import AVFoundation
import AppKit
import Observation
import QuartzCore
import SwiftUI
import SwiftNVRKit

// MARK: - Viewer model

enum CameraViewerMode: Equatable {
    case live
    case playback
}

private struct PlaybackSegment: Sendable {
    let wallStart: Date
    let wallEnd: Date
    let compStart: TimeInterval
    let compEnd: TimeInterval
}

private struct PlaybackBuildOutcome: @unchecked Sendable {
    let composition: AVMutableComposition?
    let segments: [PlaybackSegment]
    let duration: TimeInterval
    let error: String?
}

/// Owns the camera page's live/playback state and builds stitched compositions from all clips
/// covering the selected day. Scrubbing the unified timeline updates `playheadDate`; playback
/// position is mapped back to wall-clock time so the playhead follows the video while playing.
@MainActor
@Observable
final class CameraViewerModel {
    var mode: CameraViewerMode = .live
    var selectedDay: Date
    var playheadDate: Date
    var zoomHours: Double = 6
    var isPlaying = false
    var isLoadingPlayback = false
    var playbackError: String?
    var isScrubbing = false
    var isMuted = false
    var hasPlayableVideo = false
    var duration: TimeInterval = 0
    var playerTime: TimeInterval = 0

    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored private var wantsToPlay = false
    @ObservationIgnored private let calendar = Calendar.current
    @ObservationIgnored private var clips: [CameraRecording] = []
    @ObservationIgnored private var segments: [PlaybackSegment] = []
    @ObservationIgnored private var builtDay: Date?
    @ObservationIgnored private var builtClipStarts: [String: Date] = [:]
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var buildGeneration = 0
    @ObservationIgnored private var pendingPlay = false
    @ObservationIgnored private var timeObserver: Any?

