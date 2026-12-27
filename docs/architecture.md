# SwiftNVR — Architecture

Status: draft · Dec 2026 · macOS-only, Apple-silicon-first

## Vision

A native, UI-first NVR for the Mac. One SwiftUI app is the whole product, all processing runs
on-device through Apple frameworks, and state lives in a local database edited in the app.

## Principles

1. **The UI is the product.** Screens and flows come first; the engine exists to serve them.
2. **No configuration files.** Cameras, events, regions and settings live in SQLite and are
   edited in the UI. No YAML, TOML, JSON or env-var application config.
3. **Apple-native only — zero third-party dependencies.** Swift, SwiftUI/AppKit, Network,
   VideoToolbox, Vision, ImageIO and the system SQLite library (`libsqlite3`). No third-party
   weights, helpers or packages.
4. **On-device by default.**
5. **One app.** Main window + menu bar; the app runs in the background while live pipelines are
   active.

## Stack

| Layer | Choice |
|---|---|
| Language | Swift 6 (strict concurrency), macOS 27+ |
| UI | SwiftUI + AppKit |
| State | System SQLite (`libsqlite3`), in-code schema migrations (v3), JPEG snapshots via ImageIO in `~/Library/Application Support/SwiftNVR/snapshots` |
| Ingest | `RTSPClient` over Network.framework: TCP-interleaved RTP, Basic + Digest auth (MD5/SHA-256, qop, stale nonce), SDP parsing. H.264 only for now |
| Decode | `H264Depacketizer` (single NAL / STAP-A / FU-A) → `H264Decoder` (VideoToolbox → BGRA `CVPixelBuffer`); preview frames via Core Image |
| Detection | Apple Vision built-in models: `DetectHumanRectanglesRequest` (person), `RecognizeAnimalsRequest` (animal), `DetectFaceRectanglesRequest` (face), `RecognizeTextRequest` (text). No third-party weights |
| Tracking | `ObjectTracker`: IoU matching per class, confirmed after 2 frames, ended after 5 missed frames |
| Regions | `CameraRegion` polygons per camera: zones restrict detections that become events, masks drop detections inside them |
| Events | `DetectionEvent` rows with start time, duration, zone, review state, snapshot path |
| Tooling | `nvr-probe` CLI (same handshake + decode check as the app) |

## Data model (SQLite schema v18)

- `camera` — id, name, model, host, codec, resolution (from the decoded stream), isDetecting,
  sortOrder, detectionObjectsOverride, detectionConfidenceOverride, detectionMinObjectSizeOverride,
  detectionFPSOverride, rtspURL, detectionURL (optional substream for detection), recordingMode
  (off | continuous | events), sendToInbox (opt-in, default 0), useONVIFMotionTrigger,
  homeKitEnabled (0/1, whether the camera is exposed through the HomeKit bridge).
- `event` — id, title, objectClass (person | animal | vehicle | text), confidence, cameraID,
  cameraName, boxes (JSON), startedAt, duration, zone, reviewed, summary, snapshotPath, tags
  (JSON; e.g. ["face"], vehicle type). The legacy `face` object class is migrated to
  `person` + `face` tag in v7 and removed from stored class lists.
- `region` — id, cameraID, name, kind (zone | mask), points (JSON normalized polygon), enabled,
  sortOrder.
- `app_settings` — single row: confidence, minObjectSize, detectionFPS, enabledObjects,
  recordingRetentionDays, storageLimitGB (default 50), appearance (system | light | dark),
  recordingSegmentMinutes (default 5), motionSensitivity (low | medium | high, default low).

Migration v3 rebuilt the tables around real data only (RTSP cameras kept, sample data dropped);
v4 adds per-camera recording mode and the retention setting; v5 adds the remaining per-camera
detection overrides (objects, minimum object size, detection rate) alongside confidence; v6
adds the optional per-camera detection stream URL; v7 adds event tags, migrates Face events to
Person with a `face` tag and cleans legacy `.face` entries from object-class settings; v8 adds
`camera.sendToInbox` (default off for cameras) and `event.inInbox` (existing events keep 1);
v9 adds `app_settings.storageLimitGB` for the disk guard; v10 adds `app_settings.appearance`;
v11 merges legacy overlapping Motion events/exact duplicates; v12 adds
`recordingSegmentMinutes` (file rotation length passed to `StreamRecorder`, live-updatable);
v13 adds `motionSensitivity` (maps to MotionDetector pixel threshold / minimum changed cells);
v14 adds `camera.useONVIFMotionTrigger`; v15 adds `camera.homeKitMode`; v16 creates
`homekit_bridge` (bridge identity, setup code/ID, Ed25519 key material, port, configuration and
state numbers) and `homekit_pairing` (paired controllers); v17 adds the bridge `deviceID` and
`failedAttempts` counter for HAP Pair Setup lockout; v18 replaces `camera.homeKitMode` with the
`homeKitEnabled` on/off column and creates `homekit_camera_recording` (per-camera selected HKSV
recording configuration, recording/audio/camera/snapshot toggles).
`AppModel.applyAppearance()` sets `NSApplication.shared.appearance` (nil/aqua/darkAqua) and
RootView mirrors it with `.preferredColorScheme`; `Theme` tokens are dynamic `NSColor`
providers so surfaces, text and borders adapt automatically in light and dark modes.
New events get `inInbox = camera.sendToInbox`; the Inbox and its badge only count `inInbox`
events, and the Inbox can mark all currently filtered events reviewed at once.

