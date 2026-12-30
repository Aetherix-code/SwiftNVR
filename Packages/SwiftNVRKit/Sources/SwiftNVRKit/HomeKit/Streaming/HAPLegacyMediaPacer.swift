import CoreMedia
import Foundation

/// Pure pacing state: assigns each media sample a wall-clock due time based on its smoothed
/// presentation timestamp relative to the first sample, keeping entries sorted and bounded.
/// Kept separate from the async delivery loop so the timing policy is deterministic to test.
struct HAPLegacyMediaPacingState: Sendable {
    struct Entry: Sendable {
        let due: TimeInterval
        let sequence: UInt64
        let sample: HAPLegacyMediaSample
    }

    private let maximumPendingSamples: Int
    private let playoutDelay: TimeInterval
    private var entries: [Entry] = []
    private var sequence: UInt64 = 0
    private var videoAnchor: (media: Double, wall: TimeInterval)?
    private var audioAnchor: (media: Double, wall: TimeInterval)?
    /// How far ahead of its arrival a sample may be scheduled before its track is re-anchored.
    private static let maximumLead: TimeInterval = 1
    private var lastVideoSeconds: Double?
    private var lastAudioSeconds: Double?

    init(maximumPendingSamples: Int = 240, playoutDelay: TimeInterval = 0) {
        self.maximumPendingSamples = max(8, maximumPendingSamples)
        self.playoutDelay = playoutDelay.isFinite ? max(0, playoutDelay) : 0
    }

    var count: Int { entries.count }
    var firstDue: TimeInterval? { entries.first?.due }

    /// Adds one sample at wall time `now` and returns its scheduled due time.
    @discardableResult
    mutating func enqueue(
        _ sample: HAPLegacyMediaSample,
        mediaSeconds: Double?,
        now: TimeInterval
    ) -> TimeInterval {
        let due: TimeInterval
        if let mediaSeconds {
            let isVideo: Bool
            if case .video = sample { isVideo = true } else { isVideo = false }
            let previous = isVideo ? lastVideoSeconds : lastAudioSeconds
            // Audio and video share a clock anchor, but arrive from different queues. Only
            // compare successive timestamps from the same track to detect a restart.
            let restarted = previous.map { mediaSeconds < $0 - 0.3 || mediaSeconds > $0 + 2.0 } ?? false
            if restarted {
                entries.removeAll(keepingCapacity: true)
                videoAnchor = nil
                audioAnchor = nil
                lastVideoSeconds = nil
                lastAudioSeconds = nil
            }
            // Both tracks normally share the first sample's anchor.
            var anchor = (isVideo ? videoAnchor : audioAnchor)
                ?? (isVideo ? audioAnchor : videoAnchor)
                ?? (media: mediaSeconds, wall: now + playoutDelay)
            var scheduled = anchor.wall + max(0, mediaSeconds - anchor.media)
            // A track whose clock runs ahead of the other would otherwise wait forever, fill the
            // queue and push out every sample of the other track.
            if scheduled - now > playoutDelay + Self.maximumLead {
                anchor = (media: mediaSeconds, wall: now + playoutDelay)
                scheduled = anchor.wall
            }
            if isVideo {
                videoAnchor = anchor
                lastVideoSeconds = max(lastVideoSeconds ?? mediaSeconds, mediaSeconds)
            } else {
                audioAnchor = anchor
                lastAudioSeconds = max(lastAudioSeconds ?? mediaSeconds, mediaSeconds)
            }
            due = scheduled
        } else {
            due = now
        }
        sequence &+= 1
        let entry = Entry(due: due, sequence: sequence, sample: sample)
        if entries.isEmpty || entries.last!.due <= due {
            entries.append(entry)
        } else {
            let index = entries.firstIndex(where: { $0.due > due || ($0.due == due && $0.sequence > entry.sequence) }) ?? entries.endIndex
            entries.insert(entry, at: index)
        }
        if entries.count > maximumPendingSamples {
            entries.removeFirst(entries.count - maximumPendingSamples)
        }
        return due
    }

    /// Schedules a cached video backlog `spacing` apart regardless of its media timestamps,
    /// then anchors the timeline at its end so following live samples stay behind it.
    mutating func enqueueBacklog(
        _ backlog: [HAPLegacyVideoAccessUnit],
        spacing: TimeInterval,
        now: TimeInterval
    ) {
        var due = now
        for accessUnit in backlog {
            sequence &+= 1
            entries.append(Entry(due: due, sequence: sequence, sample: .video(accessUnit)))
            due += spacing
        }
        entries.sort { ($0.due, $0.sequence) < ($1.due, $1.sequence) }
        guard let last = backlog.last, last.timestamp.isNumeric else { return }
        let seconds = CMTimeGetSeconds(last.timestamp)
        videoAnchor = (media: seconds, wall: due)
        audioAnchor = nil
        lastVideoSeconds = seconds
    }

