import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// MARK: - Encoded frame

/// One HEVC access unit produced by `HEVCEncoder`.
///
/// NAL units are stored raw: no start codes and no length prefixes. For sync samples
/// (keyframes / IDR), `nalUnits` is prefixed with the active VPS, SPS and PPS when
/// `HEVCEncoderConfiguration.prependParameterSetsToKeyFrames` is true (the default), so
/// every keyframe is self-contained. Non-sync samples contain only the encoded VCL/SEI
/// NAL units. The same parameter sets are also available separately in `parameterSets`.
///
/// `lengthPrefixedData` (alias: `data`) is the HVCC length-prefixed form — a
/// concatenation of 4-byte big-endian NAL unit lengths followed by the NAL unit bytes —
/// as expected in fragmented-MP4 `mdat` samples with a 4-byte `lengthSizeMinusOne = 3`
/// in `hvcC` (see `MP4NALUnits.lengthPrefixedData(from:)`).
public struct EncodedHEVCFrame: Sendable {
    /// Raw NAL units in decode order, including VPS/SPS/PPS on sync samples when enabled.
    public let nalUnits: [Data]
    /// Presentation timestamp passed to `HEVCEncoder.encode(_:presentationTimestamp:duration:)`.
    public let presentationTimeStamp: CMTime
    /// Sample duration (from VideoToolbox when valid, otherwise `1 / framesPerSecond`).
    public let duration: CMTime
    /// True for random-access (keyframe / IDR) samples. The first frame emitted by an
    /// encoder instance is always a sync sample.
    public let isKeyframe: Bool
    /// True when `nalUnits` contains VPS, SPS and PPS NAL units (types 32, 33 and 34).
    public let containsParameterSets: Bool
    /// Active VPS/SPS/PPS at the time this frame was emitted.
    public let parameterSets: HEVCParameterSets?

    public init(
        nalUnits: [Data],
        presentationTimeStamp: CMTime,
        duration: CMTime,
        isKeyframe: Bool,
        containsParameterSets: Bool? = nil,
        parameterSets: HEVCParameterSets? = nil
    ) {
        self.nalUnits = nalUnits
        self.presentationTimeStamp = presentationTimeStamp
        self.duration = duration
        self.isKeyframe = isKeyframe
        if let containsParameterSets {
            self.containsParameterSets = containsParameterSets
        } else {
            let types = Set(nalUnits.compactMap { $0.first.map(Self.nalUnitType) })
            self.containsParameterSets = types.contains(32) && types.contains(33) && types.contains(34)
        }
        self.parameterSets = parameterSets
    }

    /// Alias for `presentationTimeStamp` (mirrors `EncodedH264Frame.presentationTimestamp`).
    public var presentationTimestamp: CMTime { presentationTimeStamp }
    /// Alias for `isKeyframe` (mirrors `EncodedH264Frame.isSyncSample`).
    public var isSyncSample: Bool { isKeyframe }

    /// HVCC length-prefixed access unit (4-byte big-endian lengths per NAL unit).
    public var lengthPrefixedData: Data {
        MP4NALUnits.lengthPrefixedData(from: nalUnits)
    }

    /// Alias for `lengthPrefixedData` (mirrors `EncodedH264Frame.data`).
    public var data: Data { lengthPrefixedData }

    /// Number of bytes in `lengthPrefixedData`.
    public var byteCount: Int { lengthPrefixedData.count }

    /// HEVC NAL unit type (6 bits: `(firstByte >> 1) & 0x3F`) of a 2-byte NAL unit header.
    /// VPS = 32, SPS = 33, PPS = 34, IDR_W_RADL = 19, IDR_N_LP = 20.
    static func nalUnitType(_ firstByte: UInt8) -> Int {
        Int((firstByte >> 1) & 0x3F)
    }

    /// True for VPS (32), SPS (33) and PPS (34).
    static func isParameterSetType(_ type: Int) -> Bool {
        type == 32 || type == 33 || type == 34
    }

    /// True for IDR_W_RADL (19) and IDR_N_LP (20).
    static func isIDRType(_ type: Int) -> Bool {
        type == 19 || type == 20
    }
}

// MARK: - Configuration

