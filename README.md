# SwiftNVR

A native, UI-first NVR for the Mac.

SwiftNVR turns an Apple-silicon Mac into an always-on home recording appliance: one SwiftUI app
is the whole product, all AI runs on-device through Apple's own frameworks, and there are no
configuration files.

> Status: **M1 in progress** — live RTSP cameras work end to end: Swift RTSP → VideoToolbox →
> Apple Vision detection → tracker → live frames, boxes and persisted events in the app. The
> sample fixture cameras remain for the screens that aren't backed by real data yet (recording,
> playback, History timeline, Ask).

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
- **Capture stack (Swift, no helpers)** — `RTSPClient` (RTSP over TCP with interleaved RTP,
  **Basic and Digest authentication** — MD5 / SHA-256, `qop=auth`, stale-nonce retry — and a
  lenient credential parser that percent-decodes user/password and tolerates raw `@` or `:` in
  passwords), `H264Depacketizer` (RFC 6184 single NAL / STAP-A / FU-A) and `H264Decoder`
  (VideoToolbox → BGRA `CVPixelBuffer`, parameter sets from SDP or in-band). Verified end-to-end
  in tests against an in-process mock RTSP camera (unauthenticated, Basic and Digest) streaming a
  real H.264 bitstream produced by VideoToolbox.
- **Detection** — `VisionDetector` runs Apple's built-in Vision models on images or
  `CVPixelBuffer`s: `DetectHumanRectanglesRequest` (person), `RecognizeAnimalsRequest` (animal),
  `DetectFaceRectanglesRequest` (face) and `RecognizeTextRequest` (text). Enabled classes,
  confidence and minimum object size come from settings; results are normalized to top-left
  coordinates and ranked by confidence. Covered by tests (text OCR on rendered images and pixel
  buffers). 16 tests in 3 suites (`swift test`).
- **Live cameras** — add an RTSP camera under **Add camera → Add manually…** (name + RTSP URL).
  `CameraPipeline` connects, decodes, runs Vision at the configured detection rate, tracks
  objects (IoU tracker, confirmed after 2 frames) and streams updates to `AppModel`: live frames
  and detection boxes appear on the Live wall, Camera page and sidebar, and each confirmed track
  becomes a `DetectionEvent` in SQLite (Inbox + camera rail). Detection settings (classes,
  confidence, minimum size, FPS) apply to running pipelines without restarting them. Use the
  camera's H.264 substream (640–1280 px).
- **Camera editing** — **Settings → Cameras → Edit** (or **Edit** on a camera page) opens the
  camera editor sheet: name, RTSP URL, detection on/off, per-camera confidence override,
  recording preference and mode, notifications, **Reconnect**, and **Remove Camera** (stops the
  pipeline and deletes its events). Everything is validated (name/URL), written to SQLite and
  applied live — changing the URL restarts that camera's pipeline.
- **Screens** — Live wall, Camera (live view, 24 h timeline, event rail, live-applied toggles),
  Inbox (filters by class, review state, AI summary panel), History, Ask, Settings (Detection,
  Cameras, Recording & Storage, Zones & Masks, Access & Pairing) and the first-run onboarding
  wizard.
- **Persisted changes** — camera Record/Detect/Notify toggles, review state, detection
  sensitivity/FPS/objects, retention, overwrite policy and Touch ID preference are written to
  SQLite immediately and survive relaunch.
- **Still placeholders** — the six sample cameras use SwiftUI Canvas scenes; recording, playback,
  the History timeline, exports, pairing and the Ask answer are visual only. Live events use the
  camera's placeholder scene as their thumbnail and capped at H.264 (no H.265 yet); the
  "Detect only on motion" switch is not enforced yet.

## Probing a camera

```sh
cd Packages/SwiftNVRKit
swift run nvr-probe 'rtsp://user:pass@192.168.1.50/Preview_01_main'
```

`nvr-probe` runs the same RTSP handshake as the app (Basic/Digest auth), prints the stream's
SDP details and tries to decode H.264 frames — useful for seeing whether a camera is rejected
for auth, has no H.264 track, or simply sends no frames.

## Testing without a camera

```sh
swift Tools/mock-camera.swift
```

This starts a local RTSP test camera (Apple-only: VideoToolbox + Network.framework) and prints an
`rtsp://127.0.0.1:<port>/cam` URL. Add it in SwiftNVR via **Add camera → Add manually…** — the
stream shows a test pattern with large "EXIT 42" text, so enable **Text** in Settings → Detection
(default classes are Person and Animal) and you'll see a live box and a "Text at …" event appear.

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
