import SwiftUI
import SwiftNVRKit

struct HistoryScreen: View {
    @Environment(AppModel.self) private var model

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM"
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "History", subtitle: "Today, \(Self.dateFormatter.string(from: Date()))") {
                ClassLegend()
            }

            if model.cameras.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(Theme.text3)
                    Text("No cameras yet")
                        .font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, 60)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        VStack(spacing: 0) {
                            ForEach(Array(model.cameras.enumerated()), id: \.element.id) { index, camera in
                                if index > 0 {
                                    Rectangle().fill(Theme.line).frame(height: 1)
                                }
                                HistoryRow(camera: camera, events: model.eventsToday(forCamera: camera.id)) {
                                    model.openCamera(camera.id)
                                }
                            }
                            TimelineTicksRow(labels: ["00:00", "06:00", "12:00", "18:00", "24:00"])
                                .padding(.leading, 172)
                                .padding(.top, 2)
                                .padding(.bottom, 2)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))

                        HStack(spacing: 12) {
                            HistoryStatCard(
                                label: "Cameras",
                                value: "\(model.cameras.count)",
                                note: "\(model.liveCameraCount) live now"
                            )
                            HistoryStatCard(
                                label: "Events today",
                                value: "\(model.eventsTodayCount)",
                                note: "\(model.unreviewedCount) unreviewed in total"
                            )
                            HistoryStatCard(
                                label: "Detection",
                                value: model.detectionLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—",
                                note: "Average Apple Vision time per frame"
                            )
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)
                }
                .scrollIndicators(.hidden)
            }
        }
    }
}

struct HistoryRow: View {
    @Environment(AppModel.self) private var model
    let camera: Camera
    let events: [DetectionEvent]
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                HStack(spacing: 9) {
                    FeedView(image: model.liveFrame(for: camera.id)?.image, boxes: [], showBoxLabels: false)
                        .frame(width: 34, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(camera.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text("\(events.count) event\(events.count == 1 ? "" : "s") today")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.text3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 158)

                TimelineTrackView(data: TimelineData.day(events: events), height: 32, showsPlayhead: false)
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .background(hovering ? Color.white.opacity(0.02) : Color.clear)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct HistoryStatCard: View {
    let label: String
    let value: String
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: label)
            Text(value).font(.system(size: 17, weight: .semibold, design: .monospaced)).tracking(-0.2)
            Text(note).font(.system(size: 11.5)).foregroundStyle(Theme.text3)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}