    init() {
        let now = Date()
        let today = Calendar.current.startOfDay(for: now)
        self.selectedDay = today
        self.playheadDate = now
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                self?.playerTimeChanged(time)
            }
        }
    }

    func tearDown() {
        buildTask?.cancel()
        buildGeneration += 1
        pendingPlay = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    // MARK: - Formatting

    nonisolated(unsafe) private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    nonisolated(unsafe) private static let dayTitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, d MMM yyyy"
        return formatter
    }()

    nonisolated(unsafe) private static let shortDateClockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy · HH:mm:ss"
        return formatter
    }()

    nonisolated(unsafe) private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    nonisolated static func clockString(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }

    nonisolated static func shortTimeString(_ date: Date) -> String {
        shortTimeFormatter.string(from: date)
    }

    nonisolated static func dayTitle(_ date: Date) -> String {
        dayTitleFormatter.string(from: date)
    }

    nonisolated static func shortDateClock(_ date: Date) -> String {
        shortDateClockFormatter.string(from: date)
    }

    nonisolated static func durationString(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    var playheadHasRecording: Bool {
        compositionTime(for: playheadDate) != nil
    }

    // MARK: - Inputs

    func setRecordings(_ newClips: [CameraRecording]) {
        let sorted = newClips.sorted { $0.startedAt < $1.startedAt }
        guard sorted != clips else { return }
        clips = sorted
        if mode == .playback {
            let day = calendar.startOfDay(for: selectedDay)
            if builtDay == day, compositionNeedsRebuild(for: day) {
                ensureComposition(for: day)
            }
        }
    }

    // MARK: - Navigation / scrub API

    func goLive() {
        if isLoadingPlayback {
            buildTask?.cancel()
            buildGeneration += 1
            isLoadingPlayback = false
            builtDay = nil
            builtClipStarts = [:]
            segments = []
            hasPlayableVideo = false
            player.replaceCurrentItem(with: nil)
        }
        mode = .live
        isPlaying = false
        isScrubbing = false
        pendingPlay = false
        wantsToPlay = false
        player.pause()
        let now = Date()
        playheadDate = now
        selectedDay = calendar.startOfDay(for: now)
    }

    /// Selects a day while keeping the current time of day (entering playback for other days).
    func selectDay(_ day: Date) {
        let newDay = calendar.startOfDay(for: day)
        guard newDay != selectedDay else { return }
        let now = Date()
        let today = calendar.startOfDay(for: now)
        let timeOfDay: TimeInterval
        if mode == .live {
            timeOfDay = now.timeIntervalSince(calendar.startOfDay(for: now))
        } else {
            timeOfDay = playheadDate.timeIntervalSince(calendar.startOfDay(for: playheadDate))
        }
        selectedDay = newDay
        var target = newDay.addingTimeInterval(timeOfDay)
        if newDay == today, target > now { target = now }
        if mode == .live {
            mode = .playback
            isPlaying = false
            wantsToPlay = false
            pendingPlay = false
            player.pause()
        }
        playheadDate = target
        pendingPlay = false
        wantsToPlay = false
        seekOrLoad(to: target)
    }

    func selectToday() {
        let now = Date()
        let today = calendar.startOfDay(for: now)
        if mode == .live {
            selectedDay = today
            playheadDate = now
            return
        }
        let timeOfDay = playheadDate.timeIntervalSince(calendar.startOfDay(for: playheadDate))
        var target = today.addingTimeInterval(timeOfDay)
        if target > now { target = now }
        if selectedDay != today {
            selectedDay = today
            playheadDate = target
            seekOrLoad(to: target)
        } else {
            playheadDate = target
            seekOrLoad(to: target)
        }
    }

    /// Clicking the timeline or an event in the top overview: jump to the time and play.
    func jump(to date: Date, autoplay: Bool = true) {
        let day = calendar.startOfDay(for: date)
        if selectedDay != day { selectedDay = day }
        mode = .playback
        isScrubbing = false
        playheadDate = date
        pendingPlay = autoplay
        wantsToPlay = autoplay
        seekOrLoad(to: date)
        if autoplay, hasPlayableVideo, builtDay == day, compositionTime(for: date) != nil {
            play()
        }
    }

    func beginScrub(to date: Date) {
        let day = calendar.startOfDay(for: date)
        if selectedDay != day { selectedDay = day }
        mode = .playback
        isScrubbing = true
        isPlaying = false
        pendingPlay = false
        wantsToPlay = false
        player.pause()
        playheadDate = date
        seekOrLoad(to: date)
    }

    func updateScrub(to date: Date) {
        guard mode == .playback else { return }
        playheadDate = date
        let day = calendar.startOfDay(for: date)
        if builtDay == day, !compositionNeedsRebuild(for: day) {
            seekToPlayhead()
        } else {
            ensureComposition(for: day)
        }
    }

    func endScrub(at date: Date, autoplay: Bool = true) {
        mode = .playback
        isScrubbing = false
        playheadDate = date
        let day = calendar.startOfDay(for: date)
        if selectedDay != day { selectedDay = day }
        if builtDay == day, !compositionNeedsRebuild(for: day), hasPlayableVideo {
            seekToPlayhead()
            if autoplay, compositionTime(for: date) != nil {
                wantsToPlay = true
                play()
            } else {
                wantsToPlay = false
                isPlaying = false
                player.pause()
            }
        } else {
            wantsToPlay = autoplay
            pendingPlay = autoplay
            ensureComposition(for: day)
        }
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        wantsToPlay = true
        guard mode == .playback else { return }
        let selectedStart = calendar.startOfDay(for: selectedDay)
        guard hasPlayableVideo, builtDay == selectedStart, !compositionNeedsRebuild(for: selectedStart) else {
            pendingPlay = true
            ensureComposition(for: selectedStart)
            return
        }
        if compositionTime(for: playheadDate) == nil {
            // Playhead is in a gap between recordings: jump to the next available recording.
            if let next = segments
                .filter({ $0.wallStart > playheadDate })
                .min(by: { $0.wallStart < $1.wallStart }) {
                playheadDate = next.wallStart
                seekToPlayhead()
            } else {
                isPlaying = false
                return
            }
        }
        pendingPlay = false
        player.isMuted = isMuted
        player.play()
        isPlaying = true
    }

    func pause() {
        pendingPlay = false
        wantsToPlay = false
        player.pause()
        isPlaying = false
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
    }

    // MARK: - Composition building

    private func seekOrLoad(to date: Date) {
        let day = calendar.startOfDay(for: date)
        if builtDay == day, !compositionNeedsRebuild(for: day), hasPlayableVideo {
            seekToPlayhead()
            if pendingPlay, !isScrubbing, compositionTime(for: playheadDate) != nil {
                play()
            }
        } else if !isLoadingPlayback || builtDay != day {
            ensureComposition(for: day)
        }
    }

    private func clips(forDay day: Date) -> [CameraRecording] {
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return clips
            .filter { $0.startedAt.addingTimeInterval(max($0.duration, 0.5)) > start && $0.startedAt < end }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// Rebuild only when the clip set changes or a clip's wall start moves significantly (e.g.
    /// event pre-roll metadata arriving). Active continuous files update their size/duration
    /// every few seconds — those changes must not tear down playback and cause flicker.
    private func compositionNeedsRebuild(for day: Date) -> Bool {
        let dayStart = calendar.startOfDay(for: day)
        guard builtDay == dayStart else { return true }
        let current = clips(forDay: dayStart)
        let paths = Set(current.map(\.url.path))
        if paths != Set(builtClipStarts.keys) { return true }
        for clip in current {
            if let existing = builtClipStarts[clip.url.path],
               abs(clip.startedAt.timeIntervalSince(existing)) > 2.0 {
                return true
            }
        }
        return false
    }

    private func ensureComposition(for day: Date) {
        let dayStart = calendar.startOfDay(for: day)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        if builtDay == dayStart, !compositionNeedsRebuild(for: dayStart) {
            if mode == .playback { seekToPlayhead() }
            if pendingPlay, !isScrubbing, hasPlayableVideo, mode == .playback { play() }
            return
        }
        let dayClips = clips(forDay: dayStart)
        builtDay = dayStart
        builtClipStarts = Dictionary(uniqueKeysWithValues: dayClips.map { ($0.url.path, $0.startedAt) })
        let resumePlayback = pendingPlay || wantsToPlay || (isPlaying && !isScrubbing)
        buildGeneration += 1
        let generation = buildGeneration
        buildTask?.cancel()
        isLoadingPlayback = true
        playbackError = nil
        hasPlayableVideo = false
        segments = []
        duration = 0
        playerTime = 0
        isPlaying = false
        player.pause()
        player.replaceCurrentItem(with: nil)

        buildTask = Task { [weak self] in
            let outcome = await Self.buildPlayback(dayStart: dayStart, dayEnd: dayEnd, clips: dayClips)
            guard !Task.isCancelled, let self, generation == self.buildGeneration else { return }
            self.isLoadingPlayback = false
            guard let composition = outcome.composition, !outcome.segments.isEmpty else {
                self.hasPlayableVideo = false
                self.playbackError = outcome.error
                self.segments = []
                self.duration = 0
                self.pendingPlay = false
                self.player.replaceCurrentItem(with: nil)
                return
            }
            self.segments = outcome.segments
            self.duration = outcome.duration
            self.hasPlayableVideo = true
            self.playbackError = nil
            self.player.replaceCurrentItem(with: AVPlayerItem(asset: composition))
            self.player.isMuted = self.isMuted
            if self.mode == .playback {
                self.seekToPlayhead()
                if (resumePlayback || self.pendingPlay), !self.isScrubbing {
                    self.pendingPlay = false
                    self.wantsToPlay = true
                    self.play()
                } else {
                    self.pendingPlay = false
                }
            } else {
                self.pendingPlay = false
            }
        }
    }

    private static func buildPlayback(
        dayStart: Date,
        dayEnd: Date,
        clips: [CameraRecording]
    ) async -> PlaybackBuildOutcome {
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            return PlaybackBuildOutcome(composition: nil, segments: [], duration: 0, error: "Could not create playback.")
        }
        var audioTrack: AVMutableCompositionTrack?
        var segments: [PlaybackSegment] = []
        var cursor = CMTime.zero
        var lastWallEnd = dayStart

        for clip in clips.sorted(by: { $0.startedAt < $1.startedAt }) {
            let asset = AVURLAsset(url: clip.url)
            guard let assetDuration = try? await asset.load(.duration),
                  assetDuration.seconds > 0.05,
                  let sourceVideo = try? await asset.loadTracks(withMediaType: .video).first else { continue }
            let clipStart = clip.startedAt
            let clipEnd = clipStart.addingTimeInterval(assetDuration.seconds)
            var segmentStart = max(clipStart, dayStart)
            let segmentEnd = min(clipEnd, dayEnd)
            if segmentStart < lastWallEnd { segmentStart = lastWallEnd }
            guard segmentEnd > segmentStart else { continue }
            let offset = segmentStart.timeIntervalSince(clipStart)
            let length = segmentEnd.timeIntervalSince(segmentStart)
            guard offset >= 0, length > 0.05, offset + length <= assetDuration.seconds + 0.05 else { continue }
            let clampedLength = min(length, max(0, assetDuration.seconds - offset))
            guard clampedLength > 0.05 else { continue }
            let range = CMTimeRange(
                start: CMTime(seconds: offset, preferredTimescale: 600),
                duration: CMTime(seconds: clampedLength, preferredTimescale: 600)
            )
            let insertAt = cursor
            do {
                try videoTrack.insertTimeRange(range, of: sourceVideo, at: insertAt)
            } catch {
                continue
            }
            if let sourceAudio = try? await asset.loadTracks(withMediaType: .audio).first {
                if audioTrack == nil {
                    audioTrack = composition.addMutableTrack(
                        withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                try? audioTrack?.insertTimeRange(range, of: sourceAudio, at: insertAt)
            }
            let compStart = insertAt.seconds
            let compEnd = compStart + clampedLength
            segments.append(PlaybackSegment(
                wallStart: segmentStart,
                wallEnd: segmentStart.addingTimeInterval(clampedLength),
                compStart: compStart,
                compEnd: compEnd
            ))
            cursor = CMTimeAdd(insertAt, range.duration)
            lastWallEnd = segmentStart.addingTimeInterval(clampedLength)
        }

        if segments.isEmpty {
            return PlaybackBuildOutcome(
                composition: nil,
                segments: [],
                duration: 0,
                error: clips.isEmpty ? "No recordings for this day." : "No playable recordings found."
            )
        }
        return PlaybackBuildOutcome(composition: composition, segments: segments, duration: cursor.seconds, error: nil)
    }

    // MARK: - Time mapping & seeking

    private func compositionTime(for date: Date) -> TimeInterval? {
        let t = date.timeIntervalSince1970
        for segment in segments {
            let start = segment.wallStart.timeIntervalSince1970
            let end = segment.wallEnd.timeIntervalSince1970
            if t >= start - 0.01, t <= end + 0.01 {
                let offset = min(max(t - start, 0), segment.wallEnd.timeIntervalSince(segment.wallStart))
                return min(segment.compEnd, segment.compStart + offset)
            }
        }
        return nil
    }

    private func wallDate(forCompositionTime time: TimeInterval) -> Date? {
        for segment in segments {
            if time >= segment.compStart - 0.05, time <= segment.compEnd + 0.05 {
                let offset = min(max(time - segment.compStart, 0), segment.compEnd - segment.compStart)
                return segment.wallStart.addingTimeInterval(offset)
            }
        }
        return nil
    }

    private func seekToPlayhead() {
        guard hasPlayableVideo else { return }
        guard let time = compositionTime(for: playheadDate) else {
            isPlaying = false
            player.pause()
            return
        }
        player.currentItem?.cancelPendingSeeks()
        playerTime = time
        player.seek(
            to: CMTime(seconds: time, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func playerTimeChanged(_ time: CMTime) {
        guard mode == .playback, hasPlayableVideo else { return }
        let seconds = time.seconds.isFinite ? max(0, time.seconds) : 0
        playerTime = seconds
        if isPlaying, !isScrubbing, let wall = wallDate(forCompositionTime: seconds) {
            if abs(wall.timeIntervalSince(playheadDate)) > 0.05 {
                playheadDate = wall
            }
        }
        if isPlaying, duration > 0, seconds >= duration - 0.15 {
            isPlaying = false
            player.pause()
        }
    }
}

/// AVPlayerLayer-backed view used by the camera viewer. No native transport controls — the
/// camera page draws its own playback controls and the timeline owns scrubbing.
struct ViewerPlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    final class PlayerLayerView: NSView {
        override func makeBackingLayer() -> CALayer {
            let layer = AVPlayerLayer()
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = NSColor.black.cgColor
            return layer
        }

        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.wantsLayer = true
        view.playerLayer?.player = player
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer?.player !== player {
            view.playerLayer?.player = player
        }
    }
}

/// Captures scroll-wheel / trackpad scrolling over the detail timeline and consumes it so
/// the bottom timeline can pan independently without scrolling anything else in the window.
struct ScrollWheelCatcher: NSViewRepresentable {
    let onScroll: (CGFloat, CGFloat) -> Void

    final class Coordinator {
        var monitor: Any?
        weak var view: NSView?
        var onScroll: ((CGFloat, CGFloat) -> Void)?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.onScroll = onScroll
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak coordinator = context.coordinator] event in
            guard let coordinator, let view = coordinator.view, let window = view.window, event.window === window else {
                return event
            }
            let point = view.convert(event.locationInWindow, from: nil)
            guard view.bounds.contains(point) else { return event }
            coordinator.onScroll?(event.scrollingDeltaX, event.scrollingDeltaY)
            return nil
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onScroll = onScroll
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor {
            NSEvent.removeMonitor(monitor)
            coordinator.monitor = nil
        }
    }
}

// MARK: - Unified timeline view

private struct TimelineEventBlock: Identifiable {
    let event: DetectionEvent
    let start: TimeInterval
    let end: TimeInterval
    let lane: Int
    var id: String { event.id }
}

private struct TimelineRecordingSpan: Identifiable {
    let id: Int
    var start: TimeInterval
    var end: TimeInterval
}

private let viewerRecordingColor = Color(hex: 0x477FD9)
private let viewerCyanColor = Color(hex: 0x5AC8FA)

private func eventColor(_ event: DetectionEvent) -> Color {
    switch event.objectClass {
    case .person, .face: Theme.amber
    case .animal: Theme.green
    case .vehicle: viewerCyanColor
    case .motion: Theme.purple
    case .text: Theme.blue
    }
}

/// Camera-page timeline: 24-hour overview plus a zoomed detail strip. The panel itself owns
/// scrubbing gestures; clicking an event in the overview jumps to its start, while clicking an
/// event block in the detail Events lane opens the event modal.
struct CameraTimelinePanel: View {
    @Environment(AppModel.self) private var model
    let camera: Camera
    let viewer: CameraViewerModel

    @State private var activeEvent: DetectionEvent?
    @State private var detailWindowStart: TimeInterval = 0
    @State private var detailWindowDay: Date?
    @State private var detailWindowZoom: Double = 0
    @State private var detailUserPanned = false

    private var calendar: Calendar { Calendar.current }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            timelineBody(now: context.date)
        }
        .sheet(item: $activeEvent) { event in
            CameraEventModal(event: event)
        }
        .task {
            model.refreshRecordings()
            viewer.setRecordings(model.recordings(forCamera: camera.id))
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { break }
                model.refreshRecordings()
                viewer.setRecordings(model.recordings(forCamera: camera.id))
            }
        }
        .onChange(of: model.recordings) { _, newValue in
            viewer.setRecordings(newValue.filter { $0.cameraID == camera.id })
        }
        .onAppear {
            viewer.setRecordings(model.recordings(forCamera: camera.id))
            revealPendingEvent()
            syncDetailWindow(force: true)
            applyDebugViewerTime()
        }
        .onChange(of: model.pendingTimelineEventID) { _, _ in
            revealPendingEvent()
        }
        .onChange(of: viewer.selectedDay) { _, _ in
            syncDetailWindow(force: true)
        }
        .onChange(of: viewer.zoomHours) { _, _ in
            syncDetailWindow(force: true)
        }
        .onChange(of: viewer.playheadDate) { _, _ in
            syncDetailWindow(force: false)
        }
    }

    private func syncDetailWindow(force: Bool) {
        let now = Date()
        let day = calendar.startOfDay(for: viewer.mode == .live ? now : viewer.selectedDay)
        let daySpan: TimeInterval = 86_400
        let zoomSpan = min(max(viewer.zoomHours, 1) * 3600, daySpan)
        let rawPlayhead = viewer.mode == .live ? now : viewer.playheadDate
        let playheadOffset = min(max(rawPlayhead.timeIntervalSince(day), 0), daySpan)
        let maxStart = max(0, daySpan - zoomSpan)
        let centered = min(max(playheadOffset - zoomSpan / 2, 0), maxStart)

        if force || detailWindowDay != day || abs(detailWindowZoom - zoomSpan) > 1 {
            detailWindowDay = day
            detailWindowZoom = zoomSpan
            detailWindowStart = centered
            detailUserPanned = false
            return
        }
        guard !detailUserPanned else { return }
        if playheadOffset < detailWindowStart || playheadOffset > detailWindowStart + zoomSpan {
            detailWindowStart = centered
        }
    }

    private func panDetailWindow(by delta: TimeInterval, dayStart: Date, daySpan: TimeInterval, detailSpan: TimeInterval) {
        let maxStart = max(0, daySpan - detailSpan)
        detailWindowDay = dayStart
        detailWindowZoom = detailSpan
        detailWindowStart = min(max(detailWindowStart + delta, 0), maxStart)
        detailUserPanned = true
    }

    private func applyDebugViewerTime() {
        guard let raw = ProcessInfo.processInfo.environment["SWIFTNVR_VIEWER_TIME"] else { return }
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2 else { return }
        let day = Calendar.current.startOfDay(for: Date())
        let seconds = Double(parts[0] * 3600 + parts[1] * 60 + (parts.count > 2 ? parts[2] : 0))
        let date = day.addingTimeInterval(seconds)
        let autoplay = ProcessInfo.processInfo.environment["SWIFTNVR_VIEWER_AUTOPLAY"] == "1"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            viewer.jump(to: date, autoplay: autoplay)
        }
    }

    private func revealPendingEvent() {
        guard let id = model.pendingTimelineEventID,
              let event = model.events.first(where: { $0.id == id }) else { return }
        viewer.jump(to: event.startedAt, autoplay: true)
        if model.pendingTimelineEventID == id {
            model.pendingTimelineEventID = nil
        }
    }

    @ViewBuilder
    private func timelineBody(now: Date) -> some View {
        let today = calendar.startOfDay(for: now)
        let dayStart = calendar.startOfDay(for: viewer.mode == .live ? now : viewer.selectedDay)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
        let daySpan = max(dayEnd.timeIntervalSince(dayStart), 1)
        let allEvents = model.events(forCamera: camera.id)
        let allClips = model.recordings(forCamera: camera.id)
        let blocks = makeEventBlocks(events: allEvents, dayStart: dayStart, dayEnd: dayEnd)
        let recordingSpans = mergedRecordingSpans(clips: allClips, dayStart: dayStart, dayEnd: dayEnd)
        let rawPlayhead = viewer.mode == .live ? now : viewer.playheadDate
        let playheadDate = min(max(rawPlayhead, dayStart), dayEnd)
        let playheadOffset = playheadDate.timeIntervalSince(dayStart)
        let earliestDay = earliestTimelineDay(events: allEvents, clips: allClips, today: today)
        let zoom = min(max(viewer.zoomHours, 1), 24) * 3600
        let detailSpan = min(zoom, daySpan)
        let centeredDetail = min(max(playheadOffset - detailSpan / 2, 0), max(0, daySpan - detailSpan))
        let rawDetailStart: TimeInterval = (detailWindowDay == dayStart && abs(detailWindowZoom - detailSpan) <= 1)
            ? detailWindowStart
            : centeredDetail
        let detailStart = min(max(rawDetailStart, 0), max(0, daySpan - detailSpan))
        let detailEnd = detailStart + detailSpan
        let latestEvent = blocks.max { $0.event.startedAt < $1.event.startedAt }?.event

        VStack(alignment: .leading, spacing: 8) {
            header(dayStart: dayStart, daySpan: daySpan, today: today, earliestDay: earliestDay, canNext: dayStart < today)
            legend
            ViewerTimelineOverview(
                dayStart: dayStart,
                daySpan: daySpan,
                blocks: blocks,
                recordings: recordingSpans,
                playheadOffset: playheadOffset,
                onBegin: { detailUserPanned = false; viewer.beginScrub(to: $0) },
                onUpdate: { viewer.updateScrub(to: $0) },
                onEnd: { viewer.endScrub(at: $0) },
                onTapEvent: { detailUserPanned = false; viewer.jump(to: $0.startedAt, autoplay: true) },
                onTapEmpty: { detailUserPanned = false; viewer.jump(to: $0, autoplay: true) }
            )
            ViewerTimelineDetail(
                dayStart: dayStart,
                windowStart: detailStart,
                windowEnd: detailEnd,
                blocks: blocks,
                recordings: recordingSpans,
                playheadOffset: playheadOffset,
                onBegin: { viewer.beginScrub(to: $0) },
                onUpdate: { viewer.updateScrub(to: $0) },
                onEnd: { viewer.endScrub(at: $0) },
                onTapEvent: { event in activeEvent = event },
                onTapEmpty: { viewer.jump(to: $0, autoplay: true) },
                onScrollBy: { delta in
                    panDetailWindow(by: delta, dayStart: dayStart, daySpan: daySpan, detailSpan: detailSpan)
                }
            )
            footer(playheadDate: playheadDate, playheadOffset: playheadOffset, recordingSpans: recordingSpans, blocks: blocks, latestEvent: latestEvent)
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1))
    }

    // MARK: Header / legend / footer

    private func header(dayStart: Date, daySpan: TimeInterval, today: Date, earliestDay: Date, canNext: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Viewer timeline")
                    .font(.system(size: 13.5, weight: .semibold))
                    .tracking(-0.1)
                Text("Continuous recording, event clips and detections in one timeline — drag anywhere to scrub the player")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                dayButton(systemName: "chevron.left", enabled: dayStart > earliestDay) {
                    if let previous = calendar.date(byAdding: .day, value: -1, to: dayStart) {
                        viewer.selectDay(previous)
                    }
                }
                Text(CameraViewerModel.dayTitle(dayStart))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 3)
                    .lineLimit(1)
                dayButton(systemName: "chevron.right", enabled: canNext) {
                    if let next = calendar.date(byAdding: .day, value: 1, to: dayStart) {
                        viewer.selectDay(next)
                    }
                }
                Button("Today") {
                    viewer.selectToday()
                }
                .buttonStyle(TimelineChipButtonStyle(isOn: false, compact: true))
                .disabled(viewer.mode == .live && dayStart == today)
                .opacity(viewer.mode == .live && dayStart == today ? 0.45 : 1)
                .padding(.leading, 2)

                HStack(spacing: 2) {
                    ForEach([1.0, 6.0, 24.0], id: \.self) { hours in
                        Button {
                            viewer.zoomHours = hours
                        } label: {
                            Text(hours == 24 ? "24h" : "\(Int(hours))h")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(viewer.zoomHours == hours ? Theme.text : Theme.text3)
                                .padding(.horizontal, 7)
                                .frame(height: 22)
                                .background(viewer.zoomHours == hours ? Theme.fill(0.085) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Theme.fill(0.02), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line, lineWidth: 1))
            }
        }
    }

    private func dayButton(systemName: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(enabled ? Theme.text2 : Theme.text3.opacity(0.45))
                .frame(width: 22, height: 22)
                .background(Theme.fill(0.025), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var legend: some View {
        HStack(spacing: 12) {
            legendItem(color: viewerRecordingColor, title: "Recording", line: true)
            legendItem(color: Theme.amber, title: "Person")
            legendItem(color: Theme.green, title: "Animal")
            legendItem(color: viewerCyanColor, title: "Vehicle")
            legendItem(color: Theme.purple, title: "Motion")
            legendItem(color: Theme.blue, title: "Text")
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 16, height: 5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5)
                    )
                Text("No recording")
            }
            Spacer(minLength: 4)
            Text("Drag to scrub  ·  Click to jump  ·  Esc live")
                .lineLimit(1)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(Theme.text3)
    }

    private func legendItem(color: Color, title: String, line: Bool = false) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: line ? 15 : 9, height: line ? 5 : 9)
            Text(title)
        }
    }

    private func footer(playheadDate: Date, playheadOffset: TimeInterval, recordingSpans: [TimelineRecordingSpan], blocks: [TimelineEventBlock], latestEvent: DetectionEvent?) -> some View {
        let activeEvent = blocks.first { $0.start <= playheadOffset && $0.end >= playheadOffset }?.event
        let hasRecording = (viewer.mode == .playback && viewer.hasPlayableVideo)
            ? viewer.playheadHasRecording
            : recordingSpans.contains { $0.start <= playheadOffset && $0.end >= playheadOffset }
        let meta: String
        if viewer.mode == .live {
            meta = "Following now · click or drag the timeline to enter playback"
        } else if let activeEvent {
            meta = "\(activeEvent.objectClass.title) event at \(CameraViewerModel.clockString(activeEvent.startedAt)) · \(hasRecording ? "recording available" : "no recording")"
        } else if hasRecording {
            meta = "Recording · \(CameraViewerModel.clockString(playheadDate))"
        } else {
            meta = "No recording at \(CameraViewerModel.clockString(playheadDate))"
        }

        return HStack(spacing: 9) {
            Circle()
                .fill(viewer.mode == .live ? Theme.green : Theme.blue)
                .frame(width: 7, height: 7)
            Text(viewer.mode == .live ? "Live view" : "Playing recording")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.text)
            Text("·")
                .foregroundStyle(Theme.text3)
            Text(meta)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                if let latestEvent { viewer.jump(to: latestEvent.startedAt, autoplay: true) }
            } label: {
                Label("Latest event", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(TimelineChipButtonStyle(isOn: false, compact: true))
            .disabled(latestEvent == nil)
            .opacity(latestEvent == nil ? 0.4 : 1)

            if viewer.mode == .playback {
                Button {
                    viewer.goLive()
                } label: {
                    Label("Go Live", systemImage: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(TimelineChipButtonStyle(isOn: true, compact: true))
            }
        }
        .padding(.top, 7)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.line).frame(height: 1)
        }
    }

    // MARK: Timeline data helpers

    private func makeEventBlocks(events: [DetectionEvent], dayStart: Date, dayEnd: Date) -> [TimelineEventBlock] {
        let daySpan = dayEnd.timeIntervalSince(dayStart)
        guard daySpan > 0 else { return [] }
        let candidates = events.compactMap { event -> (DetectionEvent, TimeInterval, TimeInterval)? in
            let start = max(event.startedAt, dayStart)
            let end = min(event.startedAt.addingTimeInterval(max(event.duration, 1)), dayEnd)
            guard end > start else { return nil }
            return (event, start.timeIntervalSince(dayStart), end.timeIntervalSince(dayStart))
        }.sorted { $0.1 < $1.1 }
        var laneEnds: [TimeInterval] = [-.infinity, -.infinity]
        return candidates.map { event, start, end in
            var lane = 0
            if laneEnds[0] <= start {
                lane = 0
            } else if laneEnds[1] <= start {
                lane = 1
            } else {
                lane = laneEnds[0] <= laneEnds[1] ? 0 : 1
            }
            laneEnds[lane] = max(laneEnds[lane], end)
            return TimelineEventBlock(event: event, start: start, end: end, lane: lane)
        }
    }

    private func mergedRecordingSpans(clips: [CameraRecording], dayStart: Date, dayEnd: Date) -> [TimelineRecordingSpan] {
        let dayStartEpoch = dayStart.timeIntervalSince1970
        let dayEndEpoch = dayEnd.timeIntervalSince1970
        var spans: [TimelineRecordingSpan] = []
        var nextID = 1
        for clip in clips.sorted(by: { $0.startedAt < $1.startedAt }) {
            let start = max(clip.startedAt.timeIntervalSince1970, dayStartEpoch)
            let end = min(clip.startedAt.timeIntervalSince1970 + max(clip.duration, 1), dayEndEpoch)
            guard end > start else { continue }
            let offsetStart = start - dayStartEpoch
            let offsetEnd = end - dayStartEpoch
            if let last = spans.last, offsetStart <= last.end + 8.0 {
                spans[spans.count - 1].end = max(last.end, offsetEnd)
            } else {
                spans.append(TimelineRecordingSpan(id: nextID, start: offsetStart, end: offsetEnd))
                nextID += 1
            }
        }
        return spans
    }

    private func earliestTimelineDay(events: [DetectionEvent], clips: [CameraRecording], today: Date) -> Date {
        var earliest = today
        for event in events {
            earliest = min(earliest, calendar.startOfDay(for: event.startedAt))
        }
        for clip in clips {
            earliest = min(earliest, calendar.startOfDay(for: clip.startedAt))
        }
        return earliest
    }
}

