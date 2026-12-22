import SwiftUI
import SwiftNVRKit

struct LiveScreen: View {
    @Environment(AppModel.self) private var model
    @State private var columns = 3

    private var layoutIndex: Binding<Int> {
        Binding(
            get: { columns == 2 ? 0 : (columns == 3 ? 1 : 2) },
            set: { columns = [2, 3, 1][$0] }
        )
    }

    private var subtitle: String {
        let recording = model.recordingCameraCount
        let recordingText = recording == model.cameras.count && !model.cameras.isEmpty ? "All recording" : "\(recording) recording"
        return "\(model.cameras.count) cameras · \(recordingText) · 2 events in the last hour"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Live", subtitle: subtitle) {
                HStack(spacing: 8) {
                    SegmentedPicker(options: ["2×2", "3×3", "1"], selection: layoutIndex)
                    Button {
                    } label: {
                        Label("Overlays", systemImage: "square.on.square")
                    }
                    .buttonStyle(ChromeButtonStyle())
                    Button {
                        model.route = .onboarding
                    } label: {
                        Label("Add Camera", systemImage: "plus")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .primary))
                }
            }

            ScrollView {
                VStack(spacing: 12) {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(minimum: 140), spacing: 12, alignment: .top), count: columns),
                        spacing: 12
                    ) {
                        ForEach(model.cameras) { camera in
                            CameraTile(camera: camera) {
                                model.openCamera(camera.id)
                            }
                        }
                    }
                    RecentEventsStrip()
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
        }
    }
}

struct CameraTile: View {
    @Environment(AppModel.self) private var model
    let camera: Camera
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let liveImage = model.liveFrame(for: camera.id)?.image
        let boxes = model.displayBoxes(for: camera)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true

        return Button(action: action) {
            VStack(spacing: 0) {
                FeedView(scene: camera.scene, boxes: boxes, liveImage: liveImage) {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            if camera.isLive {
                                FeedPill(text: "LIVE", leadingDot: streaming)
                            } else if camera.isRecording {
                                FeedPill(text: "REC", leadingDot: true)
                            }
                            FeedPill(text: camera.name)
                            Spacer(minLength: 0)
                            FeedPill(systemImage: "arrow.up.forward.app")
                        }
                        if camera.isLive && liveImage == nil {
                            Spacer(minLength: 0)
                            Text(model.statusText(for: camera))
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text2)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .padding(.horizontal, 16)
                            Spacer(minLength: 0)
                        } else {
                            Spacer(minLength: 0)
                        }
                        HStack {
                            FeedTimestamp(text: "12 Dec 2026 · 18:42:07")
                            Spacer(minLength: 0)
                            FeedPill(
                                text: camera.isLive ? (streaming ? "LIVE · H.264" : "RTSP") : "LIVE · 0.3s",
                                mono: true,
                                foreground: Color(hex: 0xCFE0F6)
                            )
                        }
                    }
                    .padding(9)
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)

                Rectangle().fill(Theme.line).frame(height: 1)

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(camera.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(model.statusText(for: camera))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if camera.isLive {
                        Tag(text: streaming ? "Live" : "RTSP", kind: streaming ? .green : .calm)
                    } else if camera.eventsToday == 0 && camera.boxes.isEmpty {
                        Tag(text: "Idle", kind: .calm)
                    } else {
                        Tag(text: camera.resolution)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
            }
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(hovering ? Color.white.opacity(0.18) : Theme.line, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.28), radius: 16, y: 8)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct RecentEventsStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Recent events").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    model.route = .inbox
                } label: {
                    Text("View all →").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.blue2)
                }
                .buttonStyle(.plain)
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(Array(model.events.prefix(6))) { event in
                    Button {
                        model.selectedEventID = event.id
                        model.route = .inbox
                    } label: {
                        RecentEventCard(event: event)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(13)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct RecentEventCard: View {
    let event: DetectionEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FeedView(scene: event.scene, boxes: event.boxes, showBoxLabels: false) {
                VStack(spacing: 0) {
                    HStack {
                        EventClassPill(event: event)
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                    HStack {
                        FeedTimestamp(text: event.timeLabel)
                        Spacer(minLength: 0)
                    }
                }
                .padding(6)
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(width: 128)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))

            Text(event.cameraName)
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.top, 2)
            Text("\(event.timeLabel) · \(event.durationLabel)")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.text3)
        }
        .frame(width: 128, alignment: .leading)
        .contentShape(Rectangle())
    }
}
