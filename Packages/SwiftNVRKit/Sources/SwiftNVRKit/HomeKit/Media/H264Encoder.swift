import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// MARK: - Encoded frame

/// One H.264 access unit produced by `H264Encoder`.
///
/// NAL unit layout is **AVCC length-prefixed**: `data` is the concatenation of 4-byte big-endian
/// NAL unit lengths followed by the NAL unit bytes (no start codes). This is the format expected
/// in fragmented-MP4 `mdat` samples (with a 4-byte `lengthSizeMinusOne = 3` in `avcC`).
/// `nalUnits` exposes the individual raw NAL units.
///
/// For sync samples (keyframes / IDR), `nalUnits` and `data` are prefixed with the active SPS
/// and PPS when `H264EncoderConfiguration.prependParameterSetsToKeyFrames` is true (the
/// default), so every keyframe is self-contained. Non-sync samples contain only the encoded
/// VCL/SEI NAL units. The same parameter sets are also available separately in `parameterSets`.
public struct EncodedH264Frame: @unchecked Sendable {
    /// AVCC length-prefixed access unit (4-byte big-endian lengths per NAL unit).
    public let data: Data
    /// Raw NAL units in decode order, including SPS/PPS on sync samples when enabled.
    public let nalUnits: [Data]
    /// Presentation timestamp passed to `H264Encoder.encode(_:presentationTimestamp:duration:)`.
    public let presentationTimestamp: CMTime
    /// Sample duration (from VideoToolbox when valid, otherwise `1 / framesPerSecond`).
    public let duration: CMTime
    /// True for random-access (keyframe / IDR) samples. The first frame emitted by an encoder
    /// instance is always a sync sample.
    public let isSyncSample: Bool
    /// True when `nalUnits` contains both SPS and PPS NAL units.
    public let containsParameterSets: Bool
    /// Active SPS/PPS at the time this frame was emitted.
    public let parameterSets: H264ParameterSets?

    public init(
        data: Data,
        nalUnits: [Data],
        presentationTimestamp: CMTime,
        duration: CMTime,
        isSyncSample: Bool,
        containsParameterSets: Bool? = nil,
        parameterSets: H264ParameterSets? = nil
    ) {
        self.data = data
        self.nalUnits = nalUnits
        self.presentationTimestamp = presentationTimestamp
        self.duration = duration
        self.isSyncSample = isSyncSample
        if let containsParameterSets {
            self.containsParameterSets = containsParameterSets
        } else {
            let types = Set(nalUnits.compactMap { $0.first.map(Self.nalUnitType) })
            self.containsParameterSets = types.contains(7) && types.contains(8)
        }
        self.parameterSets = parameterSets
    }

    /// Alias for `isSyncSample`.
    public var isKeyframe: Bool { isSyncSample }
    /// Number of bytes in `data`.
    public var byteCount: Int { data.count }

    /// H.264 NAL unit type (lower 5 bits of the 1-byte NAL unit header).
    static func nalUnitType(_ firstByte: UInt8) -> Int {
        Int(firstByte & 0x1F)
    }
}

// MARK: - Configuration

/// H.264 profile requested from VideoToolbox.
public enum H264Profile: String, Sendable, Equatable, CaseIterable {
    /// Constrained Baseline / Baseline profile, automatic level:
    /// `kVTProfileLevel_H264_Baseline_AutoLevel`. Widest decoder compatibility.
    case baseline
    /// Main profile, automatic level: `kVTProfileLevel_H264_Main_AutoLevel`.
    case main
    /// High profile, automatic level: `kVTProfileLevel_H264_High_AutoLevel`. Default; classic
    /// HomeKit Secure Video H.264 recordings use High profile at 1080p.
    case high

    var vtValue: CFString {
        switch self {
        case .baseline: kVTProfileLevel_H264_Baseline_AutoLevel
        case .main: kVTProfileLevel_H264_Main_AutoLevel
        case .high: kVTProfileLevel_H264_High_AutoLevel
        }
    }
}

