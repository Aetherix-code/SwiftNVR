import SwiftUI
import SwiftNVRKit

struct CameraScreen: View {
    @Environment(AppModel.self) private var model
    let cameraID: String
    @State private var viewer = CameraViewerModel()
    @State private var exportRequest: ExportRequest?

    /// Captures the camera and playhead at the moment Export… is clicked so the sheet's defaults
    /// stay anchored to where the user was looking, even while playback continues behind it.
    private struct ExportRequest: Identifiable {
        let id = UUID()
        let camera: Camera
        let playbackDate: Date?
    }

    private var camera: Camera? { model.camera(withID: cameraID) }

    var body: some View {
        if let camera {
            GeometryReader { geo in
                let heroHeight = max(220, min(geo.size.height * 0.38, 420))
                VStack(spacing: 0) {
                    header(camera)
                    HStack(alignment: .top, spacing: 14) {
                        hero(camera)
                            .frame(height: heroHeight)
                        VStack(spacing: 12) {
                            cameraCard(camera)
                            detectionCard(camera)
                        }
                        .frame(width: 312)
                    }
                    .padding(.horizontal, 22)

                    CameraTimelinePanel(camera: camera, viewer: viewer)
                        .padding(.horizontal, 22)
                        .padding(.top, 12)
                        .padding(.bottom, 18)
                        .frame(maxHeight: .infinity)
                }
            }
            .onAppear {
                model.setViewerPlaybackActive(cameraID: cameraID, viewer.mode == .playback)
            }
            .onChange(of: viewer.mode) { _, mode in
                model.setViewerPlaybackActive(cameraID: cameraID, mode == .playback)
            }
            .onDisappear {
                model.setViewerPlaybackActive(cameraID: cameraID, false)
                viewer.tearDown()
            }
            .onExitCommand {
                if viewer.mode == .playback { viewer.goLive() }
            }
            .sheet(item: $exportRequest) { request in
                RecordingExportSheet(camera: request.camera, playbackDate: request.playbackDate)
            }
        } else {
            VStack(spacing: 10) {
                Text("Camera not found").font(.system(size: 16, weight: .semibold))
                Button("Back to Live") { model.route = .live }
                    .buttonStyle(ChromeButtonStyle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ camera: Camera) -> some View {
        HStack(spacing: 12) {
            Button {
                model.route = .live
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(ChromeButtonStyle(iconOnly: true))

            VStack(alignment: .leading, spacing: 3) {
                Text(camera.name)
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.4)
                HStack(spacing: 6) {
                    StatusDot(color: viewer.mode == .playback ? Theme.blue : model.statusDotColor(for: camera))
                    Text(subtitle(for: camera))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            Button {
                exportRequest = ExportRequest(
                    camera: camera,
                    playbackDate: viewer.mode == .playback ? viewer.playheadDate : nil
                )
            } label: {
                Label("Export…", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(ChromeButtonStyle())
            .help("Export recorded clips in a time range as one MP4")

            Button {
                model.beginEditingCamera(camera.id)
            } label: {
                Label("Edit", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(ChromeButtonStyle())
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private func subtitle(for camera: Camera) -> String {
        if viewer.mode == .playback {
            var parts = ["Playing recording · \(CameraViewerModel.clockString(viewer.playheadDate))"]
            if !camera.resolution.isEmpty { parts.append(camera.resolution) }
            parts.append(camera.codec.isEmpty ? "H.264" : camera.codec)
            return parts.joined(separator: " · ")
        }
        var parts = [model.statusText(for: camera)]
        if !camera.resolution.isEmpty { parts.append(camera.resolution) }
        parts.append(camera.codec.isEmpty ? "H.264" : camera.codec)
        if !camera.runsDetection { parts.append("Detection off") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func hero(_ camera: Camera) -> some View {
        if viewer.mode == .live {
            liveHero(camera)
        } else {
            playbackHero(camera)
        }
    }

    private func playbackHero(_ camera: Camera) -> some View {
        let hasVideo = viewer.hasPlayableVideo && viewer.playheadHasRecording
        return ZStack {
            Color(hex: 0x070B11)
            if hasVideo {
                ViewerPlayerSurface(player: viewer.player)
            } else if viewer.isLoadingPlayback {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing playback…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
            } else {
                VStack(spacing: 7) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(.white.opacity(0.55))
                    Text(viewer.playbackError ?? "No recording at this time")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)
            }

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    FeedPill(text: "PLAYBACK", leadingDot: true, dotColor: Theme.blue)
                    FeedPill(text: CameraViewerModel.shortDateClock(viewer.playheadDate))
                    Spacer(minLength: 0)
                    PlaybackChromeButton(
                        title: "Go Live",
                        systemImage: "dot.radiowaves.left.and.right",
                        tint: Color(light: 0x168A4E, dark: 0x1B6A45)
                    ) {
                        viewer.goLive()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 7)

                Spacer(minLength: 0)

                HStack(spacing: 10) {
                    Button {
                        viewer.togglePlayPause()
                    } label: {
                        Image(systemName: viewer.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(viewer.isPlaying ? "Pause" : "Play")

                    Spacer(minLength: 0)

                    Button {
                        viewer.toggleMute()
                    } label: {
                        Image(systemName: viewer.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 26, height: 26)
                            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(viewer.isMuted ? "Unmute" : "Mute")
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 9)
                .opacity(hasVideo ? 1 : 0.45)
            }
        }
        .overlay {
            if viewer.isScrubbing {
                FeedPill(text: "Scrubbing timeline — player follows", leadingDot: true, dotColor: Theme.blue)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line, lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
    }

    private func liveHero(_ camera: Camera) -> some View {
        let hasFrame = model.hasLiveFrame(for: camera.id)
        let boxes = model.displayBoxes(for: camera)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true

        return FeedView(liveCameraID: camera.id, store: model.frameStore, boxes: boxes) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    FeedPill(text: "LIVE", leadingDot: streaming, dotColor: Theme.green)
                    Spacer(minLength: 0)
                    if let box = boxes.first {
                        FeedPill(text: box.label.replacingOccurrences(of: " ", with: " · "))
                    }
                    if streaming {
                        FeedPill(text: camera.resolution.isEmpty ? (camera.codec.isEmpty ? "H.264" : camera.codec) : "\(camera.resolution) · \(camera.codec.isEmpty ? "H.264" : camera.codec)")
                    }
                    LiveFeedControls(
                        cameraID: camera.id,
                        showsFullScreen: true,
                        onFullScreen: { model.fullscreenCameraID = camera.id }
                    )
                }
                .padding(.horizontal, 10)
                .padding(.top, 7)

                if !hasFrame {
                    Spacer(minLength: 0)
                    Text(model.statusText(for: camera))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.text2)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal, 30)
                    Spacer(minLength: 0)
                } else {
                    Spacer(minLength: 0)
                }

                if hasFrame {
                    HStack {
                        LiveFrameTimestamp(cameraID: camera.id, store: model.frameStore)
                        Spacer(minLength: 0)
                        if !boxes.isEmpty {
                            FeedPill(text: "\(boxes.count) active", mono: true, foreground: Color(hex: 0xCFE0F6))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line, lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
    }

    // MARK: - Rail cards

    private func cameraCard(_ camera: Camera) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Camera").font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 2)
            .padding(.bottom, 4)

            SwitchRow(
                systemImage: "sparkles",
                title: "Detect objects",
                isOn: Binding(
                    get: { model.camera(withID: camera.id)?.runsDetection ?? false },
                    set: { model.setCameraDetecting(camera.id, $0) }
                ),
                tint: Theme.blue
            )

            SwitchRow(
                systemImage: "tray.and.arrow.down",
                title: "Send events to Inbox",
                isOn: Binding(
                    get: { model.camera(withID: camera.id)?.sendToInbox ?? false },
                    set: { model.setCameraSendToInbox(camera.id, $0) }
                ),
                tint: Theme.green
            )

            Button {
                model.openSettings(.zones, cameraID: camera.id)
            } label: {
                Label("Zones & Masks…", systemImage: "pentagon")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromeButtonStyle(small: true))
            .padding(.top, 6)
        }
        .padding(11)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func detectionCard(_ camera: Camera) -> some View {
        let resolved = camera.resolvedDetectionOverride(global: model.settings)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Detection").font(.system(size: 12, weight: .semibold))
                Spacer()
                Tag(
                    text: camera.hasCustomDetection ? "Custom" : "Global",
                    kind: camera.hasCustomDetection ? .blue : .calm
                )
            }
            .padding(.horizontal, 2)

            if !camera.runsDetection {
                Text("Detection is off for this camera.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text3)
                    .padding(.horizontal, 2)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Objects").font(.system(size: 10.5)).foregroundStyle(Theme.text3)
                    Text(resolved.enabledObjects.isEmpty ? "None" : resolved.enabledObjects.map(\.title).joined(separator: " · "))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)

                HStack(spacing: 0) {
                    miniStat("Thresholds", "\(resolved.classConfidences.count) classes")
                    miniStat("Min size", String(format: "%.1f%%", resolved.minObjectSize))
                    miniStat("Rate", "\(resolved.detectionFPS) fps")
                }

                Button {
                    model.beginEditingCamera(camera.id)
                } label: {
                    Label("Edit Detection…", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(ChromeButtonStyle(small: true))
                .padding(.top, 2)
            }
        }
        .padding(11)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func miniStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 10)).foregroundStyle(Theme.text3)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SwitchRow: View {
    let systemImage: String
    let title: String
    @Binding var isOn: Bool
    var tint: Color = Theme.green

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 12))
                .foregroundStyle(Theme.text3)
                .frame(width: 16)
            Text(title).font(.system(size: 12.5))
            Spacer(minLength: 0)
            ToggleSwitch(isOn: $isOn, tint: tint)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 2)
    }
}