private struct TimelineChipButtonStyle: ButtonStyle {
    let isOn: Bool
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 10.5 : 12, weight: .semibold))
            .foregroundStyle(isOn ? Color(hex: 0xD6EAFF) : Theme.text2)
            .padding(.horizontal, compact ? 9 : 11)
            .frame(height: compact ? 26 : 30)
            .background(
                (isOn ? Theme.blue.opacity(0.16) : Theme.fill(0.028)).opacity(configuration.isPressed ? 0.7 : 1),
                in: RoundedRectangle(cornerRadius: compact ? 7 : 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 7 : 8)
                    .strokeBorder(isOn ? Theme.blue.opacity(0.4) : Theme.line, lineWidth: 1)
            )
    }
}

// MARK: - Overview timeline

private struct ViewerTimelineOverview: View {
    let dayStart: Date
    let daySpan: TimeInterval
    let blocks: [TimelineEventBlock]
    let recordings: [TimelineRecordingSpan]
    let playheadOffset: TimeInterval
    let onBegin: (Date) -> Void
    let onUpdate: (Date) -> Void
    let onEnd: (Date) -> Void
    let onTapEvent: (DetectionEvent) -> Void
    let onTapEmpty: (Date) -> Void

    @State private var dragStart: CGPoint?
    @State private var moved = false

