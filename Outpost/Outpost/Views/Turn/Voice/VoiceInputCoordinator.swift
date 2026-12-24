// Modified by Michael Tyson for Outpost.
import AVFoundation
import Combine
import Speech
import SwiftUI

@MainActor
final class VoiceInputCoordinator: ObservableObject {
    private enum Phase { case idle, preparing, listening, finishing }
    @Published private var phase = Phase.idle
    @Published private(set) var recovery: VoiceRecoveryPresentation?
    @Published private(set) var audioLevels: [CGFloat] = []
    @Published private(set) var recordingDuration: TimeInterval = 0
    private var transcript = ""
    @Published private(set) var status = ""

    private var engine: AVAudioEngine?
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var endAudio: (() -> Void)?
    private var cancelRecognition: (() -> Void)?
    private var updateDraft: ((String, Bool) -> Bool)?
    private var observations = Set<AnyCancellable>()
    private var generation = 0

    var isInputActive: Bool { phase != .idle }

    func buttonPresentation() -> TurnComposerVoiceButtonPresentation {
        TurnVoiceButtonPresentationBuilder.presentation(
            isTranscribing: phase == .finishing,
            isPreflighting: phase == .preparing,
            isRecording: phase == .listening
        )
    }

    func clearRecovery() { recovery = nil }

