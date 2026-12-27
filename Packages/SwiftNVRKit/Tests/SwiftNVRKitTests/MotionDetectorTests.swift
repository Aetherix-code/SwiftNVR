import CoreGraphics
import CoreVideo
import Testing
@testable import SwiftNVRKit

@Suite("MotionDetector")
struct MotionDetectorTests {
    private func makeBuffer(
        width: Int = 160,
        height: Int = 120,
        background: UInt8 = 20,
        brightBox: CGRect? = nil
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer
        )
        #expect(status == kCVReturnSuccess)
        let pixelBuffer = try #require(buffer)

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        for y in 0..<height {
            for x in 0..<width {
                let value: UInt8
                if let brightBox, brightBox.contains(CGPoint(x: x, y: y)) {
                    value = 230
                } else {
                    value = background
                }
                let offset = y * bytesPerRow + x * 4
                base[offset] = value     // B
                base[offset + 1] = value // G
                base[offset + 2] = value // R
                base[offset + 3] = 255   // A
            }
        }
        return pixelBuffer
    }

    @Test("initializes background, ignores noise, and detects a moving region")
    func detectsMotion() throws {
        var detector = MotionDetector(gridWidth: 32, gridHeight: 24)
        let background = try makeBuffer(background: 20)
        #expect(detector.detect(in: background).isEmpty) // first frame initializes the model
        #expect(detector.detect(in: background).isEmpty)

        // Small brightness noise below the pixel threshold is ignored.
        let noisy = try makeBuffer(background: 30)
        #expect(detector.detect(in: noisy).isEmpty)

        let moved = try makeBuffer(background: 20, brightBox: CGRect(x: 72, y: 36, width: 36, height: 36))
        let detections = detector.detect(in: moved)
        let motion = try #require(detections.first)
        #expect(motion.objectClass == .motion)
        #expect(motion.confidence >= 0.5)
        #expect(motion.boundingBox.midX > 0.4 && motion.boundingBox.midX < 0.8)
        #expect(motion.boundingBox.midY > 0.2 && motion.boundingBox.midY < 0.6)
        #expect(motion.boundingBox.width > 0.1)
        #expect(motion.boundingBox.height > 0.1)

        // Motion persists on the next frame while the object stays there.
        #expect(!detector.detect(in: moved).isEmpty)

        // Minimum area filter works the same way as for Vision detections.
        var areaDetector = MotionDetector(gridWidth: 32, gridHeight: 24)
        _ = areaDetector.detect(in: background)
        #expect(areaDetector.detect(in: moved, minimumAreaPercent: 100).isEmpty)
    }

    @Test("static illumination changes settle instead of sticking as motion")
    func staticChangeSettles() throws {
        var detector = MotionDetector(
            gridWidth: 32, gridHeight: 24,
            pixelThreshold: 32, learningRate: 0.04,
            minimumCells: 14, minimumTotalCells: 22
        )
        let dark = try makeBuffer(background: 20)
        _ = detector.detect(in: dark)

        // A uniform +70 brightness shift (e.g. a light turning on or IR switching) starts as motion.
        let brighter = try makeBuffer(background: 90)
        #expect(!detector.detect(in: brighter).isEmpty)

        // Once the change is static the background model catches up and motion clears.
        var cleared = false
        for _ in 0..<80 where !cleared {
            cleared = detector.detect(in: brighter).isEmpty
        }
        #expect(cleared)
    }

    private func makeNV12Buffer(
        width: Int = 160,
        height: Int = 120,
        background: UInt8 = 20,
        brightBox: CGRect? = nil
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer
        )
        #expect(status == kCVReturnSuccess)
        let pixelBuffer = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0))
            .assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        for y in 0..<height {
            for x in 0..<width {
                yBase[y * yStride + x] = (brightBox?.contains(CGPoint(x: x, y: y)) ?? false) ? 230 : background
            }
        }
        if let cBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let cStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            memset(cBase, 128, cStride * ((height + 1) / 2))
        }
        return pixelBuffer
    }

    @Test("detects motion in NV12 (420v) decoded frames")
    func detectsMotionInNV12() throws {
        var detector = MotionDetector(gridWidth: 32, gridHeight: 24)
        let background = try makeNV12Buffer(background: 20)
        #expect(detector.detect(in: background).isEmpty)
        #expect(detector.detect(in: background).isEmpty)
        let moved = try makeNV12Buffer(background: 20, brightBox: CGRect(x: 72, y: 36, width: 36, height: 36))
        let motion = try #require(detector.detect(in: moved).first)
        #expect(motion.objectClass == .motion)
        #expect(motion.boundingBox.midX > 0.4 && motion.boundingBox.midX < 0.8)
    }

    @Test("tiny changes are filtered out")
    func ignoresTinyChanges() throws {
        var detector = MotionDetector(gridWidth: 16, gridHeight: 12)
        let background = try makeBuffer(background: 20)
        _ = detector.detect(in: background)

        // A 3×3 px bright dot covers less than a cell and fewer than minimumCells.
        let tiny = try makeBuffer(background: 20, brightBox: CGRect(x: 10, y: 10, width: 3, height: 3))
        #expect(detector.detect(in: tiny).isEmpty)
    }
}
