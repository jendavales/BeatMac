import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let sounds = SoundBank(name: "Sounds", bundled: "Sounds")                 // slaps: swearing
    private let turnSounds = SoundBank(name: "Turn Sounds", bundled: "TurnSounds")    // turns: whoa / dizzy / screams
    private let sensor = MotionSensor()              // read directly, no root needed on most Macs
    private let listener = SensorListener()          // fallback: events from the root helper
    private var statusItem: NSStatusItem!
    /// Keeps macOS from App-Napping us. A menu bar app with no windows otherwise gets
    /// suspended for many seconds at a time and misses every slap and turn meanwhile
    /// (seen: 19 s gaps while a separate process kept receiving 805 Hz).
    private var appNapBlocker: NSObjectProtocol?

    // live state
    private var localHz = 0
    private var localLevel = 0.0
    private var localSilentSeconds = 0
    private var loggedStreaming = false
    private var heartbeat: Timer?
    private var lastAlive: Date?                     // last heartbeat from the helper
    private var sensorHz = 0
    private var gyroHz = 0
    private var gyroLevel = 0.0
    private var helperTurnAngle = 0.0
    private var helperTurnHandled = false
    private var lastHit: (g: Double, outcome: String, at: Date)?
    private var lastTurn: (turn: RotationEvent, played: Bool, at: Date)?
    private var lastSwear: (pick: SoundBank.Pick, force: Double)?
    private var lastPlayedAt = Date.distantPast
    private var flashTimer: Timer?
    private var menuTimer: Timer?

    // menu items that change
    private let enabledItem = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "e")
    private let sensorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastHitItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastTurnItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastSwearItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let rotationItem = NSMenuItem(title: "Swear When Turned", action: #selector(toggleRotation), keyEquivalent: "")
    private var rotationLabel: NSTextField!
    private let countItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let matchItem = NSMenuItem(title: "Harder Slap → Angrier Swear", action: #selector(toggleMatch), keyEquivalent: "")
    private let forceItem = NSMenuItem(title: "Louder When You Slap Harder", action: #selector(toggleForce), keyEquivalent: "")
    private let soundsMenuItem = NSMenuItem(title: "Slap Sounds, Mild → Furious", action: nil, keyEquivalent: "")
    private var soundsMenuSnapshot: [URL] = []
    private let turnSoundsMenuItem = NSMenuItem(title: "Turn Sounds, Slow → Fast", action: nil, keyEquivalent: "")
    private var turnSoundsMenuSnapshot: [URL] = []
    private let installItem = NSMenuItem(title: "", action: #selector(installHelper), keyEquivalent: "")
    private let uninstallItem = NSMenuItem(title: "Uninstall Sensor Helper…", action: #selector(uninstallHelper), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private var sensitivityLabel: NSTextField!
    private var volumeLabel: NSTextField!

    static let cooldown: TimeInterval = 0.5
    static let helperPlist = "/Library/LaunchDaemons/\(SlapProtocol.helperLabel).plist"

    // MARK: settings

    private var enabled: Bool {
        get { defaults.object(forKey: "enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "enabled") }
    }
    /// 0…1, right = more sensitive
    private var sensitivity: Double {
        // ≈ 0.13 g. Calibrated on an M4 MacBook Pro: light slaps peak at 0.13–0.19 g,
        // firm ones at 0.3–0.8 g, clicks, typing and handling reach up to ~0.10 g.
        get { defaults.object(forKey: "sensitivity") as? Double ?? 0.49 }
        set { defaults.set(newValue, forKey: "sensitivity") }
    }
    private var volume: Double {
        get { defaults.object(forKey: "volume") as? Double ?? 0.9 }
        set { defaults.set(newValue, forKey: "volume") }
    }
    private var volumeFollowsForce: Bool {
        get { defaults.object(forKey: "volumeFollowsForce") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "volumeFollowsForce") }
    }
    /// Pick clips by slap force (mild ↔ furious) instead of at random.
    private var swearFollowsForce: Bool {
        get { defaults.object(forKey: "swearFollowsForce") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "swearFollowsForce") }
    }
    private var slapCount: Int {
        get { defaults.integer(forKey: "slapCount") }
        set { defaults.set(newValue, forKey: "slapCount") }
    }
    private var turnCount: Int {
        get { defaults.integer(forKey: "turnCount") }
        set { defaults.set(newValue, forKey: "turnCount") }
    }
    private var reactToRotation: Bool {
        get { defaults.object(forKey: "reactToRotation") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "reactToRotation") }
    }
    /// Degrees the Mac must be turned before it swears.
    private var rotationAngle: Double {
        get { defaults.object(forKey: "rotationAngle") as? Double ?? 45 }
        set { defaults.set(newValue, forKey: "rotationAngle"); sensor.rotationDetector.minAngle = newValue }
    }
    static let rotationAngleRange = SlapProtocol.minTurnAngle...180.0

    /// Minimum peak acceleration (g) that counts as a slap. Log scale 0.8 g … 0.02 g.
    private var threshold: Double {
        exp(log(0.8) + (log(0.02) - log(0.8)) * sensitivity)
    }

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("launch — \(sounds.count) slap + \(turnSounds.count) turn sounds in \(SoundBank.rootFolder.path)")
        appNapBlocker = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Listening to the motion sensor for slaps and turns")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIdleIcon()
        statusItem.menu = buildMenu()

        sensor.onHit = { [weak self] g, rotation in MainActor.assumeIsolated { self?.handleHit(g, rotation: rotation) } }
        sensor.onMovedBump = { [weak self] g, reason in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastHit = (g, " (Mac was being handled)", Date())
                if g >= self.threshold {
                    Log.write(String(format: "bump %.3f g ignored: %@", g, reason))
                }
            }
        }
        sensor.onTurn = { [weak self] turn in MainActor.assumeIsolated { self?.handleTurn(turn) } }
        sensor.rotationDetector.onTurnEnded = { [weak self] angle, peak, duration in
            MainActor.assumeIsolated {
                guard let self, angle >= 10 else { return }      // calibration record of every real turn
                Log.write(String(format: "turn ended: %.0f° · peak %.0f°/s · %.2f s%@", angle, peak, duration,
                                 angle < self.rotationAngle ? " (below the \(Int(self.rotationAngle))° setting)" : ""))
            }
        }
        sensor.rotationDetector.minAngle = rotationAngle
        let openResult = sensor.open()
        Log.write(openResult == kIOReturnSuccess ? "motion sensor opened"
                                                 : String(format: "motion sensor open failed: 0x%08x", openResult))
        heartbeat = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sensorHeartbeat() }
        }
        RunLoop.main.add(heartbeat!, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated { _ = self?.sensor.open() }
            }
        }

        listener.onHit = { [weak self] g in
            MainActor.assumeIsolated {
                guard let self, !self.localSensorLive else { return }   // avoid double triggers
                self.handleHit(g)
            }
        }
        listener.onTurn = { [weak self] turn in
            MainActor.assumeIsolated {
                // The helper streams the running angle of each turn; fire once per turn at our threshold.
                guard let self, !self.sensor.gyroscope.isLive else { return }
                if turn.angle < self.helperTurnAngle { self.helperTurnHandled = false }   // a new turn
                self.helperTurnAngle = turn.angle
                guard !self.helperTurnHandled, turn.angle >= self.rotationAngle else { return }
                self.helperTurnHandled = true
                self.handleTurn(turn)
            }
        }
        listener.onSimulatedHit = { [weak self] g in MainActor.assumeIsolated { self?.handleHit(g) } }
        listener.onSimulatedTurn = { [weak self] turn in MainActor.assumeIsolated { self?.handleTurn(turn) } }
        listener.onAlive = { [weak self] hz, _ in
            MainActor.assumeIsolated {
                self?.lastAlive = Date()
                self?.sensorHz = hz
            }
        }
        guard listener.start(port: SlapProtocol.port) else {
            let alert = NSAlert()
            alert.messageText = "SlapBack is already running"
            alert.informativeText = "UDP port \(SlapProtocol.port) is in use, most likely by another SlapBack."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        // First run: offer to install the root helper if no sensor data shows up.
        if CommandLine.arguments.contains("--no-helper-prompt") { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.localSensorLive, self.lastAlive == nil,
                  !FileManager.default.fileExists(atPath: Self.helperPlist) else { return }
            self.offerHelperInstall()
        }
    }

    // MARK: sensor

    private var localSensorLive: Bool { sensor.accelerometer.isLive }

    private func sensorHeartbeat() {
        localHz = sensor.accelerometer.takeReportCount()
        localLevel = sensor.slapDetector.maxSinceReset
        sensor.slapDetector.maxSinceReset = 0
        gyroHz = sensor.gyroscope.takeReportCount()
        gyroLevel = sensor.rotationDetector.maxSpeedSinceReset
        sensor.rotationDetector.maxSpeedSinceReset = 0
        if localHz > 0 {
            if localSilentSeconds > 0 || !loggedStreaming {
                Log.write(String(format: "sensor streaming · accel %d Hz · noise %.4f g · gyro %d Hz",
                                 localHz, sensor.slapDetector.noise, gyroHz))
                loggedStreaming = true
            }
            localSilentSeconds = 0
            return
        }
        if localSilentSeconds == 2 { Log.write("sensor silent") }
        localSilentSeconds += 1
        if localSilentSeconds % 5 == 0 { sensor.open() }     // e.g. after sleep
    }

    // MARK: slaps

    /// `rotation`: net orientation change (deg) around the bump (nil when it came from the helper).
    private func handleHit(_ g: Double, rotation: Double? = nil) {
        let now = Date()
        let isSlap = enabled && g >= threshold && now.timeIntervalSince(lastPlayedAt) >= Self.cooldown
        lastHit = (g, isSlap ? " · 🤬" : g >= threshold ? "" : " (too soft)", now)
        let rock = rotation.map { String(format: " (moved %.1f°)", $0) } ?? ""
        guard isSlap else {
            if g >= threshold * 0.5 || defaults.bool(forKey: "verboseLog") {
                Log.write(String(format: "hit %.3f g%@ ignored (threshold %.3f)", g, rock, threshold))
            }
            return
        }
        lastPlayedAt = now
        slapCount += 1
        swear(force: force(of: g), event: String(format: "SLAP %.3f g%@", g, rock), bank: sounds)
    }

    private func handleTurn(_ turn: RotationEvent) {
        let now = Date()
        let play = enabled && reactToRotation && now.timeIntervalSince(lastPlayedAt) >= Self.cooldown
        lastTurn = (turn, play, now)
        let description = String(format: "TURN %.0f° · peak %.0f°/s", turn.angle, turn.peakSpeed)
        guard play else {
            Log.write("\(description) ignored")
            return
        }
        lastPlayedAt = now
        turnCount += 1
        // Turns get their own themed clips; fall back to the swears if that folder is empty.
        swear(force: turnForce(of: turn.peakSpeed), event: description,
              bank: turnSounds.count > 0 ? turnSounds : sounds)
    }

    /// Plays a clip from `bank` matching `force` (0…1) — angrier and louder for harder
    /// slaps / faster turns.
    private func swear(force f: Double, event: String, bank: SoundBank) {
        let playVolume = Float(volumeFollowsForce ? volume * (0.3 + 0.7 * f) : volume)
        let pick = swearFollowsForce ? bank.play(force: f, volume: playVolume)
                                     : bank.playRandom(volume: playVolume)
        if let pick {
            lastSwear = (pick, f)
            Log.write(String(format: "%@ · force %3.0f %% → #%d/%d %@",
                             event, f * 100, pick.rank, pick.count, pick.name))
        } else {
            Log.write("\(event) → (no sounds)")
        }
        flashIcon()
    }

    /// Turning speed to force (log scale): 50°/s or slower = 0, 500°/s or faster = 1.
    /// Calibrated on an M4 MacBook Pro: ordinary hand turns peaked at 167–299°/s ≈ 52–78 %,
    /// so a slow deliberate turn gets a mild swear and only a flick gets the furious ones.
    private func turnForce(of peakSpeed: Double) -> Double {
        max(0, min(1, log(peakSpeed / 50) / log(10)))
    }

    /// 0 = a slap right at the threshold, 1 = 6× the threshold or more (log scale).
    /// With the default 0.13 g threshold: light slap 0.15 g ≈ 8 %, firm 0.4 g ≈ 63 %,
    /// hard 0.8 g ≈ 100 %.
    private func force(of g: Double) -> Double {
        max(0, min(1, log(g / threshold) / log(6)))
    }

    // MARK: status icon

    private func setIdleIcon() {
        guard let button = statusItem.button else { return }
        let image = NSImage(systemSymbolName: enabled ? "hand.raised.fill" : "hand.raised.slash",
                            accessibilityDescription: "SlapBack")
        image?.isTemplate = true
        button.image = image
        button.title = ""
    }

    private func flashIcon() {
        guard let button = statusItem.button else { return }
        button.image = nil
        button.attributedTitle = NSAttributedString(string: "#@$%!", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .heavy),
            .foregroundColor: NSColor.systemRed,
        ])
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.setIdleIcon() }
        }
    }

    // MARK: menu

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        let header = NSMenuItem(title: "SlapBack — slap your Mac, it swears back", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(enabledItem)
        menu.addItem(.separator())
        for item in [sensorItem, lastHitItem, lastTurnItem, lastSwearItem, countItem] {
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let (sensView, sensLabel) = sliderView(value: sensitivity, action: #selector(sensitivityChanged(_:)))
        sensitivityLabel = sensLabel
        let sensItem = NSMenuItem()
        sensItem.view = sensView
        menu.addItem(sensItem)
        menu.addItem(rotationItem)
        let range = Self.rotationAngleRange
        let (rotView, rotLabel) = sliderView(value: (rotationAngle - range.lowerBound) / (range.upperBound - range.lowerBound),
                                             action: #selector(rotationChanged(_:)))
        rotationLabel = rotLabel
        let rotItem = NSMenuItem()
        rotItem.view = rotView
        menu.addItem(rotItem)
        menu.addItem(.separator())

        let (volView, volLabel) = sliderView(value: volume, action: #selector(volumeChanged(_:)))
        volumeLabel = volLabel
        let volItem = NSMenuItem()
        volItem.view = volView
        menu.addItem(volItem)
        menu.addItem(matchItem)
        menu.addItem(forceItem)
        menu.addItem(.separator())

        soundsMenuItem.submenu = NSMenu()
        menu.addItem(soundsMenuItem)
        turnSoundsMenuItem.submenu = NSMenu()
        menu.addItem(turnSoundsMenuItem)
        menu.addItem(NSMenuItem(title: "Play Random Sound", action: #selector(testSound), keyEquivalent: "t"))
        menu.addItem(NSMenuItem(title: "Open Sounds Folder…", action: #selector(openSounds), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "Restore Bundled Sounds", action: #selector(restoreSounds), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Sound Credits…", action: #selector(openCredits), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Log…", action: #selector(openLog), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(installItem)
        menu.addItem(uninstallItem)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit SlapBack", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != nil && item.target == nil
            && item.action != #selector(NSApplication.terminate(_:)) {
            item.target = self
        }
        rebuildSoundsMenus()
        refreshMenu()
        return menu
    }

    private func rebuildSoundsMenus() {
        rebuildSoundsMenu(soundsMenuItem, bank: sounds, snapshot: &soundsMenuSnapshot,
                          tiers: ["😐  Mild — light slaps", "😠  Angry — firm slaps", "🤬  Furious — hard slaps"])
        rebuildSoundsMenu(turnSoundsMenuItem, bank: turnSounds, snapshot: &turnSoundsMenuSnapshot,
                          tiers: ["😮  Surprised — slow turns", "😵  Dizzy — brisk turns", "😱  Screaming — fast spins"])
    }

    /// Lists every clip of a bank from mildest to most furious; clicking one plays it.
    private func rebuildSoundsMenu(_ menuItem: NSMenuItem, bank: SoundBank, snapshot: inout [URL], tiers: [String]) {
        guard let submenu = menuItem.submenu, bank.ranked != snapshot || submenu.items.isEmpty else { return }
        snapshot = bank.ranked
        submenu.removeAllItems()
        for (index, url) in bank.ranked.enumerated() {
            let tier = index * tiers.count / max(bank.count, 1)
            if index == 0 || tier != (index - 1) * tiers.count / max(bank.count, 1) {
                if index > 0 { submenu.addItem(.separator()) }
                let header = NSMenuItem(title: tiers[tier], action: nil, keyEquivalent: "")
                header.isEnabled = false
                submenu.addItem(header)
            }
            let item = NSMenuItem(title: "\(index + 1). \(bank.name(of: url))", action: #selector(playChosen(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = url
            submenu.addItem(item)
        }
        if bank.count == 0 {
            let empty = NSMenuItem(title: "(no sounds — add some to \(bank.folder.lastPathComponent))",
                                   action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        }
    }

    private func sliderView(value: Double, action: Selector) -> (NSView, NSTextField) {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 46))
        let label = NSTextField(labelWithString: "")
        label.font = NSFont.menuFont(ofSize: 0)
        label.frame = NSRect(x: 20, y: 25, width: 250, height: 17)
        let slider = NSSlider(value: value, minValue: 0, maxValue: 1, target: self, action: action)
        slider.frame = NSRect(x: 18, y: 4, width: 248, height: 20)
        slider.isContinuous = true
        view.addSubview(label)
        view.addSubview(slider)
        return (view, label)
    }

    nonisolated func menuWillOpen(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            sounds.reload()
            turnSounds.reload()
            rebuildSoundsMenus()
            refreshMenu()
            menuTimer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshMenu() }
            }
            RunLoop.main.add(menuTimer!, forMode: .common)
        }
    }

    nonisolated func menuDidClose(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            menuTimer?.invalidate()
            menuTimer = nil
        }
    }

    private func refreshMenu() {
        enabledItem.state = enabled ? .on : .off
        forceItem.state = volumeFollowsForce ? .on : .off
        matchItem.state = swearFollowsForce ? .on : .off
        rotationItem.state = reactToRotation ? .on : .off

        let helperInstalled = FileManager.default.fileExists(atPath: Self.helperPlist)
        if localSensorLive {
            sensorItem.title = sensor.gyroscope.isLive
                ? String(format: "Sensor: live · %d Hz · %.3f g · %.0f°/s", localHz, localLevel, gyroLevel)
                : String(format: "Sensor: live · %d Hz · %.3f g · no gyro", localHz, localLevel)
        } else if let alive = lastAlive, Date().timeIntervalSince(alive) < 3 {
            sensorItem.title = "Sensor: live via helper · \(sensorHz) Hz"
        } else if helperInstalled {
            sensorItem.title = "Sensor: helper installed, waiting for data…"
        } else if !sensor.accelerometer.isPresent {
            sensorItem.title = "Sensor: not found (needs Apple Silicon MacBook, M2+)"
        } else {
            sensorItem.title = "Sensor: asleep — install the helper below"
        }
        if let hit = lastHit {
            let ago = Int(Date().timeIntervalSince(hit.at))
            lastHitItem.title = String(format: "Last hit: %.2f g%@ · %ds ago", hit.g, hit.outcome, ago)
        } else {
            lastHitItem.title = "Last hit: —"
        }
        if let turn = lastTurn {
            let ago = Int(Date().timeIntervalSince(turn.at))
            lastTurnItem.title = String(format: "Last turn: %.0f° · peak %.0f°/s%@ · %ds ago",
                                        turn.turn.angle, turn.turn.peakSpeed, turn.played ? " · 🤬" : "", ago)
        } else {
            lastTurnItem.title = "Last turn: —"
        }
        if let swear = lastSwear {
            lastSwearItem.title = String(format: "Last swear: %@ · #%d of %d · force %.0f %%",
                                         swear.pick.name, swear.pick.rank, swear.pick.count, swear.force * 100)
        } else {
            lastSwearItem.title = "Last swear: —"
        }
        countItem.title = "Slaps: \(slapCount) · turns: \(turnCount) · sounds: \(sounds.count) + \(turnSounds.count)"
        rotationLabel.stringValue = String(format: "Turning — swears after %.0f°", rotationAngle)
        sensitivityLabel.stringValue = String(format: "Sensitivity — triggers at %.2f g", threshold)
        volumeLabel.stringValue = "Volume — \(Int((volume * 100).rounded())) %"
        installItem.title = helperInstalled ? "Reinstall Sensor Helper…" : "Install Sensor Helper (wakes the sensor)…"
        installItem.isHidden = localSensorLive && !helperInstalled     // not needed when the sensor already streams
        uninstallItem.isHidden = !helperInstalled
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // MARK: actions

    @objc private func toggleEnabled() { enabled.toggle(); setIdleIcon(); refreshMenu() }
    @objc private func toggleForce() { volumeFollowsForce.toggle(); refreshMenu() }
    @objc private func toggleMatch() { swearFollowsForce.toggle(); refreshMenu() }
    @objc private func toggleRotation() { reactToRotation.toggle(); refreshMenu() }
    @objc private func rotationChanged(_ sender: NSSlider) {
        let range = Self.rotationAngleRange
        rotationAngle = (range.lowerBound + sender.doubleValue * (range.upperBound - range.lowerBound)).rounded()
        refreshMenu()
    }

    @objc private func playChosen(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if sounds.play(url, volume: Float(volume)) == nil {
            turnSounds.play(url, volume: Float(volume))
        }
    }
    @objc private func sensitivityChanged(_ sender: NSSlider) { sensitivity = sender.doubleValue; refreshMenu() }
    @objc private func volumeChanged(_ sender: NSSlider) { volume = sender.doubleValue; refreshMenu() }

    @objc private func testSound() {
        let pick = sounds.playRandom(volume: Float(volume))
        Log.write("test → \(pick?.name ?? "(no sounds)")")
        flashIcon()
    }

    /// Opens ~/Library/Application Support/SlapBack, which holds both "Sounds" and "Turn Sounds".
    @objc private func openSounds() { NSWorkspace.shared.open(SoundBank.rootFolder) }
    @objc private func restoreSounds() {
        sounds.restoreBundledSounds()
        turnSounds.restoreBundledSounds()
        rebuildSoundsMenus()
    }
    @objc private func openLog() { NSWorkspace.shared.open(Log.url) }

    @objc private func openCredits() {
        if let url = Bundle.main.url(forResource: "CREDITS", withExtension: "md") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showError("Could not change Launch at Login", error.localizedDescription)
        }
        refreshMenu()
    }

    private func offerHelperInstall() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "SlapBack needs its sensor helper"
        alert.informativeText = """
            The motion sensor in this MacBook is asleep, and only a process running as root can wake it. \
            SlapBack can install a tiny helper (slapd) as a launchd daemon that wakes the sensor and tells \
            the app when you slap the Mac.

            macOS will ask for your administrator password. You can remove the helper any time from the menu.
            """
        alert.addButton(withTitle: "Install Helper")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn { installHelper() }
    }

    @objc private func installHelper() {
        guard let script = Bundle.main.url(forResource: "helper", withExtension: "sh"),
              let binary = Bundle.main.url(forResource: "slapd", withExtension: nil) else {
            showError("Helper files missing", "The app bundle is incomplete — rebuild it with build.sh.")
            return
        }
        if runPrivileged(["/bin/bash", script.path, "install", binary.path]) {
            Log.write("helper installed")
        }
        refreshMenu()
    }

    @objc private func uninstallHelper() {
        guard let script = Bundle.main.url(forResource: "helper", withExtension: "sh") else { return }
        if runPrivileged(["/bin/bash", script.path, "uninstall"]) {
            Log.write("helper removed")
            lastAlive = nil
        }
        refreshMenu()
    }

    /// Runs a command as root via the standard macOS administrator prompt.
    private func runPrivileged(_ arguments: [String]) -> Bool {
        let shell = arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?
            .executeAndReturnError(&error)
        guard let error else { return true }
        if (error[NSAppleScript.errorNumber] as? Int) != -128 {      // -128 = user cancelled
            showError("Helper command failed", error[NSAppleScript.errorMessage] as? String ?? "\(error)")
        }
        return false
    }

    private func showError(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

enum Log {
    static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/SlapBack.log")

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
            try? fm.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
