import SwiftUI
import SwiftNVRKit

struct CameraScreen: View {
    @Environment(AppModel.self) private var model
    let cameraID: String

    private var camera: Camera? { model.camera(withID: cameraID) }

    var body: some View {
        if let camera {
            GeometryReader { geo in
                let heroHeight = max(220, min(geo.size.height * 0.40, 440))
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

                    CameraTimelinePanel(camera: camera)
                        .padding(.horizontal, 22)
                        .padding(.top, 12)
                        .padding(.bottom, 18)
                        .frame(maxHeight: .infinity)
                }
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
                    StatusDot(color: model.statusDotColor(for: camera))
                    Text(subtitle(for: camera))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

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
        var parts = [model.statusText(for: camera)]
        if !camera.resolution.isEmpty { parts.append(camera.resolution) }
        parts.append("H.264")
        if !camera.isDetecting { parts.append("Detection off") }
        return parts.joined(separator: " · ")
    }

    private func hero(_ camera: Camera) -> some View {
        let frame = model.liveFrame(for: camera.id)
        let boxes = model.displayBoxes(for: camera)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true

        return FeedView(image: frame?.image, boxes: boxes) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    FeedPill(text: "LIVE", leadingDot: streaming, dotColor: Theme.green)
                    Spacer(minLength: 0)
                    if let box = boxes.first {
                        FeedPill(text: box.label.replacingOccurrences(of: " ", with: " · "))
                    }
                    if streaming {
                        FeedPill(text: camera.resolution.isEmpty ? "H.264" : "\(camera.resolution) · H.264")
                    }
                    LiveFeedControls(
                        cameraID: camera.id,
                        showsFullScreen: true,
                        onFullScreen: { model.fullscreenCameraID = camera.id }
                    )
                }
                .padding(.horizontal, 10)
                .padding(.top, 7)

                if frame == nil {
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

                if let frame {
                    HStack {
                        FeedTimestamp(text: model.clockText(for: frame.timestamp))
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
                    get: { model.camera(withID: camera.id)?.isDetecting ?? false },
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

            if !camera.isDetecting {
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
                    miniStat("Confidence", String(format: "%.2f", resolved.confidence))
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
