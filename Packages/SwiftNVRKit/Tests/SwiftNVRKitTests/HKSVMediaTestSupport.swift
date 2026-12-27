import AudioToolbox
import CoreAudioTypes
import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import SwiftNVRKit

/// All HKSV media tests run serially inside this suite. VideoToolbox and AVFoundation share a
/// finite pool of hardware encoder/decoder sessions, so serializing these tests keeps the rest of
/// the package's parallel test suite from being starved of media resources.
@Suite(.serialized)
struct HKSVMediaTests {}

// MARK: - Synthetic pixel buffers

/// Creates a nonzero synthetic frame (color bars + moving gradient) so consecutive frames differ
/// and inter-frame prediction has real residual data to encode.
func hksvMakePixelBuffer(
    width: Int,
    height: Int,
    pixelFormat: OSType = kCVPixelFormatType_32BGRA,
    frameIndex: Int = 0
) -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        pixelFormat,
        attributes as CFDictionary,
        &pixelBuffer
    )
    precondition(status == kCVReturnSuccess && pixelBuffer != nil, "CVPixelBufferCreate failed: \(status)")
    let buffer = pixelBuffer!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

    if pixelFormat == kCVPixelFormatType_32BGRA {
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return buffer }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let barWidth = max(1, width / 8)
        let shift = (frameIndex * 7) % max(1, width)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let bar = ((x + shift) / barWidth) % 8
                let gradient = UInt8((y * 255) / max(1, height - 1))
                let phase = UInt8((x * 255) / max(1, width - 1))
                row[x * 4 + 0] = UInt8((bar * 32) & 0xFF) ^ gradient // B
                row[x * 4 + 1] = UInt8((bar * 24 + frameIndex * 3) & 0xFF) // G
                row[x * 4 + 2] = UInt8((bar * 16) & 0xFF) ^ phase // R
                row[x * 4 + 3] = 255 // A
            }
        }
    } else {
        // Bi-planar 4:2:0 (420f full range or 420v video range).
        guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            return buffer
        }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let isFullRange = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let lumaBaseValue = isFullRange ? 16 : 16
        let lumaRange = isFullRange ? 219 : 219
        let barWidth = max(1, width / 8)
        let shift = (frameIndex * 5) % max(1, width)
        for y in 0..<height {
            let lumaRow = lumaBase.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let bar = ((x + shift) / barWidth) % 8
                let value = lumaBaseValue + ((bar * lumaRange) / 7 + (y * 17) / max(1, height)) % lumaRange
                lumaRow[x] = UInt8(clamping: value)
            }
        }
        let chromaHeight = height / 2
        let chromaWidth = (width + 1) / 2
        for y in 0..<chromaHeight {
            let chromaRow = chromaBase.advanced(by: y * chromaStride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<chromaWidth {
                let bar = ((x * 2 + shift) / barWidth) % 8
                chromaRow[x * 2] = UInt8(clamping: 96 + bar * 14) // Cb
                chromaRow[x * 2 + 1] = UInt8(clamping: 160 - bar * 10 + (frameIndex % 4) * 3) // Cr
            }
        }
    }
    return buffer
}

// MARK: - ISO BMFF box parser (tests)

struct HKSVTestBox {
    let type: String
    let payload: Data
    let children: [HKSVTestBox]
    let offset: Int
    let size: Int

    func child(_ type: String) -> HKSVTestBox? {
        children.first { $0.type == type }
    }

    func children(ofType type: String) -> [HKSVTestBox] {
        children.filter { $0.type == type }
    }

    /// FullBox version and 24-bit flags (first four payload bytes).
    var fullBoxVersion: UInt8 { payload.isEmpty ? 0 : payload[payload.startIndex] }
    var fullBoxFlags: UInt32 {
        guard payload.count >= 4 else { return 0 }
        let start = payload.startIndex
        return UInt32(payload[start + 1]) << 16 | UInt32(payload[start + 2]) << 8 | UInt32(payload[start + 3])
    }
}

private let hksvContainerBoxTypes: Set<String> = [
    "moov", "trak", "mdia", "minf", "dinf", "stbl", "mvex", "moof", "traf", "edts", "udta", "mfra",
]

