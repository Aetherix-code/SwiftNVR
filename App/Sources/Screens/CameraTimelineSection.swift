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

    var id: String { event.id }
    var date: Date { event.startedAt }
}

private struct TimelineDaySection: Identifiable {
    let id: Date
    let title: String
    let eventsCount: Int
    let nodes: [TimelineEventNode]
}

/// Associates clips with the events they overlap. Clips that overlap no event are not shown
/// on the timeline: recordings only appear as part of an event.
private func timelineSections(
    events: [DetectionEvent],
    clips: [CameraRecording],
    calendar: Calendar
) -> [TimelineDaySection] {
    var clipsByEvent: [String: [CameraRecording]] = [:]

    for clip in clips {
        let clipStart = clip.startedAt
        let clipEnd = clipStart.addingTimeInterval(60)
        for event in events where event.cameraID == clip.cameraID {
            let eventStart = event.startedAt
            let eventEnd = eventStart.addingTimeInterval(max(event.duration, 1))
            guard clipStart < eventEnd, clipEnd > eventStart else { continue }
            clipsByEvent[event.id, default: []].append(clip)
        }
    }

    let nodes = events.map { event in
        TimelineEventNode(
            event: event,
            recordings: (clipsByEvent[event.id] ?? []).sorted { $0.startedAt < $1.startedAt }
        )
    }

    let grouped = Dictionary(grouping: nodes) { calendar.startOfDay(for: $0.date) }
    return grouped.keys.sorted(by: >).map { day in
        let dayNodes = grouped[day, default: []].sorted { $0.date > $1.date }
        return TimelineDaySection(
            id: day,
            title: timelineDayTitle(day, calendar: calendar),
            eventsCount: dayNodes.count,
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

/// Continuous list of calendar days shown on the horizontal timeline: from the earliest event
/// (or today) through today.
private func timelineStripDays(events: [DetectionEvent], calendar: Calendar) -> [Date] {
    let today = calendar.startOfDay(for: Date())
    let eventDays = events.map { calendar.startOfDay(for: $0.startedAt) }
    let earliest = min(eventDays.min() ?? today, today)
    let latest = max(eventDays.max() ?? today, today)

    var days: [Date] = []
    var day = earliest
    while day <= latest {
        days.append(day)
        guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
        day = next
    }
    return days.isEmpty ? [today] : days
}

private struct TimelineRowOffsetKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] { [:] }

    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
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

/// Full-width timeline card on the camera screen: a multi-day colorful timeline that scrolls
/// horizontally in sync with the event list below it. Only events are listed; recording clips
/// appear solely inside the event they overlap.
struct CameraTimelinePanel: View {
    @Environment(AppModel.self) private var model
    let camera: Camera

    @State private var activeSheet: TimelineSheet?
    @State private var cursorDate: Date?

    var body: some View {
        let calendar = Calendar.current
        let events = model.events(forCamera: camera.id)
        let clips = model.recordings(forCamera: camera.id)
        let sections = timelineSections(events: events, clips: clips, calendar: calendar)
        let stripDays = timelineStripDays(events: events, calendar: calendar)
        let cursor = cursorDate ?? events.first?.startedAt

        VStack(alignment: .leading, spacing: 10) {
            header(events: events, sections: sections)

            ScrollableTimelineStrip(
                events: events,
                days: stripDays,
                cursorDate: cursor,
                onOpenEvent: { activeSheet = .event($0) }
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
                                    .background(
                                        GeometryReader { geo in
                                            Color.clear.preference(
                                                key: TimelineRowOffsetKey.self,
                                                value: [node.id: geo.frame(in: .named("timelineList")).minY]
                                            )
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
                .coordinateSpace(name: "timelineList")
                .onPreferenceChange(TimelineRowOffsetKey.self) { offsets in
                    updateCursor(offsets: offsets, sections: sections)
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

    private func header(events: [DetectionEvent], sections: [TimelineDaySection]) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Timeline").font(.system(size: 13.5, weight: .semibold)).tracking(-0.1)
                Text(summary(events: events, days: sections.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 10)
            ClassLegend()
        }
    }

    private func summary(events: [DetectionEvent], days: Int) -> String {
        let eventText = "\(events.count) event\(events.count == 1 ? "" : "s")"
        return "\(eventText) · \(days) day\(days == 1 ? "" : "s")"
    }

    // MARK: Scroll cursor

    /// Moves the timeline cursor to the event row currently at the top of the scrolled list.
    private func updateCursor(offsets: [String: CGFloat], sections: [TimelineDaySection]) {
        let nodes = sections.flatMap(\.nodes)
        guard !nodes.isEmpty else { return }

        // Rows at or just below the pinned day header (roughly 30 pt tall).
        let referenceY: CGFloat = 36
        let atOrAbove = nodes.filter {
            guard let y = offsets[$0.id] else { return false }
            return y <= referenceY
        }
        let active = atOrAbove.max { (offsets[$0.id] ?? 0) < (offsets[$1.id] ?? 0) }
            ?? nodes.min { (offsets[$0.id] ?? .infinity) < (offsets[$1.id] ?? .infinity) }
        guard let active else { return }
        if cursorDate != active.event.startedAt {
            cursorDate = active.event.startedAt
        }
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
                Text("No events yet.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Horizontal multi-day timeline

private struct ScrollableTimelineStrip: View {
    let events: [DetectionEvent]
    let days: [Date]
    let cursorDate: Date?
    let onOpenEvent: (DetectionEvent) -> Void

    private var calendar: Calendar { Calendar.current }

    var body: some View {
        let focusedDay = calendar.startOfDay(for: cursorDate ?? Date())
        GeometryReader { geo in
            let viewport = max(geo.size.width, 100)
            let dayWidth = days.count <= 1 ? viewport : max(360, viewport * 0.78)
            let totalWidth = dayWidth * CGFloat(days.count)

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.white.opacity(0.028))
                            .frame(width: totalWidth, height: 46)
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.white.opacity(0.04), lineWidth: 1)
                            .frame(width: totalWidth, height: 46)

                        HStack(spacing: 0) {
                            ForEach(days, id: \.self) { day in
                                TimelineDayColumn(
                                    day: day,
                                    dayWidth: dayWidth,
                                    events: eventsForDay(day),
                                    cursorDate: cursorDate,
                                    onOpenEvent: onOpenEvent
                                )
                                .frame(width: dayWidth, height: 68, alignment: .topLeading)
                                .id(day)
                            }
                        }
                    }
                    .frame(width: totalWidth, height: 68, alignment: .topLeading)
                }
                .scrollIndicators(.visible)
                .onAppear {
                    proxy.scrollTo(focusedDay, anchor: .center)
                }
                .onChange(of: focusedDay) { _, newDay in
                    withAnimation(.easeInOut(duration: 0.22)) {
                        proxy.scrollTo(newDay, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 68)
        .background(Color.white.opacity(0.012), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func eventsForDay(_ day: Date) -> [DetectionEvent] {
        events.filter { calendar.isDate($0.startedAt, inSameDayAs: day) }
    }
}

private struct TimelineDayColumn: View {
    let day: Date
    let dayWidth: CGFloat
    let events: [DetectionEvent]
    let cursorDate: Date?
    let onOpenEvent: (DetectionEvent) -> Void

    private var calendar: Calendar { Calendar.current }

    var body: some View {
        let start = day
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        let span = max(end.timeIntervalSince(start), 1)

        ZStack(alignment: .topLeading) {
            // Day separator
            Rectangle()
                .fill(Theme.line)
                .frame(width: 1, height: 46)

            // Six-hour grid lines and labels
            ForEach([6, 12, 18], id: \.self) { hour in
                let x = CGFloat(hour) / 24 * dayWidth
                Rectangle()
                    .fill(Color.white.opacity(0.045))
                    .frame(width: 1, height: 46)
                    .offset(x: x)
                Text(String(format: "%02d:00", hour))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(Theme.text3.opacity(0.8))
                    .offset(x: x + 4, y: 31)
            }

            // Day label below the track
            Text(dayLabel)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(calendar.isDateInToday(day) ? Theme.text : Theme.text2)
                .offset(x: 8, y: 51)

            // Event segments, colored by object class
            ForEach(events) { event in
                let rawStart = max(event.startedAt, start)
                let rawEnd = min(event.startedAt.addingTimeInterval(max(event.duration, 1)), end)
                let x = rawStart.timeIntervalSince(start) / span * dayWidth
                let width = max(4, rawEnd.timeIntervalSince(rawStart) / span * dayWidth)
                Button {
                    onOpenEvent(event)
                } label: {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(event.objectClass.timelineColor)
                        .frame(width: width, height: 18)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .help("\(event.title) · \(String(format: "%.2f", event.confidence))")
                .offset(x: min(x, max(0, dayWidth - width)), y: 10)
            }

            // Faint "now" marker for today
            if calendar.isDateInToday(day) {
                let nowX = min(max(Date().timeIntervalSince(start) / span, 0), 1) * dayWidth
                Rectangle()
                    .fill(Color.white.opacity(0.28))
                    .frame(width: 1, height: 46)
                    .offset(x: nowX)
            }

            // Scroll cursor: moves horizontally along the timeline as the event list scrolls
            if let cursorDate, calendar.isDate(cursorDate, inSameDayAs: day) {
                let cursorX = min(max(cursorDate.timeIntervalSince(start) / span, 0), 1) * dayWidth
                Rectangle()
                    .fill(Color.white.opacity(0.95))
                    .frame(width: 1.5, height: 46)
                    .offset(x: cursorX)
                Circle()
                    .fill(Color.white)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(Theme.card, lineWidth: 2))
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .offset(x: cursorX - 4, y: 2)
            }
        }
        .timelineCursorAnimation(cursorDate: cursorDate)
    }

    private var dayLabel: String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: day)
    }
}

private extension View {
    func timelineCursorAnimation(cursorDate: Date?) -> some View {
        animation(.easeOut(duration: 0.16), value: cursorDate)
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
            Text("\(section.eventsCount) event\(section.eventsCount == 1 ? "" : "s")")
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
    let node: TimelineEventNode
    let onOpenEvent: (DetectionEvent) -> Void
    let onPlay: (CameraRecording) -> Void
    let onDelete: (CameraRecording) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Time gutter
            VStack(alignment: .trailing, spacing: 1) {
                Text(model.clockText(for: node.event.startedAt))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.text2)
                Text(model.durationText(for: node.event))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            .frame(width: 62, alignment: .trailing)
            .padding(.top, 6)

            // Rail dot (the connecting line is drawn behind the row)
            ZStack(alignment: .top) {
                ZStack {
                    Circle().fill(Theme.card).frame(width: 16, height: 16)
                    Circle().fill(node.event.objectClass.timelineColor).frame(width: 9, height: 9)
                }
                .padding(.top, 8)
            }
            .frame(width: 26)

            VStack(alignment: .leading, spacing: 5) {
                TimelineEventCard(
                    event: node.event,
                    clipCount: node.recordings.count,
                    onOpen: { onOpenEvent(node.event) }
                )
                if !node.recordings.isEmpty {
                    VStack(spacing: 3) {
                        ForEach(node.recordings) { clip in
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
