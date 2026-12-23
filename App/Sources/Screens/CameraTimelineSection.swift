import SwiftUI
import SwiftNVRKit
import AppKit
import AVKit
import AVFoundation

// MARK: - Event modal

/// In-page modal for an event on the camera timeline: shows the event's recording inline when
/// one covers it (otherwise its snapshot) plus the event details, without leaving the camera.
struct CameraEventModal: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let event: DetectionEvent

    @State private var confirmDelete = false

    private var linkedRecordings: [CameraRecording] {
        model.recordings(forEvent: event)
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
        .preferredColorScheme(model.preferredColorScheme)
        .confirmationDialog(
            "Delete this event?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Event", role: .destructive) {
                model.deleteEvent(event.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The event, its snapshot and any videos used only by this event will be removed.")
        }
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
        if !linkedRecordings.isEmpty {
            EventVideoPlayerView(event: event)
                .frame(width: 580, height: 400, alignment: .leading)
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
                            colors: [event.objectClass.timelineColor.opacity(0.28), Theme.card],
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
                Text("No video saved for this event.")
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

            if !event.tags.isEmpty {
                HStack(spacing: 5) {
                    ForEach(event.tags, id: \.self) { tag in
                        Text(tag.capitalized)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.text2)
                            .padding(.horizontal, 7)
                            .frame(height: 20)
                            .background(Theme.fill(0.07), in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 1))
                    }
                }
            }

            HStack(spacing: 7) {
                DetCell(title: "Detected", value: event.detectionText)
                DetCell(title: "Zone", value: event.zone)
            }
            HStack(spacing: 7) {
                DetCell(title: "Started", value: model.timeText(for: event.startedAt))
                DetCell(title: "Duration", value: model.durationText(for: event))
            }

            Spacer(minLength: 0)

            if event.inInbox {
                Button {
                    model.selectedEventID = event.id
                    model.route = .inbox
                    dismiss()
                } label: {
                    Label("Open in Inbox", systemImage: "tray.full")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(ChromeButtonStyle())
            } else {
                Button {
                    model.sendEventToInbox(event.id)
                    model.route = .inbox
                    dismiss()
                } label: {
                    Label("Send to Inbox", systemImage: "tray.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(ChromeButtonStyle())
            }

            Button {
                confirmDelete = true
            } label: {
                Label("Delete Event…", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))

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

/// AVKit player view (inline transport controls) that starts playing as soon as it appears
/// and pauses + releases its player when removed from the hierarchy.
struct PlayerView: NSViewRepresentable {
    enum Source {
        case url(URL)
        case asset(AVAsset)
    }

    let source: Source

    init(url: URL) {
        source = .url(url)
    }

    init(asset: AVAsset) {
        source = .asset(asset)
    }

    final class Coordinator {
        var key: String?
    }

    private var key: String {
        switch source {
        case .url(let url): "url:\(url.path)"
        case .asset(let asset): "asset:\(ObjectIdentifier(asset))"
        }
    }

    private func makeItem() -> AVPlayerItem {
        switch source {
        case .url(let url): AVPlayerItem(url: url)
        case .asset(let asset): AVPlayerItem(asset: asset)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        let player = AVPlayer(playerItem: makeItem())
        view.player = player
        context.coordinator.key = key
        player.play()
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        guard context.coordinator.key != key else { return }
        context.coordinator.key = key
        view.player?.pause()
        let player = AVPlayer(playerItem: makeItem())
        view.player = player
        player.play()
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.player?.pause()
        view.player = nil
        coordinator.key = nil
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
