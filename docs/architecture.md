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

## Data model (SQLite schema v3)

- `camera` — id, name, model, host, codec, resolution (from the decoded stream), isDetecting,
  sortOrder, detectionConfidenceOverride, rtspURL.
- `event` — id, title, objectClass, confidence, cameraID, cameraName, boxes (JSON), startedAt,
  duration, zone, reviewed, summary, snapshotPath.
- `region` — id, cameraID, name, kind (zone | mask), points (JSON normalized polygon), enabled,
  sortOrder.
- `app_settings` — single row: confidence, minObjectSize, detectionFPS, enabledObjects.

Migration v3 rebuilds these tables from the earlier prototype schema: RTSP cameras are kept,
sample/mock data and placeholder events are dropped.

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
- **M2 — Recording & playback.** fMP4 recording (stream copy), retention, timeline playback,
  clip export.
- **M3 — More.** H.265 support, notifications, menu bar/widgets/Shortcuts, Home Assistant client.

## Non-goals (for now)

- Windows, Linux, web UI, mobile.
- Application config files, manual database edits.
- Third-party frameworks, models or command-line helpers.
