import SwiftUI
import SwiftNVRKit
import AppKit
import AVKit
import AVFoundation

/// One entry in the camera's combined activity timeline: a detection event or a recorded clip.
private enum CameraTimelineEntry: Identifiable {
    case event(DetectionEvent)
    case recording(CameraRecording)

    var id: String {
        switch self {
        case .event(let event): "event-\(event.id)"
        case .recording(let recording): "recording-\(recording.id)"
        }
    }

    var date: Date {
        switch self {
        case .event(let event): event.startedAt
        case .recording(let recording): recording.startedAt
        }
    }
}

private struct TimelineDayGroup: Identifiable {
    let id: Date
    let title: String
    let entries: [CameraTimelineEntry]
}

/// Card on the camera screen combining events and recordings into one chronological timeline,
/// grouped by day, newest first. Events open in the Inbox; clips play in a sheet.
struct CameraTimelineSection: View {
    @Environment(AppModel.self) private var model
    let cameraID: String

    @State private var playing: CameraRecording?

    private var camera: Camera? { model.camera(withID: cameraID) }
    private var clips: [CameraRecording] { model.recordings(forCamera: cameraID) }
    private var events: [DetectionEvent] { model.events(forCamera: cameraID) }
    private var directory: URL {
        AppPaths.recordingsDirectory().appendingPathComponent(cameraID, isDirectory: true)
    }

    private var groups: [TimelineDayGroup] {
        let entries = events.map(CameraTimelineEntry.event) + clips.map(CameraTimelineEntry.recording)
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: entries) { calendar.startOfDay(for: $0.date) }
        return grouped.keys.sorted(by: >).map { day in
            TimelineDayGroup(
                id: day,
                title: dayTitle(day, calendar: calendar),
                entries: grouped[day, default: []].sorted { $0.date > $1.date }
            )
        }
    }

    private var subtitle: String {
        let clipBytes = clips.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let clipText = "\(clips.count) \(clips.count == 1 ? "clip" : "clips")"
        let eventText = "\(events.count) \(events.count == 1 ? "event" : "events")"
        if clips.isEmpty { return eventText }
        return "\(eventText) · \(clipText) · \(formatBytes(clipBytes))"
    }

    var body: some View {
        let groups = groups
        VStack(alignment: .leading, spacing: 6) {
            CardHeader(title: "Timeline", subtitle: subtitle) {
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

            if groups.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            Text(group.title)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.text3)
                                .padding(.horizontal, 6)
                                .padding(.top, 4)
                                .padding(.bottom, 3)
                            ForEach(group.entries) { entry in
                                row(entry)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(11)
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
        .sheet(item: $playing) { recording in
            RecordingPlayerView(recording: recording)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func row(_ entry: CameraTimelineEntry) -> some View {
        switch entry {
        case .event(let event):
            CameraEventRow(event: event, isActive: model.selectedEventID == event.id) {
                model.selectedEventID = event.id
                model.route = .inbox
            }
        case .recording(let recording):
            RecordingRow(
                recording: recording,
                onPlay: { playing = recording },
                onDelete: {
                    if playing?.id == recording.id { playing = nil }
                    model.deleteRecording(recording)
                }
            )
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if camera?.recordingMode == .off {
            Text("No events yet. Recording is off for this camera.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 2)
                .padding(.vertical, 6)
        } else {
            Text("No events or recordings yet.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 2)
                .padding(.vertical, 6)
        }
    }

    private func dayTitle(_ day: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy"
        return formatter.string(from: day)
    }

    // MARK: - Finder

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

// MARK: - Row

private struct RecordingRow: View {
    let recording: CameraRecording
    let onPlay: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onPlay) {
                HStack(spacing: 10) {
                    ZStack {
                        Circle().fill(Theme.red.opacity(hovering ? 0.28 : 0.16))
                        Circle().strokeBorder(Theme.red.opacity(0.5), lineWidth: 1)
                        Image(systemName: "play.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xFF9A92))
                            .offset(x: 1)
                    }
                    .frame(width: 26, height: 26)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("Recording · \(RecordingTime.clock(for: recording.startedAt))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(recording.sizeText)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Play recording")

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(hovering ? Theme.red : Theme.text3)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete recording")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 9).fill(hovering ? Color.white.opacity(0.055) : Color.clear))
        .onHover { hovering = $0 }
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

private enum RecordingTime {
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
