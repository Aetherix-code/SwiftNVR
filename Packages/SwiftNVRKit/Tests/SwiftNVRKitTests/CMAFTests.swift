import CoreMedia
import Foundation
import Network
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers

private func cmafTime(_ seconds: Double, timescale: Int32 = 90_000) -> CMTime {
    CMTime(value: Int64((seconds * Double(timescale)).rounded()), timescale: timescale)
}

private func cmafBox(type: String, payload: Data) -> Data {
    var data = Data()
    data.append(contentsOf: [UInt8((8 + payload.count) >> 24), UInt8((8 + payload.count) >> 16),
                             UInt8((8 + payload.count) >> 8), UInt8(8 + payload.count)])
    data.append(contentsOf: type.utf8)
    data.append(payload)
    return data
}

private func cmafBoxTypes(_ data: Data) -> [String] {
    CMAFBoxSplitter.split(data)?.map(\.type) ?? []
}

private func cmafFTYPBrands(_ data: Data) throws -> (major: String, compatible: [String]) {
    let boxes = try #require(CMAFBoxSplitter.split(data))
    let ftyp = try #require(boxes.first)
    #expect(ftyp.type == "ftyp")
    let bytes = [UInt8](ftyp.data)
    let major = String(decoding: bytes[8..<12], as: UTF8.self)
    var compatible: [String] = []
    var offset = 16
    while offset + 4 <= bytes.count {
        compatible.append(String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self))
        offset += 4
    }
    return (major, compatible)
}

private struct BitWriter {
    private var bits: [UInt8] = []
    mutating func write(_ value: UInt64, count: Int) {
        for index in stride(from: count - 1, through: 0, by: -1) {
            bits.append(UInt8((value >> index) & 1))
        }
    }
    mutating func writeUE(_ value: UInt32) {
        let code = UInt64(value) + 1
        var length = 0
        var probe = code
        while probe > 0 { length += 1; probe >>= 1 }
        for _ in 0..<(length - 1) { bits.append(0) }
        write(code, count: length)
    }
    mutating func bytes() -> Data {
        var all = bits
        all.append(1) // stop bit
        while all.count % 8 != 0 { all.append(0) }
        var data = Data()
        for chunk in stride(from: 0, to: all.count, by: 8) {
            var byte: UInt8 = 0
            for bit in all[chunk..<(chunk + 8)] { byte = (byte << 1) | bit }
            data.append(byte)
        }
        return data
    }
}

/// Minimal HEVC SPS (type 33) that `HEVCSPSParser` accepts: Main profile,
/// level 120, 4:2:0, 8-bit, 64×48, no sub-layers.
private func syntheticHEVCParameterSets() -> HEVCParameterSets {
    var writer = BitWriter()
    writer.write(0, count: 4) // sps_video_parameter_set_id
    writer.write(0, count: 3) // maxNumSubLayersMinus1
    writer.write(1, count: 1) // temporalIdNestedFlag
    writer.write(0, count: 2) // profile_space
    writer.write(0, count: 1) // tier_flag
    writer.write(1, count: 5) // profile_idc (Main)
    writer.write(0x0000_0001, count: 32) // general_profile_compatibility_flags
    writer.write(0, count: 48) // general_constraint_indicator_flags
    writer.write(120, count: 8) // level_idc
    writer.writeUE(0) // sps_seq_parameter_set_id
    writer.writeUE(1) // chroma_format_idc
    writer.writeUE(64) // pic_width_in_luma_samples
    writer.writeUE(48) // pic_height_in_luma_samples
    writer.write(0, count: 1) // conformance_window_flag
    writer.writeUE(0) // bit_depth_luma_minus8
    writer.writeUE(0) // bit_depth_chroma_minus8
    var sps = Data([0x42, 0x01])
    sps.append(writer.bytes())
    return HEVCParameterSets(
        vps: Data([0x40, 0x01, 0x10, 0x00, 0x00, 0x00]),
        sps: sps,
        pps: Data([0x44, 0x01, 0x00, 0x00])
    )
}

