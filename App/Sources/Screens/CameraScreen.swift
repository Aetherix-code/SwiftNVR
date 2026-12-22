import SwiftUI
import SwiftNVRKit

struct CameraScreen: View {
    @Environment(AppModel.self) private var model
    let cameraID: String

    private var camera: Camera? { model.camera(withID: cameraID) }

    var body: some View {
        if let camera {
            VStack(spacing: 0) {
                header(camera)
                HStack(alignment: .top, spacing: 14) {
                    VStack(spacing: 12) {
                        hero(camera)
                        CameraTimelinePanel()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    CameraRail(camera: camera)
                        .frame(width: 312)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 18)
                .frame(maxHeight: .infinity, alignment: .top)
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
                    StatusDot(color: camera.isLive ? model.statusDotColor(for: camera) : (camera.isRecording ? Theme.green : Theme.text3))
                    Text(camera.isLive ? "\(model.statusText(for: camera)) · \(camera.model)" : "\(recordingLine(camera)) · \(camera.resolution) main stream · ONVIF · \(camera.model)")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Button {} label: { Label("PiP", systemImage: "pip.enter") }
                    .buttonStyle(ChromeButtonStyle())
                Button {} label: { Label("Pop out", systemImage: "arrow.up.forward.app") }
                    .buttonStyle(ChromeButtonStyle())
                Button {} label: { Label("Pause", systemImage: "pause") }
                    .buttonStyle(ChromeButtonStyle())
                Button {
                    model.beginEditingCamera(camera.id)
                } label: {
                    Label("Edit", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(ChromeButtonStyle())
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private func recordingLine(_ camera: Camera) -> String {
        if !camera.isRecording { return "Not recording" }
        switch camera.recordMode {
        case .continuous: return "Recording 24/7"
        case .motion: return "Recording on motion"
        case .off: return "Recording"
        }
    }

    private func hero(_ camera: Camera) -> some View {
        let liveImage = model.liveFrame(for: camera.id)?.image
        let boxes = model.displayBoxes(for: camera)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true
        let statusText = model.statusText(for: camera)

        return FeedView(scene: camera.scene, boxes: boxes, liveImage: liveImage) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if camera.isLive {
                        FeedPill(text: "LIVE", leadingDot: streaming)
                    } else if camera.isRecording {
                        FeedPill(text: "LIVE", leadingDot: true)
                    }
                    FeedPill(text: "18:42:07", mono: true)
                    Spacer(minLength: 0)
                    FeedPill(text: camera.isLive ? "H.264" : "\(camera.codec) · \(camera.resolution)")
                    if let box = boxes.first {
                        FeedPill(text: box.label.replacingOccurrences(of: " ", with: " · "))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 9)

                if camera.isLive && liveImage == nil {
                    Spacer(minLength: 0)
                    Text(statusText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.text2)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal, 30)
                    Spacer(minLength: 0)
                } else {
                    Spacer(minLength: 0)
                }

                ZStack {
                    LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                    HStack(spacing: 10) {
                        Circle()
                            .fill(.white.opacity(0.16))
                            .frame(width: 32, height: 32)
                            .overlay(Image(systemName: "play.fill").font(.system(size: 11, weight: .bold)))
                            .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                        Text("18:42:07").font(.system(size: 12, weight: .medium, design: .monospaced))
                        Text("/ 18:42:07").font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.text3)
                        Spacer(minLength: 0)
                        Image(systemName: "speaker.wave.2").font(.system(size: 12)).foregroundStyle(Theme.text2)
                        FeedPill(text: "AUTO", mono: true)
                        Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 12)).foregroundStyle(Theme.text2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 26)
                    .padding(.bottom, 12)
                }
                .frame(height: 74)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line, lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
    }
}

// MARK: - Timeline panel

struct CameraTimelinePanel: View {
    @State private var range = 2
    @State private var speed = 0
    private let data = TimelineFixtures.main()

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Button {} label: { Image(systemName: "chevron.left") }
                        .buttonStyle(ChromeButtonStyle(small: true, iconOnly: true))
                    Text("Today, 12 Dec").font(.system(size: 12.5, weight: .semibold))
                    Button {} label: { Image(systemName: "chevron.right") }
                        .buttonStyle(ChromeButtonStyle(small: true, iconOnly: true))
                }
                HStack(spacing: 10) {
                    MiniLegend(color: Theme.amber, title: "People")
                    MiniLegend(color: Theme.green, title: "Animals")
                    MiniLegend(color: Theme.purple, title: "Faces")
                    MiniLegend(color: Theme.blue, title: "Text")
                    MiniLegend(color: Color(hex: 0xA0B4D2).opacity(0.6), title: "Motion")
                }
                .padding(.leading, 4)

                Spacer(minLength: 8)

                SegmentedPicker(options: ["1h", "6h", "24h"], selection: $range)
                Button {} label: { Label("Export clip", systemImage: "square.and.arrow.up") }
                    .buttonStyle(ChromeButtonStyle(small: true))
            }

            TimelineTrackView(data: data)

            TimelineTicksRow(labels: ["00:00", "03:00", "06:00", "09:00", "12:00", "15:00", "18:00", "21:00", "24:00"])

            HStack(spacing: 9) {
                Circle()
                    .fill(Theme.blue)
                    .frame(width: 30, height: 30)
                    .overlay(Image(systemName: "play.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.white))
                    .shadow(color: Theme.blue.opacity(0.4), radius: 7, y: 3)
                Text("18:42:07").font(.system(size: 12.5, weight: .medium, design: .monospaced))
                Text("Playback · 1×").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer(minLength: 0)
                SegmentedPicker(options: ["1×", "2×", "4×"], selection: $speed)
                Button {} label: {
                    HStack(spacing: 6) {
                        Circle().fill(Theme.red).frame(width: 6, height: 6)
                        Text("Go live")
                    }
                }
                .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}

// MARK: - Rail

struct CameraRail: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    private var cameraEvents: [DetectionEvent] {
        model.events(forCamera: camera.name)
    }

    var body: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Events · Today").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("\(cameraEvents.count) clip\(cameraEvents.count == 1 ? "" : "s")")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 4)

                if cameraEvents.isEmpty {
                    Text("No events for this camera today.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text3)
                        .padding(.horizontal, 2)
                        .padding(.top, 6)
                } else {
                    ForEach(cameraEvents) { event in
                        CameraEventRow(event: event, isActive: model.selectedEventID == event.id) {
                            model.selectedEventID = event.id
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Camera").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("applies live").font(.system(size: 11)).foregroundStyle(Theme.text3)
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 4)

                SwitchRow(systemImage: "video", title: "Record", isOn: model.cameraBinding(camera.id, \.isRecording))
                SwitchRow(systemImage: "sparkles", title: "Detect", isOn: model.cameraBinding(camera.id, \.isDetecting), tint: Theme.blue)
                SwitchRow(systemImage: "bell", title: "Notify", isOn: model.cameraBinding(camera.id, \.notify))

                Button {
                    model.openSettings(.zones)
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

struct CameraEventRow: View {
    let event: DetectionEvent
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                FeedView(scene: event.scene, boxes: event.boxes, showBoxLabels: false)
                    .frame(width: 58, height: 37)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text("\(event.timeLabel) · \(event.durationLabel) · \(event.confidenceText)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 10).fill(isActive ? Color.white.opacity(0.075) : .clear))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isActive ? Color.white.opacity(0.05) : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
