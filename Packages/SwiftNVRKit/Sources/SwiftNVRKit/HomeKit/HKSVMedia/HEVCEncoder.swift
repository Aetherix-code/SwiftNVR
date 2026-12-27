import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// MARK: - Parameter sets

/// HEVC decoder configuration parameter sets (VPS, SPS, PPS).
///
/// Each value is a raw NAL unit including its 2-byte HEVC NAL unit header, without a start code
/// (`00 00 01` / `00 00 00 01`) or a length prefix. NAL unit types are 32 (VPS), 33 (SPS) and
/// 34 (PPS).
public struct HEVCParameterSets: Sendable, Equatable {
    public let vps: Data
    public let sps: Data
    public let pps: Data

    public init(vps: Data, sps: Data, pps: Data) {
        self.vps = vps
        self.sps = sps
        self.pps = pps
    }

    /// Extracts VPS/SPS/PPS from a CoreMedia/VideoToolbox HEVC format description.
    public init(formatDescription: CMVideoFormatDescription) throws {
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
            switch Self.nalUnitType(first) {
            case 32: vps = data
            case 33: sps = data
            case 34: pps = data
            default: break
            }
        }
        guard let vps, let sps, let pps else {
            throw HEVCEncoderError.incompleteParameterSets
        }
        self.init(vps: vps, sps: sps, pps: pps)
    }

    /// True when all three NAL units are non-empty and carry the expected NAL unit types
    /// (VPS = 32, SPS = 33, PPS = 34).
    public var isValid: Bool {
        guard let vpsType = vps.first.map(Self.nalUnitType), vpsType == 32,
              let spsType = sps.first.map(Self.nalUnitType), spsType == 33,
              let ppsType = pps.first.map(Self.nalUnitType), ppsType == 34 else {
            return false
        }
        return true
    }

    /// All three parameter sets in VPS, SPS, PPS order.
    public var all: [Data] { [vps, sps, pps] }

    static func nalUnitType(_ firstByte: UInt8) -> Int {
        Int((firstByte >> 1) & 0x3F)
    }
}

// MARK: - Encoded frame

/// One HEVC access unit produced by `HEVCEncoder`.
///
/// NAL unit layout is **AVCC/HVCC length-prefixed**: `data` is the concatenation of 4-byte
/// big-endian NAL unit lengths followed by the NAL unit bytes (no start codes). This is the
/// format expected in fragmented-MP4 `mdat` samples (with a 4-byte `lengthSizeMinusOne = 3`
/// in `hvcC`/`avcC`). `nalUnits` exposes the individual raw NAL units.
///
/// For sync samples (keyframes), `nalUnits` and `data` are prefixed with the active VPS, SPS and
/// PPS when `HEVCEncoderConfiguration.prependParameterSetsToKeyFrames` is true (the default), so
/// every keyframe is self-contained. Non-sync samples contain only the encoded VCL/SEI NAL units.
/// The same parameter sets are also available separately in `parameterSets` and as a
/// deterministic `formatDescription` suitable for `hvcC` generation and decoding.
public struct EncodedHEVCFrame: @unchecked Sendable {
    /// AVCC length-prefixed access unit (4-byte big-endian lengths per NAL unit).
    public let data: Data
    /// Raw NAL units in decode order, including VPS/SPS/PPS on sync samples when enabled.
    public let nalUnits: [Data]
    /// Presentation timestamp passed to `HEVCEncoder.encode(_:presentationTimestamp:duration:)`.
    public let presentationTimestamp: CMTime
    /// Sample duration (from VideoToolbox when valid, otherwise the requested duration or
    /// `1 / framesPerSecond`).
    public let duration: CMTime
    /// True for random-access (keyframe / IRAP) samples. The first frame emitted by an encoder
    /// instance is always a sync sample.
    public let isSyncSample: Bool
    /// True when `nalUnits` contains VPS, SPS and PPS NAL units.
    public let containsParameterSets: Bool
    /// Active VPS/SPS/PPS at the time this frame was emitted.
    public let parameterSets: HEVCParameterSets?
    /// Deterministic HEVC format description rebuilt from `parameterSets` (4-byte NAL unit
    /// length field, no extensions), or nil if parameter sets were not available yet.
    public let formatDescription: CMVideoFormatDescription?