## HomeKit bridge

`SwiftNVRKit/HomeKit/` implements a HAP accessory server in pure Swift (Network.framework +
CryptoKit): SRP Pair Setup/Verify, encrypted sessions, pairings, Bonjour `_hap._tcp`, accessory
database and characteristic callbacks, legacy camera RTP/SRTP streaming (H.264 + Opus +
snapshots), classic HomeKit Secure Video services (CameraOperatingMode,
CameraRecordingManagement with linked MotionSensor and DataStreamTransportManagement), the HDS
dataSend transport, a VideoToolbox H.264 encoder, AAC-LC audio encoding, a fragmented-MP4
muxer, a per-camera HKSV recording pipeline with keyframe-aligned fragment ring buffer, and the
dataSend recording stream handler. `HAPSQLitePairingStore` persists bridge identity, pairings
and failed-auth attempts in the `homekit_bridge`/`homekit_pairing` tables; per-camera HKSV
state lives in `homekit_camera_recording`. The app (`HomeKitBridgeDelegate`,
`HomeKitMediaStreaming`, `HomeKitSettingsPanel`) wires camera pipeline taps, live RTP streams,
snapshots, motion notifications and the per-camera HomeKit on/off toggle.

## Recording pipeline

- `StreamRecorder` (SwiftNVRKit) receives the compressed H.264 access units from
  `CameraPipeline` and muxes them with AVAssetWriter in pass-through mode (fragmented MP4,
  one-minute files) into `recordings/<cameraID>/`. Modes: off, continuous, or events-only with a
  5 s in-memory pre-roll ring buffer and 5 s post-roll. Parameter sets (SPS/PPS) are tracked
  from SDP or in-band NALs. Every file starts on an IDR keyframe and non-key samples carry the
  not-sync attachment so AVFoundation writes keyframe metadata (`stss`) and can decode/seek;
  `AppModel.shutdown()` finalizes the open clip on app quit.
- Missing event snapshots are repaired on startup by extracting a frame from an overlapping
  recording; events without any snapshot show a class-colored placeholder instead of black.
  Clicking a timeline event opens `CameraEventModal` (inline player, snapshot, details, link to
  Inbox) instead of navigating away from the camera.
- `CameraPipeline` emit a preview CGImage for every decoded frame (no wall-clock throttle, which
  would alias against a ~20 fps stream). `FeedView` fits the image into its container preserving
  aspect ratio and offsets detection boxes to the fitted video rect.
- Generic motion detection (`MotionDetector`) runs alongside Vision on the same detection
  frames: it downsamples BGRA pixel buffers to a 64×48 luma grid, compares against an adaptive
  background model, and groups changed cells into connected-component bounding boxes. It is an
  ordinary `.motion` object class, so zones/masks, per-camera overrides, tracking, events and
  Inbox filters apply unchanged. Motion sensitivity low/medium/high selects pixel threshold
  (32/24/16) and minimum changed cells (22/14/6 total). Motion detections overlapping
  Person/Animal/Vehicle are dropped, and AppModel ends an open Motion event when an object
  event starts (and ignores Motion tracks while an object event is open).
- Detection runs in a separate task fed by the latest decoded frame, so slow classes (e.g. text
  on a 5 MP stream) can't stall the RTSP reader. When a camera has a `detectionURL`, the app
  runs a second detection-only `CameraPipeline` (no previews/audio/recording) on that substream
  and the main pipeline sets `enableDetection: false`; both feed the same event tracker and the
  substream's normalized boxes overlay the main video (same aspect ratio). Vehicle detection
  uses `GenerateObjectnessBasedSaliencyImageRequest` boxes + `ClassifyImageRequest` region
  classification (Apple Vision has no built-in vehicle bounding-box model). Person detection
  also runs `DetectFaceRectanglesRequest` and adds a `face` tag when a face overlaps a person
  box; isolated faces are ignored and Face is no longer a top-level class. Keep-alive requests
  (`GET_PARAMETER`, 15 s) maintain the camera session; a watchdog stops the connection after
  12 s without RTP packets and the app reconnects after a drop.
