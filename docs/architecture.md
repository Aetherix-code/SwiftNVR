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
3. **Apple frameworks first.** Own the pipeline with Swift, SwiftUI/AppKit, VideoToolbox, Metal,
   Core AI/Core ML, Vision, Foundation Models. Bundle a helper only where Apple has no answer
   (camera protocol zoo, containerized recording).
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
| State | SQLite via GRDB (WAL, embedded migrations); Keychain for camera passwords and pairing tokens |
| Ingest | RTSP/RTP client in Swift over Network.framework (H.264/H.265), ONVIF discovery + PTZ; bundled go2rtc (MIT) as fallback for exotic camera protocols |
| Decode / display | VideoToolbox hardware decode → `CVPixelBuffer` → Metal/MetalKit layers; AVKit for playback where convenient |
| Recording | Stream copy to fMP4 segments (ffmpeg helper, no transcode), SQLite segment index, retention by days/GB |
| Detection | Core AI (`.aimodel`, ANE/GPU/CPU; Core ML fallback where needed) — YOLO26n-class detector, ByteTrack-style tracker in Swift |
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
Helpers/                bundled go2rtc (MIT) and ffmpeg (LGPL build) helpers, with licenses
clients/ha/             Home Assistant integration (later)
docs/
```

## Milestones

- **M0 — Shell & contract.** Xcode project + `SwiftNVRKit` package, GRDB store, SwiftUI app shell
  with onboarding, live wall, inbox, and settings screens against fixtures.
- **M1 — Real pipeline.** RTSP ingest → VideoToolbox decode → Core AI detector on ANE → tracker
  → events. Add-camera wizard and live wall work end-to-end on a Mac.
- **M2 — Recording & review.** fMP4 recording, retention, playback timeline, zones editor,
  complete settings, backup/restore.
- **M3 — Apple extras & client.** Menu bar, notifications, widgets, Shortcuts/App Intents,
  PiP, Vision/Sound/Foundation Models enrichments, Home Assistant client.

## Non-goals

- Windows, Linux, web UI, mobile (for now). The API keeps that door open.
- No application config files, no manual database edits, no cloud dependency.