    private let canvasHeight: CGFloat = 102
    private let trackTop: CGFloat = 22
    private let trackHeight: CGFloat = 64

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                draw(context: &context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragStart == nil {
                            dragStart = value.startLocation
                            moved = false
                        }
                        if !moved, hypot(value.translation.width, value.translation.height) > 3 {
                            moved = true
                            onBegin(date(atX: value.startLocation.x, width: geo.size.width))
                        }
                        if moved {
                            onUpdate(date(atX: value.location.x, width: geo.size.width))
                        }
                    }
                    .onEnded { value in
                        let width = geo.size.width
                        let tapDate = date(atX: value.location.x, width: width)
                        if !moved {
                            if let event = event(at: value.location, width: width) {
                                onTapEvent(event)
                            } else {
                                onTapEmpty(tapDate)
                            }
                        } else {
                            onEnd(tapDate)
                        }
                        dragStart = nil
                        moved = false
                    }
            )
        }
        .frame(height: canvasHeight)
    }

    private func date(atX x: CGFloat, width: CGFloat) -> Date {
        let ratio = min(max(x / max(width, 1), 0), 1)
        return dayStart.addingTimeInterval(ratio * daySpan)
    }

    private func event(at point: CGPoint, width: CGFloat) -> DetectionEvent? {
        guard point.y >= trackTop + 2, point.y <= trackTop + 34 else { return nil }
        let ratio = min(max(point.x / max(width, 1), 0), 1)
        let offset = ratio * daySpan
        let tolerance = max(daySpan / max(Double(width), 1) * 2, 0.25)
        return blocks.first { block in
            offset >= block.start - tolerance && offset <= block.end + tolerance
        }?.event
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let width = max(size.width, 1)
        let trackRect = CGRect(x: 0, y: trackTop, width: width, height: trackHeight)
        let roundedTrack = Path(roundedRect: trackRect, cornerRadius: 9)

        context.fill(Path(roundedRect: trackRect.insetBy(dx: 0, dy: 0), cornerRadius: 9), with: .color(Color(hex: 0x0B111A)))
        context.stroke(roundedTrack, with: .color(Theme.line), lineWidth: 1)

        // Hour grid lines
        for hour in stride(from: 0, through: 24, by: 1) {
            let ratio = CGFloat(hour) / 24
            let x = ratio * width
            let isMajor = hour % 3 == 0
            var path = Path()
            path.move(to: CGPoint(x: x, y: trackTop))
            path.addLine(to: CGPoint(x: x, y: trackTop + trackHeight))
            context.stroke(
                path,
                with: .color(Color.white.opacity(isMajor ? 0.09 : 0.035)),
                lineWidth: isMajor ? 1 : 0.5
            )
        }

        // Lanes clipped to track
        context.drawLayer { layer in
            layer.clip(to: roundedTrack)
            // Events lane
            for block in blocks {
                let startX = CGFloat(block.start / daySpan) * width
                let endX = CGFloat(block.end / daySpan) * width
                let blockWidth = max(3, endX - startX)
                let x = min(startX, max(0, width - blockWidth))
                let y = trackTop + 5 + CGFloat(block.lane) * 14
                let rect = CGRect(x: x, y: y, width: blockWidth, height: 12)
                layer.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(eventColor(block.event)))
            }
            // Recording lane background + spans
            let recordRect = CGRect(x: 0, y: trackTop + 40, width: width, height: 18)
            layer.fill(Path(roundedRect: recordRect, cornerRadius: 0), with: .color(Color.white.opacity(0.028)))
            for span in recordings {
                let startX = CGFloat(span.start / daySpan) * width
                let endX = CGFloat(span.end / daySpan) * width
                let spanWidth = max(2, endX - startX)
                let rect = CGRect(x: startX, y: trackTop + 40, width: spanWidth, height: 18)
                layer.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(viewerRecordingColor.opacity(0.92)))
            }
            // Recording lane separator
            var separator = Path()
            separator.move(to: CGPoint(x: 0, y: trackTop + 39.5))
            separator.addLine(to: CGPoint(x: width, y: trackTop + 39.5))
            layer.stroke(separator, with: .color(Color.white.opacity(0.055)), lineWidth: 1)
        }

        // Hour labels
        let labelY = trackTop + trackHeight + 9
        for hour in stride(from: 0, through: 24, by: 3) {
            let ratio = CGFloat(hour) / 24
            let text = Text(String(format: "%02d:00", hour))
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text3)
            let anchor: UnitPoint = hour == 0 ? .leading : (hour == 24 ? .trailing : .center)
            context.draw(text, at: CGPoint(x: ratio * width, y: labelY), anchor: anchor)
        }

        // Playhead
        let ratio = CGFloat(min(max(playheadOffset / daySpan, 0), 1))
        let playheadX = ratio * width
        let lineRect = CGRect(x: playheadX - 0.75, y: trackTop, width: 1.5, height: trackHeight)
        context.fill(Path(roundedRect: lineRect, cornerRadius: 0.75), with: .color(Color(hex: 0xF5F8FF).opacity(0.95)))
        let handleRect = CGRect(x: playheadX - 6, y: trackTop - 1, width: 12, height: 15)
        context.fill(Path(roundedRect: handleRect, cornerRadius: 4), with: .color(Color(hex: 0xF5F8FF)))
        let badgeText = Text(CameraViewerModel.clockString(dayStart.addingTimeInterval(playheadOffset)))
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(Color(hex: 0x0B111A))
        let badgeWidth: CGFloat = 54
        let badgeX = min(max(playheadX - badgeWidth / 2, 2), max(2, width - badgeWidth - 2))
        let badgeRect = CGRect(x: badgeX, y: 1, width: badgeWidth, height: 19)
        context.fill(Path(roundedRect: badgeRect, cornerRadius: 6), with: .color(Color(hex: 0xF5F8FF)))
        context.draw(badgeText, at: CGPoint(x: badgeRect.midX, y: badgeRect.midY), anchor: .center)
    }
}

