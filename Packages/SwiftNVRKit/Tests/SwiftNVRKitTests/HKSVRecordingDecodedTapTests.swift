import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import SwiftNVRKit

private struct HKSVRecordingTappedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let timestamp: CMTime
    let width: Int
    let height: Int
    let pixelFormat: OSType
    let firstByteSum: Int
}

extension HKSVRecordingTests {
    @Test func cameraPipelineDecodedFrameTapReceivesEveryFrameIndependentlyOfPreview() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 14)

        // First access unit carries only SPS/PPS (like cameras that signal parameter sets out of
        // band); the remaining access units are the encoder's frames.
        var sequence: UInt16 = 1
        var timestamp: UInt32 = 90_000
        var packets: [Data] = []
        packets += RTPTestPacketizer.packets(for: [stream.sps, stream.pps], timestamp: timestamp, sequenceStart: &sequence)
        timestamp += 3_000
        for accessUnit in stream.accessUnits {
            packets += RTPTestPacketizer.packets(for: accessUnit, timestamp: timestamp, sequenceStart: &sequence)
            timestamp += 3_000
        }

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: packets)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "Decoded Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: true
        )
        // Throttle UI previews to one frame per 10 s: the decoded tap must still see every frame.
        pipeline.setPreviewInterval(10)

        let tapped = HKSVRecordingCollector<HKSVRecordingTappedFrame>()
        pipeline.setDecodedFrameTap { pixelBuffer, timestamp in
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
            var byteSum = 0
            if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
               let luma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
                let row = luma.assumingMemoryBound(to: UInt8.self)
                byteSum = Int(row[0]) + Int(row[1]) + Int(row[2]) + Int(row[3])
            } else if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let row = base.assumingMemoryBound(to: UInt8.self)
                byteSum = Int(row[0]) + Int(row[1]) + Int(row[2]) + Int(row[3])
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            // Keep the pixel buffer reference to prove it stays valid after the callback returns.
            tapped.append(HKSVRecordingTappedFrame(
                pixelBuffer: pixelBuffer,
                timestamp: timestamp,
                width: width,
                height: height,
                pixelFormat: format,
                firstByteSum: byteSum
            ))
        }

        var previewFrameCount = 0
        var updateCount = 0
        for await update in pipeline.updates() {
            updateCount += 1
            if update.frame != nil { previewFrameCount += 1 }
        }
        #expect(updateCount > 0)
        // Preview throttling limited UI frames to the first decoded frame.
        #expect(previewFrameCount == 1)

        let frames = tapped.values
        #expect(frames.count == stream.accessUnits.count)
        #expect(frames.count == 14)

        // Timestamps match the recorder / video-tap presentation timeline (90 kHz, 1/30 s steps)
        // and are strictly monotonic.
        for (index, frame) in frames.enumerated() {
            let expected = CMTime(value: CMTimeValue((index + 1) * 3_000), timescale: 90_000)
            #expect(frame.timestamp == expected)
            #expect(frame.width == 640)
            #expect(frame.height == 360)
            #expect(frame.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            if index > 0 {
                #expect(CMTimeCompare(frame.timestamp, frames[index - 1].timestamp) > 0)
                #expect(abs(CMTimeGetSeconds(CMTimeSubtract(frame.timestamp, frames[index - 1].timestamp)) - 1.0 / 30.0) < 1e-9)
            }
        }

        // Pixel buffers retained by the tap are still readable after the stream ended.
        for frame in frames {
            CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
            let base = CVPixelBufferGetBaseAddressOfPlane(frame.pixelBuffer, 0)
            CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly)
            #expect(base != nil)
            #expect(CVPixelBufferGetWidth(frame.pixelBuffer) == 640)
            #expect(frame.firstByteSum > 0)
        }

        // Clearing the tap stops delivery and is safe after the reader loop has finished.
        pipeline.setDecodedFrameTap(nil)
        #expect(tapped.count == 14)
    }
}
