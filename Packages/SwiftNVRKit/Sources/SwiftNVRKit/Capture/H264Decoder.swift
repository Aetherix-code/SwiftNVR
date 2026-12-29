import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes H.264 access units to `CVPixelBuffer`s using VideoToolbox (hardware decode when available).
///
/// Parameter sets (SPS/PPS) are picked up automatically from the SDP or from in-band NAL units.
/// Input access units contain NAL units without length prefixes; the decoder adds AVCC length
/// prefixes and wraps them in a `CMSampleBuffer`.
public final class H264Decoder: @unchecked Sendable {
    private let lock = NSLock()

    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var lastParameterSetsKey = ""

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
    /// Access units that only carry SPS/PPS configure the decoder and return no frames.
    public func decode(accessUnit: [Data]) throws -> [CVPixelBuffer] {
        lock.lock()
        defer { lock.unlock() }

        var videoNals: [Data] = []
        var parameterSetsChanged = false

        for nal in accessUnit where !nal.isEmpty {
            let type = nal[nal.startIndex] & 0x1F
            switch type {
            case 7: // SPS
                if sps != nal { sps = nal; parameterSetsChanged = true }
            case 8: // PPS
                if pps != nal { pps = nal; parameterSetsChanged = true }
            case 9: // Access unit delimiter
                continue
            default:
                videoNals.append(nal)
            }
        }

        if parameterSetsChanged {
            try rebuildSessionIfPossible()
        }

        guard !videoNals.isEmpty else { return [] }
        // Metadata-only access units (SEI/AUD) contain no coded picture; never hand them to
        // VideoToolbox as standalone samples.
        guard videoNals.contains(where: { nal in
            guard let first = nal.first else { return false }
            let type = first & 0x1F
            return type >= 1 && type <= 5
        }) else { return [] }
        guard let formatDescription, let session else { return [] }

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

        let box = OutputBox()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil) { status, _, imageBuffer, _, _ in
            if status == noErr, let imageBuffer {
                box.append(imageBuffer)
            }
        }
        guard status == noErr else {
            throw CaptureError.decoder("VTDecompressionSessionDecodeFrame failed (\(status))")
        }
        return box.frames
    }

    /// Resets decoder state (e.g. after a stream discontinuity).
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = nil
        lastParameterSetsKey = ""
    }

    // MARK: - Setup

    private func rebuildSessionIfPossible() throws {
        guard let sps, let pps else { return }
        let key = sps.base64EncodedString() + "|" + pps.base64EncodedString()
        guard key != lastParameterSetsKey else { return }

        var format: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        guard status == noErr, let format else {
            throw CaptureError.decoder("Could not create a format description from SPS/PPS (\(status))")
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        // Decode directly to bi-planar 4:2:0 (NV12) so downstream scalers/encoders do not pay
        // for a BGRA round trip: H.264 uses 4:2:0 natively, and VideoToolbox's encoder accepts
        // this format directly (roughly 4x less pixel data to scale than BGRA).
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: Int(dimensions.width),
            kCVPixelBufferHeightKey: Int(dimensions.height),
            // IOSurface-backed frames can be handed to VideoToolbox encoders and pixel transfer
            // sessions without a CPU copy.
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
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
            throw CaptureError.decoder("VTDecompressionSessionCreate failed (\(sessionStatus))")
        }
        // Real-time decoding: skip frame reordering/buffering so decoder latency stays low when
        // many cameras share the hardware decoder.
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        if let oldSession = session {
            VTDecompressionSessionInvalidate(oldSession)
        }
        formatDescription = format
        session = newSession
        lastParameterSetsKey = key
    }

    private static func makeSampleBuffer(
        nalUnits: [Data],
        formatDescription: CMVideoFormatDescription,
        timing: inout CMSampleTimingInfo
    ) throws -> CMSampleBuffer {
        // Write the AVCC length-prefixed NAL units directly into the block buffer, so the
        // access unit is copied once instead of first into an intermediate `Data` and then
        // again into the block buffer.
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

        var rawDestination: UnsafeMutablePointer<CChar>?
        let pointerStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: nil,
            dataPointerOut: &rawDestination
        )
        guard pointerStatus == kCMBlockBufferNoErr, let rawDestination else {
            throw CaptureError.decoder("CMBlockBufferGetDataPointer failed (\(pointerStatus))")
        }
        let destination = UnsafeMutableRawPointer(rawDestination)
        var offset = 0
        for nal in nalUnits {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { raw in
                destination.advanced(by: offset).copyMemory(from: raw.baseAddress!, byteCount: 4)
            }
            offset += 4
            nal.withUnsafeBytes { raw in
                if let base = raw.baseAddress, !raw.isEmpty {
                    destination.advanced(by: offset).copyMemory(from: base, byteCount: raw.count)
                }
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

/// Thread-safe collector for frames handed back by the VideoToolbox output handler.
private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CVPixelBuffer] = []

    func append(_ buffer: CVPixelBuffer) {
        lock.lock()
        storage.append(buffer)
        lock.unlock()
    }

    var frames: [CVPixelBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
