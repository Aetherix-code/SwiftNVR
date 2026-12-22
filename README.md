# SwiftNVR

A native, UI-first NVR for the Mac.

SwiftNVR turns an Apple-silicon Mac into an always-on home recording appliance: one SwiftUI app
is the whole product, all AI runs on-device through Apple's own frameworks, and there are no
configuration files.

> Status: **M1 in progress** — Apple-native foundation in place. The app shell, store and screens
> run against fixtures; real detection through Apple Vision is implemented and tested. The Swift
> RTSP → VideoToolbox capture path is next.

## Design

- Architecture: [docs/architecture.md](docs/architecture.md)
- Interactive UI mock: [docs/design/mock.html](docs/design/mock.html)
- App screenshots: [docs/design/screenshots/app/](docs/design/screenshots/app/)

## Principles

- **Apple-native only, zero third-party dependencies.** No YOLO or third-party weights, no
  ffmpeg/go2rtc helpers, no third-party Swift packages. Only Apple frameworks plus the system
  SQLite library (`libsqlite3`) that ships with macOS.
- **No configuration files.** All state lives in SQLite and is edited in the UI.
- **On-device by default.** No cloud, no accounts.

## What works today

- **Native app** — SwiftUI + AppKit, Swift 6 strict concurrency, macOS 27+, no webview.
- **`SwiftNVRKit`** — SQLite store (system libsqlite3, WAL, in-code migrations), models for
  cameras, events and settings, zero-config bootstrap and fixture seeding.
- **Detection** — `VisionDetector` runs Apple's built-in Vision models on images or
  `CVPixelBuffer`s: `DetectHumanRectanglesRequest` (person), `RecognizeAnimalsRequest` (animal),
  `DetectFaceRectanglesRequest` (face) and `RecognizeTextRequest` (text). Enabled classes,
  confidence and minimum object size come from settings; results are normalized to top-left
  coordinates and ranked by confidence. Covered by tests (text OCR on rendered images and pixel
  buffers).
- **Screens** — Live wall, Camera (live view, 24 h timeline, event rail, live-applied toggles),
  Inbox (filters by class, review state, AI summary panel), History, Ask, Settings (Detection,
  Cameras, Recording & Storage, Zones & Masks, Access & Pairing) and the first-run onboarding
  wizard.
- **Persisted changes** — camera Record/Detect/Notify toggles, review state, detection
  sensitivity/FPS/objects, retention, overwrite policy and Touch ID preference are written to
  SQLite immediately and survive relaunch.
- **Placeholders** — camera feeds are drawn in SwiftUI Canvas; playback, exports, pairing and the
  Ask answer are visual only. No camera capture yet.

## Development

Requirements: macOS 27+, Xcode 27, XcodeGen (`brew install xcodegen`).

```sh
xcodegen generate          # regenerate SwiftNVR.xcodeproj from project.yml after adding files
open SwiftNVR.xcodeproj    # then ⌘R
```

Package tests:

```sh
cd Packages/SwiftNVRKit && swift test
```

CLI build:

```sh
xcodebuild -project SwiftNVR.xcodeproj -scheme SwiftNVR -configuration Debug \
  -derivedDataPath .build/xcode -destination 'platform=macOS' build
```

State lives in `~/Library/Application Support/SwiftNVR/swiftnvr.sqlite`; fixtures are seeded on
first launch. Delete that file to reset the sample data. There are no config files.

### Development helpers

| Environment variable | Effect |
|---|---|
| `SWIFTNVR_IN_MEMORY=1` | Use an in-memory database instead of the on-disk one |
| `SWIFTNVR_ROUTE` | Open `live`, `camera:<id>`, `inbox`, `history`, `ask`, `settings` or `onboarding` |
| `SWIFTNVR_SETTINGS_PANEL` | Open `detection`, `cameras`, `recording`, `zones` or `access` in Settings |
| `SWIFTNVR_SNAPSHOT=/path/out.png` | Render the window to a PNG shortly after launch, then quit |