private func syntheticH264ParameterSets() -> H264ParameterSets {
    H264ParameterSets(
        sps: Data([0x67, 0x42, 0x00, 0x1F]),
        pps: Data([0x68, 0xCE, 0x3C, 0x80])
    )
}

private func hevcAccessUnit(_ sets: HEVCParameterSets, keyframe: Bool) -> [Data] {
    let slice: Data = keyframe
        ? Data([0x26, 0x01, 0xAA, 0xBB]) // IRAP, type 19
        : Data([0x02, 0x01, 0xCC, 0xDD]) // coded slice, type 1
    return keyframe ? [sets.vps, sets.sps, sets.pps, slice] : [slice]
}

private func h264AccessUnit(_ sets: H264ParameterSets, keyframe: Bool) -> [Data] {
    let slice: Data = keyframe
        ? Data([0x65, 0xAA, 0xBB]) // IDR, type 5
        : Data([0x41, 0xCC, 0xDD]) // non-IDR, type 1
    guard keyframe, let sps = sets.sps.first, let pps = sets.pps.first else { return [slice] }
    return [sps, pps, slice]
}

/// Feeds 2.5 s at 10 fps with keyframes every 1 s and 20 ms audio
/// packets, interleaved by timestamp (video first on ties).
private func feedSynthetic(
    _ builder: CMAFChunkBuilder,
    sets: HEVCParameterSets?,
    h264Sets: H264ParameterSets?,
    seconds: Double = 2.5
) -> [Data] {
    var segments: [Data] = []
    let frameCount = Int((seconds * 10).rounded())
    let audioCount = Int((seconds * 50).rounded())
    var frameIndex = 0
    var audioIndex = 0
    while frameIndex < frameCount || audioIndex < audioCount {
        let nextVideo = frameIndex < frameCount ? Double(frameIndex) / 10.0 : .infinity
        let nextAudio = audioIndex < audioCount ? Double(audioIndex) * 0.02 : .infinity
        if nextVideo <= nextAudio {
            let keyframe = frameIndex % 10 == 0
            if let sets {
                segments.append(contentsOf: builder.appendVideo(
                    nalUnits: hevcAccessUnit(sets, keyframe: keyframe),
                    pts: cmafTime(nextVideo),
                    duration: cmafTime(0.1),
                    isKeyframe: keyframe
                ))
            } else if let h264Sets {
                segments.append(contentsOf: builder.appendVideo(
                    nalUnits: h264AccessUnit(h264Sets, keyframe: keyframe),
                    pts: cmafTime(nextVideo),
                    duration: cmafTime(0.1),
                    isKeyframe: keyframe
                ))
            }
            frameIndex += 1
        } else {
            segments.append(contentsOf: builder.appendAudio(
                data: Data([0xFF, 0xF3, 0x80, 0x01, 0x02]),
                pts: cmafTime(nextAudio, timescale: 48_000),
                duration: cmafTime(0.02, timescale: 48_000)
            ))
            audioIndex += 1
        }
    }
    return segments
}

// MARK: - Tests

struct CMAFTests {
    // (a) Box splitting.
    @Test func boxSplitterSeparatesInitFromFirstMediaSegment() {
        let ftyp = cmafBox(type: "ftyp", payload: Data("isom".utf8) + Data([0, 0, 0, 0]) + Data("dash".utf8))
        let moov = cmafBox(type: "moov", payload: Data([1, 2, 3]))
        let styp = cmafBox(type: "styp", payload: Data("dash".utf8))
        let moof = cmafBox(type: "moof", payload: Data([4, 5]))
        let mdat = cmafBox(type: "mdat", payload: Data([6, 7, 8]))
        let combined = ftyp + moov + styp + moof + mdat

        #expect(CMAFBoxSplitter.split(combined)?.map(\.type) == ["ftyp", "moov", "styp", "moof", "mdat"])

        let split = CMAFBoxSplitter.splitInitAndMedia(combined)
        #expect(split.initSegment == ftyp + moov)
        #expect(split.mediaSegment == styp + moof + mdat)

        // Media alone has no init to split.
        let mediaOnly = CMAFBoxSplitter.splitInitAndMedia(styp + moof + mdat)
        #expect(mediaOnly.initSegment.isEmpty)
        #expect(mediaOnly.mediaSegment == nil)
        // Truncated input is malformed, not silently accepted.
        #expect(CMAFBoxSplitter.split(Data(combined.prefix(combined.count - 1))) == nil)
    }

