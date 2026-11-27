import AVFoundation
import Foundation

/// A set of clips living in ~/Library/Application Support/SlapBack/<name> so they can
/// be added or removed by hand ("Sounds" for slaps, "Turn Sounds" for turns). The
/// bundled clips are copied there on first launch.
///
/// Every clip is analyzed on load (see SoundAnalysis) and ranked from mild to
/// furious, so a slap's force (or a turn's speed) can pick a matching clip — clips
/// added later are ranked automatically too.
final class SoundBank {
    static let audioExtensions: Set<String> = ["m4a", "mp3", "wav", "aif", "aiff", "caf", "aac"]
    static let rootFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SlapBack", isDirectory: true)
    /// Shared by all banks so a new clip always cuts off the previous one.
    private static weak var current: AVAudioPlayer?

    struct Pick {
        let name: String
        let rank: Int          // 1 = mildest
        let count: Int
    }

    let folder: URL
    private let bundledFolder: String
    /// All clips, mildest first.
    private(set) var ranked: [URL] = []
    var count: Int { ranked.count }
    private var players: [URL: AVAudioPlayer] = [:]
    private var features: [URL: SoundFeatures] = [:]
    private var bag: [URL] = []
    private var recent: [URL] = []

    /// How many neighbouring clips (by rank) a given force may choose from.
    private var windowSize: Int { min(count, max(3, count / 7)) }

    /// - Parameters:
    ///   - name: folder name under ~/Library/Application Support/SlapBack
    ///   - bundled: folder inside the app's Resources holding the default clips
    init(name: String, bundled: String) {
        folder = Self.rootFolder.appendingPathComponent(name, isDirectory: true)
        bundledFolder = bundled
        installBundledSoundsIfNeeded()
        reload()
    }

    private func installBundledSoundsIfNeeded() {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: folder.path),
              let bundled = Bundle.main.resourceURL?.appendingPathComponent(bundledFolder) else { return }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in (try? fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
        }
    }

    /// Restores any bundled clips that are missing from the user's folder.
    func restoreBundledSounds() {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent(bundledFolder) else { return }
        for file in (try? fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil)) ?? [] {
            let dest = folder.appendingPathComponent(file.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: file, to: dest) }
        }
        reload()
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let found = Set(files.filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) })
        guard found != Set(ranked) else { return }

        players = players.filter { found.contains($0.key) }
        features = features.filter { found.contains($0.key) }
        for url in found where players[url] == nil {
            guard let player = try? AVAudioPlayer(contentsOf: url),
                  let analysis = SoundAnalysis.analyze(url) else { continue }
            player.prepareToPlay()                        // pre-decode for instant playback
            players[url] = player
            features[url] = analysis
        }
        let usable = found.filter { players[$0] != nil }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let scores = SoundAnalysis.intensityScores(usable.map { features[$0]! })
        ranked = zip(usable, scores).sorted { $0.1 < $1.1 }.map(\.0)
        bag = []
        recent = recent.filter { found.contains($0) }
    }

    func name(of url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    /// Picks a clip whose intensity matches `force` (0 = gentlest slap, 1 = hardest):
    /// one of the few clips ranked closest to that position, avoiding recent repeats.
    @discardableResult
    func play(force: Double, volume: Float) -> Pick? {
        guard count > 0 else { return nil }
        let jitter = Double.random(in: -0.5...0.5)
        let target = max(0, min(1, force)) * Double(count - 1) + jitter
        let nearest = ranked.indices.sorted { abs(Double($0) - target) < abs(Double($1) - target) }
            .prefix(windowSize)
        let fresh = nearest.filter { !recent.contains(ranked[$0]) }
        guard let index = (fresh.isEmpty ? Array(nearest) : fresh).randomElement() else { return nil }
        return play(ranked[index], volume: volume)
    }

    /// Random order without repeats until every clip has been played once.
    @discardableResult
    func playRandom(volume: Float) -> Pick? {
        if bag.isEmpty {
            bag = ranked.shuffled()
            if bag.count > 1, let last = recent.last, bag.last == last { bag.swapAt(0, bag.count - 1) }
        }
        guard let url = bag.popLast() else { return nil }
        return play(url, volume: volume)
    }

    @discardableResult
    func play(_ url: URL, volume: Float) -> Pick? {
        guard let player = players[url] else { return nil }
        Self.current?.stop()
        player.currentTime = 0
        player.volume = max(0, min(1, volume))
        guard player.play() else { return nil }
        Self.current = player
        recent.append(url)
        if recent.count > 3 { recent.removeFirst() }
        return Pick(name: name(of: url), rank: (ranked.firstIndex(of: url) ?? 0) + 1, count: count)
    }
}