// MARK: - Detail timeline

private struct ViewerTimelineDetail: View {
    let dayStart: Date
    let windowStart: TimeInterval
    let windowEnd: TimeInterval
    let blocks: [TimelineEventBlock]
    let recordings: [TimelineRecordingSpan]
    let playheadOffset: TimeInterval
    let onBegin: (Date) -> Void
    let onUpdate: (Date) -> Void
    let onEnd: (Date) -> Void
    let onTapEvent: (DetectionEvent) -> Void
    let onTapEmpty: (Date) -> Void
    let onScrollBy: (TimeInterval) -> Void

    @State private var dragStart: CGPoint?
    @State private var moved = false

    private let canvasHeight: CGFloat = 108
    private let labelWidth: CGFloat = 66

    private var span: TimeInterval { max(windowEnd - windowStart, 1) }
    private let eventsTop: CGFloat = 7
    private let eventsHeight: CGFloat = 31
    private let recordingTop: CGFloat = 45
    private let recordingHeight: CGFloat = 17
    private let motionTop: CGFloat = 70
    private let motionHeight: CGFloat = 13

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                laneLabel("Events", sub: "overlay")
                    .frame(height: 38, alignment: .topLeading)
                laneLabel("Recording", sub: "continuous")
                    .frame(height: 27, alignment: .topLeading)
                laneLabel("Motion", sub: "activity")
                    .frame(height: 27, alignment: .topLeading)
                Spacer(minLength: 0)
            }
            .frame(width: labelWidth, alignment: .leading)
            .padding(.top, eventsTop)

            GeometryReader { geo in
                Canvas { context, size in
                    draw(context: &context, size: size)
                }
                .background(
                    ScrollWheelCatcher { deltaX, deltaY in
                        let delta = abs(deltaX) > abs(deltaY) ? deltaX : deltaY
                        guard abs(delta) > 0.01 else { return }
                        let secondsPerPoint = span / Double(max(geo.size.width, 1))
                        onScrollBy(-Double(delta) * secondsPerPoint)
                    }
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if dragStart == nil {
                                dragStart = value.startLocation
                                moved = false
                            }
                            if !moved, hypot(value.translation.width, value.translation.height) > 3 {
                                moved = true
                                onBegin(date(atX: value.startLocation.x, width: geo.size.width))
                            }
                            if moved {
                                onUpdate(date(atX: value.location.x, width: geo.size.width))
                            }
                        }
                        .onEnded { value in
                            let tapDate = date(atX: value.location.x, width: geo.size.width)
                            if !moved {
                                if let event = event(at: value.location, width: geo.size.width) {
                                    onTapEvent(event)
                                } else {
                                    onTapEmpty(tapDate)
                                }
                            } else {
                                onEnd(tapDate)
                            }
                            dragStart = nil
                            moved = false
                        }
                )
            }
            .frame(height: canvasHeight)
        }
        .frame(height: canvasHeight)
    }

    private func laneLabel(_ title: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.text2)
            Text(sub).font(.system(size: 8.5)).foregroundStyle(Theme.text3)
        }
    }

    private func date(atX x: CGFloat, width: CGFloat) -> Date {
        let ratio = min(max(x / max(width, 1), 0), 1)
        return dayStart.addingTimeInterval(windowStart + ratio * span)
    }

    private func event(at point: CGPoint, width: CGFloat) -> DetectionEvent? {
        guard point.y >= eventsTop, point.y <= eventsTop + eventsHeight else { return nil }
        let ratio = min(max(point.x / max(width, 1), 0), 1)
        let offset = windowStart + ratio * span
        let tolerance = max(span / max(Double(width), 1) * 2, 0.25)
        return blocks.first { block in
            block.end >= windowStart && block.start <= windowEnd &&
                offset >= block.start - tolerance && offset <= block.end + tolerance
        }?.event
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let width = max(size.width, 1)
        let trackRect = CGRect(x: 0, y: 0, width: width, height: 86)
        let roundedTrack = Path(roundedRect: trackRect, cornerRadius: 9)
        context.fill(roundedTrack, with: .color(Color(hex: 0x0B111A)))
        context.stroke(roundedTrack, with: .color(Theme.line), lineWidth: 1)

        let tickStep = tickStep()
        let firstTick = ceil(windowStart / tickStep) * tickStep
        var tick = firstTick
        while tick <= windowEnd + 0.001 {
            let x = CGFloat((tick - windowStart) / span) * width
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: 86))
            context.stroke(path, with: .color(Color.white.opacity(0.055)), lineWidth: 0.75)
            let label = Text(CameraViewerModel.clockString(dayStart.addingTimeInterval(tick)).prefix(5).description)
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text3)
            let anchor: UnitPoint = x <= 2 ? .leading : (x >= width - 2 ? .trailing : .center)
            context.draw(label, at: CGPoint(x: x, y: 98), anchor: anchor)
            tick += tickStep
        }

        context.drawLayer { layer in
            layer.clip(to: roundedTrack)
            // Events
            for block in blocks where block.end >= windowStart && block.start <= windowEnd {
                let a = max(block.start, windowStart)
                let b = min(block.end, windowEnd)
                guard b > a else { continue }
                let startX = CGFloat((a - windowStart) / span) * width
                let endX = CGFloat((b - windowStart) / span) * width
                let blockWidth = max(4, endX - startX)
                let rect = CGRect(x: startX, y: eventsTop, width: blockWidth, height: 20)
                layer.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(eventColor(block.event)))
                if blockWidth > 30 {
                    let label = Text(block.event.objectClass.title)
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color(hex: 0x0B111A))
                    layer.draw(label, at: CGPoint(x: rect.minX + 5, y: rect.midY), anchor: .leading)
                }
            }
            // Recording lane
            layer.fill(
                Path(CGRect(x: 0, y: recordingTop, width: width, height: recordingHeight)),
                with: .color(Color.white.opacity(0.028))
            )
            for recording in recordings where recording.end >= windowStart && recording.start <= windowEnd {
                let a = max(recording.start, windowStart)
                let b = min(recording.end, windowEnd)
                guard b > a else { continue }
                let startX = CGFloat((a - windowStart) / span) * width
                let endX = CGFloat((b - windowStart) / span) * width
                let rect = CGRect(x: startX, y: recordingTop + 2, width: max(2, endX - startX), height: recordingHeight - 4)
                layer.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(viewerRecordingColor.opacity(0.92)))
            }
            // Motion lane: compact activity ticks for all events
            layer.fill(
                Path(CGRect(x: 0, y: motionTop, width: width, height: motionHeight)),
                with: .color(Color.white.opacity(0.018))
            )
            for block in blocks where block.end >= windowStart && block.start <= windowEnd {
                let a = max(block.start, windowStart)
                let b = min(block.end, windowEnd)
                guard b > a else { continue }
                let startX = CGFloat((a - windowStart) / span) * width
                let endX = CGFloat((b - windowStart) / span) * width
                let rect = CGRect(x: startX, y: motionTop + 2, width: max(2, endX - startX), height: motionHeight - 4)
                layer.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(eventColor(block.event).opacity(0.9)))
            }
        }

        // Playhead
        let clampedPlayhead = min(max(playheadOffset, windowStart), windowEnd)
        let x = CGFloat((clampedPlayhead - windowStart) / span) * width
        let lineRect = CGRect(x: x - 0.75, y: 0, width: 1.5, height: 86)
        context.fill(Path(roundedRect: lineRect, cornerRadius: 0.75), with: .color(Color(hex: 0xF5F8FF).opacity(0.95)))
        let badgeText = Text(CameraViewerModel.clockString(dayStart.addingTimeInterval(clampedPlayhead)))
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(Color(hex: 0x0B111A))
        let badgeWidth: CGFloat = 50
        let badgeX = min(max(x - badgeWidth / 2, 2), max(2, width - badgeWidth - 2))
        let badgeRect = CGRect(x: badgeX, y: 89, width: badgeWidth, height: 17)
        context.fill(Path(roundedRect: badgeRect, cornerRadius: 5), with: .color(Color(hex: 0xF5F8FF)))
        context.draw(badgeText, at: CGPoint(x: badgeRect.midX, y: badgeRect.midY), anchor: .center)
    }

    private func tickStep() -> TimeInterval {
        let candidates: [TimeInterval] = [300, 600, 900, 1800, 3600, 7200, 10800, 21600]
        let target = span / 6
        return candidates.first(where: { $0 >= target }) ?? 21600
    }
}

// MARK: - Hero playback helpers

struct PlaybackChromeButton: View {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(tint.opacity(0.82), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(tint.opacity(0.9), lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }
}