/// Configuration for `H264Encoder`.
///
/// Defaults target low-latency HomeKit Secure Video recording: real-time encoding with no frame
/// reordering (no B-frames, so decode order equals presentation order), H.264 High profile at
/// automatic level, a 2 second keyframe interval and hardware encoding when available.
public struct H264EncoderConfiguration: Sendable, Equatable {
    /// Encoded width in pixels. Must be even and at least 16.
    public var width: Int
    /// Encoded height in pixels. Must be even and at least 16.
    public var height: Int
    /// Expected capture frame rate in frames per second (0 < fps <= 240).
    public var framesPerSecond: Double
    /// Average target bit rate in bits per second (VideoToolbox `AverageBitRate`).
    public var averageBitRate: Int
    /// Optional hard maximum number of frames between keyframes. When nil it is derived from
    /// `framesPerSecond * keyFrameIntervalDuration` (for example 60 frames at 30 fps / 2 s).
    public var keyFrameInterval: Int?
    /// Maximum keyframe interval in seconds (`MaxKeyFrameIntervalDuration`). Default 2.0.
    public var keyFrameIntervalDuration: TimeInterval
    public var profile: H264Profile
    /// Request a hardware H.264 encoder (`EnableHardwareAcceleratedVideoEncoder`). When false, or
    /// when no hardware encoder exists and `requireHardwareAcceleration` is false, VideoToolbox
    /// chooses its default (possibly software) encoder.
    public var preferHardwareAcceleration: Bool
    /// Require a hardware H.264 encoder (`RequireHardwareAcceleratedVideoEncoder`); session
    /// creation fails when no hardware encoder is available.
    public var requireHardwareAcceleration: Bool
    /// Prepend SPS/PPS NAL units to every sync sample (default true) so keyframes are
    /// self-contained outside the out-of-band `avcC` record.
    public var prependParameterSetsToKeyFrames: Bool
    /// Hint VideoToolbox to prioritize encoding speed over quality (best effort).
    public var prioritizeEncodingSpeedOverQuality: Bool

    public init(
        width: Int,
        height: Int,
        framesPerSecond: Double = 30,
        averageBitRate: Int = 2_000_000,
        keyFrameInterval: Int? = nil,
        keyFrameIntervalDuration: TimeInterval = 2.0,
        profile: H264Profile = .high,
        preferHardwareAcceleration: Bool = true,
        requireHardwareAcceleration: Bool = false,
        prependParameterSetsToKeyFrames: Bool = true,
        prioritizeEncodingSpeedOverQuality: Bool = true
    ) {
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.averageBitRate = averageBitRate
        self.keyFrameInterval = keyFrameInterval
        self.keyFrameIntervalDuration = keyFrameIntervalDuration
        self.profile = profile
        self.preferHardwareAcceleration = preferHardwareAcceleration
        self.requireHardwareAcceleration = requireHardwareAcceleration
        self.prependParameterSetsToKeyFrames = prependParameterSetsToKeyFrames
        self.prioritizeEncodingSpeedOverQuality = prioritizeEncodingSpeedOverQuality
    }

    /// `keyFrameInterval` when set, otherwise `round(framesPerSecond * keyFrameIntervalDuration)`.
    public var resolvedKeyFrameInterval: Int {
        keyFrameInterval ?? max(1, Int((framesPerSecond * keyFrameIntervalDuration).rounded()))
    }

    /// Nominal frame duration at `framesPerSecond` on a 90 kHz timescale.
    public var frameDuration: CMTime {
        CMTime(seconds: 1.0 / framesPerSecond, preferredTimescale: 90_000)
    }

    /// Human-readable validation error, or nil when the configuration is usable.
    public var validationError: String? {
        guard width >= 16, height >= 16, width <= 8_192, height <= 8_192 else {
            return "width and height must be between 16 and 8192 pixels"
        }
        guard width % 2 == 0, height % 2 == 0 else {
            return "width and height must be even for 4:2:0 H.264 encoding"
        }
        guard framesPerSecond.isFinite, framesPerSecond > 0, framesPerSecond <= 240 else {
            return "framesPerSecond must be greater than 0 and at most 240"
        }
        guard averageBitRate > 0, averageBitRate <= 200_000_000 else {
            return "averageBitRate must be between 1 and 200,000,000 bits per second"
        }
        guard keyFrameIntervalDuration.isFinite, keyFrameIntervalDuration > 0 else {
            return "keyFrameIntervalDuration must be greater than 0 seconds"
        }
        if let keyFrameInterval, keyFrameInterval < 1 {
            return "keyFrameInterval must be at least 1 frame"
        }
        return nil
    }
}