    public init(
        data: Data,
        nalUnits: [Data],
        presentationTimestamp: CMTime,
        duration: CMTime,
        isSyncSample: Bool,
        containsParameterSets: Bool? = nil,
        parameterSets: HEVCParameterSets? = nil,
        formatDescription: CMVideoFormatDescription? = nil
    ) {
        self.data = data
        self.nalUnits = nalUnits
        self.presentationTimestamp = presentationTimestamp
        self.duration = duration
        self.isSyncSample = isSyncSample
        if let containsParameterSets {
            self.containsParameterSets = containsParameterSets
        } else {
            let types = Set(nalUnits.compactMap { $0.first.map(HEVCParameterSets.nalUnitType) })
            self.containsParameterSets = types.contains(32) && types.contains(33) && types.contains(34)
        }
        self.parameterSets = parameterSets
        self.formatDescription = formatDescription
    }

    /// Alias for `isSyncSample`.
    public var isKeyframe: Bool { isSyncSample }
    /// Number of bytes in `data`.
    public var byteCount: Int { data.count }
}

// MARK: - Configuration

/// HEVC profile/level requested from VideoToolbox.
public enum HEVCProfileLevel: String, Sendable, Equatable, CaseIterable {
    /// HEVC Main profile (8-bit 4:2:0), automatic level: `kVTProfileLevel_HEVC_Main_AutoLevel`.
    case mainAutoLevel = "HEVC_Main_AutoLevel"
    /// HEVC Main 10 profile, automatic level: `kVTProfileLevel_HEVC_Main10_AutoLevel`.
    /// Not used by default; 8-bit camera input should stay on Main and 10-bit output has not
    /// been validated with the HKSV pipeline.
    case main10AutoLevel = "HEVC_Main10_AutoLevel"

    var vtValue: CFString {
        switch self {
        case .mainAutoLevel: kVTProfileLevel_HEVC_Main_AutoLevel
        case .main10AutoLevel: kVTProfileLevel_HEVC_Main10_AutoLevel
        }
    }
}

/// Configuration for `HEVCEncoder`.
///
/// Defaults target low-latency HomeKit Secure Video recording: real-time encoding with no frame
/// reordering (no B-frames, so decode order equals presentation order), 8-bit HEVC Main profile
/// at automatic level, a 2 second keyframe interval and hardware encoding when available.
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
    public var profileLevel: HEVCProfileLevel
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
        profileLevel: HEVCProfileLevel = .mainAutoLevel,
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
        self.profileLevel = profileLevel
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

