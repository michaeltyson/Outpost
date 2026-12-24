import Foundation
import Network

enum OutpostRouteSocketError: Error { case closed, invalidFrame, invalidUpgrade, timedOut }

// Resolve once, use a literal IP and scope the WebSocket to the discovery interface.
nonisolated final class OutpostRouteSocket: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "Outpost.OutpostRouteSocket", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var lastPathChange: ContinuousClock.Instant?
    private var viable = true

    // A viable path can justify a short wait, never proof of delivery.
    var pathUnavailable: Bool {
        guard let path = connection.currentPath else { return false }
        return path.status != .satisfied || (remote == nil && !path.usesInterfaceType(.wifi))
    }

    var echoPath: RouteEchoPolicy.Path {
        guard case .ready = connection.state, connection.currentPath != nil, !pathUnavailable else { return .unavailable }
        return lock.withLock {
            guard viable, !cancelled else { return .unavailable }
            if let lastPathChange, lastPathChange.duration(to: .now) < .seconds(5) { return .changing }
            return .stable
        }
    }

    private let endpoint: NWEndpoint
    let remote: ManagedRemote?

    @MainActor init(endpoint: NWEndpoint, parameters: NWParameters, remote: ManagedRemote? = nil) throws {
        self.remote = remote
        self.endpoint = endpoint
        guard case .hostPort(let host, let port) = endpoint else { throw OutpostRouteSocketError.invalidUpgrade }
        let literal: String
        switch host {
        case .ipv4(let address):
            parameters.requiredInterface = address.interface
            literal = IPv4Address(address.rawValue)!.debugDescription
        case .ipv6(let address):
            parameters.requiredInterface = address.interface
            literal = "[\(IPv6Address(address.rawValue)!.debugDescription)]"
        default: throw OutpostRouteSocketError.invalidUpgrade
        }
        guard let url = URL(string: "ws://\(literal):\(port.rawValue)/v1/route") else {
            throw OutpostRouteSocketError.invalidUpgrade
        }
        if let remote {
            guard remote.valid, remote.host == literal, remote.port == port.rawValue else {
                throw OutpostRouteSocketError.invalidUpgrade
            }
        }
        connection = NWConnection(to: .url(url), using: parameters)
    }

    @MainActor func open() async throws {
        try await waitUntilReady()
        // Only a validated literal from an invitation or authenticated profile
        // can use ordinary routing. Discovery always requires on-link Wi-Fi.
        if remote != nil { return }
        guard let path = connection.currentPath, path.status == .satisfied, path.usesInterfaceType(.wifi),
              let remote = path.remoteEndpoint,
              OutpostRouteDiscovery.verifiedCandidate(remote,
                wifiInterfaces: path.availableInterfaces.filter { $0.type == .wifi },
                records: OutpostRouteDiscovery.interfaceRecords()) == endpoint else {
            throw OutpostRouteSocketError.invalidUpgrade
        }
    }

    @MainActor func send(text: String) async throws { try await send(Data(text.utf8), opcode: .text) }
    @MainActor func sendPing() async throws { try await send(Data(), opcode: .ping) }

    @MainActor private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode) async throws {
        let context = NWConnection.ContentContext(identifier: "route", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed {
                if let error = $0 { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    // Queue the echo synchronously with counter allocation on the main actor.
    // The matching encrypted reply, rather than local write completion, proves delivery.
    @MainActor func enqueueEcho(_ text: String) {
        enqueueTransient(text, identifier: "route-echo")
    }

    @MainActor func enqueueTransient(_ text: String, identifier: String) {
        let context = NWConnection.ContentContext(identifier: identifier,
            metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: Data(text.utf8), contentContext: context, isComplete: true,
            completion: .contentProcessed { [weak self] error in
                if error != nil { self?.cancel() }
            })
    }

    func receiveText() async throws -> String {
        try await withTaskCancellationHandler {
            try await nextText()
        } onCancel: { self.cancel() }
    }

    private func nextText() async throws -> String {
        while true {
            let text: String? = try await withCheckedThrowingContinuation { continuation in
                connection.receiveMessage { data, context, _, error in
                    if let error { continuation.resume(throwing: error); return }
                    let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    if frame?.opcode == .ping || frame?.opcode == .pong { continuation.resume(returning: nil); return }
                    guard frame?.opcode == .text, let data, let text = String(data: data, encoding: .utf8) else {
                        continuation.resume(throwing: OutpostRouteSocketError.closed)
                        return
                    }
                    continuation.resume(returning: text)
                }
            }
            if let text { return text }
        }
    }

    func cancel() {
        let shouldCancel = lock.withLock { () -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldCancel { connection.cancel() }
    }

    private func waitUntilReady() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = OneShotContinuation(continuation)
                connection.stateUpdateHandler = { value in
                    switch value {
                    case .ready: state.resume(.success(()))
                    case .failed(let error): state.resume(.failure(error))
                    case .cancelled: state.resume(.failure(OutpostRouteSocketError.closed))
                    default: break
                    }
                }
                connection.pathUpdateHandler = { [weak self] _ in
                    guard let self else { return }
                    self.lock.withLock { self.lastPathChange = .now }
                }
                connection.viabilityUpdateHandler = { [weak self] viable in
                    guard let self else { return }
                    self.lock.withLock {
                        if self.viable != viable { self.lastPathChange = .now }
                        self.viable = viable
                    }
                }
                connection.start(queue: queue)
                Task {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    state.resume(.failure(OutpostRouteSocketError.timedOut))
                }
            }
        } onCancel: { cancel() }
    }
}

private nonisolated final class OneShotContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func resume(_ result: Result<Void, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}

private extension NSLock {
    nonisolated func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}
