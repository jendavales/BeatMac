# SlapBack

Slap your MacBook, it swears back. A menu bar app in the spirit of SlapMac / spank:
it reads the motion sensor (accelerometer + gyroscope) hidden in Apple Silicon
MacBooks, detects slaps and turns, and plays an English swear clip — angrier and
louder the harder you hit or the faster you turn it.

## Build & run

```bash
./build.sh
open build/SlapBack.app
```

Needs only the Xcode Command Line Tools. Copy `build/SlapBack.app` to `/Applications`
if you want to keep it, and enable **Launch at Login** from its menu.

## Menu

- **Enabled** (⌘E) — on/off
- **Sensor** — live sample rate, current vibration level (g) and turning speed (°/s)
- **Last hit** — peak of the last bump and whether it counted as a slap
- **Last turn** — angle and peak speed of the last turn
- **Sensitivity** — the minimum peak (g) that counts as a slap (default ≈ 0.13 g; on an
  M4 MacBook Pro light slaps peak at 0.13–0.19 g, firm ones at 0.3–0.8 g, clicks,
  typing and handling reach up to ~0.10 g). Swears while you type? Move it left.
- **Swear When Turned** and **Turning — swears after N°** (15–180°, default 45°) — turn
  the Mac (rotate it on the desk, pick it up and turn it…) and it swears once per turn.
  The angle is the real change of orientation, so wobbling while carrying it does not
  add up. The faster the turn, the angrier.
- **Harder Slap → Angrier Swear** — a light slap gets a muttered "dammit", a hard one
  a screamed "FUCK!" (see *Matching force to swear* below)
- **Volume** and **Louder When You Slap Harder**
- **Slap Sounds, Mild → Furious** and **Turn Sounds, Slow → Fast** — every clip in ranked
  order, grouped into thirds; click to play
- **Play Random Sound**, **Open Sounds Folder…** — drop in any `.m4a/.mp3/.wav/.aiff/.caf`
- **Open Log…** — `~/Library/Logs/SlapBack.log`, handy for calibrating sensitivity

## How it works

- `Sources/Shared/Sensor.swift` — opens `AppleSPUHIDDevice` (vendor page `0xFF00`,
  usage 3 = accelerometer in g, usage 9 = gyroscope in °/s) through IOKit HID.
  22-byte reports at ~800 Hz, x/y/z as little-endian Q16 Int32 at offsets 6/10/14.
  Samples are integrated using the sensor's own report timestamps (mach time), so
  reports that arrive late or in bursts still give the right angle; brief losses
  (≤ 0.2 s) are bridged at the last known speed. The devices are scheduled in the
  run loop's common modes, so data keeps flowing while the menu is open.
  - *Slaps:* a ~8 Hz high-pass removes gravity and tilting; an impulse above 6× the
    background noise is captured for 40 ms and its peak reported.
  - *Turns:* the angular velocity is integrated into an orientation (quaternion), so
    back-and-forth wobble cancels out and only a real change of orientation counts.
    A turn starts above 8°/s and ends after 0.5 s below 4°/s. It swears once the net
    rotation passes the set angle; short pauses before that (re-gripping) keep adding
    up, a 0.25 s pause after it re-arms for the next turn, and continuous spinning
    swears again every 180°. Turn force = `log(peak / 50°/s) / log(10)`: 50°/s → 0 %,
    ordinary hand turns (170–300°/s measured) ≈ 50–80 %, 500°/s → 100 %.
  - *Slap or handling?* Grabbing and turning the Mac jolts the accelerometer as hard
    as a real slap (0.7 g measured), so each bump waits 0.15 s for the gyroscope and
    is ignored when the Mac's orientation changed ≥ 4° around it (a slap rocks it back
    and forth and ends where it started), when it happens mid-turn after ≥ 8°, or
    within 0.8 s after a turn of ≥ 20° ended (putting it down).
- `Sources/App` — menu bar app; applies the sensitivity threshold, a 0.5 s cooldown
  and maps force to volume. Sounds are shuffled without repeats. App Nap is disabled
  (`NSAppSleepDisabled` + a user-initiated activity): without it macOS suspended the
  windowless app for ~20 s at a time and every slap or turn in that window was lost.
- `Sources/Helper` — `slapd`, a small root helper. Any process may *read* the sensor
  while it streams, but only root can *wake* it. It is sometimes already awake
  (WindowServer keeps a client open), yet on an M4 MacBook Pro it stayed asleep after
  a restart — so in practice you want the helper. If the menu says the sensor is
  asleep, *Install Sensor Helper* (admin password) installs `slapd` as a launchd
  daemon (`local.slapback.slapd`) that wakes the sensor at boot and after sleep;
  remove it from the same menu or with `sudo Resources/helper.sh uninstall`.
- `./build/SlapBack.app/Contents/Resources/slapd --debug` prints live sensor levels
  and hits — useful to calibrate.

## Matching force to swear

Every clip is analyzed when the app loads it (`Sources/App/SoundAnalysis.swift`), so
clips you add are ranked too:

- **loudness** — max momentary loudness (400 ms, K-weighted, ≈ LUFS). All clips are
  peak-normalized, so this measures how dense/loud a clip *sounds*;
- **vocal effort** — share of 1–5 kHz energy in the speech band; shouting pushes
  energy up there, calm speech does not.

Both are standardized across the set and added up; clips are sorted mild → furious.
A slap's force is `log(peak / threshold) / log(6)` clamped to 0…1 (with the default
threshold: 0.15 g ≈ 8 %, 0.4 g ≈ 63 %, 0.8 g = 100 %). The app picks randomly among
the ~5 clips ranked closest to that position, avoiding the last three played.

Print the ranking: `swiftc -parse-as-library Tools/rank-sounds.swift
Sources/App/SoundAnalysis.swift -o build/rank-sounds && build/rank-sounds Resources/Sounds`

Simulate without touching the Mac: `printf 'sim 0.4' | nc -u -w0 127.0.0.1 47474` (slap,
peak in g) or `printf 'simturn 90 180' | nc -u -w0 127.0.0.1 47474` (turn: degrees, peak °/s).

## Sounds

All clips come from [Freesound](https://freesound.org), CC0 or CC BY, trimmed and
normalized with `Tools/prep-sounds.swift` (`--split` cuts multi-take recordings at
pauses). Authors and licenses: `Resources/CREDITS.md`.

- **Slap sounds** (`Resources/Sounds`, 36 clips) — English swearing: "dammit", "shit",
  "fuck you", "holy shit", "DAMN YOU!!"…
- **Turn sounds** (`Resources/TurnSounds`, 41 clips) — being turned around: "whoa",
  "uh oh", "oh no", "wee", "help me", "oh shit oh shit", retching and belching from
  dizziness, falling and roller-coaster screams, Wilhelm screams. Slow turns get the
  quiet ones, fast spins the screams. If that folder is empty, turns use the slap sounds.

The app copies both sets to `~/Library/Application Support/SlapBack/Sounds` and
`…/Turn Sounds` on first launch; add or delete clips there (menu → Open Sounds Folder…).