/// Thread-safe VideoToolbox HEVC encoder for HomeKit Secure Video recording.
///
/// Accepts decoded `CVPixelBuffer` frames in 32BGRA, 420f (full-range NV12) or 420v (video-range
/// NV12) format whose dimensions match the configuration, and emits `EncodedHEVCFrame` values
/// with AVCC length-prefixed NAL units, the original presentation timestamp and sync-sample
/// flags. All pixel formats are handed to `VTCompressionSession` unchanged; on Apple silicon
/// VideoToolbox accepts all three directly for the HEVC hardware encoder.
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
    private var activeFormatDescription: CMVideoFormatDescription?
    private var framesSubmitted = 0
    private var framesEmitted = 0

    // MARK: Init

    public init(configuration: HEVCEncoderConfiguration) throws {
        if let error = configuration.validationError {
            throw HEVCEncoderError.invalidConfiguration(error)
        }
        let created = try Self.makeSession(configuration: configuration)
        self.configuration = configuration
        self.session = created.session
        self.isHardwareAccelerated = created.isHardwareAccelerated
        _ = VTCompressionSessionPrepareToEncodeFrames(created.session)
    }

    deinit {
        invalidate()
    }

    // MARK: Capabilities

    /// Whether VideoToolbox can create an HEVC compression session for `width` x `height` on
    /// this Mac (hardware preferred, software fallback allowed).
    public static func isHEVCEncodingAvailable(width: Int = 640, height: Int = 360) -> Bool {
        let configuration = HEVCEncoderConfiguration(width: width, height: height)
        guard let created = try? makeSession(configuration: configuration) else { return false }
        VTCompressionSessionInvalidate(created.session)
        return true
    }

    /// Whether VideoToolbox can create a hardware-accelerated HEVC compression session for
    /// `width` x `height` on this Mac.
    public static func isHardwareHEVCEncodingAvailable(width: Int = 640, height: Int = 360) -> Bool {
        var configuration = HEVCEncoderConfiguration(width: width, height: height)
        configuration.requireHardwareAcceleration = true
        guard let created = try? makeSession(configuration: configuration) else { return false }
        VTCompressionSessionInvalidate(created.session)
        return created.isHardwareAccelerated
    }

    // MARK: State

    /// Active HEVC parameter sets (VPS/SPS/PPS), available after the first frame with a format
    /// description has been emitted.
    public var parameterSets: HEVCParameterSets? {
        lock.lock()
        defer { lock.unlock() }
        return activeParameterSets
    }

    /// Deterministic HEVC format description built from `parameterSets` (4-byte NAL length
    /// field, no extensions), available after the first encoded frame.
    public var formatDescription: CMVideoFormatDescription? {
        lock.lock()
        defer { lock.unlock() }
        return activeFormatDescription
    }

    /// True after `invalidate()` has been called.
    public var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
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
    /// - Returns: Zero or more encoded frames. VideoToolbox may buffer a few frames internally
    ///   (for example, 320x180 sessions on Apple silicon held back up to four frames in testing,
    ///   while 640x360 returned one frame per input), so `encode` can return zero, one or several
    ///   frames; call `flush()` at end of stream to drain everything. Frames are always returned
    ///   in submission (presentation) order.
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
        let frameDuration = duration ?? configuration.frameDuration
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
            (kVTCompressionPropertyKey_ProfileLevel, configuration.profileLevel.vtValue),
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

        // Low-latency hints and a hard rate ceiling are best effort: not every encoder supports
        // them, and the required properties above already guarantee real-time, reorder-free output.
        if configuration.prioritizeEncodingSpeedOverQuality {
            _ = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                value: kCFBooleanTrue
            )
        }
        let bytesPerSecond = max(1, configuration.averageBitRate * 3 / 2 / 8)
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
        // sets from a previous frame when the output carries none.
        if let sourceFormat = CMSampleBufferGetFormatDescription(sampleBuffer),
           let extracted = try? HEVCParameterSets(formatDescription: sourceFormat) {
            if extracted != activeParameterSets || activeFormatDescription == nil {
                let description = try Self.makeFormatDescription(from: extracted)
                activeParameterSets = extracted
                activeFormatDescription = description
            }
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

        var nalUnits = try Self.parseNALUnits(from: data)
        guard !nalUnits.isEmpty else {
            throw HEVCEncoderError.malformedEncodedData
        }

        let isSyncSample = Self.isSyncSample(sampleBuffer, nalUnits: nalUnits)
        let presentTypes = Set(nalUnits.compactMap { $0.first.map(HEVCParameterSets.nalUnitType) })
        var containsParameterSets = presentTypes.contains(32) || presentTypes.contains(33) || presentTypes.contains(34)

        if isSyncSample, configuration.prependParameterSetsToKeyFrames {
            guard let sets = activeParameterSets else {
                throw HEVCEncoderError.missingParameterSets
            }
            let hasAllParameterSets = presentTypes.isSuperset(of: [32, 33, 34])
            if !hasAllParameterSets {
                // Always emit VPS, SPS, PPS in that order at the front of a keyframe, dropping
                // any partial or duplicate in-band parameter sets from the encoder output.
                nalUnits = sets.all + nalUnits.filter { nal in
                    guard let first = nal.first else { return true }
                    let type = HEVCParameterSets.nalUnitType(first)
                    return type != 32 && type != 33 && type != 34
                }
                containsParameterSets = true
            }
        }

        // Always emit AVCC length-prefixed data: re-framing keeps the layout identical for
        // AVCC encoder output and normalizes Annex-B output (accepted defensively).
        let avccData = MP4NALUnits.lengthPrefixedData(from: nalUnits)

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
            data: avccData,
            nalUnits: nalUnits,
            presentationTimestamp: timestamp,
            duration: duration,
            isSyncSample: isSyncSample,
            containsParameterSets: containsParameterSets,
            parameterSets: activeParameterSets,
            formatDescription: activeFormatDescription
        )
    }

    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer, nalUnits: [Data]) -> Bool {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            return !notSync
        }
        // Fallback: an IRAP picture (BLA/IDR/CRA, NAL unit types 16...21).
        return nalUnits.contains { nal in
            guard let first = nal.first else { return false }
            let type = HEVCParameterSets.nalUnitType(first)
            return (16...21).contains(type)
        }
    }

    private static func makeFormatDescription(from parameterSets: HEVCParameterSets) throws -> CMVideoFormatDescription {
        let sets = parameterSets.all
        var flat: [UInt8] = []
        var sizes: [Int] = []
        flat.reserveCapacity(sets.reduce(0) { $0 + $1.count })
        for set in sets {
            flat.append(contentsOf: set)
            sizes.append(set.count)
        }

        // All parameter sets live in one contiguous buffer for the duration of the call;
        // CMVideoFormatDescriptionCreateFromHEVCParameterSets copies them.
        let result: (OSStatus, CMVideoFormatDescription?) = flat.withUnsafeBufferPointer { buffer -> (OSStatus, CMVideoFormatDescription?) in
            guard let base = buffer.baseAddress else { return (-1, nil) }
            var pointers: [UnsafePointer<UInt8>] = []
            pointers.reserveCapacity(sizes.count)
            var offset = 0
            for size in sizes {
                pointers.append(base.advanced(by: offset))
                offset += size
            }
            var description: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &description
            )
            return (status, description)
        }
        guard result.0 == noErr, let description = result.1 else {
            throw HEVCEncoderError.parameterSetExtractionFailed(result.0)
        }
        return description
    }

    /// Parses VideoToolbox output into NAL units. Length-prefixed (4-byte AVCC) output is the
    /// normal case; Annex-B start codes are also accepted defensively.
    ///
    /// AVCC is tried first: a first NAL unit whose length is 256...511 bytes (0x0000_01xx) has a
    /// big-endian length prefix that begins with `00 00 01`, which must not be mistaken for an
    /// Annex-B start code. The AVCC layout is accepted only when it consumes the buffer exactly
    /// and every unit has a plausible single-layer HEVC NAL header; otherwise the data is parsed
    /// as Annex-B.
    static func parseNALUnits(from data: Data) throws -> [Data] {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return [] }

        if let units = try? parseLengthPrefixedNALUnits(bytes), !units.isEmpty,
           units.allSatisfy(looksLikeHEVCNALUnit) {
            return units
        }
        if bytes.count >= 3, bytes[0] == 0, bytes[1] == 0, bytes[2] == 1 {
            return MP4NALUnits.splitAnnexB(bytes)
        }
        if bytes.count >= 4, bytes[0] == 0, bytes[1] == 0, bytes[2] == 0, bytes[3] == 1 {
            return MP4NALUnits.splitAnnexB(bytes)
        }
        if let units = try? parseLengthPrefixedNALUnits(bytes), !units.isEmpty {
            return units
        }
        throw HEVCEncoderError.malformedEncodedData
    }

    /// Splits 4-byte big-endian length-prefixed (AVCC) sample data into NAL units.
    private static func parseLengthPrefixedNALUnits(_ bytes: [UInt8]) throws -> [Data] {
        var units: [Data] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = Int(bytes[offset]) << 24
                | Int(bytes[offset + 1]) << 16
                | Int(bytes[offset + 2]) << 8
                | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, offset + length <= bytes.count else {
                throw HEVCEncoderError.malformedEncodedData
            }
            units.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        guard offset == bytes.count else {
            throw HEVCEncoderError.malformedEncodedData
        }
        return units
    }

    /// HEVC NAL unit header sanity check for single-layer streams: two-byte header,
    /// `forbidden_zero_bit == 0`, `nuh_layer_id == 0` and a non-zero `nuh_temporal_id_plus1`.
    private static func looksLikeHEVCNALUnit(_ unit: Data) -> Bool {
        guard unit.count >= 2 else { return false }
        let first = unit[unit.startIndex]
        let second = unit[unit.startIndex + 1]
        let forbiddenZeroBit = first & 0x80
        let layerID = (UInt16(first & 0x01) << 5) | UInt16(second >> 3)
        let temporalIDPlus1 = second & 0x07
        return forbiddenZeroBit == 0 && layerID == 0 && temporalIDPlus1 != 0
    }
}

// MARK: - Output queue

/// Thread-safe hand-off for frames delivered by VideoToolbox output callbacks, which may run
/// asynchronously on another thread.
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
