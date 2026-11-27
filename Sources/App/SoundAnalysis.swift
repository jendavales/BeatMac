import AVFoundation
import Accelerate

/// Acoustic features used to rank clips from mild to furious.
///
/// All clips are peak-normalized, so raw level says little. What still differs is how
/// loud a clip *sounds* (dense, sustained shouting vs. a short muttered word) and the
/// vocal effort: shouting pushes energy into the 1–5 kHz range, calm speech does not.
struct SoundFeatures {
    /// Max momentary loudness (400 ms window, K-weighted, ≈ LUFS).
    let loudness: Double
    /// Share of 1–5 kHz energy within 80 Hz–5 kHz, 0…1 (higher = more strained/shouted).
    let brightness: Double
    let duration: Double
}

enum SoundAnalysis {
    static func analyze(_ url: URL) -> SoundFeatures? {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil,
              let channels = buffer.floatChannelData else { return nil }
        let n = Int(buffer.frameLength)
        let channelCount = Int(file.processingFormat.channelCount)
        let sampleRate = file.processingFormat.sampleRate
        guard n > 0 else { return nil }

        var mono = [Double](repeating: 0, count: n)
        for c in 0..<channelCount {
            for i in 0..<n { mono[i] += Double(channels[c][i]) / Double(channelCount) }
        }

        // ITU-R BS.1770 style K-weighting, then max momentary (400 ms) loudness.
        var k = mono
        Biquad.highShelf(f0: 1681.97, gainDB: 4.0, q: 0.7072, sampleRate: sampleRate).process(&k)
        Biquad.highPass(f0: 38.13, q: 0.5003, sampleRate: sampleRate).process(&k)
        let window = min(n, Int(0.4 * sampleRate)), hop = max(1, Int(0.1 * sampleRate))
        var maxMeanSquare = 0.0
        var start = 0
        repeat {
            var sum = 0.0
            for i in start..<(start + window) { sum += k[i] * k[i] }
            maxMeanSquare = max(maxMeanSquare, sum / Double(window))
            start += hop
        } while start + window <= n
        let loudness = -0.691 + 10 * log10(maxMeanSquare + 1e-12)

        // Vocal effort: energy above 1 kHz relative to the whole speech band.
        var band = mono
        for _ in 0..<2 {
            Biquad.highPass(f0: 80, q: 0.7071, sampleRate: sampleRate).process(&band)
            Biquad.lowPass(f0: 5000, q: 0.7071, sampleRate: sampleRate).process(&band)
        }
        var high = band
        for _ in 0..<2 { Biquad.highPass(f0: 1000, q: 0.7071, sampleRate: sampleRate).process(&high) }
        let bandEnergy = band.reduce(0) { $0 + $1 * $1 }
        let highEnergy = high.reduce(0) { $0 + $1 * $1 }

        return SoundFeatures(loudness: loudness,
                             brightness: bandEnergy > 0 ? highEnergy / bandEnergy : 0,
                             duration: Double(n) / sampleRate)
    }

    /// Intensity scores (higher = more furious): loudness and vocal effort, each
    /// standardized across the given set and weighted equally.
    static func intensityScores(_ features: [SoundFeatures]) -> [Double] {
        func z(_ values: [Double]) -> [Double] {
            let mean = values.reduce(0, +) / Double(max(values.count, 1))
            let sd = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(values.count, 1))).squareRoot()
            return values.map { sd > 0 ? ($0 - mean) / sd : 0 }
        }
        let zl = z(features.map(\.loudness))
        let zb = z(features.map(\.brightness))
        return zip(zl, zb).map { $0 + $1 }
    }
}

/// RBJ audio-EQ-cookbook biquad, direct form I.
struct Biquad {
    let b0, b1, b2, a1, a2: Double

    static func highPass(f0: Double, q: Double, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * f0 / sampleRate, alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
        return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0,
                      a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    static func lowPass(f0: Double, q: Double, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * f0 / sampleRate, alpha = sin(w) / (2 * q), c = cos(w), a0 = 1 + alpha
        return Biquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0,
                      a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    static func highShelf(f0: Double, gainDB: Double, q: Double, sampleRate: Double) -> Biquad {
        let a = pow(10, gainDB / 40), w = 2 * Double.pi * f0 / sampleRate
        let alpha = sin(w) / (2 * q), c = cos(w), s = 2 * a.squareRoot() * alpha
        let a0 = (a + 1) - (a - 1) * c + s
        return Biquad(b0: a * ((a + 1) + (a - 1) * c + s) / a0,
                      b1: -2 * a * ((a - 1) + (a + 1) * c) / a0,
                      b2: a * ((a + 1) + (a - 1) * c - s) / a0,
                      a1: 2 * ((a - 1) - (a + 1) * c) / a0,
                      a2: ((a + 1) - (a - 1) * c - s) / a0)
    }

    func process(_ x: inout [Double]) {
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in x.indices {
            let input = x[i]
            let y = b0 * input + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = input; y2 = y1; y1 = y
            x[i] = y
        }
    }
}
