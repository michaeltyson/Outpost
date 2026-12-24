import AVFoundation

// Both helpers are confined to one serial audio tap for the life of a recording.
nonisolated final class SpeechBufferConverter: @unchecked Sendable {
    private let converter: AVAudioConverter

    init(from source: AVAudioFormat, to target: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: source, to: target) else {
            throw CocoaError(.formatting)
        }
        converter.primeMethod = .none
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = converter.outputFormat
        let frames = ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames) + 16)
        else { return nil }
        var supplied = false
        let status = converter.convert(to: output, error: nil) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }
}

nonisolated final class SpeechMeter: @unchecked Sendable {
    static let meterWindowSeconds = 0.08
    private let sampleRate: Double
    private var frames = 0
    private var last = 0
    private var peak: Float = 0

    init(sampleRate: Double) { self.sampleRate = sampleRate }

    func sample(_ buffer: AVAudioPCMBuffer) -> (duration: Double, level: CGFloat)? {
        let count = Int(buffer.frameLength)
        if let samples = buffer.floatChannelData?[0] {
            for i in 0..<count { peak = max(peak, abs(samples[i])) }
        }
        frames += count
        guard Double(frames - last) >= sampleRate * Self.meterWindowSeconds else { return nil }
        last += Int(sampleRate * Self.meterWindowSeconds)
        defer { peak = 0 }
        return (Double(frames) / sampleRate, CGFloat(min(1, sqrt(peak))))
    }
}

/// Serializes tap delivery with the final drain after the audio engine stops.
nonisolated final class SpeechPauseFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var compressor: SpeechPauseCompressor
    private let format: AVAudioFormat
    private let sink: @Sendable (AVAudioPCMBuffer) -> Void
    private var finished = false

    init(format: AVAudioFormat, sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.format = format
        self.sink = sink
        compressor = SpeechPauseCompressor(sampleRate: format.sampleRate)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !finished, let channel = buffer.floatChannelData?[0] else { return }
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            emit(compressor.process(samples))
        }
    }

    func finish() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            emit(compressor.finish())
        }
    }

    private func emit(_ samples: [Float]) {
        // AVAudioConverter may request only part of a long restored pause.
        // Deliver tap-sized blocks so it consumes every sample before the next call.
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            let block = min(1024, 2 * Int((format.sampleRate / 100).rounded()))
            for start in stride(from: 0, to: source.count, by: block) {
                let count = min(block, source.count - start)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                      let channel = buffer.floatChannelData?[0] else { return }
                buffer.frameLength = buffer.frameCapacity
                channel.update(from: base.advanced(by: start), count: count)
                sink(buffer)
            }
        }
    }
}