- **Camera setup:** `CameraBrandPreset` provides RTSP path templates for popular brands and
  percent-encodes credentials; presets with a substream can fill `detectionURL` automatically.
  `CameraDiscovery` combines ONVIF WS-Discovery (POSIX UDP multicast to 239.255.255.250:3702,
  parsing ProbeMatch XAddrs/Scopes) with Bonjour browsing via `NWBrowser` (`_rtsp._tcp`,
  `_onvif._tcp`). Discovered hosts are deduplicated and guessed brand presets are suggested.
- **Recorded audio:** `StreamRecorder` accepts decoded PCM via `appendAudio(_:timestamp:)`
  (configured from the SDP AAC track) and writes an AAC audio input through AVAssetWriter
  alongside the pass-through H.264 video input. Audio timestamps are mapped onto the video
  presentation timeline; continuous mode appends while a file is open, events mode buffers
  audio in the same pre-roll ring as video. The AAC bitrate is chosen per format (32 kbps for
  16 kHz mono, 64 kbps otherwise).
- **Live audio:** the SDP's optional AAC track (MPEG4-GENERIC / AAC-hbr, fmtp `config=` →
  AudioSpecificConfig) is SETUP on interleaved channels 2-3. `AACDepacketizer` extracts RFC 3640
  access units, `AACDecoder` (AVAudioConverter) decodes them to non-interleaved Float32 PCM
  `AudioChunk`s carried in `PipelineUpdate.audio`, and `LiveAudioPlayer` (AVAudioEngine +
  AVAudioPlayerNode) plays them. Audio is only scheduled for the camera currently on the camera
  page or full-screen overlay; mute is per camera and volume is shared. The full-screen overlay
  (`AppModel.fullscreenCameraID`) covers the window and exits on Esc.
- The app rescans the recordings folder every 4 s, deletes files older than the retention
  period, then enforces the disk guard: total size of `~/Library/Application Support/SwiftNVR`
  (recordings, snapshots, SQLite files) is compared with `storageLimitGB * 1e9`, and the oldest
  recordings (skipping clips modified in the last 3 s) are deleted until under the limit.
  Recordings are shown with an AVKit player. On the camera screen, the full-width Timeline
  card has a multi-day horizontal timeline strip (class-colored event segments) with a cursor
  that moves horizontally to the event row at the top of the scrolled vertical list, panning
  the strip across days when the cursor crosses a day boundary. A clip is tied to
  every event it overlaps (clips are 60 s long) and is shown only inside those events; clips
  with no overlapping event are not listed. The same overlap rule links recordings in the Inbox
  event detail panel. History filters by date range, specific day, camera, object class and
  review state.
- `DetectionOverride` resolves each camera's detection settings (objects, confidence, minimum
  object size, rate) over the global defaults; the editor's single "custom detection settings"
  switch writes all four override columns or clears them.

## UI map

- **Live** — camera grid (2×2 / 3×3 / 1), real frames with detection boxes, status pills, frame
  timestamps, recent events strip, empty state when no cameras exist.
- **Camera page** — live frame with active detection labels, today's detection timeline built
  from real events, event list, detection toggle, Edit Camera and Zones & Masks shortcuts.
- **Inbox** — event cards with real snapshots, class filters (People / Animals / Faces / Text),
  review state, detail panel with detected class, zone, start time, duration and summary.
- **History** — per-camera 24-hour timelines for today built from events, plus live counts
  (cameras, events today, measured average detection time).
- **Add a camera** — name + RTSP URL form with validation and error reporting.
- **Camera editor sheet** — name, RTSP URL, reconnect, detection toggle, per-camera confidence
  override, remove camera (with its events, snapshots and regions).
- **Settings** — Detection (object classes, confidence, minimum object size, detection rate,
  per-camera overrides), Cameras (list + edit), Zones & Masks (per-camera polygon editor drawn
  on the live frame, with editable names, enable toggles and delete).

## Repo layout

```
App/Sources/              SwiftUI app (SwiftNVR)
Packages/SwiftNVRKit/     SwiftNVRKit library: capture, detection, tracker, SQLite store
  Sources/NVRProbe/       nvr-probe CLI
docs/
```

## Milestones

- **M0 — done.** SwiftUI shell, SQLite store (system libsqlite3), screens.
- **M1 — done.** Swift RTSP ingest → VideoToolbox decode → Vision detection → region filtering →
  IoU tracker → snapshot + events; camera editor; per-camera zones & masks; all placeholder data
  removed.
- **M2 — in progress.** Recording (stream copy MP4, per-camera modes, pre/post-roll for events),
  retention, recordings list and player are in place. Remaining: timeline playback of
  recordings, clip export.
- **M3 — More.** H.265 support, notifications, menu bar/widgets/Shortcuts, Home Assistant client.

## Non-goals (for now)

- Windows, Linux, web UI, mobile.
- Application config files, manual database edits.
- Third-party frameworks, models or command-line helpers.
