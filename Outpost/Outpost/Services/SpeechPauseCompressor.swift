import Foundation

/// Shorten thinking pauses in the recognizer's audio clock only. Work in 10 ms
/// windows independent of tap buffer boundaries, keeping the original samples.
nonisolated struct SpeechPauseCompressor {
    private let windowSize: Int
    private var window: [Float] = []
    private var held: [Float] = []
    private var quietWindows = 0
    private static let referenceWindows = 75
    private var recentPeaks = [Float](repeating: 0, count: referenceWindows)
    private var recentBandPower = [Float](repeating: 0, count: referenceWindows)
    private var previousBandPower: Float = 0
    private var bandCeiling: Float = 0
    private var band: SpeechBand
    private var peakIndex = 0
    private var pauseCeiling: Float = 0
    private var minimumPower = Float.infinity
    private var maximumPower: Float = 0

    init(sampleRate: Double) {
        band = SpeechBand(rate: sampleRate)
        windowSize = max(1, Int((sampleRate / 100).rounded()))
        window.reserveCapacity(windowSize)
        held.reserveCapacity(270 * windowSize)
    }

    mutating func process(_ samples: UnsafeBufferPointer<Float>) -> [Float] {
        var output: [Float] = []
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + windowSize - window.count)
            window.append(contentsOf: samples[offset..<end])
            offset = end
            if window.count == windowSize {
                consume(into: &output)
                window.removeAll(keepingCapacity: true)
            }
        }
        return output
    }

    mutating func finish() -> [Float] {
        var output: [Float] = []
        flush(into: &output)
        output.append(contentsOf: window)
        window.removeAll()
        return output
    }

    private mutating func consume(into output: inout [Float]) {
        var peak: Float = 0
        var energy: Float = 0
        var bandEnergy: Float = 0
        for sample in window {
            peak = max(peak, abs(sample))
            energy += sample * sample
            let filtered = band.process(sample)
            bandEnergy += filtered * filtered
        }

        // In addition to Mumbles' -40 dBFS ceiling, require 20 dB of contrast
        // with recent speech. Freeze the reference while a pause is in progress.
        // Near-digital silence can qualify even before the first word.
        let power = max(energy / Float(windowSize), 1e-13)
        let bandPower = bandEnergy / Float(windowSize)
        if quietWindows == 0 {
            pauseCeiling = min(0.01, max(0.00001, (recentPeaks.max() ?? 0) * 0.1))
            // Low-frequency noise can exceed the peak ceiling during a pause.
            // Above 500 Hz require both -49 dBFS RMS and 15 dB below speech.
            bandCeiling = min(0.0000126, (recentBandPower.max() ?? 0) / 32)
        }
        recentPeaks[peakIndex] = peak
        // Require two consecutive windows so a single click cannot set the reference.
        recentBandPower[peakIndex] = min(previousBandPower, bandPower)
        previousBandPower = bandPower
        peakIndex = (peakIndex + 1) % recentPeaks.count
        // Allow 3 dB of variation in steady noise. Only relax the peak limit
        // by 10 dB for rumble, keeping digital silence on the steady path.
        let steady = peak < pauseCeiling && power <= minimumPower * 2 && power * 2 >= maximumPower
        let rumble = peak < pauseCeiling * 3.2 && bandPower < bandCeiling && power > 1e-12
        guard steady || rumble else {
            flush(into: &output)
            output.append(contentsOf: window)
            return
        }
        minimumPower = min(minimumPower, power)
        maximumPower = max(maximumPower, power)
        quietWindows += 1
        if quietWindows <= 30 || quietWindows > 300 {
            output.append(contentsOf: window)
        } else {
            held.append(contentsOf: window)
            if quietWindows == 300 {
                // At three seconds release the whole pause for phrase completion.
                output.append(contentsOf: held)
                held.removeAll(keepingCapacity: true)
            }
        }
    }

    private mutating func flush(into output: inout [Float]) {
        // Under 600 ms, restore the full gap. Otherwise keep the last 150 ms
        // alongside the 300 ms already emitted, protecting the next word's onset.
        if !held.isEmpty {
            output.append(contentsOf: held.suffix(quietWindows >= 60 ? 15 * windowSize : held.count))
            held.removeAll(keepingCapacity: true)
        }
        quietWindows = 0
        minimumPower = .infinity
        maximumPower = 0
    }
}

/// Second-order Butterworth high-pass used for detection only. The recognizer
/// always receives the original, unfiltered audio at its original volume.
private nonisolated struct SpeechBand {
    private let b: Float
    private let a1: Float
    private let a2: Float
    private var z1: Float = 0
    private var z2: Float = 0

    init(rate: Double) {
        let k = tan(Double.pi * 500 / rate)
        let norm = 1 / (1 + sqrt(2.0) * k + k * k)
        b = Float(norm)
        a1 = Float(2 * (k * k - 1) * norm)
        a2 = Float((1 - sqrt(2.0) * k + k * k) * norm)
    }

    mutating func process(_ sample: Float) -> Float {
        let y = b * sample + z1
        z1 = -2 * b * sample - a1 * y + z2
        z2 = b * sample - a2 * y
        return y
    }
}
