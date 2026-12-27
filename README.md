# SwiftNVR

A macOS NVR built with Apple frameworks only: Swift, SwiftUI, Network, VideoToolbox, Vision,
ImageIO and the system SQLite library. No third-party dependencies.

## Requirements

macOS 27+, Xcode 27+, XcodeGen (`brew install xcodegen`).

## Run

```sh
xcodegen generate          # regenerate SwiftNVR.xcodeproj after adding/removing files
open SwiftNVR.xcodeproj    # then ⌘R
```

Or from the command line:

```sh
xcodebuild -project SwiftNVR.xcodeproj -scheme SwiftNVR -configuration Debug \
  -derivedDataPath .build/xcode -destination 'platform=macOS' build
open .build/xcode/Build/Products/Debug/SwiftNVR.app
```

Tests:

```sh
cd Packages/SwiftNVRKit && swift test
```

## Features

- **Cameras** — add an RTSP camera with an H.264 stream using **Add Camera**: pick a **brand
  preset** (Reolink, Hikvision, Dahua/Amcrest, Axis, Uniview, TP-Link Tapo), enter host,
  credentials and optionally use the substream for detection, or paste a custom RTSP URL.
  **Discover Cameras** finds cameras on the local network with ONVIF WS-Discovery (UDP
  multicast 239.255.255.250:3702) and Bonjour (`_rtsp._tcp` / `_onvif._tcp`); `swift run
  nvr-probe --discover` prints the same results from the CLI. `RTSPClient` speaks RTSP over
  TCP with interleaved RTP, Basic and Digest authentication (MD5 / SHA-256, `qop=auth`,
  stale-nonce retry), lenient credential parsing and SDP parsing.
- **Live view** — H.264 depacketizer (single NAL / STAP-A / FU-A), VideoToolbox decode to
  `CVPixelBuffer`; every decoded frame (camera rate, ~20-25 fps) is drawn on the Live wall,
  camera page and sidebar while preserving the stream's aspect ratio (letterboxed, with
  detection boxes aligned to the video rect).
  When the camera has an AAC audio track (RTP MPEG4-GENERIC/AAC-hbr) or G.711 audio
  (PCMA/PCMU, used by TP-Link/Tapo cameras), SwiftNVR decodes it to PCM (AAC via
  AVAudioConverter, G.711 via native A-law/µ-law decoding upsampled to 16 kHz) and plays it
  through AVAudioEngine with mute/volume controls; a full-screen live view (Esc or the button to exit) is available from
  the camera page with the same sound controls.
