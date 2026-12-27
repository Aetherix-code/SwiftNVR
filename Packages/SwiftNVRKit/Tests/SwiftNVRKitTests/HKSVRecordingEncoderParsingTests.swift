import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

extension HKSVRecordingTests {
    /// Regression: AVCC length prefixes for NAL units of 256...511 bytes begin with `00 00 01`
    /// and used to be mistaken for Annex-B start codes, corrupting ~300 byte frames.
    @Test func hevcEncoderParsesAVCCLengthsThatResembleAnnexBStartCodes() throws {
        // NAL lengths 257, 323, 324, 330 and 502 bytes all have a 4-byte big-endian length prefix
        // whose first three bytes are 00 00 01.
        for payloadCount in [255, 321, 322, 328, 500] {
            let nal = Data([0x02, 0x01]) + Data(repeating: 0xAB, count: payloadCount)
            let avcc = MP4NALUnits.lengthPrefixedData(from: [nal])
            #expect(Array(avcc.prefix(3)) == [0x00, 0x00, 0x01])
            let parsed = try HEVCEncoder.parseNALUnits(from: avcc)
            #expect(parsed == [nal])
            #expect(parsed.first?.count == nal.count)
            #expect(parsed.first?.prefix(2) == Data([0x02, 0x01]))
        }

        // Multi-NAL AVCC access unit: parameter sets plus a ~330 byte slice.
        let vps = Data([0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF])
        let sps = Data([0x42, 0x01, 0x01, 0x01, 0x60, 0x01])
        let pps = Data([0x44, 0x01, 0xC1, 0x72])
        let slice = Data([0x02, 0x01]) + Data(repeating: 0x5A, count: 328)
        let accessUnit = MP4NALUnits.lengthPrefixedData(from: [vps, sps, pps, slice])
        #expect(try HEVCEncoder.parseNALUnits(from: accessUnit) == [vps, sps, pps, slice])

        // Genuine Annex-B (3- and 4-byte start codes) still parses.
        let annexB3 = Data([0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01])
        #expect(try HEVCEncoder.parseNALUnits(from: annexB3) == [Data([0x40, 0x01, 0x0C]), Data([0x42, 0x01, 0x01])])
        let annexB4 = MP4NALUnits.annexBData(from: [vps, sps, pps])
        #expect(try HEVCEncoder.parseNALUnits(from: annexB4) == [vps, sps, pps])

        // Malformed data still fails.
        #expect(throws: HEVCEncoderError.malformedEncodedData) {
            _ = try HEVCEncoder.parseNALUnits(from: Data([0x00, 0x00, 0x00, 0x10, 0x01]))
        }
        #expect(throws: HEVCEncoderError.malformedEncodedData) {
            _ = try HEVCEncoder.parseNALUnits(from: Data([0x00, 0x00, 0x00, 0x05, 0x02, 0x01]))
        }
    }

    /// End-to-end regression at low bitrate/320x180 where hardware encoder frames land in the
    /// 256...511 byte range: every emitted frame must be valid AVCC with a VCL NAL unit.
    @Test func hevcEncoderLowBitrateFramesStayValidAVCC() throws {
        let configuration = HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 100_000,
            keyFrameInterval: 30,
            keyFrameIntervalDuration: 2.0
        )
        let encoder = try HEVCEncoder(configuration: configuration)
        // Scaled 640x360 test-pattern frames land in the 256...511 byte range at 250 kbps
        // (the same path the HKSV recording pipeline uses).
        let scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: 320, height: 180, mode: .stretch))
        var frames: [EncodedHEVCFrame] = []
        for index in 0..<60 {
            let source = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: index)
            let buffer = try scaler.scale(source)
            let pts = CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000)
            frames.append(contentsOf: try encoder.encode(buffer, presentationTimestamp: pts))
        }
        frames.append(contentsOf: try encoder.flush())
        encoder.invalidate()
        #expect(frames.count == 60)
        var sawMimickingLength = false
        for (index, frame) in frames.enumerated() {
            let units = try #require(MP4NALUnits.splitLengthPrefixed(frame.data))
            #expect(MP4NALUnits.lengthPrefixedData(from: units) == frame.data)
            let types = units.compactMap { $0.first.map { Int(($0 >> 1) & 0x3F) } }
            #expect(types.contains { $0 <= 31 }, "frame \(index) has no VCL NAL: \(types)")
            if frame.isSyncSample {
                #expect(Array(types.prefix(3)) == [32, 33, 34])
            } else {
                #expect(!types.contains(32) && !types.contains(33) && !types.contains(34))
            }
            let prefix = [UInt8](frame.data.prefix(4))
            if prefix.count == 4, prefix[0] == 0, prefix[1] == 0, prefix[2] == 1 {
                sawMimickingLength = true
            }
        }
        // The low-bitrate stream exercises 256...511 byte NAL units (prefix 00 00 01 xx).
        #expect(sawMimickingLength)
    }
}
