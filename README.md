# PixelLab

[English](README.md) | [简体中文](README.zh-CN.md)

A native macOS **HDR & RAW photo grading** app built with SwiftUI, Metal, Apple RAW (`CIRAWFilter`), and Liquid Glass (macOS 26+).

Download the latest public macOS DMG (without bundled API keys) from **[GitHub Releases](https://github.com/Shawbbb/PixelLab/releases/latest)**.

![PixelLab zoomed HDR grading canvas with Liquid Glass panels](docs/screenshots/zoom-glass.jpg)

## Features

- **Native Apple RAW + End-to-End HDR Pipeline**: Custom Metal compute kernel (`extendedLinearDisplayP3`) keeping highlight headroom up to `+4.0 EV` across exposure, tone, saturation/vibrance, extrapolated HDR curves (`0…1.5`), five-point levels, and selective HSL.
- **HDR Scopes & SDR Compatibility Preview**: Real-time Waveform, RGB Parade, Vectorscope skin-tone line, and HDR Histogram marking SDR Clamp and `+4 EV` specular headroom, plus one-click `SDR Proof` (`CISystemToneMap`) to check how photos compress on non-HDR apps or low-power screens.
- **Look Templates & Non-Destructive Sync**: Parameter-based look presets (`autumn_film`, `cool_matte`, `japanese`, `teal_orange`, `bw_classic`, `fade`) with strength slider, multi-select batch editing, before/after split compare (`⌘Y`), and XMP star/flag/label sidecars.
- **AI Grading Assistant (BYO API)**: Natural-language grading via any Anthropic-compatible API, supporting HDR activation, HDR curves beyond `1.0`, selective colour, multi-photo style matching, and clickable target file chips that jump straight to each edited photo.
- **Cross-Platform Gain Map / Ultra HDR Export**: Dual Gain Map (Apple `HDRGainMap` + ISO 21496-1 + Google Ultra HDR `GContainer` JPEG) so exported photos display HDR cleanly across Apple Photos, iOS, Xiaomi/Android, and WeChat without SDR darkening, alongside 10-bit PQ HEIF, 16-bit PQ PNG, 16-bit Float TIFF, and OpenEXR.
- **Fast Culling & Full-Screen Preview**: Instant embedded-JPEG grid/list thumbnails, `↑`/`↓` navigation, `Space` / `Esc` borderless full-screen preview with zoom/pan, compare split, and Lightroom-style rating keys.

## Screenshots

### HDR Grading, Before/After Compare & Scopes
Compare graded HDR/SDR-proof results side-by-side with live HDR Waveform, RGB Parade, Vectorscope, and extended HDR Tone Curve (`HDR +4 EV` cyan zone).

![HDR compare split, scopes, and tone curves](docs/screenshots/hdr-compare-scopes.png)

### Batch Editing & AI Grading Assistant
Select multiple photos (`⌘` / `⇧` / `⌘A`), apply look templates across the selection, or ask the AI assistant to turn on HDR and unify exposure across a set — every reply displays clickable photo chips to jump right back to the edited files.

![Multi-select grid and AI assistant request](docs/screenshots/multi-select-ai.png)

![AI reply with clickable target file chips and HDR tone curve](docs/screenshots/ai-chat-targets.png)

### White Balance, Selective Colour, Detail & Perspective Guides
Dedicated panels for temperature/tint & 6-hue HSL selective colour, sharpening / luminance & colour noise reduction / film grain, and interactive vertical/horizontal perspective guide lines (`4/4`) with lens correction.

| Colour & Selective HSL | Detail, NR & Film Grain |
|---|---|
| ![Colour and selective HSL panel](docs/screenshots/color-selective.png) | ![Detail, noise reduction, and grain panel](docs/screenshots/detail-panel.png) |

| Interactive Perspective Guides | Distraction-Free Full Canvas |
|---|---|
| ![Perspective guide lines overlay](docs/screenshots/perspective-guides.png) | ![Minimal canvas with collapsed panels](docs/screenshots/clean-canvas.png) |

### Cross-Platform HDR Export
One-click **Universal JPEG** (Display P3 SDR base + EXIF thumbnail + Ultra HDR / ISO 21496-1 / Apple Dual Gain Map) and **iPhone Native HEIF**, or 10-bit PQ HEIF, 16-bit PQ PNG, 16-bit Float TIFF, and OpenEXR to Folder, Photos, or AirDrop.

![HDR export dialog with Universal JPEG and iPhone Native HEIF presets](docs/screenshots/export-hdr.png)

## Shortcuts

| Key | Action |
|---|---|
| `↑` / `↓` | Previous / next photo (updates selection & library scroll) |
| `Space` | Toggle instant borderless full-screen preview (`Esc` to exit) |
| `0`–`5` | Set star rating (`6`–`9` colour labels) |
| `P` / `X` / `U` / `⌫` | Pick / Reject / Unflag |
| `⌘Y` | Toggle before/after split compare |
| `⌥⌘H` | Toggle SDR Compatibility Preview (`SDR Proof`) |
| `⌘K` | Toggle AI chat bar |
| `⌥⌘L` / `⌥⌘P` / `⌥⌘S` | Toggle Library / Inspector / Scopes |
| `⌘1`–`⌘4` | Switch Exposure / Colour / Detail / Transform tabs |
| `⇧⌘E` | Open Export & Share window |

## Build & Test

Requires **macOS 26+** and **Xcode 27 (beta)** (or Xcode with SwiftUI Macros support):

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test
```

## Package

Public release (no bundled API keys — users configure their own Anthropic-compatible API inside the app):

```sh
PUBLIC=1 DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# → dist-public/PixelLab.app and dist-public/PixelLab.dmg
```

Standard local package:

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# → dist/PixelLab.app and dist/PixelLab.dmg
```

### Bundled API (optional, local only)

`Tools/seal.swift` encrypts an API base URL, key, and model with a passphrase into `Resources/agent.sealed`, which the packaged app unlocks after entering the passphrase. This file is gitignored and never included in public builds (`PUBLIC=1`).
