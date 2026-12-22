# SwiftNVR

A native, UI-first NVR for the Mac.

SwiftNVR turns an Apple-silicon Mac into an always-on home recording appliance: one SwiftUI app
is the whole product, all AI runs on-device on the Neural Engine, and there are no configuration
files.

> Status: **M0** — native SwiftUI shell, SQLite-backed store and every primary screen are running
> against fixture data. The real camera pipeline (RTSP → VideoToolbox → Core AI) is next.

## Design

- Architecture: [docs/architecture.md](docs/architecture.md)
- Interactive UI mock: [docs/design/mock.html](docs/design/mock.html)
- App screenshots: [docs/design/screenshots/app/](docs/design/screenshots/app/)

## What works today (M0)

- **Native app** — SwiftUI + AppKit, Swift 6 strict concurrency, macOS 27+, no webview.
- **`SwiftNVRKit`** — SQLite (GRDB) store with migrations, models for cameras, events and
  settings, zero-config bootstrap and fixture seeding.
- **Screens** — Live wall, Camera (live view, 24 h timeline, event rail, live-applied toggles),
  Inbox (filters, review state, AI summary panel), History, Ask, Settings (Detection, Cameras,
  Recording & Storage, Zones & Masks, Access & Pairing) and the first-run onboarding wizard.
- **Persisted changes** — camera Record/Detect/Notify toggles, review state, detection
  sensitivity/FPS/objects, retention, overwrite policy and Touch ID preference are written to
  SQLite immediately and survive relaunch.
- **Placeholders** — camera feeds are drawn in SwiftUI Canvas; timeline playback, exports, pairing
  and the Ask answer are visual only. No real video yet.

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
