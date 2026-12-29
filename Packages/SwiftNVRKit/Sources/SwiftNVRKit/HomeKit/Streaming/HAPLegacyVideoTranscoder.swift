import CoreMedia
import CoreVideo
import Foundation

/// Video encoding settings for a legacy HomeKit RTP live stream, derived from the controller's
/// `SelectedRTPStreamConfiguration`.
public struct HAPLegacyVideoTranscodeConfiguration: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var framesPerSecond: Double
    public var averageBitRate: Int
    /// Lowest bitrate the adaptive congestion controller may downshift to.
    public var minimumBitRate: Int
    public var profile: H264Profile
    public var keyFrameIntervalDuration: TimeInterval

    public init?(
        selected: HAPLegacySelectedVideoParameters,
        keyFrameIntervalDuration: TimeInterval = 4.0
    ) {
        let width = Int(selected.width)
        let height = Int(selected.height)
        guard selected.codecType == HAPLegacySelectedVideoParameters.codecH264,
              width >= 16, height >= 16, width <= 4096, height <= 4096,
              width % 2 == 0, height % 2 == 0 else { return nil }
        let requestedFPS = Double(selected.frameRate)
        let fps = requestedFPS >= 1 && requestedFPS <= 60 ? requestedFPS : 30
        // Apple Home requests a very low maximum bitrate in SelectedRTPStreamConfiguration
        // (typically 299 kbps on iPhone, ~802 kbps on iPad/Apple TV) regardless of resolution.
        // Encoding 1080p at that cap produces visibly poor quality, so pick a quality-oriented
        // bitrate from the selected resolution and frame rate and only honour higher controller
        // requests (matching how go2rtc overrides the iPhone's 299 kbps query).
        let requestedBps = min(Int(selected.rtp.maximumBitrate), 100_000) * 1_000
        let qualityBps = Int((Double(width * height) * fps * 0.10).rounded())
        let targetBps = min(max(qualityBps, 1_500_000), 10_000_000)
        let bitrate = min(max(targetBps, requestedBps), 12_000_000)
        // The adaptive floor must scale with resolution: a flat 1 Mbps floor
        // smears 720p+ motion whenever the box is busy and the controller steps
        // the bitrate down (and it needs 8 s of stability to ramp back up).
        // Half the quality target keeps motion readable under congestion.
        let minimumBitRate = min(bitrate, max(1_000_000, qualityBps / 2))
        let profile: H264Profile
        switch selected.profileID {
        case HAPLegacySelectedVideoParameters.profileBaseline: profile = .baseline
        case HAPLegacySelectedVideoParameters.profileMain: profile = .main
        default: profile = .high
        }
        self.width = width
        self.height = height
        self.framesPerSecond = fps
        self.averageBitRate = bitrate
        self.minimumBitRate = minimumBitRate
        self.profile = profile
        self.keyFrameIntervalDuration = keyFrameIntervalDuration
    }

    public init(
        width: Int,
        height: Int,
        framesPerSecond: Double,
        averageBitRate: Int,
        minimumBitRate: Int? = nil,
        profile: H264Profile = .high,
        keyFrameIntervalDuration: TimeInterval = 4.0
    ) {
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.averageBitRate = averageBitRate
        self.minimumBitRate = min(
            averageBitRate,
            max(50_000, minimumBitRate ?? max(1_000_000, averageBitRate / 4))
        )
        self.profile = profile
        self.keyFrameIntervalDuration = keyFrameIntervalDuration
    }

    public var encoderConfiguration: H264EncoderConfiguration {
        H264EncoderConfiguration(
            width: width,
            height: height,
            framesPerSecond: framesPerSecond,
            averageBitRate: averageBitRate,
            keyFrameInterval: nil,
            keyFrameIntervalDuration: keyFrameIntervalDuration,
            profile: profile,
            preferHardwareAcceleration: true,
            requireHardwareAcceleration: false,
            prependParameterSetsToKeyFrames: true,
            prioritizeEncodingSpeedOverQuality: false
        )
    }

    public var validationError: String? {
        encoderConfiguration.validationError
    }
}

