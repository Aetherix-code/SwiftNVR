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
        let cameraWord = model.cameras.count == 1 ? "camera" : "cameras"
        let eventWord = model.eventsTodayCount == 1 ? "event" : "events"
        return "\(model.cameras.count) \(cameraWord) · \(model.liveCameraCount) live · \(model.eventsTodayCount) \(eventWord) today"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Live", subtitle: subtitle) {
                HStack(spacing: 8) {
                    SegmentedPicker(options: ["2×2", "3×3", "1"], selection: layoutIndex)
                    Button {
                        model.route = .onboarding
                    } label: {
                        Label("Add Camera", systemImage: "plus")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .primary))
                }
            }

            if model.cameras.isEmpty {
                emptyState
            } else {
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
                        if !model.events.isEmpty {
                            RecentEventsStrip()
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 16)
                }
                .scrollIndicators(.hidden)
            }
        }
        .onAppear {
            model.setLiveGridColumns(columns)
        }
        .onChange(of: columns) { _, newColumns in
            model.setLiveGridColumns(newColumns)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "video.badge.plus")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(Theme.text3)
            Text("No cameras yet")
                .font(.system(size: 15, weight: .semibold))
            Text("Add an RTSP camera to start monitoring.")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.text2)
            Button {
                model.route = .onboarding
            } label: {
                Label("Add Camera", systemImage: "plus")
            }
            .buttonStyle(ChromeButtonStyle(kind: .primary))
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }
}

struct CameraTile: View {
    @Environment(AppModel.self) private var model
    let camera: Camera
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let hasFrame = model.hasLiveFrame(for: camera.id)
        let boxes = model.displayBoxes(for: camera)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true

        return Button(action: action) {
            VStack(spacing: 0) {
                FeedView(liveCameraID: camera.id, store: model.frameStore, boxes: boxes) {
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            FeedPill(text: "LIVE", leadingDot: streaming, dotColor: Theme.green)
                            FeedPill(text: camera.name)
                            Spacer(minLength: 0)
                        }
                        if !hasFrame {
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
                            if hasFrame {
                                LiveFrameTimestamp(cameraID: camera.id, store: model.frameStore)
                            }
                            Spacer(minLength: 0)
                            if streaming {
                                FeedPill(
                                    text: camera.resolution.isEmpty ? (camera.codec.isEmpty ? "H.264" : camera.codec) : camera.resolution,
                                    mono: true,
                                    foreground: Color(hex: 0xCFE0F6)
                                )
                            }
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
                    Tag(text: streaming ? "Live" : "Offline", kind: streaming ? .green : .calm)
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
            }
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(hovering ? Theme.lineStrong : Theme.line, lineWidth: 1)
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
                    model.route = .history
                } label: {
                    Text("View all →").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.blue2)
                }
                .buttonStyle(.plain)
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(Array(model.events.prefix(6))) { event in
                    Button {
                        model.openEventInCamera(event)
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
    @Environment(AppModel.self) private var model
    let event: DetectionEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            EventThumbnail(event: event)
                .frame(width: 128, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    EventClassPill(event: event).padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    FeedTimestamp(text: model.timeText(for: event.startedAt)).padding(6)
                }

            Text(event.cameraName)
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.top, 2)
            Text("\(model.timeText(for: event.startedAt)) · \(model.durationText(for: event))")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.text3)
        }
        .frame(width: 128, alignment: .leading)
        .contentShape(Rectangle())
    }
}