- **Detection** — Apple Vision built-in models: **Person** (`DetectHumanRectanglesRequest`),
  **Animal** (`RecognizeAnimalsRequest`), **Text** (`RecognizeTextRequest`), **Motion** (adaptive
  background frame-differencing on a downsampled luma grid, with a Low/Medium/High sensitivity
  setting in Settings → Detection; default Low)
  and **Vehicle** (objectness saliency boxes classified with `ClassifyImageRequest` for
  car/vehicle labels — Apple has no dedicated vehicle detector, so this is best-effort for
  prominent vehicles).
  Person/Animal/Vehicle detections take precedence over Motion: overlapping motion is suppressed
  and an open Motion event ends when a person/animal/vehicle event starts.
  `DetectFaceRectanglesRequest` runs as part of Person detection: a face inside a person box
  becomes a `face` tag on that person event instead of a separate event (isolated faces are
  ignored). Events also carry tags such as the vehicle type. Object classes, confidence,
  minimum object size and detection rate are configurable globally; each camera can override
  them in its editor and can optionally use a separate lower-resolution **Detection stream URL**
  (e.g. the camera's substream) so detection runs on its own RTSP pipeline while live view and
  recording stay on the main stream. Average detection time is measured from the live pipelines.
- **Tracking and events** — IoU tracker (confirmed after 2 matching frames), one event per
  track with a JPEG snapshot from the camera frame, persisted to SQLite. Inbox is opt-in per
  camera (**Send events to Inbox** switch, off by default) with class filters, **Mark All
  Reviewed**, review state, Delete Event and an inline Play Video button; individual events can
  also be sent to the Inbox from the camera event modal. History has date range, specific day,
  camera, detection class and review filters.
- **Zones and masks** — drawn per camera on the live frame (Settings → Zones & Masks, or the
  "Zones & Masks…" button on a camera). While drawing, drag a point to move it and double-click
  a point to delete it. Enabled zones restrict which detections become events; enabled masks
  ignore detections inside them. Changes apply to the running pipeline.
- **Recording** — per camera in the camera editor: **Off**, **Continuous** (one-minute MP4
  files, H.264 stream copy via AVAssetWriter, no re-encoding) or **When objects are detected**
  (5 s pre-roll and 5 s post-roll). In **When objects are detected** mode, a camera can also
  enable **Wake detection from camera ONVIF motion** in its editor: SwiftNVR subscribes to the
  camera's ONVIF event service (PullPoint, WS-Security + HTTP Digest) and keeps the detection
  stream stopped while the scene is quiet, starting Vision detection only when the camera
  reports motion (CellMotionDetector/Motion or MotionAlarm), then stopping it again after
  motion ends. TP-Link Tapo cameras expose ONVIF on port 2020; their event endpoint often drops
  individual pull connections, so SwiftNVR retries on the same subscription and renews it
  instead of recreating it. Cameras without ONVIF or without a detection stream automatically
  fall back to always-on detection. MP4 files rotate every **5 minutes** by default; the file
  length is configurable in **Settings → Recording** (1 / 5 / 10 / 15 / 30 / 60 min) and
  applies live to running recorders. Video is stream-copied H.264; when the camera has AAC or G.711 (PCMA/PCMU) audio the decoded
  live audio is muxed into the MP4 as an AAC track (aligned to the
  video timeline, including event pre/post-roll). Files are written to `recordings/<camera>/`. The camera page
  has a unified **Viewer timeline** card combining continuous recordings, event clips and
  detections: a 24-hour overview (recording band + colored event blocks) and a zoomed detail
  strip (default 6 h, with 1 h / 6 h / 24 h options) with Events, Recording and Motion lanes.
  The detail strip has its own scroll/pan gesture (scroll wheel/trackpad pans that window
  independently without scrolling the rest of the window). Dragging either timeline scrubs the
  main player, which stitches adjacent MP4 files into one composition for smooth playback across
  file boundaries; pressing Play while the playhead is in a gap jumps to the next recording. The player shows **PLAYBACK** with
  **Go Live** buttons (also Esc) to return to the live feed. Clicking an event block in the
  24-hour overview jumps to the event start; clicking an event block in the detail Events lane
  opens the in-page event modal (snapshot/video, tags and details) without leaving the camera.
  The event player plays exactly the event window (5 s before the event through 5 s after its
  end), automatically stitching across file segments, and **Save Video…** exports that trimmed
  range as a single MP4. File durations are measured from the actual MP4 media so event pre-roll
  lines up with the timeline. The camera page header's **Export…** button opens a sheet to choose
  any start and end date and time (seconds precision, quick ranges such as the last hour or the
  window around the playhead), shows the total recorded duration in that window, and exports every
  overlapping clip — trimmed to the exact boundaries across file, midnight and multi-day
  boundaries, gaps skipped, video and audio included — as one MP4 with live progress.
  **Settings → Recording**
  shows disk usage and lets you set the retention period (default 30 days), a **Disk Limit**
  (default 50 GB, 5 GB steps) — when total SwiftNVR storage (recordings, snapshots and
  database) exceeds it the oldest recordings are deleted automatically — or delete all
  recordings.
- **HomeKit bridge** — **Settings → HomeKit** enables a native HomeKit Accessory Protocol
  bridge implemented with Network.framework and CryptoKit (no third-party HAP stack). It
  advertises a `_hap._tcp` bridge accessory with QR/setup code pairing (SRP Pair Setup,
  Pair Verify, encrypted sessions, pairings and failed-attempt lockout), persists identity and
  paired controllers in SQLite, and publishes bridged camera accessories with Accessory
  Information, camera streaming/recording service profiles and a Motion sensor driven by
  detection activity. Each camera has a **HomeKit** mode in its editor and in Settings →
  HomeKit: **Off**, **Automatic**, **Legacy RTP** or **HKSV v2**. Multiple camera modes can
  coexist in one bridge. Legacy RTP live view (H.264 + Opus over SRTP), camera snapshot
  `/resource` requests, HomeKit Data Stream setup, and HKSV v2 (HAP 17.99) services are wired:
  the v2 profile publishes Camera Capabilities, Global Operating Mode, Motion Zones, Buffer
  Management, Multi-Tier RTP, WebRTC Stream Management, Recording Management, Key Management
  and Client Certificate Management; the app handles CSR/certificate, Camera Key, publishing
  point and buffer commands, and encodes a 720p HEVC + Opus buffer for CMAF clip upload.
  Remaining HomeKit work: WebRTC live view and multi-tier RTP media, classic HDS dataSend
  recording streams, multi-tier video ladder encoding, and validation against a real Apple
  Home hub (certificate provisioning, CMAF ingest, HDS keys).
- **RTSP keep-alive and recovery** — `GET_PARAMETER` keep-alives keep the camera session alive
  past its ~30 s timeout; a watchdog ends a stream that stops delivering packets and the app
  reconnects automatically after a drop. Detection runs in its own task so slow object classes
  never block the stream.
- **Camera editor** — rename, change the RTSP URL, optional detection stream URL, toggle
  detection, per-camera detection overrides, recording mode, reconnect, or remove the camera
  together with its events, snapshots, recordings and regions.
- **Preview efficiency** — preview frames are downscaled with vImage to 1024 px, rendered through a CALayer-backed view (no SwiftUI image conversion), and generated adaptively: every frame (~20–25 fps) for the camera page/fullscreen feed, ~3 fps for Live-wall tiles and ~1 fps for background cameras (sidebar thumbnails only).
- **Resource monitor** — the sidebar status card shows live CPU % of total CPU capacity (process CPU time delta divided by core count),
  RAM (physical footprint via `task_info`) and Disk usage (total SwiftNVR storage), sampled
  every 1.5 s.
- **Storage & appearance** — everything lives in `~/Library/Application Support/SwiftNVR/`
  (`swiftnvr.sqlite`, `snapshots/`, `recordings/`). Settings → Appearance switches between
  **System**, **Light** and **Dark** UI (stored in SQLite, applied to windows and sheets). All
  configuration is done in the app.

## Not implemented yet

- H.265 streams (H.264 only)
- HomeKit WebRTC live view / multi-tier RTP and real Apple Home hub validation (pairing, legacy RTP live view, snapshots, HKSV v2 services, provisioning and single-tier HKSV recording/CMAF upload are implemented)
- Notifications and remote/pairing clients

## Building & distribution

- `Scripts/release.sh` builds a Release archive, verifies the code signature, and creates a
  drag-to-Applications disk image at `build/SwiftNVR-0.1.0.dmg`.
  - With no environment variables it produces an ad-hoc signed build for local use.
  - For distribution, set `SIGN_IDENTITY="Developer ID Application: …"`, `TEAM_ID=…` and
    optionally `NOTARY_PROFILE=…` (a `notarytool` keychain profile) to sign, notarize and
    staple both the app and the DMG.
- **Menu bar:** SwiftNVR adds a menu bar icon showing live camera/event counts and CPU/RAM,
  with **Open SwiftNVR** and **Quit**. Closing the window keeps detection and recording running
  in the background.
- **Launch at login:** Settings → Appearance → Startup → **Launch SwiftNVR at login**
  (`SMAppService.mainApp`, visible in System Settings → General → Login Items).
- App icon asset catalog: `App/Resources/Assets.xcassets/AppIcon.appiconset`.

## Structure

```
App/Sources/                  SwiftUI app
Packages/SwiftNVRKit/         Capture pipeline, Vision detection, tracker, SQLite store
  Sources/NVRProbe/           `swift run nvr-probe <rtsp-url>` diagnostic CLI
docs/architecture.md          Architecture notes
```

## Probing a camera

```sh
cd Packages/SwiftNVRKit
swift run nvr-probe 'rtsp://user:pass@192.168.1.50/Preview_01_main'
```

`nvr-probe` performs the same RTSP handshake as the app, prints SDP details, decodes frames and
reports the video size.

## Development helpers

| Environment variable | Effect |
|---|---|
| `SWIFTNVR_IN_MEMORY=1` | Use an in-memory database |
| `SWIFTNVR_DB_PATH=/path/db.sqlite` | Use a specific database file |
| `SWIFTNVR_ROUTE` | Open `live`, `camera:<id>`, `inbox`, `history`, `settings` or `onboarding` |
| `SWIFTNVR_SETTINGS_PANEL` | Open `detection`, `cameras` or `zones` in Settings |
| `SWIFTNVR_EDIT_CAMERA=<id>` | Open the camera editor sheet for a camera |
| `SWIFTNVR_ZONES_CAMERA=<id>` | Select a camera in the Zones & Masks editor |
| `SWIFTNVR_FOCUS_EVENT=<event-id>` | Open the event's camera and jump its viewer timeline to the event |
| `SWIFTNVR_VIEWER_TIME=HH:mm:ss` | On the camera page, open playback at that time of day |
| `SWIFTNVR_VIEWER_AUTOPLAY=1` | Auto-play when opening playback via `SWIFTNVR_VIEWER_TIME` |
| `SWIFTNVR_SNAPSHOT=/path/out.png` | Render the window to a PNG and quit |
| `SWIFTNVR_SNAPSHOT_DELAY=<seconds>` | Delay before the snapshot is taken (default 1.4) |