/// Bitrate adaptation state for one live-view transcode session.
///
/// When the transcoder detects sustained queue backlog/encode lag (congestion), it steps the
/// target bitrate down toward ``minimumBitRate``; after a stable period it ramps back toward
/// ``maximumBitRate``. Pure value type so the policy can be unit tested with synthetic times.
public struct HAPLegacyAdaptiveBitrate: Sendable, Equatable {
    public let maximumBitRate: Int
    public let minimumBitRate: Int
    public private(set) var currentBitRate: Int
    public var downshiftCooldown: TimeInterval
    public var upshiftInterval: TimeInterval
    public var upshiftStableDuration: TimeInterval
    private var lastAdjustmentTime: TimeInterval = -.infinity
    private var lastCongestionTime: TimeInterval = -.infinity

    public init(
        maximumBitRate: Int,
        minimumBitRate: Int,
        currentBitRate: Int? = nil,
        downshiftCooldown: TimeInterval = 0.75,
        upshiftInterval: TimeInterval = 2.0,
        upshiftStableDuration: TimeInterval = 8.0
    ) {
        let maximum = max(1, maximumBitRate)
        let minimum = min(max(1, minimumBitRate), maximum)
        self.maximumBitRate = maximum
        self.minimumBitRate = minimum
        self.currentBitRate = min(maximum, max(minimum, currentBitRate ?? maximum))
        self.downshiftCooldown = downshiftCooldown
        self.upshiftInterval = upshiftInterval
        self.upshiftStableDuration = upshiftStableDuration
    }

    /// Records congestion at `time`; returns a new lower bitrate when one should be applied.
    public mutating func recordCongestion(at time: TimeInterval) -> Int? {
        lastCongestionTime = time
        guard time - lastAdjustmentTime >= downshiftCooldown else { return nil }
        let next = max(minimumBitRate, Int((Double(currentBitRate) * 0.75).rounded(.down)))
        guard next < currentBitRate else { return nil }
        currentBitRate = next
        lastAdjustmentTime = time
        return next
    }

    /// Records a healthy frame at `time`; returns a higher bitrate when the session has been
    /// stable long enough to step back up.
    public mutating func recordHealthy(at time: TimeInterval) -> Int? {
        guard currentBitRate < maximumBitRate else { return nil }
        guard time - lastCongestionTime >= upshiftStableDuration else { return nil }
        guard time - lastAdjustmentTime >= upshiftInterval else { return nil }
        let next = min(maximumBitRate, max(currentBitRate + 1, Int((Double(currentBitRate) * 1.10).rounded(.up))))
        guard next > currentBitRate else { return nil }
        currentBitRate = next
        lastAdjustmentTime = time
        return next
    }
}

/// Live transcoder counters, including adaptive bitrate state.
public struct HAPLegacyVideoTranscoderStatistics: Sendable, Equatable {
    public var enqueuedFrames: Int = 0
    public var droppedFrames: Int = 0
    public var encodedFrames: Int = 0
    public var currentBitRate: Int = 0

    public init() {}
}

public enum HAPLegacyVideoTranscoderError: Error, LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case encoderUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            "Invalid live video transcode configuration: \(message)."
        case .encoderUnavailable(let message):
            "Live H.264 encoder unavailable: \(message)."
        }
    }
}

/// Real-time H.264 transcoder for legacy HomeKit live view.
///
/// Decoded camera frames (from `CameraPipeline`'s decoded-frame tap) are scaled to the
/// resolution the controller selected in `SelectedRTPStreamConfiguration` and encoded with
/// VideoToolbox at the selected profile, frame rate and bitrate. The controller then receives
/// exactly the negotiated resolution instead of the camera's native stream, which is required
/// for cameras whose native stream is larger than the Home app's selected live size.
///
/// `enqueue` is non-blocking and safe to call from the RTSP reader task. Frames are processed in
/// order on a dedicated serial queue; a small bounded queue drops the oldest frames when the
/// encoder cannot keep up. All methods are thread-safe.
public final class HAPLegacyVideoTranscoder: @unchecked Sendable {
    public let configuration: HAPLegacyVideoTranscodeConfiguration

