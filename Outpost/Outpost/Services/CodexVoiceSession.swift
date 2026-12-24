// Modified by Michael Tyson for Outpost.
import AVFoundation
import Observation
import UIKit

// Follow new-chat setup through nested worktree, rootless folder and thread
// RPCs. A stale task must never issue its next request on a replacement Mac.
enum VoiceChatCreation {
    @TaskLocal static var valid: (@MainActor @Sendable () -> Bool)?
}

@MainActor @Observable
final class CodexVoiceSession {
    enum Phase { case idle, preparing, connecting, live }
    private(set) var phase: Phase = .idle
    private(set) var muted = false
    private(set) var threadID: String?
    var failure: String?
    var active: Bool { phase != .idle }

    private var pending = 0
    var blocksPromotion: Bool { active || pending > 0 }

    // A new-chat request belongs only to the immediate navigation, never to a
    // later reopen, another connection, or a restored app session.
    private var navigation: (thread: String, generation: UUID, until: ContinuousClock.Instant)?

    func openAfterNavigation(_ thread: String, on service: CodexService) {
        navigation = (thread, service.voiceConnectionGeneration, .now + .seconds(5))
    }

    func consumeNavigation(_ thread: String, on service: CodexService) -> Bool {
        guard let navigation, navigation.thread == thread else { return false }
        self.navigation = nil
        return service.isAppInForeground && navigation.generation == service.voiceConnectionGeneration && .now < navigation.until
    }

    func opening(_ thread: String?) -> Bool {
        navigation != nil && navigation?.thread == thread
    }

    func cancelNavigation() { navigation = nil }

    private weak var service: CodexService?
    private var attempt: UUID?
    private var peer: VoicePeer?
    private var preparing: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var dispatched = false
    private var answered = false
    private var background: NSObjectProtocol?
    private let makePeer: (@escaping @Sendable (VoicePeerEvent) -> Void) -> VoicePeer
    private let permission: () async -> Bool

    init(makePeer: @escaping (@escaping @Sendable (VoicePeerEvent) -> Void) -> VoicePeer = { CodexVoicePeer(emit: $0) },
         permission: @escaping () async -> Bool = { await AVAudioApplication.requestRecordPermission() }) {
        self.makePeer = makePeer
        self.permission = permission
    }

    func begin(in service: CodexService, threadID: String) {
        guard !blocksPromotion, service.routePromotionID == nil, service.isConnected, service.activeThreadId == threadID,
              service.thread(for: threadID)?.runtimeProvider == .codex else { return }
        let id = UUID()
        self.service = service
        self.threadID = threadID
        attempt = id
        failure = nil
        phase = .preparing
        background = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { if self?.attempt == id { self?.end() } }
        }
        preparing = Task { [weak self] in
            guard let self else { return }
            let status = try? await service.sendRequest(method: "outpost/voice/status", params: .object([:]),
                                                        timeoutNanoseconds: 5_000_000_000)
            guard attempt == id else { return }
            guard status?.result?.objectValue?["version"]?.intValue == 1 else {
                return end("Voice requires a compatible Outpost companion and Codex daemon on your Mac.")
            }
            let allowed = await permission()
            guard attempt == id else { return }
            guard allowed else { return end("Allow microphone access for Outpost in Settings.") }
            phase = .connecting
            let media = makePeer { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.attempt == id else { return }
                    self.receive(event, id: id)
                }
            }
            peer = media
            media.start()
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, self?.attempt == id else { return }
                self?.end("Voice timed out. Check your network and try again.")
            }
        }
    }

    private func receive(_ event: VoicePeerEvent, id: UUID) {
        switch event {
        case .offer(let sdp):
            guard let service, let threadID, !dispatched else { return }
            // The service owns this bounded waiter even if the panel disappears.
            Task { [weak self] in
                guard let self, attempt == id else { return }
                pending += 1
                defer { pending -= 1 }
                do {
                    _ = try await service.sendRequest(method: "outpost/voice/start", params: .object([
                        "threadId": .string(threadID), "attempt": .string(id.uuidString), "sdp": .string(sdp)
                    ]), timeoutNanoseconds: 25_000_000_000, onDispatch: { self.startLease(id) })
                } catch {
                    if attempt == id { end("Codex couldn’t start voice. Reopen the chat and try again.") }
                }
            }
        case .ready:
            guard answered, phase == .connecting else { return }
            timeout?.cancel()
            phase = .live
            peer?.setMuted(muted)
        case .failed: end("Voice connection failed. Check your audio device and network.")
        case .closed: end()
        }
    }

    func receive(method: String, params: JSONValue?) {
        guard let id = attempt, let fields = params?.objectValue,
              fields["attempt"]?.stringValue == id.uuidString else { return }
        if method == "outpost/voice/ended" {
            end(phase == .live ? nil : "Codex ended voice before it connected.", notify: false)
        } else if method == "outpost/voice/answer", !answered, dispatched,
                  let sdp = fields["sdp"]?.stringValue, !sdp.isEmpty {
            answered = true
            peer?.answer(sdp)
        }
    }

    private func startLease(_ id: UUID) {
        guard attempt == id else { return }
        dispatched = true
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let self, self.attempt == id,
                      let service = self.service, let threadID = self.threadID else { return }
                let response = try? await service.sendRequest(method: "outpost/voice/keepAlive",
                    params: .object(["threadId": .string(threadID), "attempt": .string(id.uuidString)]),
                    timeoutNanoseconds: 5_000_000_000)
                guard self.attempt == id else { return }
                if response?.result?.objectValue?["ending"]?.boolValue != false {
                    self.end("Lost connection to voice on your Mac.")
                    return
                }
            }
        }
    }

    func toggleMute() {
        guard phase == .live else { return }
        muted.toggle()
        peer?.setMuted(muted)
    }

    func end(_ message: String? = nil, notify: Bool = true) {
        guard let id = attempt, let threadID else { return }
        attempt = nil
        if let background { NotificationCenter.default.removeObserver(background) }
        background = nil
        preparing?.cancel()
        preparing = nil
        timeout?.cancel()
        timeout = nil
        heartbeat?.cancel()
        heartbeat = nil
        peer?.close()
        peer = nil
        if notify, dispatched, let service, service.isConnected {
            let generation = service.voiceConnectionGeneration
            pending += 1
            Task {
                defer { pending -= 1 }
                guard service.voiceConnectionGeneration == generation else { return }
                _ = try? await service.sendRequest(method: "outpost/voice/stop",
                    params: .object(["threadId": .string(threadID), "attempt": .string(id.uuidString)]),
                    timeoutNanoseconds: 5_000_000_000)
            }
        }
        self.threadID = nil
        service = nil
        muted = false
        dispatched = false
        answered = false
        failure = message
        phase = .idle
    }

    func permitsStart(_ token: String?) -> Bool {
        guard let attempt else { return false }
        return attempt.uuidString == token && phase == .connecting
    }
}
