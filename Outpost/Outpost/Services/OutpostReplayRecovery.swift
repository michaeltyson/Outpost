// Hold ordinary events during canonical repair, but never hold the RPC replies
// needed to perform that repair. All access is serialized by CodexService.
import Foundation

@MainActor
final class OutpostReplayRecovery {
    var lastSeen: Int
    var events: [RPCMessage] = []
    var bytes = 0
    var task: Task<Void, Never>?
    var timeout: Task<Void, Never>?

    init(sequence: Int) {
        lastSeen = sequence
    }

    func cancel() {
        task?.cancel()
        timeout?.cancel()
    }
}

extension CodexService {
    func recoverSequence(_ sequence: Int, text: String) {
        flushAppliedRouteEvents()
        let message = try? decoder.decode(RPCMessage.self, from: Data(text.utf8))
        if let current = replayRecovery, sequence <= current.lastSeen { return }
        if replayRecovery?.lastSeen != sequence - 1 || message == nil {
            let previous = replayRecovery
            previous?.cancel()
            let repair = OutpostReplayRecovery(sequence: sequence)
            repair.events = previous?.events ?? []
            repair.bytes = previous?.bytes ?? 0
            if isRouteSession { beginRouteApprovalRecovery() }
            replayRecovery = repair
            markReplayDiscontinuityForCanonicalRefresh()
            repair.timeout = Task { [weak self, weak repair] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, let repair, replayRecovery === repair else { return }
                handleReceiveError(URLError(.networkConnectionLost))
            }
            repair.task = Task { [weak self, weak repair] in
                guard let self, let repair else { return }
                do {
                    while !isInitialized {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    try await listThreads()
                    var refreshed = Set<String>()
                    while replayRecovery === repair && !Task.isCancelled {
                        let affected = Set(repair.events.compactMap { extractThreadID(from: $0.params?.objectValue) })
                            .union(runningThreadIDs).union([activeThreadId].compactMap { $0 })
                        guard let thread = affected.subtracting(refreshed).first else { break }
                        try await loadThreadHistoryIfNeeded(threadId: thread, forceRefresh: true)
                        refreshed.insert(thread)
                    }
                    if isRouteSession && replayRecovery === repair {
                        await recoverRouteApprovals(for: repair)
                    }
                    guard replayRecovery === repair, !Task.isCancelled else { return }
                    repair.timeout?.cancel()
                    replayRecovery = nil
                    for event in repair.events { handleIncomingRPCMessage(event, allowAutomaticResponse: false) }
                    flushAllPendingStreamingDeltas()
                    advanceBridgeOutboundReplayCursor(to: repair.lastSeen)
                } catch {
                    guard replayRecovery === repair, !Task.isCancelled else { return }
                    handleReceiveError(URLError(.networkConnectionLost))
                }
            }
        }
        guard let repair = replayRecovery, let message else { return }
        repair.lastSeen = sequence
        if isRouteSession && message.id != nil && message.method != nil {
            // The route snapshot is authoritative. Never auto-answer an
            // ID-bearing historical request before seeing its resolution.
            if !isRouteApprovalRecoveryActive {
                // A fresh request after the ordered snapshot has already passed
                // the recovery boundary, even if its task has not resumed yet.
                handleIncomingRPCMessage(message)

            }
            return
        }
        if isRouteSession && message.method == "serverRequest/resolved" {
            handleIncomingRPCMessage(message)
            return
        }
        if message.method == nil {
            handleIncomingRPCMessage(message)
            return
        }
        repair.bytes += text.utf8.count
        guard repair.bytes <= codexWebSocketMaximumMessageSizeBytes, repair.events.count < 2048 else {
            handleReceiveError(URLError(.networkConnectionLost))
            return
        }
        repair.events.append(message)
    }
}
