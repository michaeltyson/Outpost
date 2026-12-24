import Foundation

@main struct ChannelTest {
    @MainActor static func main() async throws {
        let channel = ManagedTerminalChannel()
        let owner = UUID()
        channel.bind(owner)
        let ready = ManagedTerminalFrame(op:"ready", body:["allowed":.bool(true)])
        channel.receive(ready, from:UUID())
        precondition(channel.allowed == nil)
        channel.receive(ready, from:owner)
        do {
            _ = try await channel.request(.init(op:"pasteCommit", cancelled:{ true })) { _, _ in
                fatalError("Cancelled paste reached transport")
            }
            fatalError()
        } catch ManagedTerminalChannel.Failure.cancelledBeforeSend {}
        for extra in ["payloadText", "bridgeOutboundSeq", "routeControl"] {
            let bytes = Data(#"{"terminal":{"v":1,"op":"list","body":{}},"\#(extra)":null}"#.utf8)
            guard case .rejected = try JSONDecoder().decode(TerminalEnvelope.self, from:bytes) else { fatalError() }
        }
        let generation = channel.generation
        for op in ["pasteCommit", "status"] {
            var outstanding: ManagedTerminalFrame?
            let operation = Task {
                try await channel.request(.init(op:op, sessionID:"a", lease:"first")) { bytes, _ in
                    guard case .frame(let request) = try JSONDecoder().decode(TerminalEnvelope.self, from:bytes)
                    else { fatalError() }
                    outstanding = request
                }
            }
            while outstanding == nil { await Task.yield() }
            operation.cancel()
            await Task.yield()
            do {
                _ = try await channel.request(.init(op:"status", sessionID:"b")) { _, _ in fatalError() }
                fatalError()
            } catch ManagedTerminalChannel.Failure.busy {}
            channel.receive(outstanding!, from:owner)
            _ = try await operation.value
            precondition(channel.generation == generation)
            for frame in [ManagedTerminalFrame(op:"detach", sessionID:"a", lease:"first"),
                          ManagedTerminalFrame(op:"status", sessionID:"b", lease:"second")] {
                _ = try await channel.request(frame) { bytes, _ in
                    guard case .frame(let request) = try JSONDecoder().decode(TerminalEnvelope.self, from:bytes)
                    else { fatalError() }
                    channel.receive(request, from:owner)
                }
            }
        }
        let stalled = ManagedTerminalChannel(replyTimeout:.milliseconds(30))
        stalled.bind(owner)
        stalled.receive(ready, from:owner)
        let initial = stalled.generation
        var late: ManagedTerminalFrame?
        do {
            _ = try await stalled.request(.init(op:"pasteCommit", sessionID:"a", lease:"old")) { bytes, _ in
                guard case .frame(let frame) = try JSONDecoder().decode(TerminalEnvelope.self, from:bytes)
                else { fatalError() }
                late = frame
            }
            fatalError()
        } catch ManagedTerminalChannel.Failure.unknownDelivery {}
        precondition(stalled.generation == initial)
        let cleanup = try await stalled.request(.init(op:"detach", sessionID:"a", lease:"old")) { bytes, _ in
            stalled.receive(late!, from:owner)
            guard case .frame(var reply) = try JSONDecoder().decode(TerminalEnvelope.self, from:bytes)
            else { fatalError() }
            reply.body = ["detached":.bool(true)]
            stalled.receive(reply, from:owner)
        }
        precondition(cleanup["detached"] == .bool(true))
        let result = try await channel.request(.init(op:"list")) { bytes, route in
            precondition(route == owner)
            guard case .frame(var reply) = try JSONDecoder().decode(TerminalEnvelope.self, from:bytes) else { fatalError() }
            channel.receive(reply, from:UUID())
            reply.body = ["host":.string("one")]
            channel.receive(reply, from:owner)
        }
        precondition(result["host"] == .string("one"))
        do {
            _ = try await channel.request(.init(op:"input")) { _, _ in
                channel.bind(UUID())
                throw ManagedTerminalChannel.Failure.unavailable
            }
            fatalError()
        } catch ManagedTerminalChannel.Failure.unknownDelivery {}
        precondition(channel.allowed == nil)
        print("Terminal owner change, unknown delivery, mixed envelopes and reply matching passed")
    }
}
