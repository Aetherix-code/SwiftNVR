import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes HEVC access units to `CVPixelBuffer`s using VideoToolbox (hardware decode when available).
///
/// Mirrors `H264Decoder`: parameter sets (VPS/SPS/PPS) are picked up automatically from the SDP
/// or from in-band NAL units. Input access units contain NAL units without length prefixes;
/// the decoder adds 4-byte HVCC length prefixes and wraps them in a `CMSampleBuffer`.
/// Recording stays encoded — this decoder exists for detection/preview of HEVC streams.
public final class HEVCDecoder: @unchecked Sendable {
    private let lock = NSLock()

    private var vps: Data?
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
    /// Access units that only carry VPS/SPS/PPS configure the decoder and return no frames.
    public func decode(accessUnit: [Data]) throws -> [CVPixelBuffer] {
        lock.lock()
        defer { lock.unlock() }

        var videoNals: [Data] = []
        var parameterSetsChanged = false

        for nal in accessUnit where !nal.isEmpty {
            guard let type = HEVCDepacketizer.nalType(of: nal) else { continue }
            switch type {
            case 32: // VPS
                if vps != nal { vps = nal; parameterSetsChanged = true }
            case 33: // SPS
                if sps != nal { sps = nal; parameterSetsChanged = true }
            case 34: // PPS
                if pps != nal { pps = nal; parameterSetsChanged = true }
            case 35, 36, 37, 38, 39, 40:
                // AUD, EOS, EOB, filler and SEI: no coded picture.
                continue
            case 0...23:
                videoNals.append(nal)
            default:
                // Reserved / non-VCL types carry no picture.
                continue
            }
        }

        if parameterSetsChanged {
            try rebuildSessionIfPossible()
        }

        guard !videoNals.isEmpty else { return [] }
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

        let box = HEVCOutputBox()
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
        vps = nil
        sps = nil
        pps = nil
        lastParameterSetsKey = ""
    }

    // MARK: - Setup

    private func rebuildSessionIfPossible() throws {
        guard let vps, let sps, let pps else { return }
        let key = vps.base64EncodedString() + "|" + sps.base64EncodedString() + "|" + pps.base64EncodedString()
        guard key != lastParameterSetsKey else { return }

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
                        nalUnitHeaderLength: 2,
                        extensions: nil,
                        formatDescriptionOut: &format
                    )
                }
            }
        }
        guard status == noErr, let format else {
            throw CaptureError.decoder("Could not create a format description from VPS/SPS/PPS (\(status))")
        }

        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        // Decode directly to bi-planar 4:2:0 (NV12), mirroring H264Decoder, so downstream
        // scalers/encoders do not pay for a BGRA round trip.
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: Int(dimensions.width),
            kCVPixelBufferHeightKey: Int(dimensions.height),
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
private final class HEVCOutputBox: @unchecked Sendable {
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