func hksvFourCC(_ string: String) -> UInt32 {
    var value: UInt32 = 0
    for byte in string.utf8.prefix(4) {
        value = (value << 8) | UInt32(byte)
    }
    return value
}

func hksvString(fromFourCC value: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
    return String(bytes: bytes, encoding: .ascii) ?? "????"
}

func hksvReadU16(_ data: Data, _ offset: Int) -> UInt16 {
    let start = data.startIndex + offset
    return UInt16(data[start]) << 8 | UInt16(data[start + 1])
}

func hksvReadU32(_ data: Data, _ offset: Int) -> UInt32 {
    let start = data.startIndex + offset
    return UInt32(data[start]) << 24
        | UInt32(data[start + 1]) << 16
        | UInt32(data[start + 2]) << 8
        | UInt32(data[start + 3])
}

func hksvReadI32(_ data: Data, _ offset: Int) -> Int32 {
    Int32(bitPattern: hksvReadU32(data, offset))
}

func hksvReadU64(_ data: Data, _ offset: Int) -> UInt64 {
    UInt64(hksvReadU32(data, offset)) << 32 | UInt64(hksvReadU32(data, offset + 4))
}

/// Parses a sequence of ISO BMFF boxes. Known pure container boxes get their children parsed
/// recursively; leaf boxes have an empty `children` array.
func hksvParseBoxes(_ data: Data) -> [HKSVTestBox] {
    var boxes: [HKSVTestBox] = []
    let bytes = [UInt8](data)
    var offset = 0
    while offset + 8 <= bytes.count {
        let size32 = Int(hksvReadU32(data, offset))
        let type = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? "????"
        var headerSize = 8
        var boxSize = size32
        if size32 == 1 {
            guard offset + 16 <= bytes.count else { break }
            boxSize = Int(hksvReadU64(data, offset + 8))
            headerSize = 16
        } else if size32 == 0 {
            boxSize = bytes.count - offset
        }
        guard boxSize >= headerSize, offset + boxSize <= bytes.count else {
            break
        }
        let payload = data.subdata(in: (data.startIndex + offset + headerSize)..<(data.startIndex + offset + boxSize))
        let children = hksvContainerBoxTypes.contains(type) ? hksvParseBoxes(payload) : []
        boxes.append(HKSVTestBox(type: type, payload: payload, children: children, offset: offset, size: boxSize))
        offset += boxSize
    }
    return boxes
}

/// Parses child boxes from `box.payload` after skipping `payloadOffset` bytes (for `stsd` and
/// sample entries, whose fixed headers precede their child boxes).
func hksvParseChildBoxes(_ box: HKSVTestBox, payloadOffset: Int) -> [HKSVTestBox] {
    guard box.payload.count >= payloadOffset else { return [] }
    let slice = box.payload.subdata(in: (box.payload.startIndex + payloadOffset)..<box.payload.endIndex)
    return hksvParseBoxes(slice)
}

// MARK: - Real HEVC test frames

struct HKSVEncodedTestVideo {
    let frames: [EncodedHEVCFrame]
    let parameterSets: HEVCParameterSets
    let formatDescription: CMVideoFormatDescription
}

/// Encodes synthetic frames with `HEVCEncoder` at 640x360, mixing BGRA and 420f inputs.
func hksvEncodeTestHEVC(
    frameCount: Int,
    width: Int = 640,
    height: Int = 360,
    framesPerSecond: Double = 30,
    keyFrameInterval: Int? = 30,
    bitRate: Int = 500_000
) throws -> HKSVEncodedTestVideo {
    let configuration = HEVCEncoderConfiguration(
        width: width,
        height: height,
        framesPerSecond: framesPerSecond,
        averageBitRate: bitRate,
        keyFrameInterval: keyFrameInterval,
        keyFrameIntervalDuration: 2.0
    )
    let encoder = try HEVCEncoder(configuration: configuration)
    var frames: [EncodedHEVCFrame] = []
    for index in 0..<frameCount {
        let pixelFormat: OSType = index % 2 == 0
            ? kCVPixelFormatType_32BGRA
            : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let buffer = hksvMakePixelBuffer(width: width, height: height, pixelFormat: pixelFormat, frameIndex: index)
        let timestamp = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(framesPerSecond))
        frames.append(contentsOf: try encoder.encode(buffer, presentationTimestamp: timestamp))
    }
    frames.append(contentsOf: try encoder.flush())
    let parameterSets = try #require(encoder.parameterSets)
    let formatDescription = try #require(encoder.formatDescription)
    encoder.invalidate()
    return HKSVEncodedTestVideo(frames: frames, parameterSets: parameterSets, formatDescription: formatDescription)
}

