import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Synthetic HEVC NAL helpers

private func hevcNAL(type: Int, payload: [UInt8] = [0x11, 0x22, 0x33]) -> Data {
    // 2-byte header: forbidden bit 0, 6-bit type, LayerId 0, TID+1 = 1.
    Data([UInt8(type << 1), 0x01] + payload)
}

private var hevcVPS: Data { hevcNAL(type: 32, payload: [0x20, 0x01, 0x0F, 0x40]) }
private var hevcSPS: Data { hevcNAL(type: 33, payload: [0x59, 0x80, 0x01, 0x02]) }
private var hevcPPS: Data { hevcNAL(type: 34, payload: [0x02, 0x40, 0xA0]) }

@Suite("HEVC ingest")
struct HEVCIngestTests {
    @Test("HEVCParameterSets collects VPS/SPS/PPS from raw NAL units in any order")
    func parameterSetsFromNALUnits() throws {
        let idr = hevcNAL(type: 19, payload: [0x9A])
        let sets = try HEVCParameterSets(nalUnits: [hevcPPS, idr, hevcSPS, hevcVPS])
        #expect(sets.vps == hevcVPS)
        #expect(sets.sps == hevcSPS)
        #expect(sets.pps == hevcPPS)
        #expect(sets.all == [hevcVPS, hevcSPS, hevcPPS])
        #expect(sets.isValid)
    }

