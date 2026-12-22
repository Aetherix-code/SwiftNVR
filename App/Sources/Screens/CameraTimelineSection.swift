import SwiftUI
import SwiftNVRKit
import AppKit
import AVKit
import AVFoundation

// MARK: - Timeline model

/// A detection event with the recording clips that overlap it.
private struct TimelineEventNode: Identifiable {
    let event: DetectionEvent
    let recordings: [CameraRecording]

    var id: String { "event-\(event.id)" }
    var date: Date { event.startedAt }
}

/// An entry on the camera timeline: either an event (with its clips) or a clip that did not
/// overlap any event.
private enum CameraTimelineNode: Identifiable {
    case event(TimelineEventNode)
    case recording(CameraRecording)

    var id: String {
        switch self {
        case .event(let node): node.id
        case .recording(let clip): "recording-\(clip.id)"
        }
    }

    var date: Date {
        switch self {
        case .event(let node): node.date
        case .recording(let clip): clip.startedAt
        }
    }
}

private struct TimelineDaySection: Identifiable {
    let id: Date
    let title: String
    let eventsCount: Int
    let clipsCount: Int
    let nodes: [CameraTimelineNode]
}

private func timelineSections(
    events: [DetectionEvent],
    clips: [CameraRecording],
    calendar: Calendar
) -> [TimelineDaySection] {
    // Tie a clip to every event it overlaps; clips with no overlapping event stay on the
    // timeline as standalone recordings.
    var clipsByEvent: [String: [CameraRecording]] = [:]
    var attachedClipIDs: Set<String> = []

    for clip in clips {
        let clipStart = clip.startedAt
        let clipEnd = clipStart.addingTimeInterval(60)
        for event in events where event.cameraID == clip.cameraID {
            let eventStart = event.startedAt
            let eventEnd = eventStart.addingTimeInterval(max(event.duration, 1))
            guard clipStart < eventEnd, clipEnd > eventStart else { continue }
            clipsByEvent[event.id, default: []].append(clip)
            attachedClipIDs.insert(clip.id)
        }
    }

    var nodes: [CameraTimelineNode] = []
    for event in events {
        let linked = (clipsByEvent[event.id] ?? []).sorted { $0.startedAt < $1.startedAt }
        nodes.append(.event(TimelineEventNode(event: event, recordings: linked)))
    }
    for clip in clips where !attachedClipIDs.contains(clip.id) {
        nodes.append(.recording(clip))
    }

    let grouped = Dictionary(grouping: nodes) { calendar.startOfDay(for: $0.date) }
    return grouped.keys.sorted(by: >).map { day in
        let dayNodes = grouped[day, default: []].sorted { $0.date > $1.date }
        var dayEvents = 0
        var dayClipIDs: Set<String> = []
        for node in dayNodes {
            switch node {
            case .event(let eventNode):
                dayEvents += 1
                for clip in eventNode.recordings { dayClipIDs.insert(clip.id) }
            case .recording(let clip):
                dayClipIDs.insert(clip.id)
            }
        }
        return TimelineDaySection(
            id: day,
            title: timelineDayTitle(day, calendar: calendar),
            eventsCount: dayEvents,
            clipsCount: dayClipIDs.count,
            nodes: dayNodes
        )
    }
}

private func timelineDayTitle(_ day: Date, calendar: Calendar) -> String {
    if calendar.isDateInToday(day) { return "Today" }
    if calendar.isDateInYesterday(day) { return "Yesterday" }
    let formatter = DateFormatter()
    formatter.dateFormat = "EEEE, d MMMM yyyy"
    return formatter.string(from: day)
}

// MARK: - Panel

private enum TimelineSheet: Identifiable {
    case event(DetectionEvent)
    case recording(CameraRecording)

    var id: String {
        switch self {
        case .event(let event): "event-\(event.id)"
        case .recording(let recording): "recording-\(recording.id)"
        }
    }
}