    // (b) CMAFChunkBuilder: HEVC + Opus.
    @Test func chunkBuilderHEVCAndOpus() throws {
        let sets = syntheticHEVCParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: .opus()
        )
        let initSegment = try #require(builder.initSegment)
        let (major, compatible) = try cmafFTYPBrands(initSegment)
        #expect(major == "isom")
        for brand in ["isom", "iso6", "dash", "mmp4"] {
            #expect(compatible.contains(brand), "ftyp missing \(brand)")
        }
        #expect(cmafBoxTypes(initSegment) == ["ftyp", "moov"])

        var segments = feedSynthetic(builder, sets: sets, h264Sets: nil)
        segments.append(contentsOf: builder.finish())

        #expect(segments.count >= 1)
        for segment in segments {
            // The init segment is never re-emitted with media segments.
            #expect(cmafBoxTypes(segment) == ["styp", "moof", "mdat"])
            let bytes = [UInt8](segment)
            #expect(String(decoding: bytes[8..<12], as: UTF8.self) == "dash")
        }
        #expect(builder.initSegment == initSegment)
    }

    // (b) CMAFChunkBuilder: H.264 + AAC.
    @Test func chunkBuilderH264AndAAC() throws {
        let sets = syntheticH264ParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .h264(parameterSets: sets, width: 64, height: 48),
            audioTrack: .aac(AACAudioConfiguration(sampleRate: 48_000, channels: 1))
        )
        let initSegment = try #require(builder.initSegment)
        let (major, compatible) = try cmafFTYPBrands(initSegment)
        #expect(major == "isom")
        #expect(compatible.contains("dash"))

        var segments = feedSynthetic(builder, sets: nil, h264Sets: sets)
        segments.append(contentsOf: builder.finish())
        #expect(segments.count >= 1)
        for segment in segments {
            #expect(cmafBoxTypes(segment) == ["styp", "moof", "mdat"])
        }
    }

    // (b) Video-only: missing audio must not block video segments.
    @Test func chunkBuilderVideoOnlyEmitsWithoutAudio() throws {
        let sets = syntheticHEVCParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: nil
        )
        var segments: [Data] = []
        for frame in 0..<25 {
            let keyframe = frame % 10 == 0
            segments.append(contentsOf: builder.appendVideo(
                nalUnits: hevcAccessUnit(sets, keyframe: keyframe),
                pts: cmafTime(Double(frame) / 10.0),
                duration: cmafTime(0.1),
                isKeyframe: keyframe
            ))
        }
        #expect(segments.count >= 1)
        #expect(cmafBoxTypes(segments[0]) == ["styp", "moof", "mdat"])
    }

    @Test func ingestErrorStatusMapping() {
        #expect(CMAFIngestError.fromHTTPStatus(400) == .httpBadRequest)
        #expect(CMAFIngestError.fromHTTPStatus(400).code == 15)
        #expect(CMAFIngestError.fromHTTPStatus(401) == .httpInvalidToken)
        #expect(CMAFIngestError.fromHTTPStatus(401).code == 16)
        #expect(CMAFIngestError.fromHTTPStatus(415) == .httpUnsupportedMediaType)
        #expect(CMAFIngestError.fromHTTPStatus(415).code == 21)
        #expect(CMAFIngestError.fromHTTPStatus(503) == .httpServiceUnavailable)
        #expect(CMAFIngestError.fromHTTPStatus(503).code == 25)
        #expect(CMAFIngestError.fromHTTPStatus(200) == .httpError(statusCode: 200))
    }

}