    private let queue = DispatchQueue(label: "com.swiftnvr.hap-live-transcode", qos: .userInitiated)
    private let lock = NSLock()
    private let encoderConfiguration: H264EncoderConfiguration
    private let scaler: HKSVFrameScaler?
    private var encoder: H264Encoder
    private var pending: [PendingFrame] = []
    private var scheduled = false
    private var stopped = false
    private var lastVideoPTS: CMTime?
    private var lastKeyFramePTS: CMTime?
    private var hasRequestedInitialKeyFrame = false
    /// Next presentation time at which a source frame should be encoded, enforcing
    /// the controller-selected live frame rate as an upper bound.
    private var nextOutputTarget: CMTime?
    private var cadenceEstimator = FrameCadenceEstimator()
    private var appliedExpectedFrameRate: Double
    private var framesSinceCadenceCheck = 0
    private var adaptiveBitrate: HAPLegacyAdaptiveBitrate
    private var statistics = HAPLegacyVideoTranscoderStatistics()
    private var congestionFlag = false
    private var keyFrameRequested = false
    private var externalBitrateCap: Int?
    // Absorb brief camera/network bursts without dropping frames; drops oldest only if a
    // sustained overload exceeds roughly half a second of video.
    private let maximumPendingFrames = 12

    private struct PendingFrame {
        let pixelBuffer: CVPixelBuffer
        let timestamp: CMTime
        let enqueuedAt: TimeInterval
    }

