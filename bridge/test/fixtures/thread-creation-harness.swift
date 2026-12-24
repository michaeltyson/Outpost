import Foundation

struct Draft {
    let firstSendKey: String?
    var creationRequestKey: String?
    var firstSendTarget: String?
}
struct Session { let macDeviceId = "mac" }
struct Row { enum Role { case user }; let role: Role }

@MainActor final class CodexService {
    var secureSession: Session? = Session()
    var lastAppliedBridgeReplayEpoch: String? = "epoch"
    var pendingRequests: [String: CheckedContinuation<RPCMessage, Error>] = [:]
    var interruptedReplies: [String: InterruptedRouteReply] = [:]
    var transmittedMutations: Set<String> = []
    var requestTransportOverride: ((String, JSONValue?) async throws -> RPCMessage)?
    var isConnected = true
    var webSocketConnection: Int? = 1
    var webSocketTask, activeRouteSocket, activeRouteOwnerID, routePromotionID: Int?
    var routeApprovalSnapshotID: String?
    var foregroundProbeID, foregroundWakeID: UUID?
    var foregroundWakeReplyAt: ContinuousClock.Instant?
    func finishForegroundProbe() { foregroundProbeID = nil }
    var inFlightNewChatDraftIDs: Set<String> = ["draft"]
    var composerDraftsByThreadID = ["draft": Draft(firstSendKey: "draft")]
    var locallyDeletedThreadIDs: Set<String> = []
    var writes = 0

    func persistComposerDrafts() {}
    func composerDraft(for id: String) -> Draft? { composerDraftsByThreadID[id] }
    func setComposerDraft(_ draft: Draft, for id: String) { composerDraftsByThreadID[id] = draft }
    func threadHasActiveOrRunningTurn(_ id: String) -> Bool { false }
    func messages(for id: String) -> [Row] { [] }
    func applyRouteApprovalSnapshot(_ message: RPCMessage) {}
    func debugRuntimeLog(_ text: String) {}
    func scheduleRequestTimeoutIfNeeded(requestKey: String, method: String, timeoutNanoseconds: UInt64?, timeoutMessage: String?) {}
    func shouldTreatSendFailureAsDisconnect(_ error: Error) -> Bool { false }
    func handleReceiveError(_ error: Error) { fatalError() }
    func sendMessage(_ message: RPCMessage, onSendAttempt: () -> Void, shouldSend: () -> Bool) async throws {
        precondition(shouldSend())
        writes += 1
        onSendAttempt()
        retainInterruptedReplies()
        failAllPendingRequests(with: CodexServiceError.disconnected)
    }
}

@main struct Check {
    static func main() async throws {
        let service = CodexService()
        let request = Task {
            try await FirstSendContext.$recoveryKey.withValue("draft") {
                try await service.sendRequest(method: "thread/start", params: nil, requestID: .string("create"))
            }
        }
        while service.writes == 0 { await Task.yield() }
        precondition(service.interruptedReplies.count == 1)
        let result = JSONValue.object(["thread": .object(["id": .string("new")])])
        let reply = RPCMessage(id: .string("create"), result: result, includeJSONRPC: false)
        service.lastAppliedBridgeReplayEpoch = "wrong"
        service.receive(reply)
        precondition(service.interruptedReplies.count == 1 && service.composerDraft(for: "new") == nil)
        service.lastAppliedBridgeReplayEpoch = "epoch"
        service.receive(reply)
        service.receive(reply)
        precondition(service.composerDraft(for: "new") == nil)
        let response = try await request.value
        precondition(response.id == reply.id && service.writes == 1 && service.interruptedReplies.isEmpty)

        // Relaunch with the persisted recovery record but no pending RPC.
        let relaunched = CodexService()
        relaunched.inFlightNewChatDraftIDs.removeAll()
        relaunched.composerDraftsByThreadID = service.composerDraftsByThreadID
        relaunched.receive(RPCMessage(id: .string("unrelated"), result: result, includeJSONRPC: false))
        precondition(relaunched.composerDraft(for: "new") == nil)
        relaunched.receive(reply)
        precondition(relaunched.composerDraft(for: "new")?.firstSendKey == "draft")
        relaunched.composerDraftsByThreadID.removeValue(forKey: "new")
        relaunched.receive(reply)
        precondition(relaunched.composerDraft(for: "new") == nil && relaunched.writes == 0)
        print("creation replay passed")
    }
}