/// HEVC profile requested from VideoToolbox.
public enum HEVCProfile: String, Sendable, Equatable, CaseIterable {
    /// Main profile, automatic level: `kVTProfileLevel_HEVC_Main_AutoLevel`. Default.
    case main
    /// Main 10 profile, automatic level: `kVTProfileLevel_HEVC_Main10_AutoLevel`.
    case main10
    /// Main 4:2:2 10 profile, automatic level: `kVTProfileLevel_HEVC_Main42210_AutoLevel`.
    case main42210

    var vtValue: CFString {
        switch self {
        case .main: kVTProfileLevel_HEVC_Main_AutoLevel
        case .main10: kVTProfileLevel_HEVC_Main10_AutoLevel
        case .main42210: kVTProfileLevel_HEVC_Main42210_AutoLevel
        }
    }
}

/// Configuration for `HEVCEncoder`.
///
/// Defaults target the same low-latency behaviour as `H264EncoderConfiguration`: real-time
/// encoding with no frame reordering (no B-frames, so decode order equals presentation
/// order), HEVC Main profile at automatic level, a 2 second keyframe interval and hardware
/// encoding when available.
///
/// `HEVCEncoder` is a transcode fallback only: it is used for tiers a camera does not
/// natively offer. Prefer pass-through of the camera's native HEVC when available.
public struct HEVCEncoderConfiguration: Sendable, Equatable {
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
    public var profile: HEVCProfile
    /// Request a hardware HEVC encoder (`EnableHardwareAcceleratedVideoEncoder`). When false, or
    /// when no hardware encoder exists and `requireHardwareAcceleration` is false, VideoToolbox
    /// chooses its default (possibly software) encoder.
    public var preferHardwareAcceleration: Bool
    /// Require a hardware HEVC encoder (`RequireHardwareAcceleratedVideoEncoder`); session
    /// creation fails when no hardware encoder is available.
    public var requireHardwareAcceleration: Bool
    /// Prepend VPS/SPS/PPS NAL units to every sync sample (default true) so keyframes are
    /// self-contained outside the out-of-band `hvcC` record.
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
        profile: HEVCProfile = .main,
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
            return "width and height must be even for 4:2:0 HEVC encoding"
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

public enum HEVCEncoderError: Error, LocalizedError, Sendable, Equatable {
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
            "Invalid HEVC encoder configuration: \(message)."
        case .sessionCreationFailed(let status):
            "Could not create the HEVC compression session (VideoToolbox status \(status))."
        case .propertyNotSupported(let key, let status):
            "VideoToolbox rejected HEVC encoder property \(key) (status \(status))."
        case .parameterSetExtractionFailed(let status):
            "Could not read HEVC parameter sets from the format description (status \(status))."
        case .incompleteParameterSets:
            "The HEVC format description does not contain VPS, SPS and PPS parameter sets."
        case .missingParameterSets:
            "A sync HEVC frame was produced before parameter sets were available."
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
            "HEVC encoding failed (VideoToolbox status \(status))."
        case .encoderInvalidated:
            "The HEVC encoder has been invalidated."
        }
    }
}

// MARK: - Encoder

/// Thread-safe VideoToolbox HEVC encoder, mirroring `H264Encoder`.
///
/// Accepts decoded `CVPixelBuffer` frames in 32BGRA, 420f (full-range NV12) or 420v
/// (video-range NV12) format whose dimensions match the configuration, and emits
/// `EncodedHEVCFrame` values with raw NAL units (parameter sets prepended to sync
/// samples), the original presentation timestamp and sync-sample flags. All pixel
/// formats are handed to `VTCompressionSession` unchanged; VideoToolbox converts
/// 32BGRA and accepts both NV12 variants for the HEVC encoder.
///
/// Behaviour (identical in shape to `H264Encoder`):
/// - The first frame of a session (including the first frame after `flush()`) is always
///   forced to be a keyframe, and keyframes are forced every `resolvedKeyFrameInterval`
///   frames or `keyFrameIntervalDuration` seconds, whichever comes first.
/// - `forceKeyFrame()` requests a keyframe for the next `encode` call.
/// - `flush()` drains all pending frames at end of stream
///   (`VTCompressionSessionCompleteFrames`) and leaves the encoder reusable; the next
///   frame will be a keyframe. `invalidate()` (alias: `stop()`) tears down the session.
/// - Output is collected through a lock-protected queue, so output callbacks delivered
///   asynchronously are returned by the next `encode` or `flush` call. A frame VideoToolbox
///   drops produces no output — exactly as with `H264Encoder`, `encode` returns an empty
///   array (or only previously buffered frames) rather than a placeholder.
///
/// `@unchecked Sendable`: all session access is serialized by an internal lock, and output
/// callbacks only touch a separate thread-safe queue.
public final class HEVCEncoder: @unchecked Sendable {
    public let configuration: HEVCEncoderConfiguration
    /// True when VideoToolbox reports that the created session uses a hardware encoder.
    public let isHardwareAccelerated: Bool

