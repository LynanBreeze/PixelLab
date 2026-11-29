# PixelLab

[English](README.md) | [简体中文](README.zh-CN.md)

PixelLab is a native macOS app for grading RAW and HDR photos. Import a folder, pick your shots, grade them, and export images that look right on Apple devices, Android phones, and chat apps. The interface is adapted to the macOS Liquid Glass style.

**[Download the latest DMG from GitHub Releases](https://github.com/Shawbbb/PixelLab/releases/latest)**

![PixelLab grading canvas with Liquid Glass panels](docs/screenshots/zoom-glass.jpg)

## What you can do

### Cull photos fast
- Browse a folder in grid or list view, with adjustable thumbnail size.
- Move through photos with `↑` / `↓` and press `Space` for a full-screen preview.
- Rate with `0`–`5`, add colour labels with `6`–`9`, and pick or reject with `P` / `X`.
- Filter the library by stars, flags, and colour labels. Ratings are saved to XMP sidecars that Lightroom can read.

### Grade RAW photos
- Adjust exposure, contrast, highlights, shadows, whites, and blacks.
- Shape tone with curves and five-point levels, per channel.
- Set white balance, saturation, vibrance, and six-hue selective colour.
- Add sharpening, noise reduction, and film grain.
- Crop, rotate, straighten automatically, and fix perspective by drawing guide lines on the photo.
- Use the eyedropper on the photo: drag left or right to adjust the tone or colour under the pointer.

### Work in HDR
- Turn on HDR per photo and keep highlight detail up to `+4 EV`.
- Read HDR waveform, RGB parade, vectorscope with skin-tone line, and histogram, with the SDR limit marked.
- Switch on `SDR Proof` (`⌥⌘H`) to see how the photo looks on screens without HDR.

### Apply looks and sync edits
- Start from looks such as Autumn Film, Cool Matte, Japanese Fresh, Teal & Orange, Classic B&W, and Fade. Drag a look's row to set its strength.
- Select several photos and drag one slider to change that setting on all of them.
- Copy and paste settings, or sync one photo's settings to the rest of a selection.
- Drag the split line (`⌘Y`) to compare before and after.

### Grade with AI
- Describe the look you want in plain words, and the assistant sets the sliders for you.
- Get a suggested edit for each photo, and press `Tab` to use it.
- Ask it to match exposure and style across a set. Each reply lists the photos it changed, and you can click one to jump to it.
- Connect any Anthropic-compatible API and choose the chat and vision models in the app.

### Export and share
- **Universal JPEG**: HDR gain map (Ultra HDR, ISO 21496-1, Apple) that shows HDR in Apple Photos, iOS, Android, and WeChat.
- **iPhone HEIF**: HDR in the native iPhone format.
- Also exports 10-bit PQ HEIF, 16-bit PNG, 16-bit float TIFF, and OpenEXR.
- Save to a folder, add to Photos, or send with AirDrop.

## Screenshots

### HDR grading, compare, and scopes
![HDR compare split, scopes, and tone curves](docs/screenshots/hdr-compare-scopes.png)

### Batch editing with AI
![Multi-select grid and AI assistant request](docs/screenshots/multi-select-ai.png)

![AI reply with clickable photo chips and HDR tone curve](docs/screenshots/ai-chat-targets.png)

### Colour, detail, and perspective
| Colour & selective HSL | Detail, noise reduction & grain |
|---|---|
| ![Colour and selective HSL panel](docs/screenshots/color-selective.png) | ![Detail, noise reduction, and grain panel](docs/screenshots/detail-panel.png) |

| Perspective guides | Full canvas |
|---|---|
| ![Perspective guide lines overlay](docs/screenshots/perspective-guides.png) | ![Canvas with collapsed panels](docs/screenshots/clean-canvas.png) |

### HDR export
![HDR export window with Universal JPEG and iPhone HEIF presets](docs/screenshots/export-hdr.png)

## Shortcuts

| Key | Action |
|---|---|
| `↑` / `↓` | Previous / next photo |
| `Space` | Full-screen preview (`Esc` to exit) |
| `0`–`5` | Star rating |
| `6`–`9` | Colour label |
| `P` / `X` / `U` / `⌫` | Pick / Reject / Unflag / Reject |
| `⌘Y` | Before/after compare |
| `⌥⌘H` | SDR Proof |
| `⌘K` | AI chat bar |
| `⌥⌘L` / `⌥⌘P` / `⌥⌘S` | Library / Inspector / Scopes |
| `⌘1`–`⌘4` | Exposure / Colour / Detail / Transform tabs |
| `⇧⌘E` | Export & Share |

## Build

Requires macOS 26 or later and Xcode 27 beta.

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer swift test
```

## Package

Public DMG, where each user connects their own API in the app:

```sh
PUBLIC=1 DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# → dist-public/PixelLab.app and dist-public/PixelLab.dmg
```

Local DMG:

```sh
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer Tools/package.sh
# → dist/PixelLab.app and dist/PixelLab.dmg
```

To ship a local build with a ready-to-use API, run `Tools/seal.swift` to encrypt the API URL, key, and model into `Resources/agent.sealed`. Users unlock it in the app with a passphrase. The file stays on your machine, listed in `.gitignore`.
