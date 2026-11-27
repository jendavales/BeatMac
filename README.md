# BeatMac

Slap your MacBook and it swears back. Turn it around and it screams.

A macOS menu bar app that reads the motion sensor (accelerometer + gyroscope) built
into Apple Silicon MacBooks. The harder you slap or the faster you turn the Mac, the
angrier and louder the reaction.

## Requirements

- Apple Silicon MacBook (tested on an M4 MacBook Pro)
- macOS 13 or later
- Xcode Command Line Tools

## Quick start

```bash
./build.sh
open build/SlapBack.app
```

To keep it, copy `build/SlapBack.app` to `/Applications` and turn on **Launch at Login**
in its menu.

**If the menu says the sensor is asleep**, choose **Install Sensor Helper** (asks for an
admin password). Only root can wake the sensor, so the app installs a small helper
(`slapd`) as a launchd daemon. It wakes the sensor at boot and after sleep. Remove it
from the same menu or with `sudo Resources/helper.sh uninstall`.

## Settings

All settings live in the menu bar menu:

| Setting | What it does |
|---|---|
| **Enabled** (⌘E) | Turns the app on or off |
| **Sensitivity** | Minimum slap strength (default ≈ 0.13 g). If it swears while you type, move it left. |
| **Swear When Turned** | Reacts when you turn the Mac, once per turn, after a set angle (15–180°, default 45°) |
| **Harder Slap → Angrier Swear** | A light slap gets a muttered "dammit", a hard one a screamed "FUCK!" |
| **Volume** / **Louder When You Slap Harder** | Base volume, and whether it scales with force |

The menu also shows live sensor readings, the last slap and turn, lets you play any clip,
open the sounds folder and open the log (`~/Library/Logs/SlapBack.log`).

## Sounds

| Set | Clips | Content |
|---|---|---|
| Slap sounds (`Resources/Sounds`) | 36 | Swearing, from "dammit" to "DAMN YOU!!" |
| Turn sounds (`Resources/TurnSounds`) | 41 | "Whoa", "oh no", "help me", screams, retching |

On first launch the clips are copied to `~/Library/Application Support/SlapBack/`.
Add or remove clips there (**Open Sounds Folder…**). Supported formats: `.m4a`, `.mp3`,
`.wav`, `.aiff`, `.caf`. New clips are ranked automatically.

All clips are from [Freesound](https://freesound.org) under CC0 or CC BY. Authors and
licenses are listed in [`Resources/CREDITS.md`](Resources/CREDITS.md).

## How it works

- **Slap detection:** the accelerometer signal is high-pass filtered (removes gravity
  and tilt). A spike above 6× the background noise counts as a hit.
- **Turn detection:** the gyroscope is integrated into an orientation, so wobbling
  cancels out and only a real change of orientation counts.
- **Slap vs. handling:** picking up or turning the Mac jolts the accelerometer as much as
  a slap. A hit is ignored if the orientation changed around it or a turn just ended.
- **Picking a clip:** each clip gets an intensity score from its loudness and vocal
  effort (share of 1–5 kHz energy). Clips are sorted mild → furious, and the app picks
  randomly among the clips closest to the force of the slap or the speed of the turn.

## Development

| Path | Contents |
|---|---|
| `Sources/Shared` | Sensor access over IOKit HID, app ↔ helper protocol |
| `Sources/App` | Menu bar app, sound bank and clip analysis |
| `Sources/Helper` | `slapd`, the root helper that wakes the sensor |
| `Tools` | Clip prep, clip ranking, icon rendering |

Useful commands:

```bash
# Live sensor levels and detected hits
./build/SlapBack.app/Contents/Resources/slapd --debug

# Simulate a slap (peak in g) or a turn (degrees, peak °/s) without touching the Mac
printf 'sim 0.4' | nc -u -w0 127.0.0.1 47474
printf 'simturn 90 180' | nc -u -w0 127.0.0.1 47474

# Print clips ranked mild → furious
swiftc -parse-as-library Tools/rank-sounds.swift Sources/App/SoundAnalysis.swift -o build/rank-sounds
build/rank-sounds Resources/Sounds

# Trim and normalize a new clip (--split cuts a multi-take recording at pauses)
swiftc Tools/prep-sounds.swift -o build/prep-sounds
build/prep-sounds input.wav Resources/Sounds/my-clip.m4a
```
