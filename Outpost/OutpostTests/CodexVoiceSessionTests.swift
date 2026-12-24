// Modified by Michael Tyson for Outpost.
import XCTest
@testable import Outpost

@MainActor
final class CodexVoiceSessionTests: XCTestCase {
    private func service() -> CodexService {
        let service = CodexService(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        service.threads = [CodexThread(id: "chat")]
        service.activeThreadId = "chat"
        service.isConnected = true
        return service
    }

    func testNavigationIsSingleUseAndCannotSurviveBackgroundOrThreadChange() {
        let service = service()
        let call = service.voiceSession
        call.openAfterNavigation("chat", on: service)
        XCTAssertTrue(call.consumeNavigation("chat", on: service))
        XCTAssertFalse(call.consumeNavigation("chat", on: service))
        call.openAfterNavigation("chat", on: service)
        service.activeThreadId = "other"
        service.activeThreadId = "chat"
        XCTAssertFalse(call.consumeNavigation("chat", on: service))
        call.openAfterNavigation("chat", on: service)
        service.setForegroundState(false)
        XCTAssertFalse(call.opening("chat"))
    }

    func testDeniedPermissionNeverCreatesPeer() async {
        let service = service()
        service.requestTransportOverride = { method, _ in
            XCTAssertEqual(method, "outpost/voice/status")
            return RPCMessage(id: nil, result: .object(["version": .integer(1)]))
        }
        let call = CodexVoiceSession(makePeer: { emit in
            XCTFail("Created a peer without permission")
            return FakeVoicePeer(emit: emit)
        }, permission: { false })
        call.begin(in: service, threadID: "chat")
        await waitUntil { !call.active }
        XCTAssertNotNil(call.failure)
    }

    func testOnlyMatchedAnswerAllowsAudioAndHangupCannotInterruptAgent() async throws {
        let service = service()
        var requests: [String] = []
        var token: JSONValue?
        service.requestTransportOverride = { method, params in
            requests.append(method)
            if method == "outpost/voice/start" { token = params?.objectValue?["attempt"] }
            return RPCMessage(id: nil, result: .object(["version": .integer(1)]))
        }
        var media: FakeVoicePeer?
        let call = CodexVoiceSession(makePeer: { emit in
            let peer = FakeVoicePeer(emit: emit)
            media = peer
            return peer
        }, permission: { true })
        call.begin(in: service, threadID: "chat")
        await waitUntil { token != nil }
        let peer = try XCTUnwrap(media)
        let attempt = try XCTUnwrap(token)
        call.receive(method: "outpost/voice/answer", params: .object([
            "attempt": .string("wrong"), "sdp": .string("bad")
        ]))
        XCTAssertTrue(peer.actions.isEmpty)
        let answer = JSONValue.object(["attempt": attempt, "sdp": .string("answer")])
        call.receive(method: "outpost/voice/answer", params: answer)
        call.receive(method: "outpost/voice/answer", params: answer)
        await waitUntil { call.phase == .live }
        call.toggleMute()
        call.end()
        call.end()
        peer.emit(.ready)
        await waitUntil { !call.blocksPromotion }
        XCTAssertEqual(peer.actions, ["answer", "unmute", "mute", "close"])
        XCTAssertEqual(requests, ["outpost/voice/status", "outpost/voice/start", "outpost/voice/stop"])
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition())
    }
}

private nonisolated final class FakeVoicePeer: VoicePeer, @unchecked Sendable {
    let emit: @Sendable (VoicePeerEvent) -> Void
    // The session invokes this test double exclusively on the main actor.
    private(set) var actions: [String] = []
    init(emit: @escaping @Sendable (VoicePeerEvent) -> Void) { self.emit = emit }
    func start() { emit(.offer("offer")) }
    func answer(_ sdp: String) { actions.append(sdp); emit(.ready) }
    func setMuted(_ muted: Bool) { actions.append(muted ? "mute" : "unmute") }
    func close() { actions.append("close") }
}