    private let lock = NSLock()
    private let outputQueue = HEVCOutputQueue()
    private var session: VTCompressionSession?
    private var invalidated = false
    private var needsForcedKeyFrame = true
    private var activeParameterSets: HEVCParameterSets?
    private var parameterSetsFormatDescription: CMVideoFormatDescription?
    private var framesSubmitted = 0
    private var framesEmitted = 0
    private var currentExpectedFrameRate: Double
    private var currentAverageBitRate: Int

    // MARK: Init

    public init(configuration: HEVCEncoderConfiguration) throws {
        if let error = configuration.validationError {
            throw HEVCEncoderError.invalidConfiguration(error)
        }
        let created = try Self.makeSession(configuration: configuration)
        self.configuration = configuration
        self.session = created.session
        self.isHardwareAccelerated = created.isHardwareAccelerated
        self.currentExpectedFrameRate = configuration.framesPerSecond
        self.currentAverageBitRate = configuration.averageBitRate
        _ = VTCompressionSessionPrepareToEncodeFrames(created.session)
    }

    /// Convenience initializer taking width/height, frame rate, average bit rate (bps)
    /// and keyframe interval directly.
    public convenience init(
        width: Int,
        height: Int,
        framesPerSecond: Double = 30,
        averageBitRate: Int = 2_000_000,
        keyFrameInterval: Int? = nil,
        keyFrameIntervalDuration: TimeInterval = 2.0,
        profile: HEVCProfile = .main,
        preferHardwareAcceleration: Bool = true,
        requireHardwareAcceleration: Bool = false,
        prependParameterSetsToKeyFrames: Bool = true,
        prioritizeEncodingSpeedOverQuality: Bool = true
    ) throws {
        try self.init(configuration: HEVCEncoderConfiguration(
            width: width,
            height: height,
            framesPerSecond: framesPerSecond,
            averageBitRate: averageBitRate,
            keyFrameInterval: keyFrameInterval,
            keyFrameIntervalDuration: keyFrameIntervalDuration,
            profile: profile,
            preferHardwareAcceleration: preferHardwareAcceleration,
            requireHardwareAcceleration: requireHardwareAcceleration,
            prependParameterSetsToKeyFrames: prependParameterSetsToKeyFrames,
            prioritizeEncodingSpeedOverQuality: prioritizeEncodingSpeedOverQuality
        ))
    }

    /// Convenience initializer taking the average bit rate in kbps (`bitRateKbps * 1000`
    /// bits per second) and the frame rate as `frameRate`.
    public convenience init(
        width: Int,
        height: Int,
        bitRateKbps: Int,
        frameRate: Double = 30,
        keyFrameInterval: Int? = nil,
        keyFrameIntervalDuration: TimeInterval = 2.0,
        profile: HEVCProfile = .main,
        preferHardwareAcceleration: Bool = true,
        requireHardwareAcceleration: Bool = false,
        prependParameterSetsToKeyFrames: Bool = true,
        prioritizeEncodingSpeedOverQuality: Bool = true
    ) throws {
        try self.init(
            width: width,
            height: height,
            framesPerSecond: frameRate,
            averageBitRate: bitRateKbps * 1_000,
            keyFrameInterval: keyFrameInterval,
            keyFrameIntervalDuration: keyFrameIntervalDuration,
            profile: profile,
            preferHardwareAcceleration: preferHardwareAcceleration,
            requireHardwareAcceleration: requireHardwareAcceleration,
            prependParameterSetsToKeyFrames: prependParameterSetsToKeyFrames,
            prioritizeEncodingSpeedOverQuality: prioritizeEncodingSpeedOverQuality
        )
    }

