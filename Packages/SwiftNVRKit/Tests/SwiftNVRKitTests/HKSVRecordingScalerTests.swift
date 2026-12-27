import CoreVideo
import Foundation
import Testing
@testable import SwiftNVRKit

private func makeSolidBGRABuffer(
    width: Int,
    height: Int,
    b: UInt8 = 200,
    g: UInt8 = 100,
    r: UInt8 = 50
) -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes as CFDictionary,
        &pixelBuffer
    )
    precondition(status == kCVReturnSuccess && pixelBuffer != nil)
    let buffer = pixelBuffer!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let base = CVPixelBufferGetBaseAddress(buffer)!
    let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
    for y in 0..<height {
        let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
            row[x * 4 + 0] = b
            row[x * 4 + 1] = g
            row[x * 4 + 2] = r
            row[x * 4 + 3] = 255
        }
    }
    return buffer
}

private func makeSolid420Buffer(
    width: Int,
    height: Int,
    videoRange: Bool = false,
    luma: UInt8 = 180,
    cb: UInt8 = 100,
    cr: UInt8 = 150
) -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let format = videoRange
        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        format,
        [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
        &pixelBuffer
    )
    precondition(status == kCVReturnSuccess && pixelBuffer != nil)
    let buffer = pixelBuffer!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    for y in 0..<height {
        memset(yBase.advanced(by: y * yStride), Int32(luma), width)
    }
    let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let cWidth = (width + 1) / 2
    let cHeight = (height + 1) / 2
    for y in 0..<cHeight {
        let row = cBase.advanced(by: y * cStride).assumingMemoryBound(to: UInt8.self)
        for x in 0..<cWidth {
            row[x * 2] = cb
            row[x * 2 + 1] = cr
        }
    }
    return buffer
}

private func bgraPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
    return (row[x * 4], row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3])
}

private func lumaPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    return base.advanced(by: y * stride + x).assumingMemoryBound(to: UInt8.self).pointee
}

private func chromaPixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (cb: UInt8, cr: UInt8) {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
    return (row[x * 2], row[x * 2 + 1])
}

