# New HKSV (17.99) implementation plan

Status: planned 2026-12-30. Spec: Apple "HomeKit Secure Video Open Source
Compatibility Guide" (Developer Preview, 2026-06-03, 37 pp., HAP R17+).
Reference implementations studied: go2rtc PR #2343 (CMAF ingest) and
HAP-python v6.0.1 (`pyhap/hksv3.py`, `camera_multi_tier.py`, `camera_webrtc.py`).

## What "new HKSV" is

Not a codec bump. A different recording model:

- **Recording**: accessory keeps an encoded pre-buffer and **pushes CMAF (fMP4)
  clips to a hub-provided `Camera Recording Publishing Point` URL** over mTLS
  (DASH-IF Interface-1: `POST {point}video-{sessionID}/init.mp4`, then
  `POST {point}video-{sessionID}/seg-{n}.m4s`, one `moof+mdat` per request).
  No HDS pull, no `SelectedCameraRecordingConfiguration`.
- **Provisioning**: Camera Client Certificate Management (P-256 CSR + nonce
  signature, cert install), Camera Key Management (key + key number; CENC is
  deferred — clear CMAF over mTLS, as in go2rtc).
- **Live**: Camera Multi-Tier RTP Stream Management (tiers + SSRCs via
  `RTP Streaming Control`) and Camera WebRTC Stream Management. HEVC mandatory,
  Opus mandatory (16 kHz capture, 48 kHz transmission), 3+ concurrent encodings,
  tiers Highest/High/Medium/Low.
- **Control**: Camera Capabilities (version string `"17.99"`, TLV8), Camera
  Global Operating Mode, Motion Zones v2, Contributing Sensors, Motion Enabled,
  Sensor UUID. Camera Recording Management shrinks to `Active` +
  `Recording Audio Active`.

The public guide specifies the HAP layer only. The CMAF HTTP wire format is
taken from go2rtc PR #2343 (the only working implementation found).

## Design decisions

1. **Per-camera version, default classic.** New `Camera.hksvVersion`
   (`"classic"` | `"new17_99"`), DB migration v28, dropdown in
   `CameraEditorView.homeKitCard` (visible only when HomeKit enabled).
   Changing it bumps `configNumber` and rebuilds the bridge (same path as
   `homeKitEnabled`). Existing cameras stay classic — no forced migration.
2. **Pass-through first.** The CMAF buffer stores *encoded* access units from
   the camera's main stream. HEVC/Opus (and H.264/AAC when the camera only
   offers those) go straight into the muxer — no decode, no re-encode.
   Transcode (decode → scale → VideoToolbox encode) is only a fallback for
   live multi-tier tiers the camera does not natively offer.
3. **Incremental, testable phases.** Phase 1 (this work): TLV codecs, HEVC
   ingest, CMAF buffer + ingest + provisioning, 17.99 profile that keeps
   **classic RTP live** (proven) but replaces HDS recording with the buffer
   model. Phase 2: multi-tier RTP live. Phase 3: WebRTC. Never advertise a
   service whose handler is not implemented.
4. **Persistence in SQLite only** (project rule): client key/cert, publishing
   point, and key-management keys in a new `hksv_ingest` table keyed by
   camera ID. No files, no UserDefaults.
5. **No CENC, no SFrame crypto in v1** (matches both references; transport is
   mTLS). Record the gap; do not fake encryption.

## Shared contracts (wave-1 subagents must use these names)

- `HKSVVersion: String, Codable, Sendable, CaseIterable` — `.classic`,
  `.new17_99` (display titles "Classic (HDS)" / "New (17.99, CMAF)").
- `EncodedVideoFrame` gains `public enum Codec { case h264, hevc }` and a
  `codec` property (default `.h264` in the existing initializer, so the single
  construction site keeps compiling). `containsParameterSets` must recognise
  H.264 types 7/8 and HEVC types 32/33/34; `isKeyframe` callers must treat
  HEVC types 19/20 as keyframes.
- `HEVCParameterSets.init(nalUnits: [Data]) throws` (VPS 32 / SPS 33 / PPS 34),
  mirroring `H264ParameterSets.init(nalUnits:)`. `MP4TrackConfiguration.hevc`
  already exists — CMAF uses it with `sampleEntry: .hvc1`.
- `HKSV1799` TLV codecs live in `HomeKit/HKSV/HKSV1799Types.swift` (namespace
  `enum HKSV1799` or free types prefixed `HKSV1799`). Fragment >255-byte TLV
  values into same-tag chunks; merge only when previous length == 255;
  little-endian integers; bool = any non-zero. Payload types: video 99,
  audio 110. Video codec enum: H.264=1, H.265=2; audio codec Opus=3.
