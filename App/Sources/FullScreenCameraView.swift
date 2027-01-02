import SwiftUI
import SwiftNVRKit

/// Sound (mute + volume) and full-screen controls overlaid on a live feed.
struct LiveFeedControls: View {
    @Environment(AppModel.self) private var model
    let cameraID: String
    var showsFullScreen = true
    var onFullScreen: (() -> Void)?

    var body: some View {
        let muted = model.isAudioMuted(for: cameraID)

        HStack(spacing: 5) {
            Button {
                model.setAudioMuted(!muted, for: cameraID)
            } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(muted ? Color(hex: 0xFF9A92) : .white)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(muted ? "Unmute" : "Mute")

            Slider(
                value: Binding(
                    get: { model.liveVolume },
                    set: { model.setLiveVolume($0) }
                ),
                in: 0...1
            )
            .controlSize(.mini)
            .frame(width: 56)
            .tint(.white)
            .help("Volume")

            if showsFullScreen, let onFullScreen {
                Rectangle()
                    .fill(Color.white.opacity(0.15))
                    .frame(width: 1, height: 14)

                Button(action: onFullScreen) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Full screen")
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(Color(hex: 0x07090D).opacity(0.66), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
    }
}

/// Full-window live feed overlay with sound and exit controls. Press Esc or the full-screen
/// button to return to the camera page.
struct FullScreenCameraView: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    var body: some View {
        let hasFrame = model.hasLiveFrame(for: camera.id)
        let boxes = model.displayBoxes(for: camera)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true

        ZStack {
            Color.black

            FeedView(liveCameraID: camera.id, store: model.frameStore, boxes: boxes) {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        FeedPill(text: "LIVE", leadingDot: streaming, dotColor: Theme.green)
                        FeedPill(text: camera.name)
                        Spacer(minLength: 0)
                        LiveFeedControls(
                            cameraID: camera.id,
                            showsFullScreen: true,
                            onFullScreen: { model.fullscreenCameraID = nil }
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 16)

                    if !hasFrame {
                        Spacer(minLength: 0)
                        Text(model.statusText(for: camera))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.text2)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                            .padding(.horizontal, 40)
                        Spacer(minLength: 0)
                    } else {
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        if hasFrame {
                            LiveFrameTimestamp(cameraID: camera.id, store: model.frameStore)
                        }
                        Spacer(minLength: 0)
                        if !boxes.isEmpty {
                            FeedPill(text: "\(boxes.count) active", mono: true, foreground: Color(hex: 0xCFE0F6))
                        }
                        if streaming {
                            FeedPill(
                                text: camera.resolution.isEmpty ? (camera.codec.isEmpty ? "H.264" : camera.codec) : "\(camera.resolution) · \(camera.codec.isEmpty ? "H.264" : camera.codec)",
                                mono: true,
                                foreground: Color(hex: 0xCFE0F6)
                            )
                        }
                        FeedPill(text: "Esc to exit")
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
                }
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea()
        .onExitCommand {
            model.fullscreenCameraID = nil
        }
    }
}