    func handleButtonTap(viewModel: TurnViewModel, saveDraft: @escaping (Bool) -> Void) {
        if phase == .preparing { cancelInputIfNeeded(); return }
        if phase == .listening { finish(); return }
        guard phase == .idle else { return }
        clearRecovery()
        // Each hypothesis replaces the same suffix. A manual edit takes precedence.
        let original = viewModel.input
        var expected = original
        updateDraft = { text, final in
            guard viewModel.input == expected else { return false }
            let next = TurnViewModel.dictatedDraft(original: original, transcript: text)
            if next != expected {
                expected = next
                viewModel.input = next
                saveDraft(final)
            } else if final {
                saveDraft(true)
            }
            return true
        }
        phase = .preparing
        let id = generation
        work = Task {
            do {
                let allowed = await AVAudioApplication.requestRecordPermission()
                try Task.checkCancellation()
                guard allowed else { throw DictationError.permission }
                if #available(iOS 26, *), SpeechTranscriber.isAvailable,
                   let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
                    try Task.checkCancellation()
                    try await runAnalyzer(locale: locale, id: id)
                    complete(id)
                } else {
                    try await startLegacyRecognition(id: id)
                }
            } catch {
                complete(id, error: error)
            }
        }
    }

    @available(iOS 26, *)
    private func runAnalyzer(locale: Locale, id: Int) async throws {
        // Keep live revisions without the progressive preset's speed-over-accuracy bias.
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try Task.checkCancellation()
            status = "Downloading Apple’s speech model…"
            try await installation.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw DictationError.unsupported
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        endAudio = { [weak self] in
            input.finish()
            Task { [weak self] in
                do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
                catch { self?.complete(id, error: error) }
            }
        }
        cancelRecognition = {
            input.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
        try await analyzer.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        try await analyzer.start(inputSequence: stream)
        try Task.checkCancellation()
        try startMicrophone(id: id) { source in
            let converter = try SpeechBufferConverter(from: source, to: format)
            return { [weak self] buffer in
                guard let converted = converter.convert(buffer) else {
                    Task { @MainActor [weak self] in self?.complete(id, error: DictationError.audio) }
                    return
                }
                input.yield(AnalyzerInput(buffer: converted))
            }
        }

        var finalized = ""
        for try await result in transcriber.results {
            guard generation == id else { return }
            // Apple's volatile hypothesis replaces the previous unfinished phrase.
            publish(finalized + String(result.text.characters))
            if result.isFinal { finalized = transcript }
        }
    }

    private func startLegacyRecognition(id: Int) async throws {
        try Task.checkCancellation()
        guard let recognizer = SFSpeechRecognizer(locale: .current),
              recognizer.supportsOnDeviceRecognition else { throw DictationError.unsupported }
        let authorization = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable in continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        guard authorization == .authorized else { throw DictationError.permission }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let recognition = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor [weak self] in
                guard let self, generation == id else { return }
                if let text { publish(text) }
                if final || error != nil { complete(id, error: error) }
            }
        }
        endAudio = { request.endAudio() }
        cancelRecognition = { recognition.cancel() }
        try startMicrophone(id: id) { _ in { request.append($0) } }
    }

    private func startMicrophone(
        id: Int, makeSink: (AVAudioFormat) throws -> @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        try session.setActive(true)
        let engine = AVAudioEngine()
        self.engine = engine
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.audio }
        // Use the same pause policy for both recognizers. Keep metering on the
        // original tap so the waveform and elapsed time follow the microphone.
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)
        else { throw DictationError.audio }
        let downmix = format == mono ? nil : try SpeechBufferConverter(from: format, to: mono)
        let filter = SpeechPauseFilter(format: mono, sink: try makeSink(mono))
        let finishRecognition = endAudio
        endAudio = {
            filter.finish()
            finishRecognition?()
        }
        let meter = SpeechMeter(sampleRate: format.sampleRate)
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
            if let downmix {
                guard let converted = downmix.convert(buffer) else {
                    Task { @MainActor [weak self] in self?.complete(id, error: DictationError.audio) }
                    return
                }
                filter.append(converted)
            } else {
                filter.append(buffer)
            }
            guard let reading = meter.sample(buffer) else { return }
            Task { @MainActor [weak self] in
                guard let self, generation == id, phase == .listening else { return }
                recordingDuration = reading.duration
                audioLevels.append(reading.level)
                if audioLevels.count > 128 { audioLevels.removeFirst() }
            }
        }
        try engine.start()
        phase = .listening
        status = ""
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                     .AVAudioEngineConfigurationChange] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, generation == id else { return }
                    finish()
                }.store(in: &observations)
        }
    }

    private func publish(_ text: String) {
        transcript = text
        if updateDraft?(text, false) == false { cancelInputIfNeeded() }
    }

    func finish() {
        if phase == .preparing { cancelInputIfNeeded(); return }
        guard phase == .listening else { return }
        phase = .finishing
        stopMicrophone()
        endAudio?()
        let id = generation
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.complete(id, error: DictationError.timeout)
        }
    }

    private func stopMicrophone() {
        observations.removeAll()
        guard let engine else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func cancelInputIfNeeded() {
        guard isInputActive else { return }
        generation += 1
        stopMicrophone()
        work?.cancel()
        work = nil
        timeout?.cancel()
        timeout = nil
        cancelRecognition?()
        cancelRecognition = nil
        endAudio = nil
        updateDraft = nil
        status = ""
        phase = .idle
        transcript = ""
        audioLevels = []
        recordingDuration = 0
    }

    private func complete(_ id: Int, error: Error? = nil) {
        guard generation == id else { return }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = updateDraft?(text, true)
        cancelInputIfNeeded()
        if error != nil || text.isEmpty {
            let permission = error as? DictationError == .permission
            recovery = VoiceRecoveryPresentation(
                snapshot: ConnectionRecoverySnapshot(
                    title: "Dictation",
                    summary: error?.localizedDescription ?? "No speech detected. Try again.",
                    status: .actionRequired,
                    trailingStyle: permission ? .action("Open Settings") : .none
                ),
                action: permission ? .openSystemSettings : .none
            )
        }
    }
}

private enum DictationError: LocalizedError {
    case permission, unsupported, audio, timeout
    var errorDescription: String? {
        switch self {
        case .permission: "Allow microphone and speech recognition access in Settings to dictate."
        case .unsupported: "On-device dictation is unavailable for this language or device."
        case .audio: "Couldn’t read the microphone. Check your audio input and try again."
        case .timeout: "Dictation took too long to finish. Check the draft before sending."
        }
    }
}
