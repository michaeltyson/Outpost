// Modified by Michael Tyson for Outpost.
import AVFoundation
import SwiftUI

extension EnvironmentValues {
    @Entry var startCodexVoice: Binding<Bool>?
    @Entry var codexVoiceActive = false
}

struct VoiceModeComposer: ViewModifier {
    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage("outpost.voiceDisclosure") private var disclosed = false
    @State private var requested = false
    @State private var showDisclosure = false
    let thread: CodexThread
    @ObservedObject var dictation: VoiceInputCoordinator
    let dismissKeyboard: () -> Void

    private var call: CodexVoiceSession { codex.voiceSession }

    private var canStart: Bool {
        codex.isInitialized && codex.isConnected && thread.runtimeProvider == .codex
            && thread.id == codex.activeThreadId && !dictation.isInputActive
            && !call.blocksPromotion && codex.routePromotionID == nil
    }

    func body(content: Content) -> some View {
        content
        .environment(\.codexVoiceActive, call.active)
        .environment(\.startCodexVoice, canStart ? $requested : nil)
        .onChange(of: codex.activeThreadId, initial: true) { _, active in
            guard active == thread.id, call.consumeNavigation(thread.id, on: codex), scenePhase == .active else { return }
            begin()
        }
        .onChange(of: requested) { _, value in
            guard value else { return }
            requested = false
            requestVoice()
        }
        .alert("Start Codex voice mode?", isPresented: $showDisclosure) {
            Button("Start voice") {
                disclosed = true
                begin()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Audio goes directly to OpenAI. Codex can use this chat and workspace context and perform tasks with your existing permissions. Your unsent draft stays here.")
        }
        .alert("Voice mode", isPresented: Binding(
            get: { call.failure != nil && codex.activeThreadId == thread.id },
            set: { if !$0 { call.failure = nil } }
        )) {
            if AVAudioApplication.shared.recordPermission == .denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(call.failure ?? "") }
    }

    private func requestVoice() {
        if disclosed { begin() } else { showDisclosure = true }
    }

    private func begin() {
        guard canStart else { return }
        dismissKeyboard()
        call.begin(in: codex, threadID: thread.id)
    }
}

struct VoiceCallBar: View {
    let call: CodexVoiceSession
    let activeTurnID: String?
    let isThreadRunning: Bool
    let isSending: Bool
    let onStopTurn: (String?) -> Void
    @ScaledMetric(relativeTo: .body) private var lineHeight: CGFloat = 22

    private var label: String {
        switch call.phase {
        case .preparing: "Preparing voice…"
        case .connecting: "Connecting…"
        case .live: call.muted ? "Muted" : "Voice live"
        case .idle: "Voice ended"
        }
    }

    var body: some View {
        let height = max(lineHeight, TurnComposerView.restingControlSize) + 12
        AdaptiveGlassContainer(spacing: 6) {
            controls
                .frame(height: height)
                .adaptiveGlass(.regular, in: Capsule())
                .clipShape(Capsule())
                .padding(.horizontal, TurnComposerView.collapsedComposerInset)
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if call.phase == .live {
                Image(systemName: call.muted ? "mic.slash.fill" : "waveform")
                    .foregroundStyle(call.muted ? Color.secondary : Color.green)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(label).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
            Spacer(minLength: 0)
            if isThreadRunning {
                ComposerStopControl(activeTurnID: activeTurnID, isSending: isSending, onStopTurn: onStopTurn)
            }
            if call.phase == .live {
                Button(action: call.toggleMute) {
                    Image(systemName: call.muted ? "mic.slash.fill" : "mic.fill")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(call.muted ? "Unmute microphone" : "Mute microphone")
            }
            Button { call.end() } label: {
                Image(systemName: "phone.down.fill")
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 34)
                    .background(.red, in: Capsule())
                    .frame(height: 44)
            }
            .accessibilityLabel("End voice call")
            .accessibilityHint("Codex keeps working on the current task.")
        }
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.trailing, 6)
    }
}


struct CodexVoiceButton: View {
    @Environment(\.startCodexVoice) private var startVoice

    var body: some View {
        if let startVoice {
            Button { startVoice.wrappedValue = true } label: {
                OutpostIcon.image(systemName: "waveform", size: 21)
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start Codex voice mode")
        }
    }
}

struct NewVoiceChatPrompt: ViewModifier {
    @Environment(\.openURL) private var openURL
    @Binding var requested: Bool
    @Binding var confirming: Bool
    @Binding var error: String?
    let worktree: Bool
    let start: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: requested) { _, value in
                if value {
                    requested = false
                    confirming = true
                }
            }
            .alert(worktree ? "Create a worktree and start voice?" : "Start a new voice chat?", isPresented: $confirming) {
                Button(worktree ? "Create worktree and start" : "Start voice", action: start)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Voice sends audio directly to OpenAI. Codex can use your workspace and perform tasks with your current permissions. Your draft moves to the new chat without being sent.")
            }
            .alert("Voice mode", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                if AVAudioApplication.shared.recordPermission == .denied {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
    }
}