    deinit {
        invalidate()
    }

    // MARK: Capabilities

    /// Whether VideoToolbox can create an HEVC compression session for `width` x `height`
    /// on this Mac (hardware preferred, software fallback allowed).
    public static func isHEVCEncodingAvailable(width: Int = 1920, height: Int = 1080) -> Bool {
        let configuration = HEVCEncoderConfiguration(width: width, height: height)
        guard let created = try? makeSession(configuration: configuration) else { return false }
        VTCompressionSessionInvalidate(created.session)
        return true
    }

    /// Whether VideoToolbox can create a hardware-accelerated HEVC compression session for
    /// `width` x `height` on this Mac.
    public static func isHardwareHEVCEncodingAvailable(width: Int = 1920, height: Int = 1080) -> Bool {
        var configuration = HEVCEncoderConfiguration(width: width, height: height)
        configuration.requireHardwareAcceleration = true
        guard let created = try? makeSession(configuration: configuration) else { return false }
        VTCompressionSessionInvalidate(created.session)
        return created.isHardwareAccelerated
    }

    // MARK: State

    /// Active HEVC parameter sets (VPS/SPS/PPS), available after the first frame with a
    /// format description has been emitted.
    public var parameterSets: HEVCParameterSets? {
        lock.lock()
        defer { lock.unlock() }
        return activeParameterSets
    }

    /// True after `invalidate()` / `stop()` has been called.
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

    /// Adjusts the encoder's expected frame rate at runtime. Used when a camera's actual
    /// cadence differs from the profile/controller-selected frame rate. Returns true when
    /// applied.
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

