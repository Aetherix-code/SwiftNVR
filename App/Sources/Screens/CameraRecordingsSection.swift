import SwiftUI
import SwiftNVRKit
import AppKit
import AVKit
import AVFoundation

/// Card on the camera screen listing saved clips for one camera, with an inline player sheet.
struct CameraRecordingsSection: View {
    @Environment(AppModel.self) private var model
    let cameraID: String

    @State private var playing: CameraRecording?

    private var camera: Camera? { model.camera(withID: cameraID) }
    private var recordings: [CameraRecording] { model.recordings(forCamera: cameraID) }
    private var directory: URL {
        AppPaths.recordingsDirectory().appendingPathComponent(cameraID, isDirectory: true)
    }

    var body: some View {
        let clips = recordings
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Recordings", subtitle: subtitle(for: clips)) {
                    Button {
                        revealInFinder()
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .buttonStyle(ChromeButtonStyle(small: true))
                    .disabled(clips.isEmpty)
                    .opacity(clips.isEmpty ? 0.45 : 1)
                }

                if clips.isEmpty {
                    emptyState
                } else if clips.count > 10 {
                    ScrollView {
                        rows(clips)
                    }
                    .frame(height: 220)
                } else {
                    rows(clips)
                }
            }
        }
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

    private func subtitle(for clips: [CameraRecording]) -> String {
        let total = clips.reduce(Int64(0)) { $0 + $1.sizeBytes }
        return "\(clips.count) \(clips.count == 1 ? "clip" : "clips") · \(formatBytes(total))"
    }

    @ViewBuilder
    private var emptyState: some View {
        if camera?.recordingMode == .off {
            HStack(spacing: 10) {
                Text("Recording is off for this camera.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text3)
                Spacer(minLength: 8)
                Button {
                    model.beginEditingCamera(cameraID)
                } label: {
                    Text("Edit Camera…")
                }
                .buttonStyle(ChromeButtonStyle(small: true))
            }
            .padding(.vertical, 4)
        } else {
            Text("No recordings yet.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.text3)
                .padding(.vertical, 4)
        }
    }

    private func rows(_ clips: [CameraRecording]) -> some View {
        VStack(spacing: 0) {
            ForEach(clips) { recording in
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
    }

    // MARK: - Finder

    private func revealInFinder() {
        let dir = directory
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let newest = recordings.first, fm.fileExists(atPath: newest.url.path) {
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
                        Circle().fill(Theme.blue.opacity(hovering ? 0.28 : 0.18))
                        Circle().strokeBorder(Theme.blue.opacity(0.5), lineWidth: 1)
                        Image(systemName: "play.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Theme.blue2)
                            .offset(x: 1)
                    }
                    .frame(width: 26, height: 26)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(RecordingTime.title(for: recording.startedAt))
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
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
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
    /// "Today 11:42:07" for clips from today, "22 Dec 11:42:07" otherwise.
    static func title(for date: Date) -> String {
        let calendar = Calendar.current
        let time = clock(date)
        if calendar.isDateInToday(date) {
            return "Today \(time)"
        }
        let day = calendar.component(.day, from: date)
        return "\(day) \(monthName(calendar.component(.month, from: date))) \(time)"
    }

    /// "22 Dec 2026, 11:42:07"
    static func full(for date: Date) -> String {
        let calendar = Calendar.current
        let day = calendar.component(.day, from: date)
        let month = monthName(calendar.component(.month, from: date))
        let year = calendar.component(.year, from: date)
        return "\(day) \(month) \(year), \(clock(date))"
    }

    private static func clock(_ date: Date) -> String {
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
