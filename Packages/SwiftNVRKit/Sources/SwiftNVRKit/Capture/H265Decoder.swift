import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes H.265 (HEVC) access units to `CVPixelBuffer`s using VideoToolbox (hardware decode when
/// available).
///
/// Parameter sets (VPS/SPS/PPS) are picked up automatically from the SDP or from in-band NAL
/// units. Input access units contain NAL units without length prefixes; the decoder adds HVCC
/// 4-byte length prefixes and wraps them in a `CMSampleBuffer`.
///
/// Note: Synchronized via `lock` for `@unchecked Sendable` conformance.
public final class H265Decoder: @unchecked Sendable {
    private let lock = NSLock()

    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var lastParameterSetsKey = ""
    private var awaitingKeyframe = true

    public init() {}

    deinit {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    /// Width and height of the configured stream, if known.
    public var dimensions: (width: Int32, height: Int32)? {
        lock.lock()
        defer { lock.unlock() }
        guard let formatDescription else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(formatDescription)
        return (size.width, size.height)
    }

    /// Feeds one access unit. Returns any frames produced by this unit.
    /// Access units that only carry VPS/SPS/PPS configure the decoder and return no frames.
    public func decode(accessUnit: [Data]) throws -> [CVPixelBuffer] {
        lock.lock()
        defer { lock.unlock() }

        var videoNals: [Data] = []
        var parameterSetsChanged = false

        for nal in accessUnit where !nal.isEmpty {
            let type = Self.nalType(nal)
            switch type {
            case 32: // VPS
                if vps != nal { vps = nal; parameterSetsChanged = true }
            case 33: // SPS
                if sps != nal { sps = nal; parameterSetsChanged = true }
            case 34: // PPS
                if pps != nal { pps = nal; parameterSetsChanged = true }
            case 35: // Access unit delimiter
                continue
            default:
                videoNals.append(nal)
            }
        }

        // Rebuild whenever parameter sets changed OR a prior init/reset left no active session.
        if parameterSetsChanged || session == nil || formatDescription == nil {
            try rebuildSessionIfPossible()
        }

        guard !videoNals.isEmpty else { return [] }
        // Metadata-only access units (SEI/AUD) contain no coded picture; never hand them to
        // VideoToolbox as standalone samples.
        guard videoNals.contains(where: Self.isVCLSlice) else { return [] }
        guard let formatDescription, let session else { return [] }

        let isKeyframe = videoNals.contains(where: Self.isKeyframeSlice)
        if awaitingKeyframe && !isKeyframe {
            return []
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: 1, timescale: 30),
            decodeTimeStamp: .invalid
        )
        let sampleBuffer = try Self.makeSampleBuffer(
            nalUnits: videoNals,
            formatDescription: formatDescription,
            timing: &timing
        )

        let box = HEVCOutputBox()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil) { status, _, imageBuffer, _, _ in
            if status == noErr, let imageBuffer {
                box.append(imageBuffer)
            } else if status != noErr {
                box.recordError(status)
            }
        }
        guard status == noErr else {
            awaitingKeyframe = true
            throw CaptureError.decoder("VTDecompressionSessionDecodeFrame failed (\(status))")
        }
        if let callbackStatus = box.firstError {
            awaitingKeyframe = true
            throw CaptureError.decoder("VTDecompressionSession output callback failed (\(callbackStatus))")
        }
        if !box.frames.isEmpty {
            awaitingKeyframe = false
        }
        return box.frames
    }

    /// Resets decoder state (e.g. after a stream discontinuity). Cached parameter sets are
    /// retained and automatically rebuilt on the next decode call.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = nil
        lastParameterSetsKey = ""
        awaitingKeyframe = true
    }

    // MARK: - NAL helpers

    static func nalType(_ nal: Data) -> UInt8 {
        guard let first = nal.first else { return 0xFF }
        return (first >> 1) & 0x3F
    }

    static func isVCLSlice(_ nal: Data) -> Bool {
        let type = nalType(nal)
        return type <= 31
    }

    /// True for independently decodable HEVC random-access pictures (BLA/IDR, types 16...20).
    /// Excludes CRA (21) because leading RASL pictures can reference pre-CRA frames.
    static func isKeyframeSlice(_ nal: Data) -> Bool {
        let type = nalType(nal)
        return (16...20).contains(type)
    }

    static func isParameterSet(_ nal: Data) -> Bool {
        let type = nalType(nal)
        return type == 32 || type == 33 || type == 34
    }

    // MARK: - Setup

    private func rebuildSessionIfPossible() throws {
        guard let vps, let sps, let pps else { return }
        let key = vps.base64EncodedString() + "|" + sps.base64EncodedString() + "|" + pps.base64EncodedString()
        guard key != lastParameterSetsKey || session == nil || formatDescription == nil else { return }

        var format: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsBase = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsBase, spsBase, ppsBase]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &format
                    )
                }
            }
        }
        guard status == noErr, let format else {
            if let oldSession = session {
                VTDecompressionSessionInvalidate(oldSession)
            }
            session = nil
            formatDescription = nil
            lastParameterSetsKey = ""
            awaitingKeyframe = true
            throw CaptureError.decoder("Could not create a format description from VPS/SPS/PPS (\(status))")
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: Int(dimensions.width),
            kCVPixelBufferHeightKey: Int(dimensions.height),
        ]

        var newSession: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard sessionStatus == noErr, let newSession else {
            if let oldSession = session {
                VTDecompressionSessionInvalidate(oldSession)
            }
            session = nil
            formatDescription = nil
            lastParameterSetsKey = ""
            awaitingKeyframe = true
            throw CaptureError.decoder("VTDecompressionSessionCreate failed (\(sessionStatus))")
        }

        if let oldSession = session {
            VTDecompressionSessionInvalidate(oldSession)
        }
        formatDescription = format
        session = newSession
        lastParameterSetsKey = key
        awaitingKeyframe = true
    }

    private static func makeSampleBuffer(
        nalUnits: [Data],
        formatDescription: CMVideoFormatDescription,
        timing: inout CMSampleTimingInfo
    ) throws -> CMSampleBuffer {
        let totalLength = nalUnits.reduce(0) { $0 + 4 + $1.count }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw CaptureError.decoder("CMBlockBufferCreateWithMemoryBlock failed (\(blockStatus))")
        }

        var offset = 0
        for nal in nalUnits {
            var length = UInt32(nal.count).bigEndian
            let lengthStatus: OSStatus = withUnsafeBytes(of: &length) { raw in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: offset, dataLength: 4)
            }
            guard lengthStatus == kCMBlockBufferNoErr else {
                throw CaptureError.decoder("CMBlockBufferReplaceDataBytes failed (\(lengthStatus))")
            }
            offset += 4

            let nalStatus: OSStatus = nal.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: offset, dataLength: nal.count)
            }
            guard nalStatus == kCMBlockBufferNoErr else {
                throw CaptureError.decoder("CMBlockBufferReplaceDataBytes failed (\(nalStatus))")
            }
            offset += nal.count
        }

        var sampleSize = totalLength
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            throw CaptureError.decoder("CMSampleBufferCreateReady failed (\(sampleStatus))")
        }
        return sampleBuffer
    }
}

/// Thread-safe collector for frames and error status handed back by VideoToolbox.
private final class HEVCOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CVPixelBuffer] = []
    private var errorStatus: OSStatus?

    func append(_ buffer: CVPixelBuffer) {
        lock.lock()
        storage.append(buffer)
        lock.unlock()
    }

    func recordError(_ status: OSStatus) {
        lock.lock()
        if errorStatus == nil { errorStatus = status }
        lock.unlock()
    }

    var frames: [CVPixelBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var firstError: OSStatus? {
        lock.lock()
        defer { lock.unlock() }
        return errorStatus
    }
}
