import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import SwiftNVRKit

/// Shared serialized suite for HomeKit Secure Video recording media tests: VideoToolbox and
/// AVFoundation share a finite pool of hardware encoder/decoder sessions.
@Suite(.serialized)
struct HKSVRecordingTests {}

final class HKSVRecordingCollector<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }
}

/// 20 ms (or `frameCount` samples) of a 440 Hz mono sine wave as non-interleaved Float32 PCM.
func hksvRecordingSineChunk(
    sampleIndex: Int,
    frameCount: Int = 320,
    sampleRate: Double = 16_000,
    frequency: Double = 440,
    amplitude: Float = 0.25
) -> AudioChunk {
    var samples = [Float](repeating: 0, count: frameCount)
    for index in 0..<frameCount {
        samples[index] = amplitude * Float(sin(Double(sampleIndex + index) * 2 * .pi * frequency / sampleRate))
    }
    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
    return AudioChunk(sampleRate: sampleRate, channels: [data], frameCount: frameCount)
}

/// Synthetic moving test frame with a deterministic colour pattern (32BGRA, 420f or 420v).
func hksvMakePixelBuffer(
    width: Int,
    height: Int,
    pixelFormat: OSType = kCVPixelFormatType_32BGRA,
    frameIndex: Int
) -> CVPixelBuffer {
    let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: pixelFormat,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true,
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, attributes as CFDictionary, &pixelBuffer)
    precondition(status == kCVReturnSuccess && pixelBuffer != nil, "failed to allocate test pixel buffer")
    let buffer = pixelBuffer!
    let fill: () -> Void = {
        if pixelFormat == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let row = bytes.advanced(by: y * bytesPerRow)
                for x in 0..<width {
                    let offset = x * 4
                    row[offset] = UInt8((x + frameIndex * 7) % 256)
                    row[offset + 1] = UInt8((y + frameIndex * 3) % 256)
                    row[offset + 2] = UInt8((x / 4 + y / 4 + frameIndex * 5) % 256)
                    row[offset + 3] = 255
                }
            }
        } else if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
            let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let cRowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let yBytes = yBase.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let row = yBytes.advanced(by: y * yRowBytes)
                for x in 0..<width {
                    row[x] = UInt8((x + y + frameIndex * 7) % 220 + 16)
                }
            }
            let cBytes = cBase.assumingMemoryBound(to: UInt8.self)
            let chromaHeight = (height + 1) / 2
            let chromaWidth = (width + 1) / 2
            for y in 0..<chromaHeight {
                let row = cBytes.advanced(by: y * cRowBytes)
                for x in 0..<chromaWidth {
                    row[x * 2] = UInt8((x + frameIndex * 3) % 80 + 88)
                    row[x * 2 + 1] = UInt8((y + frameIndex * 5) % 80 + 88)
                }
            }
        }
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    fill()
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}
