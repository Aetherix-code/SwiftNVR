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