extension HKSVRecordingTests {
    @Test func scalerConfigValidationAndGeometry() throws {
        #expect(HKSVFrameScalerConfiguration().width == 1280)
        #expect(HKSVFrameScalerConfiguration().height == 720)
        #expect(HKSVFrameScalerConfiguration(width: 1279, height: 720).validationError != nil)
        #expect(HKSVFrameScalerConfiguration(width: 8, height: 8).validationError != nil)
        #expect(throws: HKSVFrameScalerError.invalidConfiguration("width and height must be even for 4:2:0 HEVC encoding")) {
            _ = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 641, height: 360))
        }

        let scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360))
        // 4:3 source into 16:9 output: 480x360 content, 80 px pillarbox bars on each side.
        #expect(scaler.fitGeometry(sourceWidth: 640, sourceHeight: 480) == HKSVFrameScaler.FitGeometry(width: 480, height: 360, left: 80, top: 0))
        // Same aspect: edge-to-edge scaling, no bars.
        #expect(scaler.fitGeometry(sourceWidth: 1280, sourceHeight: 720) == HKSVFrameScaler.FitGeometry(width: 640, height: 360, left: 0, top: 0))
        // 16:9 source into 4:3 output: letterbox bars top and bottom.
        let tall = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 480))
        let letterboxed = tall.fitGeometry(sourceWidth: 1280, sourceHeight: 720)
        #expect(letterboxed == HKSVFrameScaler.FitGeometry(width: 640, height: 360, left: 0, top: 60))
        // Portrait source: fit width, centre horizontally on an even column.
        let portrait = tall.fitGeometry(sourceWidth: 1080, sourceHeight: 1920)
        #expect(portrait.height == 480)
        #expect(portrait.width == 270)
        #expect(portrait.left == 184) // (640 - 270) / 2 = 185 -> even 184
        #expect(portrait.top == 0)
        // Stretch fills the output.
        let stretch = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360, mode: .stretch))
        #expect(stretch.fitGeometry(sourceWidth: 640, sourceHeight: 480) == HKSVFrameScaler.FitGeometry(width: 640, height: 360, left: 0, top: 0))
    }

    @Test func scalerLetterboxesBGRAWithBlackBars() throws {
        let scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360))
        let source = makeSolidBGRABuffer(width: 640, height: 480)
        let scaled = try scaler.scale(source)
        #expect(CVPixelBufferGetWidth(scaled) == 640)
        #expect(CVPixelBufferGetHeight(scaled) == 360)
        #expect(CVPixelBufferGetPixelFormatType(scaled) == kCVPixelFormatType_32BGRA)

        // Scaled content occupies x in [80, 560), full height.
        let center = bgraPixel(scaled, x: 320, y: 180)
        #expect(center.b == 200)
        #expect(center.g == 100)
        #expect(center.r == 50)
        #expect(center.a == 255)
        let insetLeft = bgraPixel(scaled, x: 80, y: 180)
        #expect(insetLeft.b == 200 && insetLeft.g == 100 && insetLeft.r == 50)
        let insetRight = bgraPixel(scaled, x: 559, y: 180)
        #expect(insetRight.b == 200 && insetRight.g == 100 && insetRight.r == 50)

        // Letterbox bars are black.
        for x in [0, 40, 79, 560, 600, 639] {
            let bar = bgraPixel(scaled, x: x, y: 180)
            #expect(bar.b == 0 && bar.g == 0 && bar.r == 0, "bar pixel at x=\(x) was \(bar)")
        }
        let topBarCorner = bgraPixel(scaled, x: 600, y: 0)
        #expect(topBarCorner.b == 0 && topBarCorner.g == 0 && topBarCorner.r == 0)

        // Scaling the same buffer repeatedly reuses pooled buffers and stays correct.
        for _ in 0..<5 {
            let again = try scaler.scale(source)
            #expect(bgraPixel(again, x: 320, y: 180).b == 200)
            #expect(bgraPixel(again, x: 10, y: 180).b == 0)
        }
    }

    @Test func scalerScalesSameAspectAndStretchEdgeToEdge() throws {
        let source = makeSolidBGRABuffer(width: 1280, height: 720)
        let letterbox = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360))
        let scaled = try letterbox.scale(source)
        for (x, y) in [(0, 0), (639, 0), (0, 359), (639, 359), (320, 180)] {
            let pixel = bgraPixel(scaled, x: x, y: y)
            #expect(pixel.b == 200 && pixel.g == 100 && pixel.r == 50, "pixel at \(x),\(y) was \(pixel)")
        }

        // Stretch fills the output even for a different aspect ratio.
        let stretch = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360, mode: .stretch))
        let stretched = try stretch.scale(source)
        for (x, y) in [(0, 0), (639, 0), (0, 359), (639, 359), (320, 180)] {
            let pixel = bgraPixel(stretched, x: x, y: y)
            #expect(pixel.b == 200 && pixel.g == 100 && pixel.r == 50)
        }
    }

    @Test func scalerHandles420FullAndVideoRangeBiPlanarInputs() throws {
        let scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360))
        let fullRangeSource = makeSolid420Buffer(width: 640, height: 480, videoRange: false, luma: 180, cb: 100, cr: 150)
        let fullScaled = try scaler.scale(fullRangeSource)
        #expect(CVPixelBufferGetPixelFormatType(fullScaled) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        #expect(CVPixelBufferGetWidth(fullScaled) == 640)
        #expect(CVPixelBufferGetHeight(fullScaled) == 360)
        #expect(abs(Int(lumaPixel(fullScaled, x: 320, y: 180)) - 180) <= 1)
        #expect(abs(Int(lumaPixel(fullScaled, x: 80, y: 180)) - 180) <= 1)
        // Full-range letterbox bars: luma 0; chroma neutral 128.
        #expect(lumaPixel(fullScaled, x: 40, y: 180) == 0)
        #expect(lumaPixel(fullScaled, x: 600, y: 180) == 0)
        let chroma = chromaPixel(fullScaled, x: 160, y: 90)
        #expect(abs(Int(chroma.cb) - 100) <= 1)
        #expect(abs(Int(chroma.cr) - 150) <= 1)
        let barChroma = chromaPixel(fullScaled, x: 20, y: 90)
        #expect(barChroma.cb == 128 && barChroma.cr == 128)

        let videoRangeSource = makeSolid420Buffer(width: 640, height: 480, videoRange: true, luma: 180, cb: 100, cr: 150)
        let videoScaled = try scaler.scale(videoRangeSource)
        #expect(CVPixelBufferGetPixelFormatType(videoScaled) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(abs(Int(lumaPixel(videoScaled, x: 320, y: 180)) - 180) <= 1)
        // Video-range letterbox bars: luma 16 (black).
        #expect(lumaPixel(videoScaled, x: 40, y: 180) == 16)
        #expect(lumaPixel(videoScaled, x: 600, y: 180) == 16)
    }

    @Test func scalerRejectsUnsupportedPixelFormat() throws {
        let scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 640, height: 360))
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_OneComponent8,
            nil,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)
        #expect(throws: HKSVFrameScalerError.unsupportedPixelFormat(kCVPixelFormatType_OneComponent8)) {
            _ = try scaler.scale(buffer)
        }
    }

    @Test func hevcCodecStringFormattingHelpers() {
        // RFC 6381 lists general_profile_compatibility_flags bit-reversed: 0x60000000 -> 6.
        #expect(HKSVHEVCCodecString.reverseBits32(0x6000_0000) == 6)
        #expect(HKSVHEVCCodecString.reverseBits32(0x0000_0000) == 0)
        #expect(HKSVHEVCCodecString.reverseBits32(0x8000_0000) == 1)
        // Constraint bytes drop trailing zero bytes; all-zero flags are omitted.
        #expect(HKSVHEVCCodecString.constraintBytes(0xB000_0000_0000) == "b0")
        #expect(HKSVHEVCCodecString.constraintBytes(0x9000_0000_0000) == "90")
        #expect(HKSVHEVCCodecString.constraintBytes(0xB000_0000_00FF) == "b000000000ff")
        #expect(HKSVHEVCCodecString.constraintBytes(0x0000_0000_00FF) == "0000000000ff")
        #expect(HKSVHEVCCodecString.constraintBytes(0) == nil)
        #expect(HKSVHEVCCodecString.fallback == "hvc1.1.6.L93.b0")
    }
}
