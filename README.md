<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/icon_512@2x.png" width="128" alt="SwiftNVR icon" />
</p>

<h1 align="center">SwiftNVR</h1>

<p align="center">
  <strong>A local-first network video recorder for your Mac.</strong><br/>
  Watch, detect and record your RTSP cameras — with everything stored on your Mac. No cloud, no account, no subscription.
</p>

<p align="center">
  <a href="https://github.com/Aetherix-code/SwiftNVR/releases/latest"><img src="https://img.shields.io/badge/version-1.0.0-blue" alt="Version 1.0.0" /></a>
  <img src="https://img.shields.io/badge/macOS-27%2B-lightgrey" alt="macOS 27 or later" />
  <img src="https://img.shields.io/badge/detection-on-device-Apple_Vision-blue" alt="On-device detection with Apple Vision" />
  <img src="https://img.shields.io/badge/cloud-none-green" alt="No cloud" />
  <img src="https://img.shields.io/badge/price-free-purple" alt="Free" />
  <a href="https://www.buymeacoffee.com/JerryVDP"><img src="https://cdn.buymeacoffee.com/buttons/default-yellow.png" alt="Buy Me a Coffee" height="28" /></a>
</p>

<p align="center">
  <a href="https://github.com/Aetherix-code/SwiftNVR/releases/latest"><strong>Download SwiftNVR →</strong></a>
</p>

---

## Why SwiftNVR?

Most camera software wants your footage in someone else's cloud. SwiftNVR does the opposite:

- **Your video never leaves your Mac.** Streams, detection and recordings stay on your local network and your local disk.
- **Detection happens on-device**, using Apple's built-in Vision models — no cloud AI, no per-camera fees.
- **It just runs.** SwiftNVR keeps recording and detecting from the menu bar, even with the window closed, and can start automatically when you log in.
- **It's built to stay out of your way.** Optimized at every layer, SwiftNVR sips CPU and memory instead of hogging them — see below.

## Optimized at every layer

Most NVR software treats your Mac like a server. SwiftNVR is written from the ground up to be fast and light:

- **Apple's AI, on your chip.** Detection runs on Apple's Vision framework — the same models Apple silicon was designed for — so people, animals and vehicles are recognized locally, instantly, with no network round-trip and no cloud service watching.
- **No re-encoding.** Recordings copy your camera's H.264 stream straight to disk. Nothing is decoded and re-compressed, which means less CPU work, smaller files and a recording that looks exactly like the live feed.
- **Only the camera you're watching gets full speed.** The live wall refreshes at a relaxed ~3 frames per second and background thumbnails at ~1, while the camera you open gets every frame at full resolution. Thumbnails are capped at 1024 px, so idle screens cost almost nothing.
- **Detection on the substream.** Point detection at your camera's low-resolution substream and Vision runs on small frames while live view and recording stay on the main stream.
- **It can sleep until something moves.** With ONVIF motion wake-up, detection stays off while the scene is quiet and switches on the moment your camera reports movement.
- **Zero-copy where it counts.** Packets flow from the network straight into hardware decoding without needless copying, and detection runs in its own pipeline so a slow frame never stalls your live view.
- **Apple frameworks only.** Swift, SwiftUI, VideoToolbox and Vision — no third-party SDKs, no helper services, no background bloat. You can even watch the numbers yourself: the sidebar shows SwiftNVR's live CPU, memory and disk usage.

## Features

### See everything at a glance
- **Live wall** — all your cameras in one grid, with detection boxes drawn live as people, animals and vehicles move through frame.
- **Fullscreen view** with audio, mute and volume controls.
- **Menu bar mode** — close the window and SwiftNVR keeps working in the background, showing live camera and event counts at a glance.

### Smart detection, right on your Mac
- Detects **people, animals, vehicles, text and motion**, using Apple's on-device Vision models.
- **Faces are tagged on people** instead of creating noisy separate events.
- **One event, many objects** — a person and a dog walking past together become a single event, not two.
- **Zones and masks** — draw areas on each camera's view. Zones limit detections to where you care; masks ignore busy areas like tree branches or parked cars.
- **Tune sensitivity per type and per camera** — make animal detection more sensitive than person detection, or only on the camera that needs it.