// MARK: - Real H.264 test frames

enum HKSVMediaSupportError: Error {
    case osStatus(OSStatus)
    case missingFormatDescription
    case malformedSampleData
}

private final class HKSVBufferCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [CMSampleBuffer] = []

    func append(_ buffer: CMSampleBuffer) {
        lock.lock()
        buffers.append(buffer)
        lock.unlock()
    }

    func takeAll() -> [CMSampleBuffer] {
        lock.lock()
        defer { lock.unlock() }
        let result = buffers
        buffers.removeAll()
        return result
    }
}

struct HKSVEncodedTestH264 {
    let parameterSets: H264ParameterSets
    let samples: [MP4Sample]
}

private func copySampleBufferData(_ sampleBuffer: CMSampleBuffer) throws -> Data {
    guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
        throw HKSVMediaSupportError.malformedSampleData
    }
    let length = CMBlockBufferGetDataLength(dataBuffer)
    var data = Data(count: length)
    let status: OSStatus = data.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return -1 }
        return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
    }
    guard status == kCMBlockBufferNoErr else {
        throw HKSVMediaSupportError.osStatus(status)
    }
    return data
}

/// Encodes synthetic frames to H.264 with VideoToolbox (baseline, real-time, no reordering) and
/// returns SPS/PPS plus AVCC-length-prefixed samples for muxer tests.
func hksvEncodeTestH264(
    frameCount: Int = 30,
    width: Int = 320,
    height: Int = 180,
    framesPerSecond: Double = 30,
    keyFrameInterval: Int = 15,
    bitRate: Int = 400_000
) throws -> HKSVEncodedTestH264 {
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault,
        width: Int32(width),
        height: Int32(height),
        codecType: kCMVideoCodecType_H264,
        encoderSpecification: nil,
        imageBufferAttributes: nil,
        compressedDataAllocator: nil,
        outputCallback: nil,
        refcon: nil,
        compressionSessionOut: &session
    )
    guard status == noErr, let session else {
        throw HKSVMediaSupportError.osStatus(status)
    }
    defer { VTCompressionSessionInvalidate(session) }
    let properties: [(CFString, CFTypeRef)] = [
        (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
        (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
        (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel),
        (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: framesPerSecond)),
        (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: Int32(bitRate))),
        (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Int32(keyFrameInterval))),
        (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2.0)),
    ]
    for (key, value) in properties {
        let propertyStatus = VTSessionSetProperty(session, key: key, value: value)
        guard propertyStatus == noErr else {
            throw HKSVMediaSupportError.osStatus(propertyStatus)
        }
    }

    let collector = HKSVBufferCollector()
    for index in 0..<frameCount {
        let buffer = hksvMakePixelBuffer(
            width: width,
            height: height,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            frameIndex: index
        )
        let frameProperties: CFDictionary? = index == 0
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue as Any] as CFDictionary
            : nil
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: buffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(framesPerSecond)),
            duration: CMTime(seconds: 1.0 / framesPerSecond, preferredTimescale: 90_000),
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            if status == noErr, let sampleBuffer {
                collector.append(sampleBuffer)
            }
        }
        guard encodeStatus == noErr else {
            throw HKSVMediaSupportError.osStatus(encodeStatus)
        }
    }
    let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    guard completeStatus == noErr else {
        throw HKSVMediaSupportError.osStatus(completeStatus)
    }

    let buffers = collector.takeAll()
    guard let first = buffers.first, let formatDescription = CMSampleBufferGetFormatDescription(first) else {
        throw HKSVMediaSupportError.missingFormatDescription
    }
    let parameterSets = try H264ParameterSets(formatDescription: formatDescription)

    var samples: [MP4Sample] = []
    samples.reserveCapacity(buffers.count)
    for sampleBuffer in buffers {
        let data = try copySampleBufferData(sampleBuffer)
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        var isSync = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            isSync = !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        }
        samples.append(MP4Sample(
            data: data,
            presentationTimeStamp: timestamp,
            duration: duration.isValid && CMTimeCompare(duration, .zero) > 0
                ? duration
                : CMTime(seconds: 1.0 / framesPerSecond, preferredTimescale: 90_000),
            isSyncSample: isSync
        ))
    }
    return HKSVEncodedTestH264(parameterSets: parameterSets, samples: samples)
}