    /// Adjusts the average bitrate and matching data-rate ceiling at runtime (adaptive
    /// live view). Returns true when the session accepted the new settings.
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
    ///   - duration: Sample duration; defaults to `1 / expectedFrameRate` on a 90 kHz timescale.
    ///   - forceKeyFrame: Force this frame to be a sync sample (IDR).
    /// - Returns: Zero or more encoded frames. VideoToolbox may buffer a few frames
    ///   internally, so `encode` can return zero, one or several frames; call `flush()` at
    ///   end of stream to drain everything. Frames are always returned in submission
    ///   (presentation) order. A dropped frame yields no entry, as with `H264Encoder`.
    @discardableResult
    public func encode(
        _ pixelBuffer: CVPixelBuffer,
        presentationTimestamp: CMTime,
        duration: CMTime? = nil,
        forceKeyFrame: Bool = false
    ) throws -> [EncodedHEVCFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, let session else {
            throw HEVCEncoderError.encoderInvalidated
        }
        guard presentationTimestamp.isValid, presentationTimestamp.isNumeric else {
            throw HEVCEncoderError.invalidTimestamp
        }
        let frameDuration = duration ?? CMTime(
            seconds: 1.0 / max(currentExpectedFrameRate, 1),
            preferredTimescale: 90_000
        )
        guard frameDuration.isValid, frameDuration.isNumeric, CMTimeCompare(frameDuration, .zero) > 0 else {
            throw HEVCEncoderError.invalidDuration
        }

        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard Self.supportedPixelFormats.contains(format) else {
            throw HEVCEncoderError.unsupportedPixelBufferFormat(format)
        }
        let actualWidth = CVPixelBufferGetWidth(pixelBuffer)
        let actualHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard actualWidth == configuration.width, actualHeight == configuration.height else {
            throw HEVCEncoderError.pixelBufferDimensionMismatch(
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
            throw HEVCEncoderError.encodeFailed(status)
        }
        framesSubmitted += 1
        needsForcedKeyFrame = false
        return try drainOutputLocked()
    }

    /// Alias of ``encode(_:presentationTimestamp:duration:forceKeyFrame:)`` using the
    /// `pixelBuffer:` / `timestamp:` argument labels.
    @discardableResult
    public func encode(
        pixelBuffer: CVPixelBuffer,
        timestamp: CMTime,
        duration: CMTime? = nil,
        forceKeyFrame: Bool = false
    ) throws -> [EncodedHEVCFrame] {
        try encode(pixelBuffer, presentationTimestamp: timestamp, duration: duration, forceKeyFrame: forceKeyFrame)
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
    /// returned by `encode`. The encoder remains usable; the next encoded frame is forced
    /// to be a keyframe. Returns an empty array for an invalidated encoder.
    public func flush() throws -> [EncodedHEVCFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated, let session else { return [] }
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard status == noErr else {
            throw HEVCEncoderError.encodeFailed(status)
        }
        needsForcedKeyFrame = true
        return try drainOutputLocked()
    }

    /// Tears down the compression session. Idempotent; `encode` throws
    /// `HEVCEncoderError.encoderInvalidated` afterwards.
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

    /// Alias for `invalidate()`: stops the encoder and tears down the compression
    /// session. Call `flush()` first to drain pending frames.
    public func stop() {
        invalidate()
    }

    // MARK: Session setup

    private static let supportedPixelFormats: Set<OSType> = [
        kCVPixelFormatType_32BGRA,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ]

    private static func makeSession(
        configuration: HEVCEncoderConfiguration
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
            throw HEVCEncoderError.sessionCreationFailed(creationStatus)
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
                throw HEVCEncoderError.propertyNotSupported(key as String, status)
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
        configuration: HEVCEncoderConfiguration,
        specification: CFDictionary?,
        session: inout VTCompressionSession?
    ) -> OSStatus {
        VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(configuration.width),
            height: Int32(configuration.height),
            codecType: kCMVideoCodecType_HEVC,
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

    private func drainOutputLocked() throws -> [EncodedHEVCFrame] {
        let output = outputQueue.takeAll()
        var frames: [EncodedHEVCFrame] = []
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
            throw HEVCEncoderError.encodeFailed(firstError)
        }
        return frames
    }

    private func makeFrameLocked(from sampleBuffer: CMSampleBuffer) throws -> EncodedHEVCFrame {
        // Parameter sets: prefer the sample buffer's format description; fall back to cached
        // sets from a previous frame when the output carries none. The format description
        // normally stays identical for the whole session, so only re-extract VPS/SPS/PPS
        // when it actually changes instead of copying them out of CoreMedia on every frame.
        if let sourceFormat = CMSampleBufferGetFormatDescription(sampleBuffer),
           parameterSetsFormatDescription.map({ !CFEqual($0, sourceFormat) }) ?? true,
           let extracted = try? Self.parameterSets(from: sourceFormat) {
            activeParameterSets = extracted
            parameterSetsFormatDescription = sourceFormat
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw HEVCEncoderError.malformedEncodedData
        }
        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else {
            throw HEVCEncoderError.malformedEncodedData
        }
        var data = Data(count: length)
        let copyStatus: OSStatus = data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw HEVCEncoderError.encodeFailed(copyStatus)
        }

        let parsed = try Self.parseNALUnitsWithFormat(from: data)
        var nalUnits = parsed.nalUnits
        guard !nalUnits.isEmpty else {
            throw HEVCEncoderError.malformedEncodedData
        }

        let isKeyframe = Self.isSyncSample(sampleBuffer, nalUnits: nalUnits)
        var presentTypes = Set(nalUnits.compactMap { $0.first.map(EncodedHEVCFrame.nalUnitType) })
        var containsParameterSets = presentTypes.contains(32) && presentTypes.contains(33) && presentTypes.contains(34)

        if isKeyframe, configuration.prependParameterSetsToKeyFrames {
            guard let sets = activeParameterSets else {
                throw HEVCEncoderError.missingParameterSets
            }
            let hasAllParameterSets = presentTypes.isSuperset(of: [32, 33, 34])
            if !hasAllParameterSets {
                // Always emit VPS, SPS then PPS at the front of a keyframe, dropping any
                // partial or duplicate in-band parameter sets from the encoder output.
                nalUnits = [sets.vps, sets.sps, sets.pps] + nalUnits.filter { nal in
                    guard let first = nal.first else { return true }
                    return !EncodedHEVCFrame.isParameterSetType(EncodedHEVCFrame.nalUnitType(first))
                }
                presentTypes = Set(nalUnits.compactMap { $0.first.map(EncodedHEVCFrame.nalUnitType) })
                containsParameterSets = true
            }
        }

        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard timestamp.isValid, timestamp.isNumeric else {
            throw HEVCEncoderError.invalidTimestamp
        }
        let outputDuration = CMSampleBufferGetDuration(sampleBuffer)
        let duration: CMTime
        if outputDuration.isValid, outputDuration.isNumeric, CMTimeCompare(outputDuration, .zero) > 0 {
            duration = outputDuration
        } else {
            duration = configuration.frameDuration
        }

        return EncodedHEVCFrame(
            nalUnits: nalUnits,
            presentationTimeStamp: timestamp,
            duration: duration,
            isKeyframe: isKeyframe,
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
        // Fallback: a random-access picture carries an IDR NAL unit (19 or 20).
        return nalUnits.contains { nal in
            guard let first = nal.first else { return false }
            return EncodedHEVCFrame.isIDRType(EncodedHEVCFrame.nalUnitType(first))
        }
    }

    /// Extracts VPS, SPS and PPS from a CoreMedia/VideoToolbox HEVC format description.
    static func parameterSets(from formatDescription: CMVideoFormatDescription) throws -> HEVCParameterSets {
        var count = 0
        let countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDescription,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        )
        guard countStatus == noErr, count > 0 else {
            throw HEVCEncoderError.parameterSetExtractionFailed(countStatus)
        }

        var vps: Data?
        var sps: Data?
        var pps: Data?
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else {
                throw HEVCEncoderError.parameterSetExtractionFailed(status)
            }
            let data = Data(bytes: pointer, count: size)
            guard let first = data.first else { continue }
            switch EncodedHEVCFrame.nalUnitType(first) {
            case 32 where vps == nil: vps = data
            case 33 where sps == nil: sps = data
            case 34 where pps == nil: pps = data
            default: break
            }
        }
        guard let vps, let sps, let pps else {
            throw HEVCEncoderError.incompleteParameterSets
        }
        let sets = HEVCParameterSets(vps: vps, sps: sps, pps: pps)
        guard sets.isValid else {
            throw HEVCEncoderError.incompleteParameterSets
        }
        return sets
    }