### Events and history
- Every detection saves a **snapshot** and an event you can play back in the camera's timeline.
- **Inbox** for events you want to review (opt-in per camera), with unread/reviewed states.
- **History** with filters by date, camera, detection type and review status.

### Recording that fits your disk
- **Continuous** recording, or **record only when something is detected** (with 5 seconds before and after the event).
- Set a retention period and a disk limit — SwiftNVR cleans up the oldest footage automatically.
- **Export any range** — pick a start and end time and get a single MP4, trimmed exactly to the second.

### In Apple Home
- Expose cameras to **Apple Home**: live view, snapshots and motion.
- **HomeKit Secure Video** recording, so clips appear in the Home app like a native camera.

### Built for long-term use
- **Automatic backups** — one file, saved on a schedule, restorable with a click.
- **Automatic updates** — SwiftNVR checks for new releases and can download and install them itself (Settings → General).
- **Launch at login**, dark and light appearances, and a clean native macOS interface.

## Getting started

1. **Download** the DMG from the [latest release](https://github.com/Aetherix-code/SwiftNVR/releases/latest) and drag SwiftNVR to Applications.
   > First launch: because this build is ad-hoc signed, macOS may warn — right-click the app and choose **Open**.
2. **Add a camera** — pick a brand (Reolink, Hikvision, Dahua, Axis, Tapo and more), enter the address, or paste an RTSP URL. SwiftNVR can also discover cameras on your network automatically.
3. **Choose what to record** — continuous, or only when objects are detected. Draw zones and masks if you want to focus detection.
4. **Done.** SwiftNVR runs in the menu bar and keeps recording even when the window is closed.

## Requirements

- macOS 27 or later
- An RTSP camera with an H.264 stream on your local network
  - H.265 cameras are not supported yet

## Frequently asked questions

**Does SwiftNVR upload my video anywhere?**
No. Streams, detection, snapshots and recordings are processed and stored entirely on your Mac.

**Do I need a subscription or account?**
No. SwiftNVR is free and has no account system.

**Which cameras work?**
Any camera that exposes an RTSP H.264 stream — including Reolink, Hikvision, Dahua/Amcrest, Axis, Uniview and TP-Link Tapo models. Brand presets fill in the usual stream URLs for you.

**Can I use SwiftNVR with Apple Home?**
Yes. Enable HomeKit in Settings, pair with the QR code, and switch cameras on. Live view, snapshots, motion and Secure Video recording are supported.

**How do I update?**
SwiftNVR checks for updates automatically and shows an indicator when one is available. You can also check manually in **Settings → General → Software Update**.

**Will SwiftNVR slow down my Mac?**
It's designed not to. Detection runs on-device with Apple's Vision framework, recordings copy the camera's stream instead of re-encoding it, and previews are throttled to match what you're actually looking at. The sidebar shows live CPU and memory usage so you can see it for yourself.

## Support

Found a bug or have a feature request? [Open an issue](https://github.com/Aetherix-code/SwiftNVR/issues).

If SwiftNVR is useful to you, consider supporting its development:

<p align="center">
  <a href="https://www.buymeacoffee.com/JerryVDP"><img src="https://cdn.buymeacoffee.com/buttons/default-yellow.png" alt="Buy Me a Coffee" height="40" /></a>
  <a href="https://github.com/sponsors/Aetherix-code"><img src="https://img.shields.io/badge/Sponsor-Aetherix--code-ea4aaa?style=forTheBadge&logo=github-sponsors&logoColor=white" alt="Sponsor Aetherix-code on GitHub" height="40" /></a>
</p>

---

<p align="center">
  <sub>Built with Swift, SwiftUI and Apple frameworks — no third-party dependencies.</sub>
</p>
