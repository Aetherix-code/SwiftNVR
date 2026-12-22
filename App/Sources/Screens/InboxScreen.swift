import SwiftUI
import SwiftNVRKit

struct InboxScreen: View {
    @Environment(AppModel.self) private var model

    private let filters = ["All", "People", "Animals", "Faces", "Text", "Vehicles"]

    private var subtitle: String {
        let today = model.eventsTodayCount
        return "\(model.unreviewedCount) unreviewed · \(today) event\(today == 1 ? "" : "s") today"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Inbox", subtitle: subtitle) {
                HStack(spacing: 6) {
                    ForEach(filters, id: \.self) { filter in
                        ChipButton(title: filter, isOn: model.inboxFilter == filter) {
                            model.inboxFilter = filter
                        }
                    }
                }
            }

            if model.events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(Theme.text3)
                    Text("No events yet")
                        .font(.system(size: 13, weight: .medium))
                    Text("Detections from your cameras appear here.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, 60)
            } else {
                HStack(alignment: .top, spacing: 14) {
                    ScrollView {
                        if model.filteredEvents.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "tray")
                                    .font(.system(size: 24, weight: .regular))
                                    .foregroundStyle(Theme.text3)
                                Text("No events match this filter.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Theme.text3)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                        } else {
                            LazyVGrid(
                                columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                                spacing: 12
                            ) {
                                ForEach(model.filteredEvents) { event in
                                    InboxEventCard(event: event, isSelected: model.selectedEventID == event.id) {
                                        model.selectedEventID = event.id
                                    }
                                }
                            }
                            .padding(.bottom, 8)
                        }
                    }
                    .scrollIndicators(.hidden)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if let event = model.selectedEvent {
                        EventDetailPanel(event: event)
                            .frame(width: 322)
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 18)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }
}

struct InboxEventCard: View {
    @Environment(AppModel.self) private var model
    let event: DetectionEvent
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                FeedView(image: model.snapshotImage(for: event), boxes: event.boxes) {
                    VStack(spacing: 0) {
                        HStack {
                            EventClassBadge(event: event)
                            Spacer(minLength: 0)
                            CheckBadge(isOn: event.reviewed)
                        }
                        Spacer(minLength: 0)
                        HStack {
                            FeedTimestamp(text: model.timeText(for: event.startedAt))
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(8)
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(event.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        Text("\(event.cameraName) · \(model.timeText(for: event.startedAt))")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Tag(text: model.durationText(for: event))
                }
                .padding(.horizontal, 11)
                .frame(height: 44)
            }
            .background(Theme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isSelected ? Theme.blue.opacity(0.85) : Theme.line, lineWidth: isSelected ? 1.4 : 1)
            )
            .shadow(color: isSelected ? Theme.blue.opacity(0.25) : .clear, radius: 12, y: 4)
        }
        .buttonStyle(.plain)
    }
}

struct CheckBadge: View {
    let isOn: Bool

    var body: some View {
        Circle()
            .fill(isOn ? Theme.blue : Color(hex: 0x07090D).opacity(0.62))
            .frame(width: 20, height: 20)
            .overlay(Circle().strokeBorder(isOn ? Color.clear : Color.white.opacity(0.1), lineWidth: 1))
            .overlay(
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(isOn ? Color.white : Color.white.opacity(0.35))
            )
    }
}

struct EventDetailPanel: View {
    @Environment(AppModel.self) private var model
    let event: DetectionEvent

    @State private var playing: CameraRecording?

    var body: some View {
        let linkedRecordings = model.recordings(forEvent: event)
        VStack(alignment: .leading, spacing: 10) {
            FeedView(image: model.snapshotImage(for: event), boxes: event.boxes)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.line, lineWidth: 1))

            Text(event.title)
                .font(.system(size: 14.5, weight: .semibold))
                .tracking(-0.1)
            Text(model.metaText(for: event))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.text3)

            VStack(alignment: .leading, spacing: 2) {
                Text(event.summary)
                    .font(.system(size: 12))
                    .lineSpacing(2)
                    .foregroundStyle(Theme.text2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 7) {
                DetCell(title: "Detected", value: event.detectionText)
                DetCell(title: "Zone", value: event.zone)
            }
            HStack(spacing: 7) {
                DetCell(title: "Started", value: model.timeText(for: event.startedAt))
                DetCell(title: "Duration", value: model.durationText(for: event))
            }

            if !linkedRecordings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recordings")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.text3)
                    ForEach(linkedRecordings) { clip in
                        Button {
                            playing = clip
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color(hex: 0xFF9A92))
                                Text("Recording \(RecordingTime.clock(for: clip.startedAt))")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(clip.sizeText)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.text3)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Play recording")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                model.toggleReviewed(event.id)
            } label: {
                Label(event.reviewed ? "Reviewed" : "Mark reviewed", systemImage: event.reviewed ? "checkmark.circle.fill" : "checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromeButtonStyle(kind: .primary))
            .padding(.top, 2)

            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
        .sheet(item: $playing) { recording in
            RecordingPlayerView(recording: recording)
        }
    }
}

struct DetCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10.5)).foregroundStyle(Theme.text3)
            Text(value).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }
}
