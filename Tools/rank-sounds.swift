// Prints the clips in a folder ranked from mild to furious (same scoring as the app).
// Build together with Sources/App/SoundAnalysis.swift:
//   swiftc -parse-as-library Tools/rank-sounds.swift Sources/App/SoundAnalysis.swift -o build/rank-sounds
//   build/rank-sounds Resources/Sounds
import Foundation

@main
struct RankSounds {
  static func main() {
let folder = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/Sounds")
let urls = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
    .filter { ["m4a", "mp3", "wav", "aif", "aiff", "caf"].contains($0.pathExtension.lowercased()) }
let analyzed = urls.compactMap { url in SoundAnalysis.analyze(url).map { (url, $0) } }
let scores = SoundAnalysis.intensityScores(analyzed.map(\.1))
let ranked = zip(analyzed, scores).sorted { $0.1 < $1.1 }

print("rank\tscore\tLUFS\tbright\tdur\tfile")
for (i, ((url, f), score)) in ranked.enumerated() {
    print(String(format: "%2d\t%+.2f\t%.1f\t%.2f\t%.1fs\t%@", i + 1, score, f.loudness, f.brightness, f.duration,
                 url.deletingPathExtension().lastPathComponent))
}
  }
}
