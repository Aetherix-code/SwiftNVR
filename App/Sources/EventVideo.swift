import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SwiftNVRKit

/// Builds an event-scoped video by trimming the linked recordings to the event window
/// (5 s before the event start through 5 s after its end), stitching multiple file segments
/// into one continuous composition.
enum EventMediaBuilder {
    static let preRoll: TimeInterval = 5
    static let postRoll: TimeInterval = 5

    struct Result {
        let composition: AVMutableComposition
        let duration: TimeInterval
    }

    static func eventWindow(for event: DetectionEvent) -> (start: Date, end: Date) {
        let start = event.startedAt.addingTimeInterval(-preRoll)
        let end = event.startedAt.addingTimeInterval(max(event.duration, 1) + postRoll)
        return (start, end)
    }

    static func build(event: DetectionEvent, recordings: [CameraRecording]) async -> Result? {
        let window = eventWindow(for: event)
        let clips = recordings.filter { $0.cameraID == event.cameraID }
        guard !clips.isEmpty else { return nil }
        guard let built = await RecordingWindowBuilder.build(
            clips: clips,
            start: window.start,
            end: window.end
        ) else { return nil }
        return Result(composition: built.composition, duration: built.duration)
    }

    /// Exports the trimmed composition as a single MP4 (H.264/AAC) file.
    @MainActor
    static func export(composition: AVMutableComposition, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw EventExportError.sessionUnavailable
        }
        do {
            try await session.export(to: url, as: .mp4)
        } catch {
            throw EventExportError.failed(error.localizedDescription)
        }
    }

    static func defaultFilename(for event: DetectionEvent, duration: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let title = event.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(title) \(formatter.string(from: event.startedAt)).mp4"
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

enum EventExportError: LocalizedError {
    case sessionUnavailable
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable: "Could not create the video export."
        case .failed(let message): "Could not save the video: \(message)"
        }
    }
}

/// Inline player for an event's trimmed video plus a Save Video… button to export it as one file.
struct EventVideoPlayerView: View {
    @Environment(AppModel.self) private var model
    let event: DetectionEvent

    @State private var composition: AVMutableComposition?
    @State private var duration: TimeInterval = 0
    @State private var isLoading = true
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var savedURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Color.black
                if let composition {
                    PlayerView(asset: composition)
                } else if isLoading {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing event video…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.6))
                        Text("No playable video for this event.")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }

                if isExporting {
                    Color.black.opacity(0.55)
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Saving video…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))

            HStack(spacing: 8) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.red)
                Text(composition != nil ? "Video · \(EventMediaBuilder.durationText(duration))" : "Video")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    saveVideo()
                } label: {
                    if isExporting {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Saving…")
                        }
                    } else {
                        Label("Save Video…", systemImage: "square.and.arrow.down")
                    }
                }
                .buttonStyle(ChromeButtonStyle(kind: .standard, small: true))
                .disabled(composition == nil || isExporting)
                .opacity(composition == nil ? 0.45 : 1)
            }

            if let exportError {
                Text(exportError)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.red)
                    .lineLimit(2)
            } else if let savedURL {
                Text("Saved to \(savedURL.path)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .task(id: taskKey) {
            await load()
        }
    }

    private var taskKey: String {
        let clipIDs = model.recordings(forEvent: event).map(\.id).joined(separator: "|")
        return "\(event.id)#\(clipIDs)"
    }

    private func load() async {
        isLoading = true
        exportError = nil
        savedURL = nil
        let recordings = model.recordings(forEvent: event)
        let result = await EventMediaBuilder.build(event: event, recordings: recordings)
        guard !Task.isCancelled else { return }
        composition = result?.composition
        duration = result?.duration ?? 0
        isLoading = false
    }

    private func saveVideo() {
        guard let composition, !isExporting else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = EventMediaBuilder.defaultFilename(for: event, duration: duration)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isExporting = true
        exportError = nil
        savedURL = nil
        Task { @MainActor in
            do {
                try await EventMediaBuilder.export(composition: composition, to: url)
                savedURL = url
            } catch {
                exportError = error.localizedDescription
            }
            isExporting = false
        }
    }
}

/// Sheet wrapper used by the Inbox to play an event's trimmed video.
struct EventVideoSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let event: DetectionEvent

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title).font(.system(size: 15, weight: .semibold)).tracking(-0.2)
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

                Rectangle().fill(Theme.line).frame(height: 1)

                EventVideoPlayerView(event: event)
                    .padding(16)
            }
        }
        .frame(width: 860, height: 600)
        .preferredColorScheme(model.preferredColorScheme)
    }
}