- `CMAFChunkBuilder` wraps `FragmentedMP4Muxer` (read its init/finish
  semantics first: init segment must be emitted exactly once, before the
  first media segment). 2 s target segments cut on keyframes. ftyp:
  major `isom`, compatible `["isom", "iso6", "dash", "mmp4"]`.
- `CMAFIngestClient` (URLSession + client identity). Request shapes exactly
  as go2rtc: empty probe `POST {base}` (errors ignored), init, `seg-{n}.m4s`;
  `User-Agent: DASH-IF-Ingest/1.1 SwiftNVR`; any 2xx = success.
- Buffer upload v1 semantics: `Start`/`StartAndStop` publish a snapshot clip
  from the ring immediately (from last keyframe ≤ Start timestamp, to Stop
  timestamp or now); `Stop` finalises and returns the existing ClipID.
  Deviates from go2rtc's open-session model deliberately — simpler, and the
  hub's StopAction Finalize is honoured by finalising on publish.
- Tiers derived from the camera's native resolution (16:9 ladder, aspect-aware
  for other ratios): High = native (≤4K), Medium = 1080p if native >1080p
  else 720p, Low = 360p. Guide bitrate table: 4K 4500/5000, 2K 2800/3000,
  1080p 1700/1800, 720p 768/800, 360p 180/190 (avg/peak kbps). Codec: HEVC
  when the camera's codec string is `265`/`hevc`, else H.264.

## Phases

### Phase 1 — foundations (wave 1, parallel)
1. **TLV codecs** (`HKSV1799Types.swift` + tests): capabilities, tiers
   (video/audio, RTP + WebRTC variants share bytes), sensor UUID, motion
   enabled, zones v2, buffer upload/activity/event, event sequence,
   publishing point, RTP streaming control + setup endpoints, WebRTC
   solicit/answer/control/reoffer/update/session-status, key/key-ID,
   CSR/cert/status, contributing sensors. Encoders + decoders + round-trips.
2. **HEVC ingest**: SDP `H265` + `sprop-parameter-sets-inline`, RFC 7798
   depacketizer (single/AP/FU), HEVC decoder (NV12, mirroring `H264Decoder`),
   `EncodedVideoFrame` codec generalisation, `HEVCParameterSets(nalUnits:)`,
   `CameraPipeline` HEVC path, Opus/AAC audio config capture from SDP for
   CMAF pass-through.
3. **HEVC encoder**: VideoToolbox `kCMVideoCodecType_HEVC`, `EncodedHEVCFrame`
   (CMSampleBuffer → 4-byte length-prefixed NALs), mirroring `H264Encoder`.
   Used only by transcode fallbacks.
4. **CMAF buffer + ingest**: `CMAFChunkBuilder`, `CMAFIngestClient`,
   `HKSVBufferManager` (encoded ring, 12 s, buffer-event queue max 256,
   Query/Acknowledge, sequence notify), clip builder from ring.
5. **Provisioning**: EC P-256 key generation (CryptoKit), manual DER CSR
   builder + SHA-256 nonce signature, `SecIdentity` assembly, `hksv_ingest`
   SQLite table + repository, key-management store.

### Phase 1b — wiring (wave 2)
6. **17.99 profile + handlers** in `HAPCameraProfile` / `HomeKitBridgeDelegate`:
   Capabilities, Global Operating Mode, Motion Sensor (+ContributingSensors,
   Motion Enabled), Camera Motion Zones, Camera Recording Management (v2),
   Camera Buffer Management, Camera Key Management, Client Certificate
   Management. Classic RTP live kept; DataStreamTransport + classic recording
   config dropped for 17.99 cameras. DB migration v28 + `Camera.hksvVersion`
   + editor dropdown + `updateCamera` config bump + `reconcile` switch
   (17.99 → buffer manager fed from encoded tap, no `HKSVRecordingPipeline`).
7. Real-hub validation: CSR/cert provisioning, publishing-point write,
   motion → hub Buffer Upload → clip appears in Home app.

### Phase 2 — multi-tier RTP live
8. Multi-tier service handlers (Setup Endpoints + RTP Streaming Control),
   HEVC/H.264 packetizers, SRTP sender, tier → native pass-through or
   transcode fallback. Keep 5+ concurrent sessions.

### Phase 3 — WebRTC live
9. WebRTC signalling + media (DTLS-SRTP, RFC 7798 + Opus, SFrame storage
   first, encryption when feasible), 6+ sessions.

## Explicitly deferred
CENC sample encryption, SFrame encryption, motion-zone filtering of events,
multi-sensor (package) cameras, WebRTC talkback, H.264 multi-tier sender
(HEVC-first, H.264 via transcode fallback).