    @Test("HEVCParameterSets throws when a parameter set is missing")
    func parameterSetsMissingThrows() {
        #expect(throws: FragmentedMP4MuxerError.self) {
            try HEVCParameterSets(nalUnits: [hevcVPS, hevcSPS])
        }
        #expect(throws: FragmentedMP4MuxerError.self) {
            try HEVCParameterSets(nalUnits: [hevcNAL(type: 19)])
        }
        #expect(throws: FragmentedMP4MuxerError.self) {
            try HEVCParameterSets(nalUnits: [])
        }
    }

    @Test("HEVC depacketizer passes through single NAL unit packets")
    func singleNALUnit() throws {
        var depacketizer = HEVCDepacketizer()
        let pushed = depacketizer.push(
            RTPTestPacketizer.packet(payload: hevcSPS, marker: false, timestamp: 42, sequence: 7)
        )
        let result = try #require(pushed)
        #expect(result.nalUnits == [hevcSPS])
        #expect(!result.endOfAccessUnit)
        #expect(result.timestamp == 42)
        #expect(result.containsParameterSets)
        #expect(!result.isKeyframe)
        #expect(!result.hasPicture)
    }

    @Test("HEVC depacketizer expands an Aggregation Packet with multiple NAL units")
    func aggregationPacket() throws {
        var payload = Data([UInt8(48 << 1), 0x01]) // AP payload header (type 48)
        for nal in [hevcVPS, hevcSPS, hevcPPS] {
            let length = UInt16(nal.count)
            payload.append(UInt8(length >> 8))
            payload.append(UInt8(length & 0xFF))
            payload.append(nal)
        }
        var depacketizer = HEVCDepacketizer()
        let pushed = depacketizer.push(
            RTPTestPacketizer.packet(payload: payload, marker: true, timestamp: 100, sequence: 1)
        )
        let result = try #require(pushed)
        #expect(result.nalUnits == [hevcVPS, hevcSPS, hevcPPS])
        #expect(result.endOfAccessUnit)
        #expect(result.containsParameterSets)
        #expect(result.hasParameterSets)
        #expect(result.isParameterSetOnly)
        #expect(!result.isKeyframe)
        #expect(HEVCDepacketizer.containsParameterSets(result.nalUnits))
    }

    @Test("HEVC depacketizer reassembles a Fragmentation Unit split across three packets")
    func fragmentationUnitAcrossThreePackets() throws {
        // A 19-byte IDR NAL unit (2-byte header + 17 payload bytes).
        var original = hevcNAL(type: 19)
        original.append(contentsOf: [UInt8](0x30...0x40))
        let payloadBytes = Array(original.dropFirst(2)) // FU carries only the payload
        let chunks = [
            Array(payloadBytes[0..<6]),
            Array(payloadBytes[6..<12]),
            Array(payloadBytes[12...]),
        ]

        var depacketizer = HEVCDepacketizer()
        var outputs: [Data] = []
        for (index, chunk) in chunks.enumerated() {
            let isStart = index == 0
            let isEnd = index == chunks.count - 1
            var fuHeader = UInt8(19)
            if isStart { fuHeader |= 0x80 }
            if isEnd { fuHeader |= 0x40 }
            var fuPayload = Data([UInt8(49 << 1), 0x01, fuHeader]) // FU header (type 49)
            fuPayload.append(contentsOf: chunk)
            let result = depacketizer.push(
                RTPTestPacketizer.packet(payload: fuPayload, marker: isEnd, timestamp: 900, sequence: UInt16(10 + index))
            )
            outputs += result?.nalUnits ?? []
            if isEnd {
                #expect(result?.endOfAccessUnit == true)
            } else {
                #expect(result?.nalUnits.isEmpty == true)
                #expect(result?.endOfAccessUnit == false)
            }
        }
        #expect(outputs == [original])
        #expect(HEVCDepacketizer.isKeyframe(original))
    }

    @Test("HEVC depacketizer handles FU fragments carrying a DONL when max-don-diff is set")
    func fragmentationUnitWithDONL() throws {
        let original = hevcNAL(type: 20, payload: [0x01, 0x02, 0x03, 0x04])
        let payloadBytes = Array(original.dropFirst(2))
        var depacketizer = HEVCDepacketizer(maxDONDiff: 1)

        var startPayload = Data([UInt8(49 << 1), 0x01, 0x80 | 20, 0x00, 0x05]) // S=1, DONL
        startPayload.append(contentsOf: payloadBytes[0..<2])
        var endPayload = Data([UInt8(49 << 1), 0x01, 0x40 | 20]) // E=1, no DONL
        endPayload.append(contentsOf: payloadBytes[2...])

        _ = depacketizer.push(RTPTestPacketizer.packet(payload: startPayload, marker: false, timestamp: 1, sequence: 1))
        let pushedEnd = depacketizer.push(
            RTPTestPacketizer.packet(payload: endPayload, marker: true, timestamp: 1, sequence: 2)
        )
        let result = try #require(pushedEnd)
        #expect(result.nalUnits == [original])
        #expect(result.isKeyframe)
    }

    @Test("HEVC keyframe detection recognises IDR types 19 and 20 only")
    func keyframeDetection() throws {
        var depacketizer = HEVCDepacketizer()
        for (type, expectsKeyframe) in [(19, true), (20, true), (21, false), (1, false), (0, false)] {
            let pushed = depacketizer.push(
                RTPTestPacketizer.packet(payload: hevcNAL(type: type), marker: true, timestamp: 1, sequence: UInt16(type + 1))
            )
            let result = try #require(pushed)
            #expect(result.isKeyframe == expectsKeyframe)
            #expect(result.hasPicture)
            #expect(!result.containsParameterSets)
        }
        #expect(depacketizer.push(Data([0x00, 0x01])) == nil) // not RTP
    }

    @Test("EncodedVideoFrame recognises HEVC parameter sets and defaults to H.264")
    func encodedVideoFrameCodec() {
        let hevcFrame = EncodedVideoFrame(
            nalUnits: [hevcVPS, hevcSPS, hevcPPS],
            timestamp: .zero,
            isKeyframe: false,
            codec: .hevc
        )
        #expect(hevcFrame.codec == .hevc)
        #expect(hevcFrame.containsParameterSets)
        #expect(hevcFrame.isParameterSetOnly)
        #expect(!hevcFrame.hasPicture)

        let hevcSlice = EncodedVideoFrame(
            nalUnits: [hevcNAL(type: 19)],
            timestamp: .zero,
            isKeyframe: true,
            codec: .hevc
        )
        #expect(!hevcSlice.containsParameterSets)
        #expect(!hevcSlice.isParameterSetOnly)
        #expect(hevcSlice.hasPicture)
        #expect(EncodedVideoFrame.isKeyframeNal(hevcNAL(type: 20), codec: .hevc))
        #expect(!EncodedVideoFrame.isKeyframeNal(hevcNAL(type: 21), codec: .hevc))

        // Existing construction sites keep compiling with the default codec.
        let h264Frame = EncodedVideoFrame(nalUnits: [Data([0x67, 0x42])], timestamp: .zero, isKeyframe: false)
        #expect(h264Frame.codec == .h264)
        #expect(h264Frame.containsParameterSets)
        #expect(!EncodedVideoFrame.isParameterSet(hevcVPS, codec: .h264))
    }

    @Test("SDP parser extracts an H.265 track with inline parameter sets")
    func sdpHEVCInlineParameterSets() throws {
        let sdp = [
            "v=0",
            "o=- 0 0 IN IP4 192.168.1.42",
            "s=Media Server",
            "t=0 0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H265/90000",
            "a=fmtp:96 profile-id=1; level-id=120; min-ltr=0; max-hrd-cpb=0; packetization-mode=1; sprop-max-don-diff=0; sprop-parameter-sets-inline=\(hevcVPS.base64EncodedString()),\(hevcSPS.base64EncodedString()),\(hevcPPS.base64EncodedString())",
            "a=framesize:96 1920-1080",
            "a=control:trackID=0",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        #expect(info.codec == .hevc)
        #expect(info.payloadType == 96)
        #expect(info.clockRate == 90000)
        #expect(info.control == "trackID=0")
        #expect(info.width == 1920)
        #expect(info.height == 1080)
        #expect(info.vps == [hevcVPS])
        #expect(info.sps == [hevcSPS])
        #expect(info.pps == [hevcPPS])
        #expect(info.parameterSets == [hevcVPS, hevcSPS, hevcPPS])
        #expect(info.packetizationMode == 1)
        #expect(info.profileID == 0x01)
        #expect(info.levelID == 0x120)
        #expect(info.minLTR == 0)
        #expect(info.maxHRDCPB == 0)
        #expect(info.maxDONDiff == 0)

        let track = info.videoTrack
        #expect(track.codec == .hevc)
        #expect(track.isHEVC)
        #expect(track.parameterSets == [hevcVPS, hevcSPS, hevcPPS])
        #expect(track.packetizationMode == 1)

        // The inline sets must feed HEVCParameterSets directly.
        let sets = try HEVCParameterSets(nalUnits: info.parameterSets)
        #expect(sets.vps == hevcVPS)
        #expect(sets.sps == hevcSPS)
        #expect(sets.pps == hevcPPS)
    }

    @Test("SDP parser keeps the H.264 path and captures Opus audio")
    func sdpH264WithOpus() throws {
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=Z2QAMqzSAKAC1oQAAA+kAAG18hA=,aOqPLA==",
            "a=control:trackID=0",
            "m=audio 0 RTP/AVP 111",
            "a=rtpmap:111 opus/48000/2",
            "a=fmtp:111 minptime=10; useinbandfec=1",
            "a=control:trackID=1",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        #expect(info.codec == .h264)
        #expect(info.packetizationMode == 1)
        #expect(!info.sps.isEmpty)
        #expect(!info.pps.isEmpty)

        let audio = try #require(info.audio)
        #expect(audio.codec == .opus)
        #expect(audio.payloadType == 111)
        #expect(audio.clockRate == 48000)
        #expect(audio.channels == 2)
        #expect(audio.control == "trackID=1")

        let captured = try #require(info.audioCodecInfo)
        #expect(captured.codec == .opus)
        #expect(captured.payloadType == 111)
        #expect(captured.clockRate == 48000)
        #expect(captured.sampleRate == 48000)
        #expect(captured.channels == 2)
        #expect(captured.audioSpecificConfig == nil)
        #expect(captured.isOpus)
        #expect(captured.opusConfiguration?.channels == 2)
        #expect(captured.opusConfiguration?.inputSampleRate == 48000)
        #expect(captured.aacConfiguration == nil)
    }

    @Test("SDP parser captures AAC AudioSpecificConfig for pass-through")
    func sdpAACAudioCodecInfo() throws {
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=control:track1",
            "m=audio 0 RTP/AVP 97",
            "a=rtpmap:97 MPEG4-GENERIC/16000",
            "a=fmtp:97 streamtype=5;profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;indexdeltalength=3;config=1408",
            "a=control:track2",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        let captured = try #require(info.audioCodecInfo)
        #expect(captured.codec == .aac)
        #expect(captured.clockRate == 16000)
        #expect(captured.channels == 1)
        #expect(captured.audioSpecificConfig == Data([0x14, 0x08]))
        #expect(captured.config == Data([0x14, 0x08]))
        #expect(captured.aacConfiguration?.audioSpecificConfig == Data([0x14, 0x08]))
        #expect(captured.aacConfiguration?.sampleRate == 16000)
        #expect(captured.opusConfiguration == nil)
    }

    @Test("HEVCDecoder decodes frames produced by HEVCEncoder")
    func hevcDecoderDecodesEncodedFrames() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 1,
            prependParameterSetsToKeyFrames: true
        ))
        var encoded: [EncodedHEVCFrame] = []
        for index in 0..<5 {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            encoded.append(contentsOf: try encoder.encode(
                buffer, presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30)
            ))
        }
        encoded.append(contentsOf: try encoder.flush())
        let decoder = HEVCDecoder()
        var decoded = 0
        for frame in encoded {
            decoded += try decoder.decode(accessUnit: frame.nalUnits).count
        }
        #expect(decoded > 0)
        #expect(decoder.dimensions?.width == 320)
        #expect(decoder.dimensions?.height == 180)
    }

    @Test("HEVCDecoder ignores parameter-set-only and AUD-only access units")
    func hevcDecoderIgnoresMetadataOnlyUnits() throws {
        let decoder = HEVCDecoder()
        #expect(try decoder.decode(accessUnit: []).isEmpty)
        #expect(try decoder.decode(accessUnit: [hevcNAL(type: 35)]).isEmpty) // AUD
        #expect(try decoder.decode(accessUnit: [hevcNAL(type: 39)]).isEmpty) // SEI
        #expect(decoder.dimensions == nil)
    }
}