// MARK: - Errors

public enum H264EncoderError: Error, LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case sessionCreationFailed(OSStatus)
    case propertyNotSupported(String, OSStatus)
    case parameterSetExtractionFailed(OSStatus)
    case incompleteParameterSets
    case missingParameterSets
    case unsupportedPixelBufferFormat(OSType)
    case pixelBufferDimensionMismatch(expectedWidth: Int, expectedHeight: Int, actualWidth: Int, actualHeight: Int)
    case invalidTimestamp
    case invalidDuration
    case malformedEncodedData
    case encodeFailed(OSStatus)
    case encoderInvalidated

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            "Invalid H.264 encoder configuration: \(message)."
        case .sessionCreationFailed(let status):
            "Could not create the H.264 compression session (VideoToolbox status \(status))."
        case .propertyNotSupported(let key, let status):
            "VideoToolbox rejected H.264 encoder property \(key) (status \(status))."
        case .parameterSetExtractionFailed(let status):
            "Could not read H.264 parameter sets from the format description (status \(status))."
        case .incompleteParameterSets:
            "The H.264 format description does not contain both SPS and PPS parameter sets."
        case .missingParameterSets:
            "A sync H.264 frame was produced before parameter sets were available."
        case .unsupportedPixelBufferFormat(let format):
            "Unsupported pixel buffer format \(format); use 32BGRA, 420f or 420v."
        case .pixelBufferDimensionMismatch(let expectedWidth, let expectedHeight, let actualWidth, let actualHeight):
            "Pixel buffer is \(actualWidth)x\(actualHeight) but the encoder is configured for \(expectedWidth)x\(expectedHeight)."
        case .invalidTimestamp:
            "Presentation timestamp and duration must be valid and numeric."
        case .invalidDuration:
            "Frame duration must be a valid, positive time."
        case .malformedEncodedData:
            "VideoToolbox returned encoded data that is not valid length-prefixed NAL units."
        case .encodeFailed(let status):
            "H.264 encoding failed (VideoToolbox status \(status))."
        case .encoderInvalidated:
            "The H.264 encoder has been invalidated."
        }
    }
}

// MARK: - Encoder

/// Thread-safe VideoToolbox H.264 encoder for classic HomeKit Secure Video recording.
///
/// Accepts decoded `CVPixelBuffer` frames in 32BGRA, 420f (full-range NV12) or 420v (video-range
/// NV12) format whose dimensions match the configuration, and emits `EncodedH264Frame` values
/// with AVCC length-prefixed NAL units, the original presentation timestamp and sync-sample
/// flags. All pixel formats are handed to `VTCompressionSession` unchanged; VideoToolbox
/// converts 32BGRA and accepts both NV12 variants for the H.264 encoder.
///
/// Behaviour:
/// - The first frame of a session (including the first frame after `flush()`) is always forced
///   to be a keyframe, and keyframes are forced every `resolvedKeyFrameInterval` frames or
///   `keyFrameIntervalDuration` seconds, whichever comes first.
/// - `forceKeyFrame()` requests a keyframe for the next `encode` call.
/// - `flush()` drains all pending frames at end of stream (`VTCompressionSessionCompleteFrames`)
///   and leaves the encoder reusable; the next frame will be a keyframe. `invalidate()` tears
///   down the session.
/// - Output is collected through a lock-protected queue, so output callbacks delivered
///   asynchronously are returned by the next `encode` or `flush` call.
///
/// `@unchecked Sendable`: all session access is serialized by an internal lock, and output
/// callbacks only touch a separate thread-safe queue.
public final class H264Encoder: @unchecked Sendable {
    public let configuration: H264EncoderConfiguration
    /// True when VideoToolbox reports that the created session uses a hardware encoder.
    public let isHardwareAccelerated: Bool

