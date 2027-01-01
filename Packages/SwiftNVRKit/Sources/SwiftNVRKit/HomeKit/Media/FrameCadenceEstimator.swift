import CoreMedia
import Foundation

/// Estimates the actual frame rate of a camera video timeline from recent presentation
/// timestamps. It uses the median of a short rolling window so bursts/jitter do not skew the
/// estimate, and requires a few samples before reporting a value.
public struct FrameCadenceEstimator: Sendable {
    public static let defaultWindowSize = 31
    public static let defaultMinimumSamples = 8

    private let windowSize: Int
    private let minimumSamples: Int
    private var lastTimestamp: CMTime?
    private var intervals: [Double] = []

    public init(windowSize: Int = FrameCadenceEstimator.defaultWindowSize, minimumSamples: Int = FrameCadenceEstimator.defaultMinimumSamples) {
        self.windowSize = max(2, windowSize)
        self.minimumSamples = max(2, minimumSamples)
    }

    /// Adds the next presentation timestamp (monotonic, smoothed timeline recommended).
    public mutating func add(timestamp: CMTime) {
        guard timestamp.isValid, timestamp.isNumeric else { return }
        defer { lastTimestamp = timestamp }
        guard let last = lastTimestamp else { return }
        let delta = CMTimeGetSeconds(CMTimeSubtract(timestamp, last))
        guard delta.isFinite, delta >= 0.005, delta <= 1.0 else { return }
        intervals.append(delta)
        if intervals.count > windowSize {
            intervals.removeFirst(intervals.count - windowSize)
        }
    }

    /// Estimated frames per second, or nil until enough valid intervals have been observed.
    public var estimatedFramesPerSecond: Double? {
        guard intervals.count >= minimumSamples else { return nil }
        let sorted = intervals.sorted()
        let middle = sorted.count / 2
        let median: Double
        if sorted.count % 2 == 1 {
            median = sorted[middle]
        } else {
            median = (sorted[middle - 1] + sorted[middle]) / 2
        }
        guard median > 0 else { return nil }
        let fps = 1.0 / median
        guard fps.isFinite, fps >= 1, fps <= 240 else { return nil }
        return fps
    }

    public mutating func reset() {
        lastTimestamp = nil
        intervals.removeAll(keepingCapacity: false)
    }
}

/// Caps a frame stream to a target rate using a fixed output grid derived from the first
/// timestamp. Unlike a "time since last accepted frame" check, the grid produces the correct
/// long-run average for arbitrary source rates (for example 50 fps into a 30 fps profile).
public struct FrameRateGate: Sendable {
    private var nextTarget: CMTime?
    private var lastSeen: CMTime?

    public init() {}

    /// Returns true when the frame at `timestamp` should be kept.
    public mutating func shouldAccept(_ timestamp: CMTime, framesPerSecond: Double) -> Bool {
        guard timestamp.isValid, timestamp.isNumeric,
              framesPerSecond.isFinite, framesPerSecond > 0 else { return true }
        // A camera reconnect restarts its timeline; waiting for the old target would drop
        // every frame until the new clock caught up, which can take hours.
        if let lastSeen, CMTimeCompare(timestamp, lastSeen) < 0 { nextTarget = nil }
        lastSeen = timestamp
        let interval = CMTime(seconds: 1.0 / framesPerSecond, preferredTimescale: 90_000)
        guard let target = nextTarget else {
            nextTarget = CMTimeAdd(timestamp, interval)
            return true
        }
        guard CMTimeCompare(timestamp, target) >= 0 else { return false }
        var next = target
        var steps = 0
        while CMTimeCompare(next, timestamp) <= 0, steps < 120 {
            next = CMTimeAdd(next, interval)
            steps += 1
        }
        if steps >= 120 {
            next = CMTimeAdd(timestamp, interval)
        }
        nextTarget = next
        return true
    }

    public mutating func reset() {
        nextTarget = nil
        lastSeen = nil
    }
}