    public init(configuration: HAPLegacyVideoTranscodeConfiguration) throws {
        if let error = configuration.validationError {
            throw HAPLegacyVideoTranscoderError.invalidConfiguration(error)
        }
        let scaler: HKSVFrameScaler?
        if configuration.width == 0 || configuration.height == 0 {
            scaler = nil
        } else {
            do {
                scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(
                    width: configuration.width,
                    height: configuration.height,
                    mode: .letterbox
                ))
            } catch {
                throw HAPLegacyVideoTranscoderError.invalidConfiguration(error.localizedDescription)
            }
        }
        let encoder: H264Encoder
        do {
            encoder = try H264Encoder(configuration: configuration.encoderConfiguration)
        } catch {
            throw HAPLegacyVideoTranscoderError.encoderUnavailable(error.localizedDescription)
        }
        self.configuration = configuration
        self.encoderConfiguration = configuration.encoderConfiguration
        self.scaler = scaler
        self.encoder = encoder
        self.appliedExpectedFrameRate = configuration.framesPerSecond
        self.adaptiveBitrate = HAPLegacyAdaptiveBitrate(
            maximumBitRate: configuration.averageBitRate,
            minimumBitRate: configuration.minimumBitRate
        )
        self.statistics.currentBitRate = configuration.averageBitRate
    }

    /// Current counters and adaptive bitrate target (thread-safe).
    public func currentStatistics() -> HAPLegacyVideoTranscoderStatistics {
        lock.lock()
        defer { lock.unlock() }
        return statistics
    }

    /// Requests an IDR for the next encoded frame (RTCP PLI/FIR handling).
    public func requestKeyFrame() {
        lock.lock()
        keyFrameRequested = true
        lock.unlock()
    }

    /// Marks network congestion from RTCP receiver reports so the adaptive controller downshifts.
    public func noteCongestion() {
        lock.lock()
        congestionFlag = true
        lock.unlock()
    }

    /// Applies a temporary external bitrate ceiling (RTCP TMMBR). The cap is enforced on the next
    /// encoded frame; a later TMMBR replaces it (allowing the adaptive controller to ramp back).
    public func setExternalBitrateCap(_ bitrateBps: Int) {
        guard bitrateBps > 0 else { return }
        lock.lock()
        externalBitrateCap = max(100_000, bitrateBps)
        lock.unlock()
    }

    /// Applies a live stream reconfigure command in place (without tearing down the RTP
    /// session). HomeKit uses this to adjust bitrate/quality while the stream is running.
    public func reconfigure(selected video: HAPLegacySelectedVideoParameters) {
        guard let newConfiguration = HAPLegacyVideoTranscodeConfiguration(selected: video) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let wasStopped = self.stopped
            let cap = self.externalBitrateCap
            let maxBitrate = newConfiguration.averageBitRate
            let target = min(maxBitrate, cap ?? maxBitrate)
            let minimum = min(newConfiguration.minimumBitRate, maxBitrate)
            self.adaptiveBitrate = HAPLegacyAdaptiveBitrate(
                maximumBitRate: maxBitrate,
                minimumBitRate: minimum,
                currentBitRate: target
            )
            if !wasStopped, target > 0, self.encoder.setAverageBitRate(target) {
                self.encoder.forceKeyFrame()
                self.statistics.currentBitRate = target
            }
            self.lock.unlock()
        }
    }

    /// Enqueues one decoded camera frame. `output` is called on the transcoder's serial queue
    /// with each encoded frame in presentation order.
    public func enqueue(
        pixelBuffer: CVPixelBuffer,
        timestamp: CMTime,
        output: @escaping @Sendable (EncodedH264Frame) -> Void
    ) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        statistics.enqueuedFrames += 1
        if pending.count >= maximumPendingFrames {
            pending.removeFirst()
            statistics.droppedFrames += 1
            congestionFlag = true
        }
        pending.append(PendingFrame(
            pixelBuffer: pixelBuffer,
            timestamp: timestamp,
            enqueuedAt: ProcessInfo.processInfo.systemUptime
        ))
        let shouldSchedule = !scheduled
        if shouldSchedule { scheduled = true }
        lock.unlock()
        guard shouldSchedule else { return }
        queue.async { [weak self] in
            self?.drain(output: output)
        }
    }

    /// Flushes any delayed encoder output and releases the encoder.
    public func finish(output: @escaping @Sendable (EncodedH264Frame) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let wasStopped = self.stopped
            self.stopped = true
            self.pending.removeAll()
            let encoder = self.encoder
            self.lock.unlock()
            guard !wasStopped else { return }
            if let frames = try? encoder.flush() {
                for frame in frames { output(frame) }
            }
            encoder.invalidate()
        }
    }

    /// Stops accepting frames and invalidates the encoder.
    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let wasStopped = self.stopped
            self.stopped = true
            self.pending.removeAll()
            let encoder = self.encoder
            self.lock.unlock()
            if !wasStopped { encoder.invalidate() }
        }
    }

    // MARK: - Serial queue work

    private func drain(output: @escaping @Sendable (EncodedH264Frame) -> Void) {
        while true {
            lock.lock()
            if stopped || pending.isEmpty {
                scheduled = false
                lock.unlock()
                return
            }
            let item = pending.removeFirst()
            lock.unlock()
            process(item: item, output: output)
        }
    }

    private func process(
        item: PendingFrame,
        output: @escaping @Sendable (EncodedH264Frame) -> Void
    ) {
        let pixelBuffer = item.pixelBuffer
        let timestamp = item.timestamp
        guard timestamp.isValid, timestamp.isNumeric else { return }
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        if let last = lastVideoPTS, CMTimeCompare(timestamp, last) <= 0 {
            if CMTimeCompare(timestamp, last) < 0 {
                // Camera stream restarted: start a fresh encoder so the controller gets a new
                // sequence of SPS/PPS + IDR.
                if let fresh = try? H264Encoder(configuration: encoderConfiguration) {
                    encoder.invalidate()
                    encoder = fresh
                    lastVideoPTS = nil
                    lastKeyFramePTS = nil
                    hasRequestedInitialKeyFrame = false
                    cadenceEstimator.reset()
                    appliedExpectedFrameRate = configuration.framesPerSecond
                    framesSinceCadenceCheck = 0
                    nextOutputTarget = nil
                } else {
                    lock.unlock()
                    return
                }
            } else {
                lock.unlock()
                return
            }
        }
        let currentEncoder = encoder
        lock.unlock()

        // Drop frames above the controller-selected live rate (e.g. a 30 fps camera
        // into a 15 fps session) instead of encoding every source frame.
        let targetInterval = CMTime(seconds: 1.0 / max(configuration.framesPerSecond, 1), preferredTimescale: 90_000)
        if let target = nextOutputTarget {
            if CMTimeCompare(timestamp, target) < 0 { return }
            var next = target
            var steps = 0
            while CMTimeCompare(next, timestamp) <= 0, steps < 120 {
                next = CMTimeAdd(next, targetInterval)
                steps += 1
            }
            if steps >= 120 { next = CMTimeAdd(timestamp, targetInterval) }
            nextOutputTarget = next
        } else {
            nextOutputTarget = CMTimeAdd(timestamp, targetInterval)
        }

        // Apply an RTCP TMMBR ceiling before encoding this frame so a compounded PLI/FIR
        // refresh keyframe is produced at the newly requested bitrate (HAP 11.4.1).
        lock.lock()
        let capBeforeEncode = externalBitrateCap
        let bitRateBeforeEncode = statistics.currentBitRate
        lock.unlock()
        if let capBeforeEncode {
            let cappedTarget = min(adaptiveBitrate.currentBitRate, capBeforeEncode)
            if cappedTarget != bitRateBeforeEncode, currentEncoder.setAverageBitRate(cappedTarget) {
                lock.lock()
                statistics.currentBitRate = cappedTarget
                lock.unlock()
            }
        }

        cadenceEstimator.add(timestamp: timestamp)
        framesSinceCadenceCheck += 1
        if framesSinceCadenceCheck >= 15 {
            framesSinceCadenceCheck = 0
            if let fps = cadenceEstimator.estimatedFramesPerSecond,
               abs(fps - appliedExpectedFrameRate) >= 0.75,
               currentEncoder.setExpectedFrameRate(fps) {
                appliedExpectedFrameRate = fps
            }
        }

        let prepared: CVPixelBuffer
        if CVPixelBufferGetWidth(pixelBuffer) == configuration.width,
           CVPixelBufferGetHeight(pixelBuffer) == configuration.height {
            prepared = pixelBuffer
        } else if let scaler {
            do {
                prepared = try scaler.scale(pixelBuffer)
            } catch {
                return
            }
        } else {
            return
        }

        var forceKeyFrame = false
        lock.lock()
        if keyFrameRequested {
            keyFrameRequested = false
            forceKeyFrame = true
        }
        if !hasRequestedInitialKeyFrame {
            // VideoToolbox can buffer the first frames and return no output from the first
            // encode calls; mark the initial IDR as requested on submission so we do not turn
            // every buffered startup frame into an IDR.
            hasRequestedInitialKeyFrame = true
            forceKeyFrame = true
        } else if let lastKey = lastKeyFramePTS {
            let elapsed = CMTimeGetSeconds(CMTimeSubtract(timestamp, lastKey))
            if elapsed.isFinite, elapsed >= configuration.keyFrameIntervalDuration - 0.05 {
                forceKeyFrame = true
            }
        }
        lock.unlock()

        let encodeStarted = ProcessInfo.processInfo.systemUptime
        guard let frames = try? currentEncoder.encode(
            prepared,
            presentationTimestamp: timestamp,
            forceKeyFrame: forceKeyFrame
        ) else { return }
        let encodeDuration = ProcessInfo.processInfo.systemUptime - encodeStarted

        lock.lock()
        for frame in frames where frame.isSyncSample {
            lastKeyFramePTS = frame.presentationTimestamp
        }
        if let last = frames.last {
            lastVideoPTS = last.presentationTimestamp
        }
        statistics.encodedFrames += frames.count
        let hadOverflow = congestionFlag
        congestionFlag = false
        lock.unlock()
        for frame in frames {
            output(frame)
        }

        // Adaptive bitrate: detect sustained backlog or slow encodes, step down; ramp back up
        // after a stable period.
        let now = ProcessInfo.processInfo.systemUptime
        let queueDelay = now - item.enqueuedAt
        let nominalInterval = 1.0 / max(configuration.framesPerSecond, 1)
        let congestion = hadOverflow || queueDelay > max(0.25, nominalInterval * 5)
            || encodeDuration > max(0.12, nominalInterval * 3)
        if congestion {
            _ = adaptiveBitrate.recordCongestion(at: now)
        } else {
            _ = adaptiveBitrate.recordHealthy(at: now)
        }
        lock.lock()
        let cap = externalBitrateCap
        let currentBitRate = statistics.currentBitRate
        lock.unlock()
        let desiredBitRate = min(adaptiveBitrate.currentBitRate, cap ?? adaptiveBitrate.currentBitRate)
        if desiredBitRate != currentBitRate, currentEncoder.setAverageBitRate(desiredBitRate) {
            currentEncoder.forceKeyFrame()
            lock.lock()
            statistics.currentBitRate = desiredBitRate
            lock.unlock()
        }
    }
}
