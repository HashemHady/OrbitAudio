<div align="center">

<img src="docs/images/icon.png" width="128" height="128" alt="Orbit Audio icon">

# Orbit Audio

**A native, system-wide equalizer and audio processor for macOS.**

Shape the sound of every app on your Mac with a studio-grade EQ, a per-app mixer,<br>
stereo enhancement and headphone spatialization. No virtual driver, no background daemon.

[![Latest release](https://img.shields.io/github/v/release/HashemHady/OrbitAudio?style=flat-square&color=79D7BB&label=release)](https://github.com/HashemHady/OrbitAudio/releases/latest)
[![macOS 26+](https://img.shields.io/badge/macOS-26%2B-111111?style=flat-square&logo=apple)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-111111?style=flat-square)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white)](#building-from-source)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue?style=flat-square)](LICENSE)

[**Download**](https://github.com/HashemHady/OrbitAudio/releases/latest) ·
[Features](#features) ·
[Install](#installation) ·
[Build](#building-from-source) ·
[Report a bug](https://github.com/HashemHady/OrbitAudio/issues)

<br>

<img src="docs/images/equalizer.png" alt="Orbit Audio equalizer with a 10-band response curve, band faders and master meters" width="100%">

</div>

## Why Orbit

Most system-wide equalizers on macOS route your audio through a virtual output device. That means a driver to install, audio that breaks when you switch outputs, and conflicts with other audio software.

Orbit uses the **Core Audio process taps** built into modern macOS. It captures apps directly, processes the sound in real time and plays it to your physical output device. Nothing is installed outside the app bundle, and quitting Orbit releases every tap.

## Features

### Equalizer

- **Three modes.** Basic for quick tone shaping, a 10-band graphic EQ, and an Expert parametric EQ.
- **Edit on the curve.** Drag bands directly on the summed response. Nodes sit on the curve you actually hear, and the faders reorder themselves by frequency as you drag.
- **Eight filter types.** Peak, low shelf, high shelf, low-pass, high-pass, band-pass, notch and tilt.
- **Three filter designs.** Analog-matched (accurate up to Nyquist), Classic (Equalizer APO compatible) and AutoEq reference.
- **Linear or minimum phase**, independent left and right channels, and mid/side processing.
- **Dynamic EQ.** Any bell or shelf can follow the signal level with its own threshold, ratio and range. Level is read by a sample-peak detector with instant attack and exponential decay.
- **Compare and recall.** A/B/C/D slots, snapshots, full undo and redo, and a single Reset back to factory defaults.
- **Audition tools.** Hold to solo a band, sweep it across the spectrum, hear only the change (Delta) or bypass to Dry.
- **Import and export** Equalizer APO / AutoEq parametric text, so existing headphone corrections work right away.

<img src="docs/images/parametric-eq.png" alt="Expert equalizer with a parametric curve and band inspector" width="100%">

### Enhance

Stereo width and imaging, manual left/right alignment, spectral dynamics, resonance suppression, transient attack and body shaping, convolution, early reflections and a quiet-listening mode. Every control has a numeric readout, and a hold-to-compare delta lets you hear exactly what changed.

<img src="docs/images/enhance.png" alt="Enhance workspace with Stereo, Dynamics and Acoustics columns" width="100%">

### Space

Places the left and right channels as two sources around your head using Apple's high-quality HRTF renderer. Adjust rotation, width and elevation, and add a room from a small studio to a cathedral. Designed for headphone listening.

<img src="docs/images/space.png" alt="Space workspace showing the sound field with left and right sources" width="100%">

### Mixer, output and profiles

- **Per-app volume** with real app names and icons. System background processes are hidden by default and can be shown at any time.
- **True-peak limiter** with adjustable ceiling and release, so heavy EQ boosts never clip.
- **Analyzer** showing the live spectrum of the input and processed output, with peak hold, freeze and an EQ response inspector.
- **Profiles** that save a complete sound and switch automatically when a particular app plays or an output device connects.
- **Menu bar control.** Close the window and keep listening; bypass or resume from the menu bar.

<img src="docs/images/output.png" alt="Output workspace with device selection and limiter settings" width="100%">

## Requirements

| | |
| --- | --- |
| **macOS** | 26 or later |
| **Hardware** | Apple Silicon (M1 or newer) |
| **Output** | A physical device: built-in speakers, wired or USB headphones, or an audio interface. Virtual and aggregate devices are not supported. |
| **Permission** | System audio recording, requested on first use |

## Installation

1. Download the latest **`Orbit-Audio-<version>-arm64.dmg`** from [Releases](https://github.com/HashemHady/OrbitAudio/releases/latest).
2. Open the disk image and drag **Orbit Audio** into **Applications**.
3. Open the app. Releases are currently ad-hoc signed and not notarized, so macOS blocks the first launch. Go to **System Settings → Privacy & Security** and click **Open Anyway**.
4. Allow **system audio recording** when prompted.

> [!TIP]
> Verify your download against the SHA-256 checksum in the release notes:
> `shasum -a 256 Orbit-Audio-*.dmg`

## Getting started

1. Choose your physical output in **Output** and quit any other system-wide audio processor.
2. Turn your volume down, then press **Processing** (`⌘L`) to start processing system audio.
3. Want to try it first? **Preview** (`⌘P`) plays a generated test signal through the full chain without touching system audio.
4. Shape the sound in **Equalizer**, **Enhance** and **Space**. Each stage can be bypassed from the signal chain at the top of the window.
5. Save the result as a profile and, if you like, let it switch automatically for an app or a device.

### Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘1` … `⌘7` | Switch workspace |
| `⌘L` | Start or stop processing |
| `⌘P` | Preview with a test signal |
| `⌘Z` / `⇧⌘Z` | Undo / redo EQ changes |
| `⌥⌘E` | Toggle Simple and Expert presentation |
| `⇧⌘K` | Pin the current sound and ignore automatic profile triggers |
| `⇧⌘F` | Freeze the analyzer |
| `⌃⌘S` | Show or hide the workspace sidebar |

## How it works

```
App audio ─▶ Core Audio process taps ─▶ Per-app mix ─▶ Stereo EQ (IIR or linear-phase FIR)
          ─▶ Dynamic EQ ─▶ Enhance ─▶ Spatial (HRTF + room) ─▶ Balance and volume
          ─▶ True-peak limiter ─▶ Physical output ─▶ Analyzer
```

- Written entirely in **Swift** with **SwiftUI, AVFoundation and Core Audio**. No third-party dependencies.
- Audio is processed **locally and in real time**. Nothing is recorded, stored or uploaded.
- Settings and profiles stay on your Mac.

## Building from source

Requires an Apple Silicon Mac running macOS 26 and Xcode 26 or later.

```sh
git clone https://github.com/HashemHady/OrbitAudio.git
cd OrbitAudio
open OrbitAudio.xcodeproj
```

Choose the **OrbitAudio** scheme and press Run (⌘R) to build and launch, or Test (⌘U) to run the test suite. From the command line:

| Command | Purpose |
| --- | --- |
| `xcodebuild -scheme OrbitAudio -configuration Release build` | Build the app |
| `xcodebuild -scheme OrbitAudio test` | Run the test suite |
| `bash scripts/package.sh` | Build an ad-hoc signed release DMG in `build/` |

The project signs ad hoc by default, so it builds without an Apple account. macOS then asks for the audio capture permission again after each build. To keep the permission, create `Config/Signing.local.xcconfig` (it is git-ignored) with your own identity:

```
CODE_SIGN_IDENTITY = Apple Development
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```

### Tests

The tests use Swift Testing. Each check runs in its own process, so a failing check is reported with its exit status and the rest of the suite keeps going. Each check's console output is attached to its result in Xcode's test report. The test scheme uses the Release configuration because many checks measure real-time DSP performance.

Optional runs:

| Setting | Effect |
| --- | --- |
| `ORBIT_RUN_GUI_TESTS=1` | Also mount the real window and drive it (takes focus) |
| `ORBIT_TEST_ARGS="--ffmpeg"` | Compare loudness against `ffmpeg ebur128` (requires ffmpeg) |
| `ORBIT_TEST_ARGS="--full"` | Run the full phase lab instead of the quick set |
| `ORBIT_CAPTURE_STRESS=1` | Run the long capture concurrency stress (use with Thread Sanitizer) |

Pass these as environment variables to `xcodebuild` with the `TEST_RUNNER_` prefix, for example `TEST_RUNNER_ORBIT_RUN_GUI_TESTS=1 xcodebuild -scheme OrbitAudio test`. To check for data races, add `-enableThreadSanitizer YES`, and set `TEST_RUNNER_ORBIT_SKIP_PROFILE=1` to skip the CPU profile, which is meaningless under the sanitizer.

### Project structure

```
OrbitAudio.xcodeproj
OrbitAudio/           App target
├── App/              App entry point, the Studio model, launch diagnostics
├── Audio/
│   ├── Capture/      Core Audio process taps
│   ├── Engine/       Audio graph, limiter, audition, loudness, telemetry
│   ├── EQ/           Filter design, IIR and linear-phase processors, dynamic EQ
│   ├── Effects/      Enhance stages: spectral, transient, imaging, reflections
│   └── Analysis/     Analyzer, meters, response and phase measurements
├── Models/           EQ state, sessions and undo, profiles, scenes
├── Views/            SwiftUI workspaces: Console, Equalizer, Enhance, Analyze, Library
├── Assets.xcassets   App icon
└── Info.plist
OrbitAudioTests/      Swift Testing target: DSP, Realtime, Integration, Interface, Fixtures
Config/               Signing settings
design/               Editable SVG masters for the app icon
scripts/              Release packaging
```

## Known limitations

- Spatial processing turns stereo into binaural audio for headphones. It does not decode Dolby Atmos or multichannel audio, and it does not track head movement.
- Browser tabs that share one audio process appear as a single app in the Mixer.
- Rebuilding the audio graph, for example when changing output devices, can briefly interrupt playback.
- Very long linear-phase EQ chains can exceed the real-time processing budget.
- Some protected content may not be available to process taps.

## Contributing

Bug reports and pull requests are welcome. When reporting an issue, please include your macOS version, Mac model, output device type and the steps to reproduce it. Leave out any device names, presets or recordings you would not want to share publicly.

For larger changes, please open an issue first to discuss the approach. Before submitting, make sure the app builds and the test suite passes (⌘U in Xcode, or `xcodebuild -scheme OrbitAudio test`).

## License

Copyright © 2026 Hashem Hady.

Orbit Audio is free software released under the [GNU General Public License v3.0](LICENSE). You may use, study, modify and share it, provided derivative works remain open source under the same license. It comes with no warranty.

The AutoEq reference filter design reproduces the fitting behaviour of [AutoEq](https://github.com/jaakkopasanen/AutoEq) by Jaakko Pasanen, used under the MIT License. See [AutoEq-LICENSE](AutoEq-LICENSE).
