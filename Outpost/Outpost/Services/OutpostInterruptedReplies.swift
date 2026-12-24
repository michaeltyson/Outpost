// Only the reply waiter survives a route failure. Never retain or resend the command.
import Foundation

// Carry the owning draft through project/worktree setup and sandbox negotiation.
// Each concurrent New Chat has its own context and each RPC its own request ID.
enum FirstSendContext {
    @TaskLocal static var recoveryKey: String?
}

struct InterruptedRouteReply {
    let token = UUID()
    let mac: String
    let epoch: String
    let continuation: CheckedContinuation<RPCMessage, Error>
}

extension CodexService {
    func trackThreadCreation(requestKey: String) {
        guard let key = FirstSendContext.recoveryKey, inFlightNewChatDraftIDs.contains(key),
              var draft = composerDraftsByThreadID[key] else { return }
        draft.creationRequestKey = requestKey
        composerDraftsByThreadID[key] = draft
        persistComposerDrafts()
    }

    // After timeout or relaunch there is no longer a caller to finish the send.
    // Restore only to the exact thread returned for this Mac's creation request.
    func recoverLateThreadCreation(_ message: RPCMessage, requestKey: String) {
        guard message.error == nil,
              let threadID = message.result?.objectValue?["thread"]?.objectValue?["id"]?.stringValue,
              !threadID.isEmpty, !locallyDeletedThreadIDs.contains(threadID),
              let (key, copy) = composerDraftsByThreadID.first(where: {
                  !inFlightNewChatDraftIDs.contains($0.key) && $0.value.firstSendKey == $0.key
                      && $0.value.creationRequestKey == requestKey
                      && $0.value.firstSendTarget == nil
              }) else { return }
        var draft = copy
        draft.creationRequestKey = nil
        composerDraftsByThreadID[key] = draft
        if composerDraft(for: threadID) == nil, !threadHasActiveOrRunningTurn(threadID),
           !messages(for: threadID).contains(where: { $0.role == .user }) {
            setComposerDraft(draft, for: threadID)
        }
        persistComposerDrafts()
    }

    func retainInterruptedReplies() {
        guard let mac = secureSession?.macDeviceId, let epoch = lastAppliedBridgeReplayEpoch else { return }
        for id in transmittedMutations {
            guard let waiter = pendingRequests.removeValue(forKey: id) else { continue }
            let reply = InterruptedRouteReply(mac: mac, epoch: epoch, continuation: waiter)
            interruptedReplies[id] = reply
            let token = reply.token
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard let self, interruptedReplies[id]?.token == token else { return }
                takeInterruptedReply(id)?.resume(throwing: URLError(.networkConnectionLost))
            }
        }
    }

    func takeInterruptedReply(_ id: String, validatingOwner: Bool = false) -> CheckedContinuation<RPCMessage, Error>? {
        guard let reply = interruptedReplies[id] else { return nil }
        if validatingOwner {
            guard reply.mac == secureSession?.macDeviceId, reply.epoch == lastAppliedBridgeReplayEpoch else { return nil }
        }
        return interruptedReplies.removeValue(forKey: id)?.continuation
    }

    func discardInterruptedReplies() {
        let replies = interruptedReplies
        interruptedReplies.removeAll()
        for reply in replies.values { reply.continuation.resume(throwing: CancellationError()) }
    }
}