    private let lock = NSLock()
    private let outputQueue = H264OutputQueue()
    private var session: VTCompressionSession?
    private var invalidated = false
    private var needsForcedKeyFrame = true
    private var activeParameterSets: H264ParameterSets?
    private var parameterSetsFormatDescription: CMVideoFormatDescription?
    private var framesSubmitted = 0
    private var framesEmitted = 0
    private var currentExpectedFrameRate: Double
    private var currentAverageBitRate: Int

    // MARK: Init

    public init(configuration: H264EncoderConfiguration) throws {
        if let error = configuration.validationError {
            throw H264EncoderError.invalidConfiguration(error)
        }
        let created = try Self.makeSession(configuration: configuration)
        self.configuration = configuration
        self.session = created.session
        self.isHardwareAccelerated = created.isHardwareAccelerated
        self.currentExpectedFrameRate = configuration.framesPerSecond
        self.currentAverageBitRate = configuration.averageBitRate
        _ = VTCompressionSessionPrepareToEncodeFrames(created.session)
    }

    deinit {
        invalidate()
    }

    // MARK: Capabilities

    /// Whether VideoToolbox can create an H.264 compression session for `width` x `height` on
    /// this Mac (hardware preferred, software fallback allowed).
    public static func isH264EncodingAvailable(width: Int = 1920, height: Int = 1080) -> Bool {
        let configuration = H264EncoderConfiguration(width: width, height: height)
        guard let created = try? makeSession(configuration: configuration) else { return false }
        VTCompressionSessionInvalidate(created.session)
        return true
    }

    /// Whether VideoToolbox can create a hardware-accelerated H.264 compression session for
    /// `width` x `height` on this Mac.
    public static func isHardwareH264EncodingAvailable(width: Int = 1920, height: Int = 1080) -> Bool {
        var configuration = H264EncoderConfiguration(width: width, height: height)
        configuration.requireHardwareAcceleration = true
        guard let created = try? makeSession(configuration: configuration) else { return false }
        VTCompressionSessionInvalidate(created.session)
        return created.isHardwareAccelerated
    }

    // MARK: State

    /// Active H.264 parameter sets (SPS/PPS), available after the first frame with a format
    /// description has been emitted.
    public var parameterSets: H264ParameterSets? {
        lock.lock()
        defer { lock.unlock() }
        return activeParameterSets
    }

    /// True after `invalidate()` has been called.
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    /// Expected frame rate currently configured on the VideoToolbox session. Starts at
    /// `configuration.framesPerSecond` and can follow the camera's actual cadence via
    /// ``setExpectedFrameRate(_:)``.
    public var expectedFrameRate: Double {
        lock.lock()
        defer { lock.unlock() }
        return currentExpectedFrameRate
    }

