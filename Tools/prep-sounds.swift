// Prepares clips for SlapBack: trims silence, normalizes peak to -1 dBFS, writes AAC .m4a.
//
//   prep-sounds <input> <output.m4a>
//       one clip: trims leading/trailing silence
//   prep-sounds --split <input> <output-prefix> [max-segments] [max-seconds]
//       a recording with several takes: cuts it at pauses into <prefix>-1.m4a, -2.m4a, …
//       (loudest takes first, at most max-segments, each at most max-seconds long)
import AVFoundation

struct Audio {
    var channels: [[Float]]
    let sampleRate: Double
    var frames: Int { channels.first?.count ?? 0 }
}

func load(_ path: String) throws -> Audio {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let format = file.processingFormat
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let n = Int(buffer.frameLength)
    let data = buffer.floatChannelData!
    return Audio(channels: (0..<Int(format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: n)) },
                 sampleRate: format.sampleRate)
}

/// Max absolute sample across channels, per frame.
func envelope(_ audio: Audio) -> [Float] {
    var env = [Float](repeating: 0, count: audio.frames)
    for channel in audio.channels { for i in 0..<audio.frames { env[i] = max(env[i], abs(channel[i])) } }
    return env
}

/// Writes frames [start, end) normalized to -1 dBFS with a short fade-out.
func write(_ audio: Audio, from start: Int, to end: Int, path: String) throws -> String {
    let length = end - start
    let peak = audio.channels.map { $0[start..<end].map(abs).max() ?? 0 }.max() ?? 0
    guard peak > 0.001, length > 0 else { throw NSError(domain: "silent", code: 2) }
    let gain = 0.89 / peak
    let format = AVAudioFormat(standardFormatWithSampleRate: audio.sampleRate,
                               channels: AVAudioChannelCount(audio.channels.count))!
    let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length))!
    out.frameLength = AVAudioFrameCount(length)
    let fade = min(Int(0.03 * audio.sampleRate), length / 4)
    for (c, channel) in audio.channels.enumerated() {
        for i in 0..<length {
            var s = channel[start + i] * gain
            if i >= length - fade { s *= Float(length - i) / Float(fade) }
            out.floatChannelData![c][i] = s
        }
    }
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: audio.sampleRate,
                                   AVNumberOfChannelsKey: audio.channels.count,
                                   AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
    do {    // scoped so the file is closed (and the m4a finalized) before we return
        let file = try AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: out)
    }
    return String(format: "%@  %.2fs  gain %+.1f dB", (path as NSString).lastPathComponent,
                  Double(length) / audio.sampleRate, 20 * log10(Double(gain)))
}

let args = CommandLine.arguments
do {
    if args.count >= 4 && args[1] == "--split" {
        let audio = try load(args[2])
        let prefix = args[3]
        let maxSegments = args.count > 4 ? Int(args[4]) ?? 4 : 4
        let maxSeconds = args.count > 5 ? Double(args[5]) ?? 3.5 : 3.5
        let sr = audio.sampleRate
        let env = envelope(audio)
        let gate = (env.max() ?? 0) * 0.08                    // ~ -22 dB below the loudest take
        // active 10 ms blocks → segments, bridging pauses shorter than 0.25 s
        let block = Int(0.01 * sr)
        var segments: [(start: Int, end: Int)] = []
        var i = 0
        while i < audio.frames {
            let end = min(i + block, audio.frames)
            if env[i..<end].max()! > gate {
                if let last = segments.last, i - last.end < Int(0.25 * sr) {
                    segments[segments.count - 1].end = end
                } else {
                    segments.append((i, end))
                }
            }
            i = end
        }
        let minLength = Int(0.2 * sr), lead = Int(0.015 * sr), tail = Int(0.1 * sr), cap = Int(maxSeconds * sr)
        func padded(_ s: (start: Int, end: Int)) -> (start: Int, end: Int) {
            (max(0, s.start - lead), min(audio.frames, s.end + tail, s.start + cap))
        }
        func meanLevel(_ s: (start: Int, end: Int)) -> Float {
            env[s.start..<s.end].reduce(0, +) / Float(s.end - s.start)
        }
        let candidates: [(start: Int, end: Int)] = segments.filter { $0.end - $0.start >= minLength }.map(padded)
        let usable = candidates.sorted { meanLevel($0) > meanLevel($1) }.prefix(maxSegments)   // loudest first
        for (n, segment) in usable.enumerated() {
            print(try write(audio, from: segment.start, to: segment.end, path: "\(prefix)-\(n + 1).m4a"))
        }
        if usable.isEmpty { fputs("no takes found in \(args[2])\n", stderr); exit(2) }
    } else if args.count == 3 {
        let audio = try load(args[1])
        let env = envelope(audio)
        let gate = (env.max() ?? 0) * 0.04                    // ~ -28 dB below the peak
        let first = env.firstIndex { $0 > gate } ?? 0
        let last = env.lastIndex { $0 > gate } ?? audio.frames - 1
        let start = max(0, first - Int(0.015 * audio.sampleRate))
        let end = min(audio.frames, last + Int(0.12 * audio.sampleRate))
        print(try write(audio, from: start, to: end, path: args[2]))
    } else {
        fputs("usage: prep-sounds <in> <out.m4a> | --split <in> <out-prefix> [max-segments] [max-seconds]\n", stderr)
        exit(64)
    }
} catch {
    fputs("failed: \(args.dropFirst().joined(separator: " ")): \(error)\n", stderr)
    exit(1)
}
