# PixelLab

A native macOS RAW photo grading app built with SwiftUI and Liquid Glass (macOS 26+).

- Apple RAW (CIRAWFilter) decoding with real-time preview
- Exposure, tone, white balance, curves, five-point levels, selective colour
- Detail: sharpening, noise reduction, film grain
- Crop with aspect presets, rotation, auto-level, guide-line perspective correction
- Parameter-based look templates with strength
- Waveform / RGB parade / vectorscope / histogram scopes, image info
- Star ratings and pick/reject flags written to XMP sidecars
- Multi-select with single-parameter sync, copy/paste settings, undo/redo
- AI grading assistant (Anthropic-compatible API); its capabilities are described in `Resources/agent-skill.md`
- Export to JPEG / HEIF / PNG / 16-bit TIFF, Photos, AirDrop

## Build

Requires Xcode 27 (beta) for the SwiftUI macros:

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift build
```

## Package

```sh
Tools/package.sh   # → dist/PixelLab.dmg
```

The app icon (`Icon/RawFlow.icon`) is compiled with `xcrun actool`; see `Tools/package.sh`.

### Bundled API (optional)

`Tools/seal.swift` encrypts an API base URL, key and model with a passphrase into
`Resources/agent.sealed`, which the packaged app unlocks after the user enters the passphrase.
This file is not in the repository. Without it, users enter their own API in the app.