    /// Average bitrate currently configured on the VideoToolbox session.
    public var activeAverageBitRate: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentAverageBitRate
    }

    /// Adjusts the encoder's expected frame rate at runtime. Used when a camera's actual cadence
    /// differs from the profile/controller-selected frame rate. Returns true when applied.
    @discardableResult
    public func setExpectedFrameRate(_ framesPerSecond: Double) -> Bool {
        guard framesPerSecond.isFinite, framesPerSecond > 0, framesPerSecond <= 240 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, let session else { return false }
        guard abs(framesPerSecond - currentExpectedFrameRate) >= 0.01 else { return true }
        let status = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ExpectedFrameRate,
            value: NSNumber(value: framesPerSecond)
        )
        guard status == noErr else { return false }
        currentExpectedFrameRate = framesPerSecond
        return true
    }

    /// Adjusts the average bitrate and matching data-rate ceiling at runtime (adaptive live view).
    /// Returns true when the session accepted the new settings.
    @discardableResult
    public func setAverageBitRate(_ bitRate: Int) -> Bool {
        guard bitRate > 0, bitRate <= 200_000_000 else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, let session else { return false }
        guard bitRate != currentAverageBitRate else { return true }
        let averageStatus = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: NSNumber(value: Int32(clamping: bitRate))
        )
        guard averageStatus == noErr else { return false }
        let bytesPerSecond = max(1, bitRate * 2 / 8)
        let rateLimits: [NSNumber] = [NSNumber(value: bytesPerSecond), NSNumber(value: 1.0)]
        _ = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: rateLimits as CFArray
        )
        currentAverageBitRate = bitRate
        return true
    }

    /// Number of frames accepted by `encode` and number of frames emitted so far.
    public var frameCounts: (submitted: Int, emitted: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (framesSubmitted, framesEmitted)
    }

    // MARK: Encoding

    /// Encodes one decoded pixel buffer.
    ///
    /// - Parameters:
    ///   - pixelBuffer: 32BGRA, 420f or 420v buffer matching the configured dimensions.
    ///   - presentationTimestamp: Presentation timestamp stored on the output frame unchanged.
    ///   - duration: Sample duration; defaults to `configuration.frameDuration`.
    ///   - forceKeyFrame: Force this frame to be a sync sample (IDR).
    /// - Returns: Zero or more encoded frames. VideoToolbox may buffer a few frames internally,
    ///   so `encode` can return zero, one or several frames; call `flush()` at end of stream to
    ///   drain everything. Frames are always returned in submission (presentation) order.
    @discardableResult
    public func encode(
        _ pixelBuffer: CVPixelBuffer,
        presentationTimestamp: CMTime,
        duration: CMTime? = nil,
        forceKeyFrame: Bool = false
    ) throws -> [EncodedH264Frame] {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, let session else {
            throw H264EncoderError.encoderInvalidated
        }
        guard presentationTimestamp.isValid, presentationTimestamp.isNumeric else {
            throw H264EncoderError.invalidTimestamp
        }
        let frameDuration = duration ?? CMTime(
            seconds: 1.0 / max(currentExpectedFrameRate, 1),
            preferredTimescale: 90_000
        )
        guard frameDuration.isValid, frameDuration.isNumeric, CMTimeCompare(frameDuration, .zero) > 0 else {
            throw H264EncoderError.invalidDuration
        }

        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard Self.supportedPixelFormats.contains(format) else {
            throw H264EncoderError.unsupportedPixelBufferFormat(format)
        }
        let actualWidth = CVPixelBufferGetWidth(pixelBuffer)
        let actualHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard actualWidth == configuration.width, actualHeight == configuration.height else {
            throw H264EncoderError.pixelBufferDimensionMismatch(
                expectedWidth: configuration.width,
                expectedHeight: configuration.height,
                actualWidth: actualWidth,
                actualHeight: actualHeight
            )
        }

        let shouldForceKeyFrame = forceKeyFrame || needsForcedKeyFrame
        let frameProperties: CFDictionary? = shouldForceKeyFrame
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue as Any] as CFDictionary
            : nil

        let queue = outputQueue
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimestamp,
            duration: frameDuration,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            queue.append(status: status, sampleBuffer: sampleBuffer)
        }
        guard status == noErr else {
            throw H264EncoderError.encodeFailed(status)
        }
        framesSubmitted += 1
        needsForcedKeyFrame = false
        return try drainOutputLocked()
    }

    /// Requests a keyframe for the next `encode` call. Ignored once the encoder is invalidated.
    public func forceKeyFrame() {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, session != nil else { return }
        needsForcedKeyFrame = true
    }

    /// Drains all pending frames at end of stream.
    ///
    /// Calls `VTCompressionSessionCompleteFrames` and returns every output frame not yet
    /// returned by `encode`. The encoder remains usable; the next encoded frame is forced to be
    /// a keyframe. Returns an empty array for an invalidated encoder.
    public func flush() throws -> [EncodedH264Frame] {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, let session else { return [] }
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard status == noErr else {
            throw H264EncoderError.encodeFailed(status)
        }
        needsForcedKeyFrame = true
        return try drainOutputLocked()
    }

    /// Tears down the compression session. Idempotent; `encode` throws
    /// `H264EncoderError.encoderInvalidated` afterwards.
    public func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return }
        invalidated = true
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        needsForcedKeyFrame = true
        _ = outputQueue.takeAll() // release any buffered sample buffers
    }

    // MARK: Session setup

    private static let supportedPixelFormats: Set<OSType> = [
        kCVPixelFormatType_32BGRA,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ]

    private static func makeSession(
        configuration: H264EncoderConfiguration
    ) throws -> (session: VTCompressionSession, isHardwareAccelerated: Bool) {
        var session: VTCompressionSession?
        var creationStatus: OSStatus = noErr

        if configuration.preferHardwareAcceleration || configuration.requireHardwareAcceleration {
            var specification: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
            ]
            if configuration.requireHardwareAcceleration {
                specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = kCFBooleanTrue as Any
            }
            creationStatus = createSession(
                configuration: configuration,
                specification: specification as CFDictionary,
                session: &session
            )
        }

        if session == nil, !configuration.requireHardwareAcceleration {
            // Software/default encoder fallback (also used when hardware preference is off).
            creationStatus = createSession(configuration: configuration, specification: nil, session: &session)
        }

        guard creationStatus == noErr, let session else {
            throw H264EncoderError.sessionCreationFailed(creationStatus)
        }

        let required: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, configuration.profile.vtValue),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: configuration.framesPerSecond)),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: Int32(clamping: configuration.averageBitRate))),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Int32(clamping: configuration.resolvedKeyFrameInterval))),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: configuration.keyFrameIntervalDuration)),
        ]
        for (key, value) in required {
            let status = VTSessionSetProperty(session, key: key, value: value)
            guard status == noErr else {
                VTCompressionSessionInvalidate(session)
                throw H264EncoderError.propertyNotSupported(key as String, status)
            }
        }

        // Low-latency hint and a hard rate ceiling are best effort: not every encoder supports
        // them, and the required properties above already guarantee real-time, reorder-free output.
        if configuration.prioritizeEncodingSpeedOverQuality {
            _ = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                value: kCFBooleanTrue
            )
        }
        let bytesPerSecond = max(1, configuration.averageBitRate * 2 / 8)
        let rateLimits: [NSNumber] = [NSNumber(value: bytesPerSecond), NSNumber(value: 1.0)]
        _ = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: rateLimits as CFArray
        )

        return (session, isHardwareAccelerated(session))
    }

    private static func createSession(
        configuration: H264EncoderConfiguration,
        specification: CFDictionary?,
        session: inout VTCompressionSession?
    ) -> OSStatus {
        VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(configuration.width),
            height: Int32(configuration.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
    }

    private static func isHardwareAccelerated(_ session: VTCompressionSession) -> Bool {
        var value: Unmanaged<CFTypeRef>?
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            VTSessionCopyProperty(
                session,
                key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                allocator: kCFAllocatorDefault,
                valueOut: UnsafeMutableRawPointer(pointer)
            )
        }
        guard status == noErr, let value else { return false }
        let object = value.takeRetainedValue()
        if let number = object as? NSNumber { return number.boolValue }
        if let flag = object as? Bool { return flag }
        return false
    }

    // MARK: Output processing

    private func drainOutputLocked() throws -> [EncodedH264Frame] {
        let output = outputQueue.takeAll()
        var frames: [EncodedH264Frame] = []
        frames.reserveCapacity(output.buffers.count)
        var firstError: OSStatus?
        for sampleBuffer in output.buffers {
            frames.append(try makeFrameLocked(from: sampleBuffer))
        }
        for status in output.errors where firstError == nil {
            firstError = status
        }
        framesEmitted += frames.count
        if let firstError {
            throw H264EncoderError.encodeFailed(firstError)
        }
        return frames
    }

    private func makeFrameLocked(from sampleBuffer: CMSampleBuffer) throws -> EncodedH264Frame {
        // Parameter sets: prefer the sample buffer's format description; fall back to cached
        // sets from a previous frame when the output carries none. The format description
        // normally stays identical for the whole session, so only re-extract SPS/PPS when it
        // actually changes instead of copying them out of CoreMedia on every frame.
        if let sourceFormat = CMSampleBufferGetFormatDescription(sampleBuffer),
           parameterSetsFormatDescription.map({ !CFEqual($0, sourceFormat) }) ?? true,
           let extracted = try? Self.parameterSets(from: sourceFormat) {
            activeParameterSets = extracted
            parameterSetsFormatDescription = sourceFormat
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw H264EncoderError.malformedEncodedData
        }
        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else {
            throw H264EncoderError.malformedEncodedData
        }
        var data = Data(count: length)
        let copyStatus: OSStatus = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw H264EncoderError.encodeFailed(copyStatus)
        }

        let parsed = try Self.parseNALUnitsWithFormat(from: data)
        var nalUnits = parsed.nalUnits
        guard !nalUnits.isEmpty else {
            throw H264EncoderError.malformedEncodedData
        }

        let isSyncSample = Self.isSyncSample(sampleBuffer, nalUnits: nalUnits)
        let presentTypes = Set(nalUnits.compactMap { $0.first.map(EncodedH264Frame.nalUnitType) })
        var containsParameterSets = presentTypes.contains(7) && presentTypes.contains(8)
        // VideoToolbox normally emits AVCC length-prefixed output already. Keep that buffer as
        // the sample data (the NAL units are views into it) instead of re-framing every frame;
        // only rebuild when parameter sets are prepended or the input was Annex-B.
        var avccData = parsed.isLengthPrefixed ? data : MP4NALUnits.lengthPrefixedData(from: nalUnits)

        if isSyncSample, configuration.prependParameterSetsToKeyFrames {
            guard let sets = activeParameterSets else {
                throw H264EncoderError.missingParameterSets
            }
            let hasAllParameterSets = presentTypes.isSuperset(of: [7, 8])
            if !hasAllParameterSets {
                // Always emit SPS then PPS at the front of a keyframe, dropping any partial or
                // duplicate in-band parameter sets from the encoder output.
                nalUnits = sets.sps + sets.pps + nalUnits.filter { nal in
                    guard let first = nal.first else { return true }
                    let type = EncodedH264Frame.nalUnitType(first)
                    return type != 7 && type != 8
                }
                containsParameterSets = true
                avccData = MP4NALUnits.lengthPrefixedData(from: nalUnits)
            }
        }

        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard timestamp.isValid, timestamp.isNumeric else {
            throw H264EncoderError.invalidTimestamp
        }
        let outputDuration = CMSampleBufferGetDuration(sampleBuffer)
        let duration: CMTime
        if outputDuration.isValid, outputDuration.isNumeric, CMTimeCompare(outputDuration, .zero) > 0 {
            duration = outputDuration
        } else {
            duration = configuration.frameDuration
        }

        return EncodedH264Frame(
            data: avccData,
            nalUnits: nalUnits,
            presentationTimestamp: timestamp,
            duration: duration,
            isSyncSample: isSyncSample,
            containsParameterSets: containsParameterSets,
            parameterSets: activeParameterSets
        )
    }

    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer, nalUnits: [Data]) -> Bool {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            if let number = first[kCMSampleAttachmentKey_NotSync] as? NSNumber {
                return !number.boolValue
            }
            if let flag = first[kCMSampleAttachmentKey_NotSync] as? Bool {
                return !flag
            }
        }
        // Fallback: an IDR picture carries NAL unit type 5.
        return nalUnits.contains { nal in
            guard let first = nal.first else { return false }
            return EncodedH264Frame.nalUnitType(first) == 5
        }
    }

    /// Extracts SPS and PPS from a CoreMedia/VideoToolbox H.264 format description.
    static func parameterSets(from formatDescription: CMVideoFormatDescription) throws -> H264ParameterSets {
        var count = 0
        let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        )
        guard countStatus == noErr, count > 0 else {
            throw H264EncoderError.parameterSetExtractionFailed(countStatus)
        }

        var sps: [Data] = []
        var pps: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else {
                throw H264EncoderError.parameterSetExtractionFailed(status)
            }
            let data = Data(bytes: pointer, count: size)
            guard let first = data.first else { continue }
            switch EncodedH264Frame.nalUnitType(first) {
            case 7: sps.append(data)
            case 8: pps.append(data)
            default: break
            }
        }
        guard !sps.isEmpty, !pps.isEmpty else {
            throw H264EncoderError.incompleteParameterSets
        }
        let sets = H264ParameterSets(sps: sps, pps: pps)
        guard sets.isValid else {
            throw H264EncoderError.incompleteParameterSets
        }
        return sets
    }

    /// Parses VideoToolbox output into NAL units. Length-prefixed (4-byte AVCC) output is the
    /// normal case; Annex-B start codes are also accepted defensively.
    ///
    /// AVCC is tried first: a first NAL unit whose length is 256...511 bytes (0x0000_01xx) has a
    /// big-endian length prefix that begins with `00 00 01`, which must not be mistaken for an
    /// Annex-B start code. The AVCC layout is accepted only when it consumes the buffer exactly
    /// and every unit has a plausible H.264 NAL header; otherwise the data is parsed as Annex-B.
    static func parseNALUnits(from data: Data) throws -> [Data] {
        try parseNALUnitsWithFormat(from: data).nalUnits
    }

    /// Parses encoder output and reports whether the source bytes were already in AVCC
    /// length-prefixed layout (so the caller can keep them without a re-framing copy).
    static func parseNALUnitsWithFormat(from data: Data) throws -> (nalUnits: [Data], isLengthPrefixed: Bool) {
        guard !data.isEmpty else { return ([], true) }

        if let units = parseLengthPrefixedNALUnits(data), !units.isEmpty {
            if units.allSatisfy(looksLikeH264NALUnit) {
                return (units, true)
            }
            let bytes = [UInt8](data)
            if let annexB = annexBNALUnits(bytes) {
                return (annexB, false)
            }
            return (units, true)
        }

        let bytes = [UInt8](data)
        if let annexB = annexBNALUnits(bytes) {
            return (annexB, false)
        }
        throw H264EncoderError.malformedEncodedData
    }

    private static func annexBNALUnits(_ bytes: [UInt8]) -> [Data]? {
        if bytes.count >= 3, bytes[0] == 0, bytes[1] == 0, bytes[2] == 1 {
            let units = MP4NALUnits.splitAnnexB(bytes)
            if !units.isEmpty { return units }
        }
        if bytes.count >= 4, bytes[0] == 0, bytes[1] == 0, bytes[2] == 0, bytes[3] == 1 {
            let units = MP4NALUnits.splitAnnexB(bytes)
            if !units.isEmpty { return units }
        }
        return nil
    }

    /// Splits 4-byte big-endian length-prefixed (AVCC) sample data into NAL unit slices that
    /// share the sample's storage (no per-NAL copy). Returns nil when the data is malformed.
    private static func parseLengthPrefixedNALUnits(_ data: Data) -> [Data]? {
        var units: [Data] = []
        var offset = data.startIndex
        let end = data.endIndex
        while offset + 4 <= end {
            let length = Int(data[offset]) << 24
                | Int(data[offset + 1]) << 16
                | Int(data[offset + 2]) << 8
                | Int(data[offset + 3])
            let start = offset + 4
            guard length > 0, length <= end - start else { return nil }
            units.append(data[start..<(start + length)])
            offset = start + length
        }
        guard offset == end else { return nil }
        return units
    }

    /// H.264 NAL unit header sanity check: one-byte header with `forbidden_zero_bit == 0` and a
    /// non-zero, non-prefix NAL unit type (1...23).
    private static func looksLikeH264NALUnit(_ unit: Data) -> Bool {
        guard let first = unit.first else { return false }
        let forbiddenZeroBit = first & 0x80
        let type = EncodedH264Frame.nalUnitType(first)
        return forbiddenZeroBit == 0 && (1...23).contains(type)
    }
}

// MARK: - Output queue

/// Thread-safe hand-off for frames delivered by VideoToolbox output callbacks, which may run
/// asynchronously on another thread.
private final class H264OutputQueue: @unchecked Sendable {
    struct Output {
        var buffers: [CMSampleBuffer] = []
        var errors: [OSStatus] = []
    }

    private let lock = NSLock()
    private var buffers: [CMSampleBuffer] = []
    private var errors: [OSStatus] = []

    func append(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        lock.lock()
        defer { lock.unlock() }
        if status != noErr {
            errors.append(status)
        } else if let sampleBuffer {
            buffers.append(sampleBuffer)
        }
        // status == noErr with no sample buffer means the encoder dropped the frame; nothing to
        // return and nothing to report.
    }

    func takeAll() -> Output {
        lock.lock()
        defer { lock.unlock() }
        let output = Output(buffers: buffers, errors: errors)
        buffers.removeAll(keepingCapacity: true)
        errors.removeAll(keepingCapacity: true)
        return output
    }
}
