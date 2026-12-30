import CoreMedia
import Foundation

/// The access units of the camera's current GOP, so a new pass-through live view can start
/// at once instead of waiting for the camera's next keyframe.
public struct HAPLiveGOPCache: Sendable {
    private static let maximumFrames = 150
    private static let maximumBytes = 6 * 1024 * 1024
    /// A cache that stopped growing belongs to a stalled stream and must not be shown.
    private static let maximumAge: TimeInterval = 1
    private static let replayTimestampStep = CMTime(value: 90, timescale: 90_000)

    private var frames: [HAPLegacyVideoAccessUnit] = []
    private var bytes = 0
    private var lastAppend: TimeInterval = 0

    public init() {}

    public mutating func append(_ frame: HAPLegacyVideoAccessUnit, now: TimeInterval) {
        if frame.isKeyframe {
            clear()
        } else {
            guard let last = frames.last else { return }
            guard CMTimeCompare(frame.timestamp, last.timestamp) > 0 else {
                clear()
                return
            }
        }
        frames.append(frame)
        bytes += frame.nalUnits.reduce(0) { $0 + $1.count }
        lastAppend = now
        // A truncated GOP cannot be decoded up to the live edge, so drop it entirely.
        if frames.count > Self.maximumFrames || bytes > Self.maximumBytes {
            clear()
        }
    }

    /// The cached GOP with its timestamps squeezed to 1 ms apart, ending at the newest frame's
    /// real timestamp: the controller catches up immediately and live frames continue the
    /// same timeline.
    public func replayFrames(now: TimeInterval) -> [HAPLegacyVideoAccessUnit] {
        guard let last = frames.last, now - lastAppend <= Self.maximumAge else { return [] }
        return frames.enumerated().map { index, frame in
            let back = CMTimeMultiply(Self.replayTimestampStep, multiplier: Int32(frames.count - 1 - index))
            return HAPLegacyVideoAccessUnit(
                nalUnits: frame.nalUnits,
                timestamp: CMTimeSubtract(last.timestamp, back),
                isKeyframe: frame.isKeyframe
            )
        }
    }

    private mutating func clear() {
        frames.removeAll(keepingCapacity: true)
        bytes = 0
    }
}
