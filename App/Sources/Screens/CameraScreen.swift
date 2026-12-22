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
                        CameraDetectionsPanel(camera: camera)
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
                }
                .padding(.horizontal, 10)
                .padding(.top, 9)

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
}

/// Today's timeline for one camera, built from real events and recordings.
struct CameraDetectionsPanel: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    var body: some View {
        let events = model.eventsToday(forCamera: camera.id)
        let calendar = Calendar.current
        let recordings = model.recordings(forCamera: camera.id).filter { calendar.isDateInToday($0.startedAt) }
        let data = TimelineData.day(events: events, recordings: recordings)

        VStack(spacing: 9) {
            HStack(spacing: 12) {
                Text("Today").font(.system(size: 12.5, weight: .semibold))
                ClassLegend()
                if !recordings.isEmpty {
                    MiniLegend(color: Theme.red, title: "Recordings")
                }
                Spacer(minLength: 8)
                Text(todaySummary(events: events.count, clips: recordings.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
            }
            TimelineTrackView(data: data)
            TimelineTicksRow(labels: ["00:00", "03:00", "06:00", "09:00", "12:00", "15:00", "18:00", "21:00", "24:00"])
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func todaySummary(events: Int, clips: Int) -> String {
        let eventText = "\(events) event\(events == 1 ? "" : "s")"
        guard clips > 0 else { return eventText }
        return "\(eventText) · \(clips) clip\(clips == 1 ? "" : "s")"
    }
}

// MARK: - Rail

struct CameraRail: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    var body: some View {
        VStack(spacing: 12) {
            cameraCard
            CameraTimelineSection(cameraID: camera.id)
        }
    }

    private var cameraCard: some View {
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
    @Environment(AppModel.self) private var model
    let event: DetectionEvent
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                EventThumbnail(event: event)
                    .frame(width: 58, height: 37)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text("\(model.timeText(for: event.startedAt)) · \(model.durationText(for: event)) · \(event.confidenceText)")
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
