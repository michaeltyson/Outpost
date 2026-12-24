import Foundation
import Observation

nonisolated struct ManagedTerminalFrame: Codable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case v, op, requestID, hostID, sessionID, lease, body
    }
    var v = 1
    let op: String
    var requestID: String?
    var hostID: String?
    var sessionID: String?
    var lease: String?
    var body: [String: JSONValue] = [:]
    // Local only. Checked after any wait for capacity, immediately before encryption.
    var cancelled: (@MainActor @Sendable () -> Bool)? = nil
}

// Inspect only top-level keys. Even an invalid or mixed terminal message
// must be consumed before route control, replay or application decoding.
nonisolated enum TerminalEnvelope: Decodable {
    case other, rejected, frame(ManagedTerminalFrame)

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let key = Key(stringValue: "terminal")
        guard container.contains(key) else { self = .other; return }
        guard container.allKeys.count == 1,
              let frame = try? container.decode(ManagedTerminalFrame.self, forKey: key),
              frame.v == 1 else { self = .rejected; return }
        self = .frame(frame)
    }
}

@MainActor @Observable final class ManagedTerminalChannel {
    enum Failure: Error { case unavailable, busy, oversized, unknownDelivery, cancelledBeforeSend }
    private struct Pending {
        let request: ManagedTerminalFrame
        let continuation: CheckedContinuation<[String: JSONValue], Error>
        let timeout: Task<Void, Never>
    }

    private let replyTimeout: Duration

    init(replyTimeout: Duration = .seconds(25)) { self.replyTimeout = replyTimeout }

    private(set) var owner: UUID?
    private(set) var allowed: Bool?
    private(set) var generation = UUID()
    @ObservationIgnored private var pending: Pending?

    func bind(_ id: UUID?) {
        invalidate()
        owner = id
        allowed = nil
    }

    private func invalidate() {
        generation = UUID()
        pending?.timeout.cancel()
        pending?.continuation.resume(throwing: Failure.unknownDelivery)
        pending = nil
    }

    func receive(_ frame: ManagedTerminalFrame, from id: UUID) {
        guard id == owner, frame.v == 1 else { return }
        if frame.requestID == nil {
            guard case let .bool(value) = frame.body["allowed"] else { return }
            switch frame.op {
            case "ready" where allowed == nil: break
            case "reset", "permission":
                guard allowed != nil else { return }
                invalidate()
            default: return
            }
            allowed = value
            return
        }
        guard let pending else { return }
        let request = pending.request
        guard request.requestID == frame.requestID, request.op == frame.op,
              request.hostID == frame.hostID, request.sessionID == frame.sessionID,
              request.lease == frame.lease else { return }
        self.pending = nil
        pending.timeout.cancel()
        pending.continuation.resume(returning: frame.body)
    }

    func request(_ frame: ManagedTerminalFrame, send: @MainActor (Data, UUID) throws -> Void) async throws -> [String: JSONValue] {
        let expected = generation
        await Task.yield()
        try Task.checkCancellation()
        guard let owner, allowed == true, generation == expected else { throw Failure.unavailable }
        guard pending == nil else { throw Failure.busy }
        var message = frame
        let id = UUID().uuidString
        message.requestID = id
        let data = try JSONEncoder().encode(["terminal":message])
        guard data.count <= 32768 else { throw Failure.oversized }
        // Once sent, drain the matching reply even if the caller goes away.
        // This preserves stop-and-wait ordering and lets the cancelled viewer
        // detach its lease without invalidating unrelated sessions.
        return try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self, replyTimeout] in
                do { try await Task.sleep(for:replyTimeout) } catch { return }
                self?.abandon(id)
            }
            pending = Pending(request: message, continuation: continuation, timeout: timeout)
            do {
                try Task.checkCancellation()
                if message.cancelled?() == true { throw Failure.cancelledBeforeSend }
                try send(data, owner)
            } catch {
                guard pending?.request.requestID == id else { return }
                pending = nil
                timeout.cancel()
                continuation.resume(throwing: error)
            }
        }
    }

    private func abandon(_ id: String) {
        guard let pending, pending.request.requestID == id else { return }
        // A lost reply leaves delivery unknown, but does not replace the
        // authenticated owner. Keep its generation usable for lease cleanup.
        self.pending = nil
        pending.continuation.resume(throwing: Failure.unknownDelivery)
    }
}
