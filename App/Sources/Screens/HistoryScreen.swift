import SwiftUI
import SwiftNVRKit

struct HistoryScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "History", subtitle: "All cameras · Today, 12 Dec") {
                HStack(spacing: 11) {
                    MiniLegend(color: Color(hex: 0x6E91BE).opacity(0.6), title: "Recording")
                    MiniLegend(color: Theme.amber, title: "People")
                    MiniLegend(color: Theme.green, title: "Animals")
                    MiniLegend(color: Theme.purple, title: "Faces")
                }
                .padding(.trailing, 6)

                Button {} label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .buttonStyle(ChromeButtonStyle())
            }

            ScrollView {
                VStack(spacing: 12) {
                    VStack(spacing: 0) {
                        ForEach(Array(model.cameras.enumerated()), id: \.element.id) { index, camera in
                            if index > 0 {
                                Rectangle().fill(Theme.line).frame(height: 1)
                            }
                            HistoryRow(camera: camera, timeline: TimelineFixtures.history(for: index)) {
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
                        HistoryStatCard(label: "Recorded today", value: "142.6 GB", note: "6 cameras · stream copy, no re-encoding")
                        HistoryStatCard(label: "Storage", value: "1.1 TB of 3.5 TB", note: "Oldest recording kept: 30 days", fraction: 0.31)
                        HistoryStatCard(label: "Review", value: "14 events", note: "3 unreviewed · 2 people after 18:00")
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 18)
            }
            .scrollIndicators(.hidden)
        }
    }
}

struct HistoryRow: View {
    let camera: Camera
    let timeline: TimelineData
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                HStack(spacing: 9) {
                    FeedView(scene: camera.scene, boxes: [], showBoxLabels: false)
                        .frame(width: 34, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(camera.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text(camera.statusLine.replacingOccurrences(of: "Recording · ", with: ""))
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.text3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 158)

                TimelineTrackView(data: timeline, height: 32, showsPlayhead: false)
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
    var fraction: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: label)
            Text(value).font(.system(size: 17, weight: .semibold, design: .monospaced)).tracking(-0.2)
            if let fraction {
                ProgressBar(fraction: fraction)
            }
            Text(note).font(.system(size: 11.5)).foregroundStyle(Theme.text3)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }
}
