# SwiftNVR — Architecture

Status: draft · Dec 2026 · macOS-only, Apple-silicon-first

## Vision

A native, UI-first NVR for the Mac. It turns a Mac mini (M1 or newer) into an always-on
home recording appliance: one SwiftUI app is the whole product, all AI runs on-device on the
Neural Engine, and there is not a single configuration file.

## Principles

1. **The UI is the product.** Screens and flows come first; the engine exists to serve them.
2. **No configuration files.** All settings live in SQLite and are edited in the UI. No YAML,
   TOML, JSON, or env-var application config. Backup/restore export is a UI feature, not a
   file the app reads at startup.
3. **Apple-native only — zero third-party dependencies.** Swift, SwiftUI/AppKit, Network,
   VideoToolbox/AVFoundation, Vision, SoundAnalysis, Foundation Models and the system SQLite
   library (`libsqlite3`). No YOLO or third-party weights, no ffmpeg/go2rtc helpers, no
   third-party Swift packages. If a custom detector is ever needed it is trained with Apple's
   Create ML and run through Core ML / Core AI.
4. **On-device by default.** No cloud, no accounts, no per-token costs. Network is loopback
   plus opt-in LAN pairing for clients.
5. **One app.** Main window + menu bar extra; closing the window never stops recording.
   Login item keeps it running; a power assertion keeps the Mac awake.
6. **API-first for other clients.** Home Assistant, Shortcuts, and a future iOS companion are
   peers over one typed REST + WebSocket contract.

## Stack

| Layer | Choice |
|---|---|
| Language | Swift 6 (strict concurrency), macOS 27+ |
| UI | SwiftUI + AppKit — `WindowGroup`, `MenuBarExtra`, multi-window live wall, Picture-in-Picture, WidgetKit, App Intents / Shortcuts, UserNotifications, LocalAuthentication |
| State | System SQLite (`libsqlite3`, no wrapper library; WAL, in-code migrations); Keychain for camera passwords and pairing tokens |
| Ingest | RTSP/RTP client in Swift over Network.framework (H.264/H.265), ONVIF discovery + PTZ — no ffmpeg or go2rtc |
| Decode / display | VideoToolbox hardware decode → `CVPixelBuffer` → Metal/MetalKit layers; AVKit for playback where convenient |
| Recording | Stream copy to fMP4 segments using Apple media APIs (no transcode), SQLite segment index, retention by days/GB |
| Detection | Apple Vision built-in models, on-device: `DetectHumanRectanglesRequest` (person), `RecognizeAnimalsRequest` (animal), `DetectFaceRectanglesRequest` (face), `RecognizeTextRequest` (text) — no third-party weights; tracker in Swift |
| Enrichment | Vision (faces, OCR/LPR, person segmentation, feature prints), SoundAnalysis, SpeechAnalyzer, Foundation Models for event summaries and natural-language queries |
| API / clients | HTTP + WebSocket (SwiftNIO/Hummingbird or Network.framework), Bonjour `_swiftnvr._tcp`, pairing-code auth; Home Assistant custom component later |
| Distribution | Developer ID, notarized DMG + Homebrew Cask, Sparkle updates (not Mac App Store first — sandbox fights local servers and recording folders) |

## State & configuration model

SQLite in `~/Library/Application Support/SwiftNVR` is the single store.

- **Resources**: cameras, streams, zones, masks, detection, recording, storage, events,
  tokens, system.
- **Live apply.** Every commit bumps `config_version` and broadcasts `config.changed`; camera
  pipelines diff and reconfigure themselves. No restarts from the UI.
- **Optimistic concurrency.** Stale writes get `409`; two windows never silently clobber.
- **One validation source.** Swift types → JSON Schema/OpenAPI → generated client types.
- **Audit trail.** Every change records who/what/when; History panel can revert.

## Zero-config bootstrap

- First launch computes defaults: recordings in `~/Movies/SwiftNVR`, DB in Application Support,
  loopback API only.
- **Onboarding wizard:** choose recording folder → discover cameras (ONVIF WS-Discovery,
  Bonjour, RTSP probe) → test streams, auto-pick main/substream → pick detector (auto-detected
  hardware) → done.
- **Recovery lives in the UI:** logs, diagnostics bundle, safe mode, backup/restore, factory reset.
- No bootstrap flags needed; the app is launched from Finder/Dock/menu bar.

## UI map

- **Onboarding** — wizard above.
- **Live wall** — camera grid, drag layout, low-latency live view, detection overlays, per-camera
  controls, health badges. Pop out any camera to its own window or Picture-in-Picture.
- **Camera page** — live view + timeline strip + events + scrubber + clip export.
- **Inbox** — review feed with thumbnails/clips, filters, bulk actions.
- **History** — multi-camera timeline with motion/object bands.
- **Ask** — optional natural-language questions about events (Foundation Models, fully local).
- **Settings** — Cameras; Zones & masks (drawing editor); Detection; Recording & storage;
  Events & notifications; Access & pairing; System (logs, diagnostics, backup/restore, updates).
- **Apple extras** — menu bar status and quick toggles, desktop widgets, Shortcuts/Siri actions,
  actionable notifications with snapshot, Focus-aware alerts, Touch ID lock for settings.

## Repo layout

```
App/                    SwiftUI app target (SwiftNVR)
Packages/SwiftNVRKit/   core: Store, Ingest, Detect, Record, Events, API
clients/ha/             Home Assistant integration (later)
docs/
```

## Milestones

- **M0 — Shell & contract.** Xcode project + `SwiftNVRKit` package, GRDB store, SwiftUI app shell
  with onboarding, live wall, inbox, and settings screens against fixtures.
- **M1 — Real pipeline.** Swift RTSP ingest → VideoToolbox decode → Vision detection (person,
  animal, face, text) → tracker → events. Add-camera wizard and live wall work end-to-end.
- **M2 — Recording & review.** fMP4 recording, retention, playback timeline, zones editor,
  complete settings, backup/restore.
- **M3 — Apple extras & client.** Menu bar, notifications, widgets, Shortcuts/App Intents,
  PiP, Vision/Sound/Foundation Models enrichments, Home Assistant client.

## Non-goals

- Windows, Linux, web UI, mobile (for now). The API keeps that door open.
- No application config files, no manual database edits, no cloud dependency.
- No third-party frameworks, models or command-line helpers (for now).
