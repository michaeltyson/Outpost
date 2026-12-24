// Run with swiftc Services/Speech{PauseCompressor,BufferConverter}.swift ../scripts/CheckSpeechPauses.swift -o /tmp/check-pauses && /tmp/check-pauses
import AVFoundation
import os

@main
struct CheckSpeechPauses {
    static func filtered(_ audio: [Float], rate: Int, chunk: Int) -> [Float] {
        var compressor = SpeechPauseCompressor(sampleRate: Double(rate))
        var result = [Float]()
        audio.withUnsafeBufferPointer { samples in
            for start in stride(from: 0, to: samples.count, by: chunk) {
                let part = samples[start..<min(start + chunk, samples.count)]
                result += compressor.process(UnsafeBufferPointer(rebasing: part))
            }
        }
        result += compressor.finish()
        precondition(compressor.finish().isEmpty)
        return result
    }

    // Count the samples delivered to Apple's typical 16 kHz input, including
    // the large burst released when a gap reaches three seconds.
    static func checkConversion(rate: Double) throws {
        let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                   channels: 1, interleaved: false)!
        let converter = try SpeechBufferConverter(from: mono, to: target)
        let frames = OSAllocatedUnfairLock(initialState: 0)
        let filter = SpeechPauseFilter(format: mono) { buffer in
            let converted = converter.convert(buffer)!
            frames.withLock { $0 += Int(converted.frameLength) }
        }
        for (seconds, level) in [(0.5, 0.05), (1.5, 0.0), (0.5, 0.0005), (3.0, 0.0), (0.5, 0.002)] {
            var remaining = Int(seconds * rate)
            while remaining > 0 {
                let count = min(1024, remaining)
                let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(count))!
                buffer.frameLength = buffer.frameCapacity
                buffer.floatChannelData![0].initialize(repeating: Float(level), count: count)
                filter.append(buffer)
                remaining -= count
            }
        }
        filter.finish()
        precondition(frames.withLock { $0 } == 79_200) // 4.95 seconds
    }

    static func main() throws {
        for rate in [16_000, 44_100, 48_000] {
            try checkConversion(rate: Double(rate))
            let window = rate / 100
            let speech = [Float](repeating: -0.15, count: 20 * window)
            for gap in [0, 30, 59, 60, 100, 200, 299, 300, 500] {
                let quiet = (0..<(gap * window)).map { Float($0 % 19) / 100_000 }
                let retained = (60..<300).contains(gap)
                    ? Array(quiet.prefix(30 * window) + quiet.suffix(15 * window)) : quiet
                let audio = speech + quiet + speech + [0.1, -0.2]
                for chunk in [317, 1024, audio.count] {
                    let actual = filtered(audio, rate: rate, chunk: chunk)
                    precondition(actual == speech + retained + speech + [0.1, -0.2])
                }
                precondition(filtered(speech + quiet, rate: rate, chunk: 4096) == speech + retained)
            }

            // A low-pitched background hum can exceed the -40 dB peak ceiling
            // while the frequency range carrying whispered words goes quiet.
            let voice = (0..<(rate / 2)).map { 0.1 * sin(2 * Float.pi * 1500 * Float($0) / Float(rate)) }
            let hum = (0..<rate).map { 0.015 * sin(2 * Float.pi * 100 * Float($0) / Float(rate)) }
            let compressed = filtered(voice + hum + voice, rate: rate, chunk: 1024)
            precondition(compressed.starts(with: voice) && compressed.suffix(voice.count).elementsEqual(voice))
            precondition(abs(compressed.count - 145 * window) <= 2 * window)

            // Even after loud speech, changing low-level sounds must survive.
            for peak: Float in [0.005, 0.001, 0.0003] {
                let soft = (0..<(2 * rate)).map { ($0 / (10 * window)).isMultiple(of: 2) ? peak : peak / 4 }
                let audio = speech + soft + speech
                precondition(filtered(audio, rate: rate, chunk: 511) == audio)
                let steady = [Float](repeating: peak, count: rate)
                precondition(filtered(steady, rate: rate, chunk: 511) == steady)
            }
        }
        print("Passed pause boundaries, retained edges, drain, chunking and quiet speech checks.")
    }
}
