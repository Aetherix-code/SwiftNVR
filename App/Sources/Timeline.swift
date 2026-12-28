import SwiftUI
import SwiftNVRKit

struct TimelineSegment: Identifiable {
    let id: String
    /// Minutes from midnight.
    let start: Double
    let end: Double
    let objectClass: ObjectClass
    /// All classes detected in the event; a multi-detection event is drawn segmented.
    var objectClasses: [ObjectClass] = []
}

/// A span of recorded video on the timeline (minutes from midnight).
struct TimelineRecordingSegment: Identifiable {
    let id: String
    let start: Double
    let end: Double
}

struct TimelineData {
    var segments: [TimelineSegment]
    var recordingSegments: [TimelineRecordingSegment] = []
    var playhead: Double?
    var playheadLabel: String?

    static let empty = TimelineData(segments: [], playhead: nil, playheadLabel: nil)

    /// Builds a 24-hour timeline for one day from real detection events and recording clips.
    static func day(
        events: [DetectionEvent],
        recordings: [CameraRecording] = [],
        on date: Date = Date(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> TimelineData {
        let startOfDay = calendar.startOfDay(for: date)
        guard let endOfDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else { return .empty }

        var segments: [TimelineSegment] = []
        for event in events {
            guard calendar.isDate(event.startedAt, inSameDayAs: date) else { continue }
            let start = max(event.startedAt, startOfDay)
            let rawEnd: Date
            if event.duration > 0 {
                rawEnd = event.startedAt.addingTimeInterval(event.duration)
            } else {
                rawEnd = max(now, event.startedAt)
            }
            let end = min(max(rawEnd, start), endOfDay)
            let startMinutes = start.timeIntervalSince(startOfDay) / 60
            let endMinutes = end.timeIntervalSince(startOfDay) / 60
            segments.append(TimelineSegment(
                id: event.id,
                start: startMinutes,
                end: max(endMinutes, startMinutes + 0.3),
                objectClass: event.objectClass,
                objectClasses: event.objectClasses
            ))
        }

        // Clips are rotated every 60 seconds; draw each clip's minute span.
        var recordingSegments: [TimelineRecordingSegment] = []
        for recording in recordings {
            guard calendar.isDate(recording.startedAt, inSameDayAs: date) else { continue }
            let start = max(recording.startedAt, startOfDay)
            let end = min(recording.startedAt.addingTimeInterval(max(recording.duration, 1)), endOfDay, max(now, start))
            let startMinutes = start.timeIntervalSince(startOfDay) / 60
            let endMinutes = max(end.timeIntervalSince(startOfDay) / 60, startMinutes + 0.3)
            recordingSegments.append(TimelineRecordingSegment(
                id: recording.id,
                start: startMinutes,
                end: endMinutes
            ))
        }

        var playhead: Double?
        var label: String?
        if calendar.isDate(date, inSameDayAs: now) {
            playhead = min(max(now.timeIntervalSince(startOfDay) / 60, 0), 1440)
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            label = formatter.string(from: now)
        }
        return TimelineData(segments: segments, recordingSegments: recordingSegments, playhead: playhead, playheadLabel: label)
    }
}

extension ObjectClass {
    var timelineColor: Color {
        switch self {
        case .person: Theme.amber
        case .animal: Theme.green
        case .vehicle: Color(hex: 0x5AC8FA)
        case .text: Theme.blue
        case .motion: Theme.purple
        case .face: Theme.amber
        }
    }

    var thumbnailSymbol: String {
        switch self {
        case .person: "person.fill"
        case .animal: "pawprint.fill"
        case .vehicle: "car.fill"
        case .text: "text.viewfinder"
        case .motion: "wind"
        case .face: "person.fill"
        }
    }
}

struct TimelineTrackView: View {
    let data: TimelineData
    var height: CGFloat = 46
    var showsPlayhead = true

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Theme.fill(0.028))
                RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1)

                let hasRecordings = !data.recordingSegments.isEmpty
                ForEach(data.segments) { segment in
                    // One color per detected class, side by side, so multi-detection
                    // events stand out from single-class ones at a glance.
                    let classes = segment.objectClasses.isEmpty ? [segment.objectClass] : segment.objectClasses
                    let segmentWidth = max(2, (segment.end - segment.start) / 1440 * width)
                    HStack(spacing: 1) {
                        ForEach(Array(classes.enumerated()), id: \.offset) { _, objectClass in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(objectClass.timelineColor)
                                .frame(width: max(1, segmentWidth / CGFloat(classes.count) - 1))
                        }
                    }
                    .frame(width: segmentWidth, alignment: .leading)
                    .offset(
                        x: segment.start / 1440 * width,
                        y: hasRecordings ? (geo.size.height - 12) / 2 - 4 : (geo.size.height - 12) / 2
                    )
                }

                ForEach(data.recordingSegments) { segment in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Theme.red.opacity(0.9))
                        .frame(width: max(1.5, (segment.end - segment.start) / 1440 * width), height: 4)
                        .offset(x: segment.start / 1440 * width, y: geo.size.height - 9)
                }

                if showsPlayhead, let playhead = data.playhead {
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(Theme.text.opacity(0.85)).frame(width: 1.5, height: geo.size.height - 2)
                        if let label = data.playheadLabel {
                            Text(label)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Theme.card)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Theme.text, in: RoundedRectangle(cornerRadius: 4))
                                .offset(x: 5, y: 5)
                                .fixedSize()
                        }
                    }
                    .offset(x: playhead / 1440 * width - 0.75, y: 1)
                }
            }
            .frame(width: width, height: geo.size.height)
        }
        .frame(height: height)
    }
}

struct TimelineTicksRow: View {
    let labels: [String]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                Text(label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.text3)
                if index < labels.count - 1 {
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

struct MiniLegend: View {
    let color: Color
    let title: String

    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.text3)
        }
    }
}

/// Legend for the four object classes.
struct ClassLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            MiniLegend(color: Theme.amber, title: "People")
            MiniLegend(color: Theme.green, title: "Animals")
            MiniLegend(color: Color(hex: 0x5AC8FA), title: "Vehicles")
            MiniLegend(color: Theme.purple, title: "Motion")
            MiniLegend(color: Theme.blue, title: "Text")
        }
    }
}
