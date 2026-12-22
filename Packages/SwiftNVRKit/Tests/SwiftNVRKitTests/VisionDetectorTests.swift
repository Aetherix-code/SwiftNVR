import AppKit
import CoreGraphics
import CoreText
import CoreVideo
import Testing
@testable import SwiftNVRKit

@Suite("VisionDetector")
struct VisionDetectorTests {
    /// Renders white text onto a black 800×600 canvas using Core Graphics and Core Text.
    private func textImage(_ text: String) -> CGImage {
        let width = 800
        let height = 600
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 120, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = CGPoint(x: 100, y: 240) // bottom-left origin, lower-middle of the frame
        CTLineDraw(line, context)
        return context.makeImage()!
    }

    private func pixelBuffer(from image: CGImage) -> CVPixelBuffer {
        let width = image.width
        let height = image.height
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer
        )
        precondition(status == kCVReturnSuccess && buffer != nil)
        let bufferValue = buffer!
        CVPixelBufferLockBaseAddress(bufferValue, [])
        defer { CVPixelBufferUnlockBaseAddress(bufferValue, []) }
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(bufferValue),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(bufferValue),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bufferValue
    }

    @Test("detects rendered text and reports top-left normalized coordinates")
    func detectsTextInImage() async throws {
        let detector = VisionDetector(enabledClasses: [.text], minimumConfidence: 0.3)
        let detections = try await detector.detect(in: textImage("EXIT 42"))

        let textDetection = try #require(detections.first { $0.objectClass == .text })
        #expect(textDetection.text?.isEmpty == false)
        #expect(textDetection.text?.contains("EXIT") == true || textDetection.text?.contains("42") == true)
        #expect(textDetection.confidence >= 0.3)

        let box = textDetection.boundingBox
        #expect(box.minX >= 0 && box.maxX <= 1)
        #expect(box.minY >= 0 && box.maxY <= 1)
        // Drawn in the lower half of a bottom-left-origin canvas → upper-middle in top-left space,
        // centred horizontally around x ≈ 0.4.
        #expect(abs(box.midY - 0.5) < 0.25)
        #expect(abs(box.midX - 0.4) < 0.3)
        #expect(textDetection.label == "text \(textDetection.confidenceText)")
    }

    @Test("detects text in a BGRA pixel buffer")
    func detectsTextInPixelBuffer() async throws {
        let buffer = pixelBuffer(from: textImage("EXIT 42"))
        let detector = VisionDetector(enabledClasses: [.text], minimumConfidence: 0.3)
        let detections = try await detector.detect(in: buffer)

        let textDetection = try #require(detections.first { $0.objectClass == .text })
        #expect(textDetection.text?.contains("EXIT") == true || textDetection.text?.contains("42") == true)
    }

    @Test("only enabled classes run")
    func respectsEnabledClasses() async throws {
        let image = textImage("EXIT 42")

        let textOnly = VisionDetector(enabledClasses: [.text], minimumConfidence: 0.3)
        let textDetections = try await textOnly.detect(in: image)
        #expect(textDetections.contains { $0.objectClass == .text })

        let withoutText = VisionDetector(enabledClasses: [.person, .animal, .face], minimumConfidence: 0.3)
        let otherDetections = try await withoutText.detect(in: image)
        #expect(!otherDetections.contains { $0.objectClass == .text })
    }

    @Test("confidence and area thresholds filter results")
    func thresholds() async throws {
        let image = textImage("EXIT 42")

        let strict = VisionDetector(enabledClasses: [.text], minimumConfidence: 1.01)
        #expect(try await strict.detect(in: image).isEmpty)

        let hugeMinArea = VisionDetector(enabledClasses: [.text], minimumConfidence: 0.3, minimumAreaPercent: 100)
        #expect(try await hugeMinArea.detect(in: image).isEmpty)
    }

    @Test("settings configure the detector")
    func settingsConfiguration() {
        var settings = AppSettings()
        settings.enabledObjects = [.person, .face]
        settings.confidence = 0.7
        settings.minObjectSize = 0.5

        let detector = VisionDetector(settings: settings)
        #expect(detector.enabledClasses == [.person, .face])
        #expect(detector.minimumConfidence == 0.7)
        #expect(detector.minimumAreaPercent == 0.5)
    }
}