/// Full-width timeline card on the camera screen. The top strip is the 24-hour Today track
/// (events and recording spans); below it, a scrollable vertical timeline groups events and
/// recordings by day, with clips tied to the event they belong to.
struct CameraTimelinePanel: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    @State private var activeSheet: TimelineSheet?

    private var events: [DetectionEvent] { model.events(forCamera: camera.id) }
    private var clips: [CameraRecording] { model.recordings(forCamera: camera.id) }
    private var directory: URL {
        AppPaths.recordingsDirectory().appendingPathComponent(camera.id, isDirectory: true)
    }

    var body: some View {
        let events = events
        let clips = clips
        let calendar = Calendar.current
        let todayEvents = events.filter { calendar.isDateInToday($0.startedAt) }
        let todayClips = clips.filter {
            calendar.isDateInToday($0.startedAt)
                || calendar.isDateInToday($0.startedAt.addingTimeInterval(59))
        }
        let todayData = TimelineData.day(events: todayEvents, recordings: todayClips)
        let sections = timelineSections(events: events, clips: clips, calendar: calendar)

        VStack(alignment: .leading, spacing: 10) {
            header(events: events, clips: clips, sections: sections)

            todayStrip(
                events: todayEvents,
                clips: todayClips,
                data: todayData,
                dayCount: sections.count
            )

            if sections.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(sections) { section in
                            Section {
                                ForEach(section.nodes) { node in
                                    TimelineNodeRow(
                                        node: node,
                                        onOpenEvent: { activeSheet = .event($0) },
                                        onPlay: { activeSheet = .recording($0) },
                                        onDelete: { clip in
                                            if case .recording(let current) = activeSheet, current.id == clip.id {
                                                activeSheet = nil
                                            }
                                            model.deleteRecording(clip)
                                        }
                                    )
                                }
                            } header: {
                                TimelineDayHeader(section: section)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
        .task {
            model.refreshRecordings()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { break }
                model.refreshRecordings()
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .event(let event):
                CameraEventModal(event: event)
            case .recording(let recording):
                RecordingPlayerView(recording: recording)
            }
        }
    }

    // MARK: Header

    private func header(events: [DetectionEvent], clips: [CameraRecording], sections: [TimelineDaySection]) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Timeline").font(.system(size: 13.5, weight: .semibold)).tracking(-0.1)
                Text(summary(events: events, clips: clips, days: sections.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 10)
            ClassLegend()
            if !clips.isEmpty {
                MiniLegend(color: Theme.red, title: "Recordings")
            }
            Button {
                revealInFinder()
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(ChromeButtonStyle(small: true, iconOnly: true))
            .help("Show recordings in Finder")
            .disabled(clips.isEmpty)
            .opacity(clips.isEmpty ? 0.45 : 1)
        }
    }

    private func summary(events: [DetectionEvent], clips: [CameraRecording], days: Int) -> String {
        let eventText = "\(events.count) event\(events.count == 1 ? "" : "s")"
        let clipText = "\(clips.count) clip\(clips.count == 1 ? "" : "s")"
        let bytes = clips.reduce(Int64(0)) { $0 + $1.sizeBytes }
        var parts = [eventText, clipText]
        if bytes > 0 { parts.append(formatBytes(bytes)) }
        if days > 1 { parts.append("\(days) days") }
        return parts.joined(separator: " · ")
    }

    // MARK: Today strip

    private func todayStrip(
        events: [DetectionEvent],
        clips: [CameraRecording],
        data: TimelineData,
        dayCount: Int
    ) -> some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                Text("Today").font(.system(size: 12.5, weight: .semibold))
                Text(todaySummary(events: events.count, clips: clips.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
                Spacer(minLength: 8)
                if dayCount > 1 {
                    Label("Scroll for earlier days", systemImage: "chevron.down")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.text3)
                        .labelStyle(.titleAndIcon)
                }
            }
            TimelineTrackView(data: data, height: 40)
            TimelineTicksRow(labels: ["00:00", "03:00", "06:00", "09:00", "12:00", "15:00", "18:00", "21:00", "24:00"])
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func todaySummary(events: Int, clips: Int) -> String {
        let eventText = "\(events) event\(events == 1 ? "" : "s")"
        guard clips > 0 else { return eventText }
        return "\(eventText) · \(clips) clip\(clips == 1 ? "" : "s")"
    }

    // MARK: Empty

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(Theme.text3)
            if camera.recordingMode == .off {
                Text("No events yet. Recording is off for this camera.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.text3)
            } else {
                Text("No events or recordings yet.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Finder

    private func revealInFinder() {
        let dir = directory
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let newest = clips.first, fm.fileExists(atPath: newest.url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([newest.url])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([dir])
        }
    }
}

// MARK: - Day header

private struct TimelineDayHeader: View {
    let section: TimelineDaySection

    var body: some View {
        HStack(spacing: 8) {
            Text(section.title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("\(section.eventsCount) event\(section.eventsCount == 1 ? "" : "s") · \(section.clipsCount) clip\(section.clipsCount == 1 ? "" : "s")")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.text3)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

// MARK: - Timeline row

private struct TimelineNodeRow: View {
    @Environment(AppModel.self) private var model
    let node: CameraTimelineNode
    let onOpenEvent: (DetectionEvent) -> Void
    let onPlay: (CameraRecording) -> Void
    let onDelete: (CameraRecording) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Time gutter
            VStack(alignment: .trailing, spacing: 1) {
                Text(timeText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.text2)
                Text(gutterCaption)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            .frame(width: 62, alignment: .trailing)
            .padding(.top, 6)

            // Rail dot (the connecting line is drawn behind the row)
            ZStack(alignment: .top) {
                marker.padding(.top, 8)
            }
            .frame(width: 26)

            content
                .padding(.leading, 2)
                .padding(.bottom, 10)
        }
        .background(alignment: .topLeading) {
            Rectangle()
                .fill(Theme.line)
                .frame(width: 1)
                .padding(.leading, 74)
        }
    }

    private var timeText: String {
        switch node {
        case .event(let eventNode):
            model.clockText(for: eventNode.event.startedAt)
        case .recording(let clip):
            RecordingTime.clock(for: clip.startedAt)
        }
    }

    private var gutterCaption: String {
        switch node {
        case .event(let eventNode):
            model.durationText(for: eventNode.event)
        case .recording(let clip):
            clip.sizeText
        }
    }

    @ViewBuilder
    private var marker: some View {
        switch node {
        case .event(let eventNode):
            ZStack {
                Circle().fill(Theme.card).frame(width: 16, height: 16)
                Circle().fill(eventNode.event.objectClass.timelineColor).frame(width: 9, height: 9)
            }
        case .recording:
            ZStack {
                Circle().fill(Theme.card).frame(width: 16, height: 16)
                RoundedRectangle(cornerRadius: 2.5).fill(Theme.red).frame(width: 8, height: 8)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch node {
        case .event(let eventNode):
            VStack(alignment: .leading, spacing: 5) {
                TimelineEventCard(
                    event: eventNode.event,
                    clipCount: eventNode.recordings.count,
                    onOpen: { onOpenEvent(eventNode.event) }
                )
                if !eventNode.recordings.isEmpty {
                    VStack(spacing: 3) {
                        ForEach(eventNode.recordings) { clip in
                            TimelineClipRow(
                                recording: clip,
                                onPlay: { onPlay(clip) },
                                onDelete: { onDelete(clip) }
                            )
                        }
                    }
                    .padding(.leading, 8)
                }
            }
        case .recording(let clip):
            TimelineClipRow(
                recording: clip,
                onPlay: { onPlay(clip) },
                onDelete: { onDelete(clip) }
            )
        }
    }
}

private struct TimelineEventCard: View {
    @Environment(AppModel.self) private var model
    let event: DetectionEvent
    let clipCount: Int
    let onOpen: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                EventThumbnail(event: event)
                    .frame(width: 72, height: 45)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line, lineWidth: 1))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(event.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        if clipCount > 0 {
                            HStack(spacing: 3) {
                                Circle().fill(Theme.red).frame(width: 5, height: 5)
                                Text("\(clipCount) clip\(clipCount == 1 ? "" : "s")")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color(hex: 0xFF9A92))
                            }
                            .padding(.horizontal, 5)
                            .frame(height: 17)
                            .background(Theme.red.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(metaText)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.text3)
            }
            .padding(7)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(hovering ? Color.white.opacity(0.065) : Color.white.opacity(0.028))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(hovering ? Theme.lineStrong : Theme.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var metaText: String {
        var parts = [event.cameraName, model.durationText(for: event), event.confidenceText]
        if event.zone != "—" { parts.insert("Zone: \(event.zone)", at: 1) }
        if event.reviewed { parts.append("Reviewed") }
        return parts.joined(separator: " · ")
    }
}

private struct TimelineClipRow: View {
    let recording: CameraRecording
    let onPlay: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onPlay) {
                HStack(spacing: 8) {
                    ZStack {
                        Circle().fill(Theme.red.opacity(hovering ? 0.28 : 0.16))
                        Circle().strokeBorder(Theme.red.opacity(0.45), lineWidth: 1)
                        Image(systemName: "play.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xFF9A92))
                            .offset(x: 0.8)
                    }
                    .frame(width: 22, height: 22)

                    Text("Recording \(RecordingTime.clock(for: recording.startedAt))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    Text("· \(recording.sizeText)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Play recording")

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 10.5))
                    .foregroundStyle(hovering ? Theme.red : Theme.text3)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete recording")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(hovering ? 0.055 : 0.03)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        .onHover { hovering = $0 }
    }
}

// MARK: - Event modal

/// In-page modal for an event on the camera timeline: shows the event's recording inline when
/// one covers it (otherwise its snapshot) plus the event details, without leaving the camera.
struct CameraEventModal: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let event: DetectionEvent

    @State private var selectedClipID: String?

    private var linkedRecordings: [CameraRecording] {
        model.recordings(forEvent: event)
    }

    private var selectedClip: CameraRecording? {
        if let selectedClipID, let clip = linkedRecordings.first(where: { $0.id == selectedClipID }) {
            return clip
        }
        return linkedRecordings.first
    }

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Rectangle().fill(Theme.line).frame(height: 1)
                HStack(alignment: .top, spacing: 16) {
                    media
                    details
                        .frame(width: 232)
                }
                .padding(16)
            }
        }
        .frame(width: 880, height: 560)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Event").font(.system(size: 15, weight: .semibold)).tracking(-0.2)
                Text(model.metaText(for: event))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true, iconOnly: true))
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var media: some View {
        if let clip = selectedClip {
            VStack(alignment: .leading, spacing: 8) {
                PlayerView(url: clip.url)
                    .frame(width: 580, height: 360)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))

                if linkedRecordings.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(linkedRecordings) { recording in
                                let isSelected = recording.id == clip.id
                                Button {
                                    selectedClipID = recording.id
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle().fill(Theme.red).frame(width: 5, height: 5)
                                        Text(RecordingTime.clock(for: recording.startedAt))
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        Text(recording.sizeText)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Theme.text3)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 26)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7)
                                            .fill(isSelected ? Theme.red.opacity(0.18) : Color.white.opacity(0.05))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(isSelected ? Theme.red.opacity(0.5) : Theme.line, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                HStack(spacing: 8) {
                    Image(systemName: "record.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.red)
                    Text("Recording \(RecordingTime.clock(for: clip.startedAt)) · \(clip.sizeText)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text2)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([clip.url])
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
                }
            }
            .frame(width: 580, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let image = model.snapshotImage(for: event) {
                    FeedView(image: image, boxes: event.boxes) { EmptyView() }
                        .frame(width: 580, height: 360)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [event.objectClass.timelineColor.opacity(0.28), Color(hex: 0x12161E)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Image(systemName: event.objectClass.thumbnailSymbol)
                            .font(.system(size: 38, weight: .semibold))
                            .foregroundStyle(event.objectClass.timelineColor)
                    }
                    .frame(width: 580, height: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
                }
                Text("No recording covers this event.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
            }
            .frame(width: 580, alignment: .leading)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(event.title)
                .font(.system(size: 14, weight: .semibold))
                .tracking(-0.1)
            Text(event.summary)
                .font(.system(size: 12))
                .lineSpacing(2)
                .foregroundStyle(Theme.text2)

            HStack(spacing: 7) {
                DetCell(title: "Detected", value: event.detectionText)
                DetCell(title: "Zone", value: event.zone)
            }
            HStack(spacing: 7) {
                DetCell(title: "Started", value: model.timeText(for: event.startedAt))
                DetCell(title: "Duration", value: model.durationText(for: event))
            }

            if !linkedRecordings.isEmpty {
                Text("\(linkedRecordings.count) recording\(linkedRecordings.count == 1 ? "" : "s") cover this event")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
            }

            Spacer(minLength: 0)

            Button {
                model.selectedEventID = event.id
                model.route = .inbox
                dismiss()
            } label: {
                Label("Open in Inbox", systemImage: "tray.full")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromeButtonStyle())

            Button {
                dismiss()
            } label: {
                Text("Close")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost))
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Player sheet

struct RecordingPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    let recording: CameraRecording

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Rectangle().fill(Theme.line).frame(height: 1)
                PlayerView(url: recording.url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            }
        }
        .frame(width: 860, height: 560)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Recording")
                    .font(.system(size: 15, weight: .semibold))
                    .tracking(-0.2)
                Text("\(RecordingTime.full(for: recording.startedAt)) · \(recording.sizeText)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true, iconOnly: true))
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}

/// AVKit player view (inline transport controls) that starts playing as soon as it appears
/// and pauses + releases its player when removed from the hierarchy.
struct PlayerView: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var url: URL?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        let player = AVPlayer(url: url)
        view.player = player
        context.coordinator.url = url
        player.play()
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        view.player?.pause()
        let player = AVPlayer(url: url)
        view.player = player
        player.play()
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.player?.pause()
        view.player = nil
        coordinator.url = nil
    }
}

// MARK: - Helpers

enum RecordingTime {
    /// "22 Dec 2026, 11:42:07"
    static func full(for date: Date) -> String {
        let calendar = Calendar.current
        let day = calendar.component(.day, from: date)
        let month = monthName(calendar.component(.month, from: date))
        let year = calendar.component(.year, from: date)
        return "\(day) \(month) \(year), \(clock(for: date))"
    }

    /// "11:42:07"
    static func clock(for date: Date) -> String {
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        let second = calendar.component(.second, from: date)
        return String(format: "%02d:%02d:%02d", hour, minute, second)
    }

    private static func monthName(_ month: Int) -> String {
        let symbols = Calendar.current.shortMonthSymbols
        let index = month - 1
        guard symbols.indices.contains(index) else { return "" }
        return symbols[index]
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}