    /// Parses VideoToolbox output into NAL units. Length-prefixed (4-byte HVCC) output is
    /// the normal case; Annex-B start codes are also accepted defensively.
    ///
    /// HVCC is tried first: a first NAL unit whose length is 256...511 bytes (0x0000_01xx)
    /// has a big-endian length prefix that begins with `00 00 01`, which must not be
    /// mistaken for an Annex-B start code. The HVCC layout is accepted only when it
    /// consumes the buffer exactly and every unit has a plausible HEVC NAL header;
    /// otherwise the data is parsed as Annex-B.
    static func parseNALUnits(from data: Data) throws -> [Data] {
        try parseNALUnitsWithFormat(from: data).nalUnits
    }

    /// Parses encoder output and reports whether the source bytes were already in HVCC
    /// length-prefixed layout (so the caller can keep them without a re-framing copy).
    static func parseNALUnitsWithFormat(from data: Data) throws -> (nalUnits: [Data], isLengthPrefixed: Bool) {
        guard !data.isEmpty else { return ([], true) }

        if let units = parseLengthPrefixedNALUnits(data), !units.isEmpty {
            if units.allSatisfy(looksLikeHEVCNALUnit) {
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
        throw HEVCEncoderError.malformedEncodedData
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

    /// Splits 4-byte big-endian length-prefixed (HVCC) sample data into NAL unit slices
    /// that share the sample's storage (no per-NAL copy). Returns nil when the data is
    /// malformed.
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

    /// HEVC NAL unit header sanity check: 2-byte header with `forbidden_zero_bit == 0`
    /// (top bit of the first byte). All 6-bit NAL unit types (0...63) are structurally
    /// plausible; classification happens via `EncodedHEVCFrame.nalUnitType(_:)`.
    private static func looksLikeHEVCNALUnit(_ unit: Data) -> Bool {
        guard let first = unit.first else { return false }
        return (first & 0x80) == 0
    }
}

// MARK: - Output queue

/// Thread-safe hand-off for frames delivered by VideoToolbox output callbacks, which may
/// run asynchronously on another thread.
private final class HEVCOutputQueue: @unchecked Sendable {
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
        // status == noErr with no sample buffer means the encoder dropped the frame; nothing
        // to return and nothing to report.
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
