import CoreMedia
import CoreVideo
import Foundation

/// Admission control for the decode queue. When the decoder falls behind, whole access units are
/// skipped up to the next keyframe, so it never decodes a picture with missing references.
struct DecodeBacklog {
    let limit: Int
    private(set) var pending = 0
    private(set) var waitingForKeyframe = false

    mutating func admit(hasPicture: Bool, isKeyframe: Bool) -> Bool {
        if hasPicture {
            if waitingForKeyframe && !isKeyframe { return false }
            if pending >= limit {
                waitingForKeyframe = true
                return false
            }
            waitingForKeyframe = false
        }
        pending += 1
        return true
    }

    mutating func finish() {
        pending -= 1
    }
}

/// The VideoToolbox decoders used by `CameraPipeline` (H.264 and HEVC).
protocol VideoDecoderProtocol: AnyObject {
    func decode(accessUnit: [Data]) throws -> [CVPixelBuffer]
}

extension H264Decoder: VideoDecoderProtocol {}
extension HEVCDecoder: VideoDecoderProtocol {}

/// Decodes one camera's access units on its own queue. VideoToolbox decoding blocks its thread,
/// so it must not hold up packet reading, recording or live forwarding.
final class VideoDecodeWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.swiftnvr.video-decode", qos: .userInitiated)
    private let decoder: any VideoDecoderProtocol
    private let output: @Sendable (CVPixelBuffer, CMTime, Int) -> Void
    private let lock = NSLock()
    private var backlog = DecodeBacklog(limit: 30)
    private var stopped = false
    private var failure: Error?
    private var decodedFrames = 0
    private var skippedFrames = 0
    private var skippedSinceReport = 0
    /// Only touched on `queue`.
    private var consecutiveFailures = 0

    init(decoder: any VideoDecoderProtocol, output: @escaping @Sendable (CVPixelBuffer, CMTime, Int) -> Void) {
        self.decoder = decoder
        self.output = output
    }

    var frameIndex: Int { lock.withLock { decodedFrames } }

    /// Set after five consecutive decode failures; the stream should then reconnect.
    var decodeFailure: Error? { lock.withLock { failure } }

    func takeSkippedCount() -> Int {
        lock.withLock {
            defer { skippedSinceReport = 0 }
            return skippedSinceReport
        }
    }

    func submit(
        accessUnit: [Data],
        presentationTime: CMTime,
        parameterSets: [Data],
        hasPicture: Bool,
        isKeyframe: Bool
    ) {
        let admitted = lock.withLock {
            let admitted = backlog.admit(hasPicture: hasPicture, isKeyframe: isKeyframe)
            if !admitted {
                skippedFrames += 1
                skippedSinceReport += 1
            }
            return admitted
        }
        guard admitted else { return }
        queue.async { [self] in
            defer { lock.withLock { backlog.finish() } }
            guard !lock.withLock({ stopped }) else { return }
            decode(accessUnit, presentationTime: presentationTime, parameterSets: parameterSets)
        }
    }

    /// Discards queued work.
    func cancel() {
        lock.withLock { stopped = true }
    }

    /// Discards queued work and waits for the decode in progress, if any.
    func stop() async {
        cancel()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }

    private func decode(_ accessUnit: [Data], presentationTime: CMTime, parameterSets: [Data]) {
        let decoded: [CVPixelBuffer]
        do {
            decoded = try decoder.decode(accessUnit: accessUnit)
            consecutiveFailures = 0
        } catch {
            consecutiveFailures += 1
            if !parameterSets.isEmpty {
                _ = try? decoder.decode(accessUnit: parameterSets)
            }
            if consecutiveFailures >= 5 {
                lock.withLock { failure = error }
            }
            return
        }
        guard let pixelBuffer = decoded.last else { return }
        let index = lock.withLock {
            decodedFrames += 1
            return decodedFrames
        }
        output(pixelBuffer, presentationTime, index)
    }
}