// MARK: - Real AAC-LC test frames

private final class HKSVAACEncodeState {
    let sampleRate: Double
    let channels: Int
    var phase: Double = 0
    let scratch: [UnsafeMutablePointer<Float>]

    init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.scratch = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 1024) }
    }

    deinit {
        scratch.forEach { $0.deallocate() }
    }
}

private func hksvAACInputProc(
    _ converter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else { return noErr }
    let state = Unmanaged<HKSVAACEncodeState>.fromOpaque(inUserData).takeUnretainedValue()
    let frames = min(Int(ioNumberDataPackets.pointee), 1024)
    guard frames > 0 else {
        ioNumberDataPackets.pointee = 0
        return noErr
    }
    for channel in 0..<state.channels {
        let pointer = state.scratch[channel]
        for index in 0..<frames {
            let time = (state.phase + Double(index)) / state.sampleRate
            pointer[index] = Float(0.25 * sin(2 * .pi * (440 + Double(channel) * 110) * time))
        }
    }
    state.phase += Double(frames)
    ioData.pointee.mNumberBuffers = UInt32(state.channels)
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    for channel in 0..<state.channels {
        buffers[channel].mNumberChannels = 1
        buffers[channel].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
        buffers[channel].mData = UnsafeMutableRawPointer(state.scratch[channel])
    }
    ioNumberDataPackets.pointee = UInt32(frames)
    return noErr
}

/// Encodes a sine tone to raw AAC-LC access units with AudioToolbox (48 kHz default).
func hksvEncodeTestAACLC(
    frameCount: Int = 25,
    sampleRate: Int = 48_000,
    channels: Int = 2,
    bitRate: Int = 64_000
) throws -> (configuration: AACAudioConfiguration, samples: [MP4Sample]) {
    var input = AudioStreamBasicDescription(
        mSampleRate: Double(sampleRate),
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian
            | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4,
        mFramesPerPacket: 1,
        mBytesPerFrame: 4,
        mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 32,
        mReserved: 0
    )
    var output = AudioStreamBasicDescription(
        mSampleRate: Double(sampleRate),
        mFormatID: kAudioFormatMPEG4AAC,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: 1024,
        mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 0,
        mReserved: 0
    )
    var converter: AudioConverterRef?
    let createStatus = AudioConverterNew(&input, &output, &converter)
    guard createStatus == noErr, let converter else {
        throw HKSVMediaSupportError.osStatus(createStatus)
    }
    defer { AudioConverterDispose(converter) }
    var bitrate = UInt32(bitRate)
    _ = AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)

    let state = HKSVAACEncodeState(sampleRate: Double(sampleRate), channels: channels)
    var samples: [MP4Sample] = []
    var outputBuffer = [UInt8](repeating: 0, count: 4096)
    for index in 0..<frameCount {
        var ioPackets: UInt32 = 1
        let (fillStatus, byteCount) = outputBuffer.withUnsafeMutableBytes { raw -> (OSStatus, Int) in
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            let status = AudioConverterFillComplexBuffer(
                converter,
                hksvAACInputProc,
                Unmanaged.passUnretained(state).toOpaque(),
                &ioPackets,
                &bufferList,
                nil
            )
            return (status, Int(bufferList.mBuffers.mDataByteSize))
        }
        guard fillStatus == noErr, ioPackets > 0, byteCount > 0 else {
            throw HKSVMediaSupportError.osStatus(fillStatus)
        }
        samples.append(MP4Sample(
            data: Data(outputBuffer.prefix(byteCount)),
            presentationTimeStamp: CMTime(value: CMTimeValue(index * 1024), timescale: CMTimeScale(sampleRate)),
            duration: CMTime(value: 1024, timescale: CMTimeScale(sampleRate))
        ))
    }
    let configuration = AACAudioConfiguration(
        sampleRate: sampleRate,
        channels: channels,
        averageBitRate: bitRate
    )
    return (configuration, samples)
}