    /// Removes and returns every sample due at or before `now`, in due-time order.
    mutating func takeDue(now: TimeInterval) -> [HAPLegacyMediaSample] {
        var ready: [HAPLegacyMediaSample] = []
        while let first = entries.first, first.due <= now {
            ready.append(entries.removeFirst().sample)
        }
        return ready
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: false)
    }
}

/// Paces live HomeKit media samples to their smoothed presentation timestamps before RTP
/// packetization.
///
/// Camera pipelines decode in bursts even when their smoothed timestamps describe a steady
/// cadence. Sending every encoded frame immediately produces bursty RTP traffic, which makes
/// HomeKit players visibly hitch on Wi-Fi. This pacer buffers a short input burst and releases
/// video and audio samples at their media-timeline offsets from the first sample, so packets
/// leave at a steady rate. It is bounded: if an overloaded consumer falls far behind, the oldest
/// queued samples are discarded.
public final class HAPLegacyMediaPacer: @unchecked Sendable {
    /// Paced media samples, consumed by ``HAPLegacyStreamer/run(_:)``.
    public let samples: AsyncStream<HAPLegacyMediaSample>

    private let continuation: AsyncStream<HAPLegacyMediaSample>.Continuation
    private let lock = NSLock()
    private var state: HAPLegacyMediaPacingState
    private var finished = false
    private var task: Task<Void, Never>?

    public init(maximumPendingSamples: Int = 240, playoutDelay: TimeInterval = 0) {
        self.state = HAPLegacyMediaPacingState(
            maximumPendingSamples: maximumPendingSamples,
            playoutDelay: playoutDelay
        )
        let (stream, continuation) = AsyncStream.makeStream(
            of: HAPLegacyMediaSample.self,
            bufferingPolicy: .bufferingNewest(max(8, maximumPendingSamples))
        )
        self.samples = stream
        self.continuation = continuation
        self.task = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.run()
        }
    }

    deinit {
        stop()
    }

    /// Enqueues one media sample. Safe to call from any thread and never blocks on pacing.
    public func enqueue(_ sample: HAPLegacyMediaSample) {
        let mediaTime = Self.timestamp(of: sample)
        let mediaSeconds = mediaTime.flatMap { time -> Double? in
            guard time.isValid, time.isNumeric else { return nil }
            let seconds = CMTimeGetSeconds(time)
            return seconds.isFinite ? seconds : nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        _ = state.enqueue(sample, mediaSeconds: mediaSeconds, now: now)
        lock.unlock()
    }

    /// Releases a cached GOP quickly, ahead of any live sample enqueued afterwards. The small
    /// spacing keeps the burst from overrunning the UDP socket.
    public func enqueueBacklog(_ backlog: [HAPLegacyVideoAccessUnit], spacing: TimeInterval = 0.004) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        state.enqueueBacklog(backlog, spacing: spacing, now: now)
    }

    /// Stops accepting samples; already queued samples are still released at their due times,
    /// then ``samples`` finishes.
    public func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    /// Stops immediately, cancels pacing and finishes the output stream (used when the stream is
    /// stopped/replaced).
    public func stop() {
        lock.lock()
        guard !finished || task != nil else {
            lock.unlock()
            return
        }
        finished = true
        state.clear()
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
        continuation.finish()
    }

    private struct ReadyBatch {
        let samples: [HAPLegacyMediaSample]
        let sleepDuration: Duration
        let shouldExit: Bool
    }

    private func takeReadyBatch(now: TimeInterval) -> ReadyBatch {
        lock.lock()
        defer { lock.unlock() }
        let dueSamples = state.takeDue(now: now)
        var sleepDuration = Duration.milliseconds(8)
        var shouldExit = false
        if state.count == 0 && finished {
            shouldExit = true
        } else if let nextDue = state.firstDue {
            let wait = nextDue - now
            if wait > 0 {
                sleepDuration = Self.duration(seconds: min(wait, 0.008))
            } else {
                sleepDuration = .zero
            }
        }
        return ReadyBatch(samples: dueSamples, sleepDuration: sleepDuration, shouldExit: shouldExit)
    }

    private func run() async {
        while !Task.isCancelled {
            let batch = takeReadyBatch(now: ProcessInfo.processInfo.systemUptime)
            for sample in batch.samples {
                continuation.yield(sample)
            }
            if batch.shouldExit {
                break
            }
            if !batch.samples.isEmpty {
                continue
            }
            if batch.sleepDuration > .zero {
                try? await Task.sleep(for: batch.sleepDuration)
            }
        }
        continuation.finish()
    }

    private static func duration(seconds: Double) -> Duration {
        let clamped = min(max(seconds, 0), 60)
        return .nanoseconds(Int64((clamped * 1_000_000_000).rounded()))
    }

    private static func timestamp(of sample: HAPLegacyMediaSample) -> CMTime? {
        switch sample {
        case .video(let accessUnit):
            return accessUnit.timestamp
        case .audio(let frame):
            return frame.timestamp
        }
    }
}
