import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Box parsing helpers

private struct ParsedHvcC {
    let configurationVersion: UInt8
    let profileByte: UInt8
    let compatibilityFlags: UInt32
    let constraintIndicatorFlags: UInt64
    let levelIDC: UInt8
    let chromaFormat: UInt8
    let bitDepthLumaMinus8: UInt8
    let bitDepthChromaMinus8: UInt8
    let lengthSizeMinusOne: UInt8
    let arrays: [(type: UInt8, completeness: Bool, nals: [Data])]
}

private func parseHvcC(_ box: HKSVTestBox) -> ParsedHvcC {
    let payload = box.payload
    let profileByte = payload[1]
    let compatibility = hksvReadU32(payload, 2)
    let constraint = UInt64(hksvReadU16(payload, 6)) << 32 | UInt64(hksvReadU32(payload, 8))
    let level = payload[12]
    let chroma = payload[16] & 0x03
    let lumaDepth = payload[17] & 0x07
    let chromaDepth = payload[18] & 0x07
    let packed = payload[21]
    let arrayCount = Int(payload[22])
    var arrays: [(type: UInt8, completeness: Bool, nals: [Data])] = []
    var offset = 23
    for _ in 0..<arrayCount {
        let header = payload[offset]
        let count = Int(hksvReadU16(payload, offset + 1))
        offset += 3
        var nals: [Data] = []
        for _ in 0..<count {
            let length = Int(hksvReadU16(payload, offset))
            offset += 2
            nals.append(payload.subdata(in: (payload.startIndex + offset)..<(payload.startIndex + offset + length)))
            offset += length
        }
        arrays.append((type: header & 0x3F, completeness: (header & 0x80) != 0, nals: nals))
    }
    return ParsedHvcC(
        configurationVersion: payload[0],
        profileByte: profileByte,
        compatibilityFlags: compatibility,
        constraintIndicatorFlags: constraint,
        levelIDC: level,
        chromaFormat: chroma,
        bitDepthLumaMinus8: lumaDepth,
        bitDepthChromaMinus8: chromaDepth,
        lengthSizeMinusOne: packed & 0x03,
        arrays: arrays
    )
}

private struct ParsedAvcC {
    let configurationVersion: UInt8
    let profileIndication: UInt8
    let profileCompatibility: UInt8
    let levelIndication: UInt8
    let lengthSizeMinusOne: UInt8
    let sps: [Data]
    let pps: [Data]
}

private func parseAvcC(_ box: HKSVTestBox) -> ParsedAvcC {
    let payload = box.payload
    let lengthSizeMinusOne = payload[4] & 0x03
    let spsCount = Int(payload[5] & 0x1F)
    var offset = 6
    var sps: [Data] = []
    for _ in 0..<spsCount {
        let length = Int(hksvReadU16(payload, offset))
        offset += 2
        sps.append(payload.subdata(in: (payload.startIndex + offset)..<(payload.startIndex + offset + length)))
        offset += length
    }
    let ppsCount = Int(payload[offset])
    offset += 1
    var pps: [Data] = []
    for _ in 0..<ppsCount {
        let length = Int(hksvReadU16(payload, offset))
        offset += 2
        pps.append(payload.subdata(in: (payload.startIndex + offset)..<(payload.startIndex + offset + length)))
        offset += length
    }
    return ParsedAvcC(
        configurationVersion: payload[0],
        profileIndication: payload[1],
        profileCompatibility: payload[2],
        levelIndication: payload[3],
        lengthSizeMinusOne: lengthSizeMinusOne,
        sps: sps,
        pps: pps
    )
}

/// Parses the nested ES/DecoderConfig/DecoderSpecific/SL descriptors in an `esds` box.
private func parseEsds(_ box: HKSVTestBox) -> [UInt8: Data] {
    let data = box.payload
    var result: [UInt8: Data] = [:]

    func readLength(_ index: inout Int, _ end: Int) -> Int {
        var length = 0
        for _ in 0..<4 where index < end {
            let byte = data[data.startIndex + index]
            index += 1
            length = (length << 7) | Int(byte & 0x7F)
            if byte & 0x80 == 0 { break }
        }
        return length
    }

    func parseDescriptors(_ start: Int, _ end: Int) {
        var index = start
        while index < end {
            let tag = data[data.startIndex + index]
            index += 1
            let length = readLength(&index, end)
            let payloadEnd = min(end, index + length)
            let payload = data.subdata(in: (data.startIndex + index)..<(data.startIndex + payloadEnd))
            result[tag] = payload
            if tag == 0x03, payload.count >= 3 {
                // ES_ID(2) + flags(1); our writer emits no optional fields (flags == 0).
                parseDescriptors(index + 3, payloadEnd)
            } else if tag == 0x04, payload.count >= 13 {
                // objectTypeIndication(1) + streamType(1) + bufferSizeDB(3) + maxBitrate(4) +
                // avgBitrate(4) precede DecoderSpecificInfo/SLConfig descriptors.
                parseDescriptors(index + 13, payloadEnd)
            }
            index = payloadEnd
        }
    }

    // Skip the 4-byte FullBox version/flags header.
    parseDescriptors(4, data.count)
    return result
}

private struct ParsedTrun {
    let sampleCount: Int
    let dataOffset: Int32
    let entries: [(duration: UInt32, size: UInt32, flags: UInt32)]
}

private func parseTrun(_ box: HKSVTestBox) -> ParsedTrun {
    let payload = box.payload
    let sampleCount = Int(hksvReadU32(payload, 4))
    let dataOffset = hksvReadI32(payload, 8)
    var entries: [(duration: UInt32, size: UInt32, flags: UInt32)] = []
    entries.reserveCapacity(sampleCount)
    for index in 0..<sampleCount {
        let base = 12 + index * 12
        entries.append((
            duration: hksvReadU32(payload, base),
            size: hksvReadU32(payload, base + 4),
            flags: hksvReadU32(payload, base + 8)
        ))
    }
    return ParsedTrun(sampleCount: sampleCount, dataOffset: dataOffset, entries: entries)
}

private func tfdtValue(_ box: HKSVTestBox) -> UInt64 {
    hksvReadU64(box.payload, 4)
}

private func mfhdSequence(_ box: HKSVTestBox) -> UInt32 {
    hksvReadU32(box.payload, 4)
}

private func stypBrands(_ box: HKSVTestBox) -> (major: String, minor: UInt32, compatible: [String]) {
    let major = hksvString(fromFourCC: hksvReadU32(box.payload, 0))
    let minor = hksvReadU32(box.payload, 4)
    var compatible: [String] = []
    var offset = 8
    while offset + 4 <= box.payload.count {
        compatible.append(hksvString(fromFourCC: hksvReadU32(box.payload, offset)))
        offset += 4
    }
    return (major, minor, compatible)
}

private func expectedHEVCVideoSampleData(_ frame: EncodedHEVCFrame) -> Data {
    guard frame.containsParameterSets else { return frame.data }
    let units = (MP4NALUnits.splitLengthPrefixed(frame.data) ?? []).filter { unit in
        guard let first = unit.first else { return false }
        let type = Int((first >> 1) & 0x3F)
        return type != 32 && type != 33 && type != 34
    }
    return MP4NALUnits.lengthPrefixedData(from: units)
}

/// Generates real Opus packets (20 ms, mono, 24 kHz capture input) with `HAPAudioEncoder`.
private func makeOpusPackets(count: Int) throws -> [Data] {
    let encoder = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 1, bitrate: 24_000))
    var packets: [Data] = []
    var sampleIndex = 0
    var chunks = 0
    let chunkFrames = 480
    while packets.count < count, chunks < count * 2 + 10 {
        var samples = [Float](repeating: 0, count: chunkFrames)
        for index in 0..<chunkFrames {
            samples[index] = 0.25 * Float(sin(Double(sampleIndex + index) * 2 * .pi * 440 / 24_000))
        }
        let timestamp = CMTime(value: CMTimeValue(sampleIndex), timescale: 24_000)
        sampleIndex += chunkFrames
        chunks += 1
        let channelData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let chunk = AudioChunk(sampleRate: 24_000, channels: [channelData], frameCount: chunkFrames)
        packets.append(contentsOf: try encoder.encode(chunk, timestamp: timestamp).map(\.data))
    }
    packets.append(contentsOf: try encoder.flush().map(\.data))
    #expect(packets.count >= count)
    return Array(packets.prefix(count))
}

private func makeTempMP4URL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("hksv-media-\(UUID().uuidString).mp4")
}

private struct TimedAppend {
    let time: CMTime
    let isVideo: Bool
    let sample: MP4Sample
}

private struct AssetProbe {
    let videoTracks: [AVAssetTrack]
    let audioTracks: [AVAssetTrack]
    let duration: CMTime
}

private func probeAsset(_ url: URL) async throws -> AssetProbe {
    let asset = AVURLAsset(url: url)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    let duration = try await asset.load(.duration)
    return AssetProbe(videoTracks: videoTracks, audioTracks: audioTracks, duration: duration)
}

private struct ReaderSummary {
    var videoSampleBuffers = 0
    var videoSamples = 0
    var videoPresentationTimesMonotonic = true
    var audioSampleBuffers = 0
    var audioFrames = 0
    var status: AVAssetReader.Status = .unknown
}

/// Reads every video sample (passthrough) and decodes the first audio track to PCM using the
/// macOS 26+ `outputProvider(for:)` / `start()` / `Provider.next()` API.
private func readAsset(_ url: URL) async throws -> ReaderSummary {
    let asset = AVURLAsset(url: url)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    let reader = try AVAssetReader(asset: asset)
    let videoOutput = videoTracks.first.map { AVAssetReaderTrackOutput(track: $0, outputSettings: nil) }
    let audioOutput = audioTracks.first.map {
        AVAssetReaderTrackOutput(track: $0, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
    }
    let videoProvider = videoOutput.map { reader.outputProvider(for: $0) }
    let audioProvider = audioOutput.map { reader.outputProvider(for: $0) }
    try reader.start()

    var summary = ReaderSummary()
    if let videoProvider {
        var lastPTS = CMTime.invalid
        while let buffer = try await videoProvider.next() {
            guard buffer.sampleCount > 0 else { continue }
            summary.videoSampleBuffers += 1
            summary.videoSamples += buffer.sampleCount
            let pts = buffer.presentationTimeStamp
            if lastPTS.isValid, CMTimeCompare(lastPTS, pts) >= 0 {
                summary.videoPresentationTimesMonotonic = false
            }
            lastPTS = pts
        }
    }
    if let audioProvider {
        while let buffer = try await audioProvider.next() {
            guard buffer.sampleCount > 0 else { continue }
            summary.audioSampleBuffers += 1
            summary.audioFrames += buffer.sampleCount
        }
    }
    summary.status = reader.status
    return summary
}

extension HKSVMediaTests {
    // MARK: - Initialization segment tests

    @Test func muxerBuildsHEVCAndAudioInitializationSegment() throws {
        let encoded = try hksvEncodeTestHEVC(frameCount: 1, width: 640, height: 360)
        let parameterSets = encoded.parameterSets
        let opusConfiguration = OpusAudioConfiguration(inputSampleRate: 24_000, channels: 1, preSkip: 312)
        let aacConfiguration = AACAudioConfiguration(sampleRate: 48_000, channels: 2, averageBitRate: 64_000)

        let muxer = try FragmentedMP4Muxer(tracks: [
            .hevc(parameterSets: parameterSets, width: 640, height: 360),
            .opus(opusConfiguration),
            .aac(aacConfiguration),
        ])
        #expect(muxer.tracks.map(\.trackID) == [1, 2, 3])
        #expect(muxer.tracks.map(\.timescale) == [90_000, 48_000, 48_000])
        #expect(muxer.tracks.map(\.isVideo) == [true, false, false])
        #expect(muxer.nextSequenceNumber == 1)

        let boxes = hksvParseBoxes(muxer.initializationSegment)
        #expect(boxes.map(\.type) == ["ftyp", "moov"])

        // ftyp: iso5 major, default compatible brands plus codec brands.
        let ftyp = boxes[0]
        #expect(hksvString(fromFourCC: hksvReadU32(ftyp.payload, 0)) == "iso5")
        #expect(hksvReadU32(ftyp.payload, 4) == 0)
        var compatible: [String] = []
        var brandOffset = 8
        while brandOffset + 4 <= ftyp.payload.count {
            compatible.append(hksvString(fromFourCC: hksvReadU32(ftyp.payload, brandOffset)))
            brandOffset += 4
        }
        #expect(compatible == ["iso5", "iso6", "mp41", "hvc1", "Opus", "mp4a"])

        // moov: mvhd + 3 trak + mvex.
        let moov = boxes[1]
        #expect(moov.children.map(\.type) == ["mvhd", "trak", "trak", "trak", "mvex"])

        let mvhd = try #require(moov.child("mvhd"))
        #expect(mvhd.fullBoxVersion == 0)
        #expect(mvhd.fullBoxFlags == 0)
        #expect(hksvReadU32(mvhd.payload, 12) == 1_000) // timescale
        #expect(hksvReadU32(mvhd.payload, 16) == 0) // duration (fragmented)
        #expect(hksvReadU32(mvhd.payload, mvhd.payload.count - 4) == 4) // next_track_ID
        #expect(mvhd.payload.count == 100)

        let traks = moov.children(ofType: "trak")
        #expect(traks.count == 3)
        let expectedTrackIDs: [UInt32] = [1, 2, 3]
        let expectedHandlers = ["vide", "soun", "soun"]
        let expectedTimescales = [90_000, 48_000, 48_000]
        for (index, trak) in traks.enumerated() {
            let tkhd = try #require(trak.child("tkhd"))
            #expect(tkhd.fullBoxFlags == 0x0000_0007)
            #expect(hksvReadU32(tkhd.payload, 12) == expectedTrackIDs[index])
            if index == 0 {
                #expect(hksvReadU32(tkhd.payload, tkhd.payload.count - 8) == UInt32(640) << 16)
                #expect(hksvReadU32(tkhd.payload, tkhd.payload.count - 4) == UInt32(360) << 16)
            } else {
                #expect(hksvReadU32(tkhd.payload, tkhd.payload.count - 8) == 0)
                #expect(hksvReadU32(tkhd.payload, tkhd.payload.count - 4) == 0)
            }
            let mdia = try #require(trak.child("mdia"))
            let mdhd = try #require(mdia.child("mdhd"))
            #expect(hksvReadU32(mdhd.payload, 12) == UInt32(expectedTimescales[index]))
            #expect(hksvReadU32(mdhd.payload, 16) == 0)
            #expect(hksvReadU16(mdhd.payload, 20) == 0x55C4) // "und"
            let hdlr = try #require(mdia.child("hdlr"))
            #expect(hksvString(fromFourCC: hksvReadU32(hdlr.payload, 8)) == expectedHandlers[index])
            let minf = try #require(mdia.child("minf"))
            #expect(minf.children.map(\.type) == ["vmhd", "dinf", "stbl"] || minf.children.map(\.type) == ["smhd", "dinf", "stbl"])
            if index == 0 {
                let vmhd = try #require(minf.child("vmhd"))
                #expect(vmhd.fullBoxFlags == 1)
            } else {
                #expect(minf.child("smhd") != nil)
            }
            let stbl = try #require(minf.child("stbl"))
            #expect(stbl.children.map(\.type) == ["stsd", "stts", "stsc", "stsz", "stco"])
            #expect(hksvReadU32(stbl.child("stts")!.payload, 4) == 0)
            #expect(hksvReadU32(stbl.child("stsc")!.payload, 4) == 0)
            #expect(hksvReadU32(stbl.child("stsz")!.payload, 4) == 0)
            #expect(hksvReadU32(stbl.child("stsz")!.payload, 8) == 0)
            #expect(hksvReadU32(stbl.child("stco")!.payload, 4) == 0)
        }

        // hvc1 + hvcC
        let videoStsd = try #require(traks[0].child("mdia")?.child("minf")?.child("stbl")?.child("stsd"))
        #expect(hksvReadU32(videoStsd.payload, 4) == 1)
        let videoEntries = hksvParseChildBoxes(videoStsd, payloadOffset: 8)
        #expect(videoEntries.map(\.type) == ["hvc1"])
        let hvc1 = try #require(videoEntries.first)
        #expect(hksvReadU16(hvc1.payload, 6) == 1) // data_reference_index
        #expect(hksvReadU16(hvc1.payload, 24) == 640)
        #expect(hksvReadU16(hvc1.payload, 26) == 360)
        let videoChildren = hksvParseChildBoxes(hvc1, payloadOffset: 78)
        #expect(videoChildren.map(\.type) == ["hvcC"])
        let hvcc = parseHvcC(try #require(videoChildren.first))
        #expect(hvcc.configurationVersion == 1)
        #expect(hvcc.profileByte & 0x1F == 1) // Main profile
        #expect(hvcc.profileByte >> 5 == 0) // profile space 0
        #expect(hvcc.profileByte & 0x20 == 0) // tier 0
        #expect(hvcc.levelIDC > 0)
        // Profile/tier/compatibility/constraint/level are parsed from the SPS RBSP (after removing
        // 00 00 03 emulation prevention bytes): rbsp[0] = VPS id/max sub-layers/nesting,
        // rbsp[1] = profile_space/tier/profile_idc, rbsp[2..5] = compatibility flags,
        // rbsp[6..11] = constraint indicator flags, rbsp[12] = level_idc.
        let rbsp = HEVCSPSParser.removeEmulationPreventionBytes(Array(parameterSets.sps.dropFirst(2)))
        #expect(rbsp.count > 13)
        #expect(hvcc.profileByte == rbsp[1])
        #expect(hvcc.compatibilityFlags == (UInt32(rbsp[2]) << 24 | UInt32(rbsp[3]) << 16 | UInt32(rbsp[4]) << 8 | UInt32(rbsp[5])))
        let expectedConstraint = rbsp[6..<12].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        #expect(hvcc.constraintIndicatorFlags == expectedConstraint)
        #expect(hvcc.levelIDC == rbsp[12])
        #expect(hvcc.constraintIndicatorFlags >> 44 == UInt64(rbsp[6] >> 4)) // source flags nibble
        #expect(hvcc.chromaFormat == 1) // 4:2:0
        #expect(hvcc.bitDepthLumaMinus8 == 0)
        #expect(hvcc.bitDepthChromaMinus8 == 0)
        #expect(hvcc.lengthSizeMinusOne == 3) // 4-byte NAL lengths
        #expect(hvcc.arrays.map(\.type) == [32, 33, 34])
        #expect(hvcc.arrays.allSatisfy { $0.completeness })
        #expect(hvcc.arrays.map { $0.nals.count } == [1, 1, 1])
        #expect(hvcc.arrays[0].nals == [parameterSets.vps])
        #expect(hvcc.arrays[1].nals == [parameterSets.sps])
        #expect(hvcc.arrays[2].nals == [parameterSets.pps])

        // Opus + dOps
        let opusStsd = try #require(traks[1].child("mdia")?.child("minf")?.child("stbl")?.child("stsd"))
        let opusEntries = hksvParseChildBoxes(opusStsd, payloadOffset: 8)
        #expect(opusEntries.map(\.type) == ["Opus"])
        let opusEntry = try #require(opusEntries.first)
        #expect(hksvReadU16(opusEntry.payload, 16) == 1) // channelcount
        #expect(hksvReadU16(opusEntry.payload, 18) == 16) // samplesize
        #expect(hksvReadU32(opusEntry.payload, 24) == UInt32(48_000) << 16) // samplerate 16.16
        let opusChildren = hksvParseChildBoxes(opusEntry, payloadOffset: 28)
        #expect(opusChildren.map(\.type) == ["dOps"])
        let dops = try #require(opusChildren.first)
        #expect(dops.payload.count == 11)
        #expect(dops.payload[0] == 0) // version
        #expect(dops.payload[1] == 1) // output channel count
        #expect(hksvReadU16(dops.payload, 2) == 312) // pre-skip
        #expect(hksvReadU32(dops.payload, 4) == 24_000) // input sample rate
        #expect(hksvReadU16(dops.payload, 8) == 0) // output gain
        #expect(dops.payload[10] == 0) // channel mapping family 0

        // AAC-LC: mp4a + esds
        let aacStsd = try #require(traks[2].child("mdia")?.child("minf")?.child("stbl")?.child("stsd"))
        let aacEntries = hksvParseChildBoxes(aacStsd, payloadOffset: 8)
        #expect(aacEntries.map(\.type) == ["mp4a"])
        let mp4a = try #require(aacEntries.first)
        #expect(hksvReadU16(mp4a.payload, 16) == 2) // channelcount
        #expect(hksvReadU16(mp4a.payload, 18) == 16) // samplesize
        #expect(hksvReadU32(mp4a.payload, 24) == UInt32(48_000) << 16)
        let aacChildren = hksvParseChildBoxes(mp4a, payloadOffset: 28)
        #expect(aacChildren.map(\.type) == ["esds"])
        let esds = try #require(aacChildren.first)
        #expect(esds.fullBoxVersion == 0)
        #expect(esds.fullBoxFlags == 0)
        let descriptors = parseEsds(esds)
        let esDescriptor = try #require(descriptors[0x03])
        #expect(hksvReadU16(esDescriptor, 0) == 3) // ES_ID = track ID 3
        let decoderConfig = try #require(descriptors[0x04])
        #expect(decoderConfig[0] == 0x40) // MPEG-4 Audio
        #expect(decoderConfig[1] == 0x15) // audio stream
        #expect(hksvReadU32(decoderConfig, 5) == 64_000) // max bitrate
        #expect(hksvReadU32(decoderConfig, 9) == 64_000) // avg bitrate
        let decoderSpecific = try #require(descriptors[0x05])
        #expect(decoderSpecific == Data([0x11, 0x90])) // AAC-LC, 48 kHz, stereo
        let slConfig = try #require(descriptors[0x06])
        #expect(slConfig == Data([0x02]))

        // mvex: one trex per track.
        let mvex = try #require(moov.child("mvex"))
        let trexBoxes = mvex.children(ofType: "trex")
        #expect(trexBoxes.count == 3)
        for (index, trex) in trexBoxes.enumerated() {
            #expect(hksvReadU32(trex.payload, 4) == expectedTrackIDs[index])
            #expect(hksvReadU32(trex.payload, 8) == 1) // default_sample_description_index
            #expect(hksvReadU32(trex.payload, 12) == 0)
            #expect(hksvReadU32(trex.payload, 16) == 0)
            #expect(hksvReadU32(trex.payload, 20) == 0)
        }
    }

    @Test func muxerAACAudioSpecificConfigDefaults() {
        #expect(AACAudioConfiguration(sampleRate: 48_000, channels: 2).resolvedAudioSpecificConfig == Data([0x11, 0x90]))
        #expect(AACAudioConfiguration(sampleRate: 44_100, channels: 2).resolvedAudioSpecificConfig == Data([0x12, 0x10]))
        #expect(AACAudioConfiguration(sampleRate: 24_000, channels: 1).resolvedAudioSpecificConfig == Data([0x13, 0x08]))
        #expect(AACAudioConfiguration(sampleRate: 16_000, channels: 1).resolvedAudioSpecificConfig == Data([0x14, 0x08]))
        // Non-standard rates require an explicit config; a custom config is passed through.
        #expect(AACAudioConfiguration(sampleRate: 20_000, channels: 1).resolvedAudioSpecificConfig == nil)
        let custom = Data([0x03, 0x40])
        #expect(AACAudioConfiguration(sampleRate: 20_000, channels: 1, audioSpecificConfig: custom).resolvedAudioSpecificConfig == custom)
        #expect(throws: FragmentedMP4MuxerError.self) {
            _ = try FragmentedMP4Muxer(tracks: [.aac(AACAudioConfiguration(sampleRate: 20_000, channels: 1))])
        }
        // Opus requires a 48 kHz media timescale.
        #expect(throws: FragmentedMP4MuxerError.self) {
            _ = try FragmentedMP4Muxer(tracks: [.opus(OpusAudioConfiguration(), timescale: 24_000)])
        }
        // Brands must be four printable ASCII bytes.
        #expect(throws: FragmentedMP4MuxerError.self) {
            var bad = FragmentedMP4Configuration()
            bad.ftypMajorBrand = "toolong"
            _ = try FragmentedMP4Muxer(tracks: [.opus()], configuration: bad)
        }
        #expect(throws: FragmentedMP4MuxerError.noTracks) {
            _ = try FragmentedMP4Muxer(tracks: [])
        }
    }

    // MARK: - HEVC + Opus media segment tests

    @Test func muxerEmitsHEVCAndOpusSegmentsWithCorrectBoxes() throws {
        let frameCount = 135
        let encoded = try hksvEncodeTestHEVC(
            frameCount: frameCount,
            width: 640,
            height: 360,
            framesPerSecond: 30,
            keyFrameInterval: 30,
            bitRate: 600_000
        )
        #expect(encoded.frames.count == frameCount)
        let opusOutputCount = 225
        let opusPackets = try makeOpusPackets(count: opusOutputCount)

        let opusConfiguration = OpusAudioConfiguration(inputSampleRate: 24_000, channels: 1, preSkip: 312)
        let muxer = try FragmentedMP4Muxer(
            tracks: [
                .hevc(parameterSets: encoded.parameterSets, width: 640, height: 360),
                .opus(opusConfiguration),
            ],
            configuration: FragmentedMP4Configuration(segmentDuration: 4.0)
        )

        // Video: 30 fps starting at 1.0 s; audio: 20 ms packets starting at 1.05 s (50 ms offset).
        let videoStartTicks: Int64 = 90_000
        let audioStartTicks: Int64 = 50_400 // 1.05 s at 48 kHz
        var expectedVideoData: [Data] = []
        var timeline: [TimedAppend] = []
        for (index, frame) in encoded.frames.enumerated() {
            let sample = MP4Sample(
                data: frame.data,
                presentationTimeStamp: CMTime(value: videoStartTicks + CMTimeValue(index) * 3_000, timescale: 90_000),
                duration: CMTime(value: 3_000, timescale: 90_000),
                isSyncSample: frame.isSyncSample
            )
            expectedVideoData.append(expectedHEVCVideoSampleData(frame))
            timeline.append(TimedAppend(
                time: CMTime(value: videoStartTicks + CMTimeValue(index) * 3_000, timescale: 90_000),
                isVideo: true,
                sample: sample
            ))
        }
        for (index, packet) in opusPackets.enumerated() {
            let sample = MP4Sample(
                data: packet,
                presentationTimeStamp: CMTime(value: audioStartTicks + CMTimeValue(index) * 960, timescale: 48_000),
                duration: CMTime(value: 960, timescale: 48_000)
            )
            timeline.append(TimedAppend(
                time: CMTime(value: audioStartTicks + CMTimeValue(index) * 960, timescale: 48_000),
                isVideo: false,
                sample: sample
            ))
        }
        timeline.sort { CMTimeCompare($0.time, $1.time) < 0 }

        var segments: [HKSVMediaSegment] = []
        for entry in timeline {
            let segment: HKSVMediaSegment?
            if entry.isVideo {
                segment = try muxer.appendVideo(entry.sample)
            } else {
                segment = try muxer.appendAudio(entry.sample)
            }
            if let segment {
                segments.append(segment)
            }
        }
        segments.append(try #require(try muxer.flush()))
        #expect(segments.count == 2)
        #expect(muxer.pendingSampleCount == 0)
        #expect(muxer.nextSequenceNumber == 3)
        #expect(muxer.presentationOrigin == CMTime(value: 90_000, timescale: 90_000))

        // Segment 1: 121 video frames (4.0333 s) + 200 audio packets (4.0 s), sequence 1.
        let first = segments[0]
        #expect(first.sequenceNumber == 1)
        #expect(first.isPartial == false)
        #expect(first.trackIDs == [1, 2])
        #expect(first.containsVideo && first.containsAudio)
        #expect(first.trackFragments[0].sampleCount == 121)
        #expect(first.trackFragments[1].sampleCount == 200)
        #expect(first.trackFragments[0].baseMediaDecodeTime == 0)
        #expect(first.trackFragments[1].baseMediaDecodeTime == 2_400) // 50 ms at 48 kHz
        #expect(first.trackFragments[0].duration == CMTime(value: 121 * 3_000, timescale: 90_000))
        #expect(first.trackFragments[1].duration == CMTime(value: 200 * 960, timescale: 48_000))
        #expect(first.trackFragments[0].syncSampleCount == encoded.frames.prefix(121).filter(\.isSyncSample).count)
        #expect(first.trackFragments[1].syncSampleCount == 200)
        #expect(first.presentationStartTime == CMTime(value: 90_000, timescale: 90_000))
        #expect(first.presentationEndTime == CMTime(value: 454_500, timescale: 90_000)) // audio end 5.05 s

        // Segment 2: remaining 14 video frames + 25 audio packets, emitted by flush(), partial.
        let second = segments[1]
        #expect(second.sequenceNumber == 2)
        #expect(second.isPartial == true)
        #expect(second.trackIDs == [1, 2])
        #expect(second.trackFragments[0].sampleCount == 14)
        #expect(second.trackFragments[1].sampleCount == 25)
        #expect(second.trackFragments[0].baseMediaDecodeTime == 363_000) // 121 * 3000 ticks
        #expect(second.trackFragments[1].baseMediaDecodeTime == 194_400) // 4.05 s at 48 kHz
        #expect(second.trackFragments[0].duration == CMTime(value: 14 * 3_000, timescale: 90_000))
        #expect(second.trackFragments[1].duration == CMTime(value: 25 * 960, timescale: 48_000))
        #expect(second.presentationStartTime == CMTime(value: 453_000, timescale: 90_000)) // video 5.0333 s
        #expect(second.presentationEndTime == CMTime(value: 499_500, timescale: 90_000)) // audio end 5.55 s

        // Validate both segments' box layout and payload bytes.
        var videoSampleOffset = 0
        var audioSampleOffset = 0
        for (segmentIndex, segment) in segments.enumerated() {
            let boxes = hksvParseBoxes(segment.data)
            #expect(boxes.map(\.type) == ["styp", "moof", "mdat"])
            let styp = boxes[0]
            let stypInfo = stypBrands(styp)
            #expect(stypInfo.major == "msdh")
            #expect(stypInfo.minor == 0)
            #expect(stypInfo.compatible == ["msdh", "msix"])

            let moof = boxes[1]
            let mdat = boxes[2]
            #expect(moof.children.map(\.type) == ["mfhd", "traf", "traf"])
            #expect(mfhdSequence(try #require(moof.child("mfhd"))) == UInt32(segmentIndex + 1))
            #expect(moof.offset + moof.size == mdat.offset)
            #expect(mdat.offset + 8 == segment.data.count - mdat.payload.count)

            let videoTraf = moof.children(ofType: "traf")[0]
            let audioTraf = moof.children(ofType: "traf")[1]
            #expect(videoTraf.children.map(\.type) == ["tfhd", "tfdt", "trun"])
            #expect(audioTraf.children.map(\.type) == ["tfhd", "tfdt", "trun"])

            let videoTfhd = try #require(videoTraf.child("tfhd"))
            let audioTfhd = try #require(audioTraf.child("tfhd"))
            #expect(videoTfhd.fullBoxFlags == 0x0002_0000) // default-base-is-moof
            #expect(audioTfhd.fullBoxFlags == 0x0002_0000)
            #expect(hksvReadU32(videoTfhd.payload, 4) == 1)
            #expect(hksvReadU32(audioTfhd.payload, 4) == 2)

            let videoTfdt = try #require(videoTraf.child("tfdt"))
            let audioTfdt = try #require(audioTraf.child("tfdt"))
            #expect(videoTfdt.fullBoxVersion == 1)
            #expect(audioTfdt.fullBoxVersion == 1)
            #expect(videoTfdt.fullBoxFlags == 0)
            #expect(audioTfdt.fullBoxFlags == 0)
            #expect(tfdtValue(videoTfdt) == segment.trackFragments[0].baseMediaDecodeTime)
            #expect(tfdtValue(audioTfdt) == segment.trackFragments[1].baseMediaDecodeTime)

            let videoTrunBox = try #require(videoTraf.child("trun"))
            let audioTrunBox = try #require(audioTraf.child("trun"))
            #expect(videoTrunBox.fullBoxVersion == 0)
            #expect(videoTrunBox.fullBoxFlags == 0x0000_0701)
            #expect(audioTrunBox.fullBoxFlags == 0x0000_0701)
            let videoTrun = parseTrun(videoTrunBox)
            let audioTrun = parseTrun(audioTrunBox)
            #expect(videoTrun.sampleCount == segment.trackFragments[0].sampleCount)
            #expect(audioTrun.sampleCount == segment.trackFragments[1].sampleCount)

            // Data offsets are relative to the moof (default-base-is-moof): the first points at the
            // mdat payload, the second at the first audio byte after all video bytes.
            let videoBytes = videoTrun.entries.reduce(0) { $0 + Int($1.size) }
            let audioBytes = audioTrun.entries.reduce(0) { $0 + Int($1.size) }
            #expect(videoBytes == segment.trackFragments[0].dataByteCount)
            #expect(audioBytes == segment.trackFragments[1].dataByteCount)
            #expect(videoBytes + audioBytes == mdat.payload.count)
            #expect(moof.offset + Int(videoTrun.dataOffset) == mdat.offset + 8)
            #expect(moof.offset + Int(audioTrun.dataOffset) == mdat.offset + 8 + videoBytes)

            // Video samples: byte-for-byte payload, durations, sync flags, parameter-set stripping.
            var payloadCursor = 0
            for (entryIndex, entry) in videoTrun.entries.enumerated() {
                let expected = expectedVideoData[videoSampleOffset + entryIndex]
                #expect(Int(entry.size) == expected.count)
                #expect(mdat.payload.subdata(in: payloadCursor..<(payloadCursor + Int(entry.size))) == expected)
                payloadCursor += Int(entry.size)
                #expect(entry.duration == 3_000)
                #expect(entry.flags == (encoded.frames[videoSampleOffset + entryIndex].isSyncSample ? MP4SampleFlags.sync : MP4SampleFlags.nonSync))
            }
            if segmentIndex == 0 {
                // First segment starts on the encoder's keyframe: sync, non-sync, non-sync.
                #expect(videoTrun.entries.prefix(3).map(\.flags) == [MP4SampleFlags.sync, MP4SampleFlags.nonSync, MP4SampleFlags.nonSync])
                // The keyframe in mdat must not carry VPS/SPS/PPS for hvc1.
                let firstSampleUnits = MP4NALUnits.splitLengthPrefixed(expectedVideoData[0]) ?? []
                #expect(!firstSampleUnits.contains { unit in
                    guard let firstByte = unit.first else { return false }
                    let type = Int((firstByte >> 1) & 0x3F)
                    return type == 32 || type == 33 || type == 34
                })
                // The encoder emits SEI (39) ahead of the IDR slice (20); VPS/SPS/PPS (32/33/34)
                // were removed by the muxer.
                #expect(firstSampleUnits.first.map { Int(($0[0] >> 1) & 0x3F) } == 39)
            }

            // Audio samples: byte-for-byte Opus packets, 20 ms duration, all sync flags.
            for (entryIndex, entry) in audioTrun.entries.enumerated() {
                let expected = opusPackets[audioSampleOffset + entryIndex]
                #expect(Int(entry.size) == expected.count)
                #expect(mdat.payload.subdata(in: payloadCursor..<(payloadCursor + Int(entry.size))) == expected)
                payloadCursor += Int(entry.size)
                #expect(entry.duration == 960)
                #expect(entry.flags == MP4SampleFlags.sync)
            }
            #expect(payloadCursor == mdat.payload.count)

            videoSampleOffset += videoTrun.sampleCount
            audioSampleOffset += audioTrun.sampleCount
        }
        #expect(videoSampleOffset == 135)
        #expect(audioSampleOffset == 225)

        // finish()/reset() semantics.
        #expect(try muxer.finish() == nil)
        #expect(try muxer.flush() == nil)
        #expect(throws: FragmentedMP4MuxerError.finished) {
            _ = try muxer.appendAudio(MP4Sample(
                data: Data([1, 2, 3]),
                presentationTimeStamp: CMTime(value: 10_000_000, timescale: 48_000),
                duration: CMTime(value: 960, timescale: 48_000)
            ))
        }
        muxer.reset()
        #expect(muxer.nextSequenceNumber == 1)
        #expect(muxer.presentationOrigin == nil)
        #expect(muxer.pendingSampleCount == 0)
        let restarted = try muxer.appendAudio(MP4Sample(
            data: Data([1, 2, 3]),
            presentationTimeStamp: CMTime(value: 0, timescale: 48_000),
            duration: CMTime(value: 960, timescale: 48_000)
        ))
        #expect(restarted == nil)
        let finalSegment = try #require(try muxer.finish())
        #expect(finalSegment.sequenceNumber == 1)
        #expect(finalSegment.isPartial == true)
        #expect(finalSegment.trackIDs == [2])
        #expect(finalSegment.trackFragments[0].baseMediaDecodeTime == 0)
        #expect(finalSegment.trackFragments[0].sampleCount == 1)
    }

    // MARK: - H.264 tests

    @Test func muxerBuildsAVCInitializationAndSegmentsAndStripsParameterSets() throws {
        let h264 = try hksvEncodeTestH264(frameCount: 20, width: 320, height: 180, framesPerSecond: 30, keyFrameInterval: 10)
        #expect(h264.samples.count == 20)

        let muxer = try FragmentedMP4Muxer(
            tracks: [.h264(parameterSets: h264.parameterSets, width: 320, height: 180)],
            configuration: FragmentedMP4Configuration(segmentDuration: 0.5)
        )

        // Verify avcC in the initialization segment.
        let initBoxes = hksvParseBoxes(muxer.initializationSegment)
        #expect(initBoxes.map(\.type) == ["ftyp", "moov"])
        let ftyp = initBoxes[0]
        var ftypBrands: [String] = []
        var brandOffset = 8
        while brandOffset + 4 <= ftyp.payload.count {
            ftypBrands.append(hksvString(fromFourCC: hksvReadU32(ftyp.payload, brandOffset)))
            brandOffset += 4
        }
        #expect(ftypBrands.contains("avc1"))
        let moov = initBoxes[1]
        let trak = try #require(moov.child("trak"))
        let stsd = try #require(trak.child("mdia")?.child("minf")?.child("stbl")?.child("stsd"))
        let entries = hksvParseChildBoxes(stsd, payloadOffset: 8)
        #expect(entries.map(\.type) == ["avc1"])
        let avc1 = try #require(entries.first)
        #expect(hksvReadU16(avc1.payload, 24) == 320)
        #expect(hksvReadU16(avc1.payload, 26) == 180)
        let children = hksvParseChildBoxes(avc1, payloadOffset: 78)
        #expect(children.map(\.type) == ["avcC"])
        let avcc = parseAvcC(try #require(children.first))
        #expect(avcc.configurationVersion == 1)
        #expect(avcc.profileIndication == h264.parameterSets.sps[0][1])
        #expect(avcc.profileCompatibility == h264.parameterSets.sps[0][2])
        #expect(avcc.levelIndication == h264.parameterSets.sps[0][3])
        #expect(avcc.lengthSizeMinusOne == 3)
        #expect(avcc.sps == h264.parameterSets.sps)
        #expect(avcc.pps == h264.parameterSets.pps)

        // Prepend SPS/PPS to the first sample's NAL units: the avc1 muxer must strip them from mdat.
        var samples = h264.samples
        let firstUnits = try #require(MP4NALUnits.splitLengthPrefixed(samples[0].data))
        let withParameterSets = MP4NALUnits.lengthPrefixedData(from: h264.parameterSets.sps + h264.parameterSets.pps + firstUnits)
        samples[0] = MP4Sample(
            data: withParameterSets,
            presentationTimeStamp: samples[0].presentationTimeStamp,
            duration: samples[0].duration,
            isSyncSample: true
        )
        let expectedFirstData = MP4NALUnits.lengthPrefixedData(from: firstUnits)

        var segments: [HKSVMediaSegment] = []
        for sample in samples {
            if let segment = try muxer.appendVideo(sample) {
                segments.append(segment)
            }
        }
        if let last = try muxer.finish() {
            segments.append(last)
        }
        #expect(segments.count == 2)
        #expect(segments[0].sequenceNumber == 1)
        #expect(segments[0].trackFragments[0].sampleCount == 15) // 0.5 s at 30 fps
        #expect(segments[0].isPartial == false)
        #expect(segments[1].sequenceNumber == 2)
        #expect(segments[1].trackFragments[0].sampleCount == 5)
        #expect(segments[1].isPartial == true)
        #expect(segments[1].trackFragments[0].baseMediaDecodeTime == 15 * 3_000)
        #expect(muxer.nextSequenceNumber == 3)
        #expect(try muxer.finish() == nil)

        // Inspect first segment: mdat strips SPS/PPS, sync flags match, trun offsets correct.
        let boxes = hksvParseBoxes(segments[0].data)
        let moof = try #require(boxes.first { $0.type == "moof" })
        let mdat = try #require(boxes.first { $0.type == "mdat" })
        let traf = try #require(moof.child("traf"))
        let tfdt = try #require(traf.child("tfdt"))
        let trun = parseTrun(try #require(traf.child("trun")))
        #expect(tfdtValue(tfdt) == 0)
        #expect(trun.sampleCount == 15)
        #expect(moof.offset + Int(trun.dataOffset) == mdat.offset + 8)
        #expect(Int(trun.entries[0].size) == expectedFirstData.count)
        let firstPayload = mdat.payload.subdata(in: 0..<Int(trun.entries[0].size))
        #expect(firstPayload == expectedFirstData)
        let firstPayloadUnits = try #require(MP4NALUnits.splitLengthPrefixed(firstPayload))
        #expect(firstPayloadUnits.allSatisfy { unit in
            guard let first = unit.first else { return false }
            return (first & 0x1F) != 7 && (first & 0x1F) != 8
        })
        for (index, entry) in trun.entries.enumerated() {
            #expect(entry.flags == (samples[index].isSyncSample ? MP4SampleFlags.sync : MP4SampleFlags.nonSync))
            #expect(entry.duration == 3_000)
        }
        #expect(trun.entries[0].flags == MP4SampleFlags.sync)
        #expect(trun.entries.contains { $0.flags == MP4SampleFlags.nonSync })

        // Second segment (from finish) has 5 samples and tfdt 45000 ticks.
        let secondMoof = try #require(hksvParseBoxes(segments[1].data).first { $0.type == "moof" })
        let secondTrun = parseTrun(try #require(secondMoof.child("traf")?.child("trun")))
        #expect(secondTrun.sampleCount == 5)
        #expect(tfdtValue(try #require(secondMoof.child("traf")?.child("tfdt"))) == 45_000)
        #expect(mfhdSequence(try #require(secondMoof.child("mfhd"))) == 2)
    }

    @Test func muxerInBandParameterSetSampleEntries() throws {
        // H.264: avc1 strips SPS/PPS from mdat; avc3 keeps them.
        let h264 = try hksvEncodeTestH264(frameCount: 1, width: 320, height: 180, framesPerSecond: 30, keyFrameInterval: 30)
        let firstSample = try #require(h264.samples.first)
        let units = try #require(MP4NALUnits.splitLengthPrefixed(firstSample.data))
        let inBandData = MP4NALUnits.lengthPrefixedData(from: h264.parameterSets.sps + h264.parameterSets.pps + units)
        let sample = MP4Sample(
            data: inBandData,
            presentationTimeStamp: CMTime(value: 0, timescale: 90_000),
            duration: CMTime(value: 3_000, timescale: 90_000),
            isSyncSample: true
        )
        for entry in [AVCSampleEntry.avc1, .avc3] {
            let direct = try FragmentedMP4Muxer(tracks: [.h264(parameterSets: h264.parameterSets, width: 320, height: 180, sampleEntry: entry)])
            #expect(try direct.appendVideo(sample) == nil)
            let out = try #require(try direct.finish())
            let boxes = hksvParseBoxes(out.data)
            let mdat = try #require(boxes.first { $0.type == "mdat" })
            let sampleUnits = MP4NALUnits.splitLengthPrefixed(mdat.payload) ?? []
            let types = sampleUnits.compactMap { $0.first.map { Int($0 & 0x1F) } }
            if entry == .avc1 {
                #expect(!types.contains(7))
                #expect(!types.contains(8))
                #expect(mdat.payload == MP4NALUnits.lengthPrefixedData(from: units))
            } else {
                #expect(Array(types.prefix(2)) == [7, 8])
                #expect(mdat.payload == inBandData)
            }
            let initBoxes = hksvParseBoxes(direct.initializationSegment)
            let stsd = try #require(initBoxes[1].child("trak")?.child("mdia")?.child("minf")?.child("stbl")?.child("stsd"))
            #expect(hksvParseChildBoxes(stsd, payloadOffset: 8).map(\.type) == [entry.rawValue])
        }

        // HEVC: hvc1 strips VPS/SPS/PPS from keyframes; hev1 keeps them.
        let hevc = try hksvEncodeTestHEVC(frameCount: 1, width: 640, height: 360, keyFrameInterval: 30)
        let hevcFrame = try #require(hevc.frames.first)
        let hevcSample = MP4Sample(
            data: hevcFrame.data,
            presentationTimeStamp: CMTime(value: 0, timescale: 90_000),
            duration: CMTime(value: 3_000, timescale: 90_000),
            isSyncSample: hevcFrame.isSyncSample
        )
        for entry in [HEVCSampleEntry.hvc1, .hev1] {
            let muxer = try FragmentedMP4Muxer(tracks: [.hevc(parameterSets: hevc.parameterSets, width: 640, height: 360, sampleEntry: entry)])
            #expect(try muxer.appendVideo(hevcSample) == nil)
            let out = try #require(try muxer.finish())
            let boxes = hksvParseBoxes(out.data)
            let mdat = try #require(boxes.first { $0.type == "mdat" })
            let sampleUnits = MP4NALUnits.splitLengthPrefixed(mdat.payload) ?? []
            let types = sampleUnits.compactMap { $0.first.map { Int(($0 >> 1) & 0x3F) } }
            if entry == .hvc1 {
                #expect(!types.contains(32))
                #expect(!types.contains(33))
                #expect(!types.contains(34))
                #expect(mdat.payload == expectedHEVCVideoSampleData(hevcFrame))
            } else {
                #expect(Array(types.prefix(3)) == [32, 33, 34])
                #expect(mdat.payload == hevcFrame.data)
            }
            let initBoxes = hksvParseBoxes(muxer.initializationSegment)
            let stsd = try #require(initBoxes[1].child("trak")?.child("mdia")?.child("minf")?.child("stbl")?.child("stsd"))
            #expect(hksvParseChildBoxes(stsd, payloadOffset: 8).map(\.type) == [entry.rawValue])
        }
    }

    @Test func muxerValidatesSamplesAndTimestamps() throws {
        let opus = try FragmentedMP4Muxer(tracks: [.opus()])
        func sample(_ data: Data, _ value: Int64, _ timescale: Int32 = 48_000, duration: Int64 = 960) -> MP4Sample {
            MP4Sample(
                data: data,
                presentationTimeStamp: CMTime(value: value, timescale: timescale),
                duration: CMTime(value: duration, timescale: timescale)
            )
        }
        #expect(try opus.appendAudio(sample(Data([1]), 0)) == nil)
        #expect(try opus.appendAudio(sample(Data([1]), 960)) == nil)
        // Non-monotonic PTS within a track (equal or decreasing).
        #expect(throws: FragmentedMP4MuxerError.nonMonotonicPresentationTime) {
            _ = try opus.appendAudio(sample(Data([1]), 960))
        }
        #expect(throws: FragmentedMP4MuxerError.nonMonotonicPresentationTime) {
            _ = try opus.appendAudio(sample(Data([1]), 0))
        }
        // Empty data, invalid timestamps/durations.
        #expect(throws: FragmentedMP4MuxerError.emptySample) {
            _ = try opus.appendAudio(sample(Data(), 1_920))
        }
        #expect(throws: FragmentedMP4MuxerError.invalidPresentationTime) {
            _ = try opus.appendAudio(MP4Sample(data: Data([1]), presentationTimeStamp: .invalid, duration: CMTime(value: 960, timescale: 48_000)))
        }
        #expect(throws: FragmentedMP4MuxerError.invalidDuration) {
            _ = try opus.appendAudio(sample(Data([1]), 1_920, duration: 0))
        }
        #expect(throws: FragmentedMP4MuxerError.invalidDuration) {
            // Zero ticks after conversion to the 48 kHz track timescale.
            _ = try opus.appendAudio(sample(Data([1]), 1_920, 1_000_000_000, duration: 100))
        }
        // Unknown track.
        #expect(throws: FragmentedMP4MuxerError.unknownTrack(99)) {
            _ = try opus.append(sample(Data([1]), 1_920), toTrack: 99)
        }
        // Explicit origin: PTS before the origin cannot be represented as tfdt.
        var configuration = FragmentedMP4Configuration()
        configuration.presentationOrigin = CMTime(value: 5_000, timescale: 48_000)
        let anchored = try FragmentedMP4Muxer(tracks: [.opus()], configuration: configuration)
        #expect(throws: FragmentedMP4MuxerError.samplePrecedesPresentationOrigin) {
            _ = try anchored.appendAudio(sample(Data([1]), 0))
        }
        #expect(try anchored.appendAudio(sample(Data([1]), 5_000)) == nil)
        let segment = try #require(try anchored.flush())
        #expect(segment.trackFragments[0].baseMediaDecodeTime == 0)

        // Missing track kinds for convenience methods.
        let videoOnly = try FragmentedMP4Muxer(tracks: [.opus()])
        #expect(throws: FragmentedMP4MuxerError.noVideoTrack) {
            _ = try videoOnly.appendVideo(MP4Sample(data: Data([0, 0, 0, 1, 0x40]), presentationTimeStamp: .zero, duration: CMTime(value: 3_000, timescale: 90_000)))
        }
        let videoMuxer = try FragmentedMP4Muxer(tracks: [.h264(
            parameterSets: H264ParameterSets(sps: Data([0x67, 0x42, 0x00, 0x1E]), pps: Data([0x68, 0xCE])),
            width: 320,
            height: 180
        )])
        #expect(throws: FragmentedMP4MuxerError.noAudioTrack) {
            _ = try videoMuxer.appendAudio(sample(Data([1]), 0))
        }
    }

    // MARK: - AVFoundation validation

    @Test func muxerHEVCVideoPlaysInAVFoundation() async throws {
        let encoded = try hksvEncodeTestHEVC(frameCount: 45, width: 640, height: 360, framesPerSecond: 30, keyFrameInterval: 15)
        #expect(encoded.frames.count == 45)
        let muxer = try FragmentedMP4Muxer(
            tracks: [.hevc(parameterSets: encoded.parameterSets, width: 640, height: 360)],
            configuration: FragmentedMP4Configuration(segmentDuration: 0.5)
        )
        var segments: [HKSVMediaSegment] = []
        for (index, frame) in encoded.frames.enumerated() {
            let sample = MP4Sample(
                data: frame.data,
                presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30),
                duration: CMTime(value: 1, timescale: 30),
                isSyncSample: frame.isSyncSample
            )
            if let segment = try muxer.appendVideo(sample) {
                segments.append(segment)
            }
        }
        if let last = try muxer.finish() {
            segments.append(last)
        }
        #expect(segments.map(\.sequenceNumber) == [1, 2, 3])
        #expect(segments.map(\.isPartial) == [false, false, false])
        #expect(segments.map { $0.trackFragments[0].sampleCount } == [15, 15, 15])

        var fileData = muxer.initializationSegment
        for segment in segments {
            fileData.append(segment.data)
        }
        let url = makeTempMP4URL()
        defer { try? FileManager.default.removeItem(at: url) }
        try fileData.write(to: url)

        let probe = try await probeAsset(url)
        #expect(probe.videoTracks.count == 1)
        #expect(probe.audioTracks.isEmpty)
        let videoTrack = try #require(probe.videoTracks.first)
        let naturalSize = try await videoTrack.load(.naturalSize)
        #expect(naturalSize.width == 640)
        #expect(naturalSize.height == 360)
        #expect(abs(probe.duration.seconds - 1.5) < 0.01)

        let summary = try await readAsset(url)
        #expect(summary.videoSamples == 45)
        #expect(summary.videoPresentationTimesMonotonic)
        #expect(summary.status == .completed)
    }

    @Test func muxerHEVCAACAudioPlaysInAVFoundation() async throws {
        let encoded = try hksvEncodeTestHEVC(frameCount: 45, width: 640, height: 360, framesPerSecond: 30, keyFrameInterval: 15)
        let (aacConfig, aacSamples) = try hksvEncodeTestAACLC(frameCount: 70, sampleRate: 48_000, channels: 2)
        #expect(aacSamples.count == 70)

        let muxer = try FragmentedMP4Muxer(
            tracks: [
                .hevc(parameterSets: encoded.parameterSets, width: 640, height: 360),
                .aac(aacConfig),
            ],
            configuration: FragmentedMP4Configuration(segmentDuration: 0.5)
        )
        var timeline: [TimedAppend] = []
        for (index, frame) in encoded.frames.enumerated() {
            let pts = CMTime(value: CMTimeValue(index), timescale: 30)
            timeline.append(TimedAppend(
                time: pts,
                isVideo: true,
                sample: MP4Sample(
                    data: frame.data,
                    presentationTimeStamp: pts,
                    duration: CMTime(value: 1, timescale: 30),
                    isSyncSample: frame.isSyncSample
                )
            ))
        }
        for sample in aacSamples {
            timeline.append(TimedAppend(time: sample.presentationTimeStamp, isVideo: false, sample: sample))
        }
        timeline.sort { CMTimeCompare($0.time, $1.time) < 0 }

        var segments: [HKSVMediaSegment] = []
        for entry in timeline {
            let segment = entry.isVideo
                ? try muxer.appendVideo(entry.sample)
                : try muxer.appendAudio(entry.sample)
            if let segment {
                segments.append(segment)
            }
        }
        if let last = try muxer.finish() {
            segments.append(last)
        }
        #expect(segments.map(\.sequenceNumber) == [1, 2, 3])
        #expect(segments.allSatisfy { $0.trackIDs == [1, 2] })
        #expect(segments.map { $0.trackFragments[0].sampleCount }.reduce(0, +) == 45)
        #expect(segments.map { $0.trackFragments[1].sampleCount }.reduce(0, +) == 70)

        var fileData = muxer.initializationSegment
        for segment in segments {
            fileData.append(segment.data)
        }
        let url = makeTempMP4URL()
        defer { try? FileManager.default.removeItem(at: url) }
        try fileData.write(to: url)

        let probe = try await probeAsset(url)
        #expect(probe.videoTracks.count == 1)
        #expect(probe.audioTracks.count == 1)
        #expect(abs(probe.duration.seconds - 1.5) < 0.05)
        let audioTrack = try #require(probe.audioTracks.first)

        // Read (and decode) both tracks.
        _ = audioTrack
        let summary = try await readAsset(url)
        #expect(summary.videoSamples == 45)
        #expect(summary.videoPresentationTimesMonotonic)
        #expect(summary.audioFrames > 48_000) // ~1.49 s of 48 kHz audio
        #expect(summary.status == .completed)
    }

    @Test func muxerH264VideoPlaysInAVFoundation() async throws {
        let h264 = try hksvEncodeTestH264(frameCount: 20, width: 320, height: 180, framesPerSecond: 30, keyFrameInterval: 10)
        #expect(h264.samples.count == 20)
        let muxer = try FragmentedMP4Muxer(
            tracks: [.h264(parameterSets: h264.parameterSets, width: 320, height: 180)],
            configuration: FragmentedMP4Configuration(segmentDuration: 4.0)
        )
        var segments: [HKSVMediaSegment] = []
        for sample in h264.samples {
            if let segment = try muxer.appendVideo(sample) {
                segments.append(segment)
            }
        }
        if let last = try muxer.finish() {
            segments.append(last)
        }
        #expect(segments.count == 1)
        #expect(segments[0].isPartial == true)
        #expect(segments[0].trackFragments[0].sampleCount == 20)

        var fileData = muxer.initializationSegment
        fileData.append(segments[0].data)
        let url = makeTempMP4URL()
        defer { try? FileManager.default.removeItem(at: url) }
        try fileData.write(to: url)

        let probe = try await probeAsset(url)
        #expect(probe.videoTracks.count == 1)
        #expect(probe.audioTracks.isEmpty)
        let videoTrack = try #require(probe.videoTracks.first)
        let naturalSize = try await videoTrack.load(.naturalSize)
        #expect(naturalSize.width == 320)
        #expect(naturalSize.height == 180)
        #expect(abs(probe.duration.seconds - 20.0 / 30.0) < 0.02)

        let summary = try await readAsset(url)
        #expect(summary.videoSamples == 20)
        #expect(summary.videoPresentationTimesMonotonic)
        #expect(summary.status == .completed)
    }

    @Test func muxerHEVCOpusPlaysInAVFoundation() async throws {
        let encoded = try hksvEncodeTestHEVC(frameCount: 45, width: 640, height: 360, framesPerSecond: 30, keyFrameInterval: 15)
        let opusPackets = try makeOpusPackets(count: 75)
        let opusConfiguration = OpusAudioConfiguration(inputSampleRate: 24_000, channels: 1, preSkip: 312)
        let muxer = try FragmentedMP4Muxer(
            tracks: [
                .hevc(parameterSets: encoded.parameterSets, width: 640, height: 360),
                .opus(opusConfiguration),
            ],
            configuration: FragmentedMP4Configuration(segmentDuration: 0.5)
        )

        var timeline: [TimedAppend] = []
        for (index, frame) in encoded.frames.enumerated() {
            let pts = CMTime(value: CMTimeValue(index), timescale: 30)
            timeline.append(TimedAppend(
                time: pts,
                isVideo: true,
                sample: MP4Sample(
                    data: frame.data,
                    presentationTimeStamp: pts,
                    duration: CMTime(value: 1, timescale: 30),
                    isSyncSample: frame.isSyncSample
                )
            ))
        }
        for (index, packet) in opusPackets.enumerated() {
            let pts = CMTime(value: CMTimeValue(index * 960), timescale: 48_000)
            timeline.append(TimedAppend(
                time: pts,
                isVideo: false,
                sample: MP4Sample(data: packet, presentationTimeStamp: pts, duration: CMTime(value: 960, timescale: 48_000))
            ))
        }
        timeline.sort { CMTimeCompare($0.time, $1.time) < 0 }

        var segments: [HKSVMediaSegment] = []
        for entry in timeline {
            let segment = entry.isVideo
                ? try muxer.appendVideo(entry.sample)
                : try muxer.appendAudio(entry.sample)
            if let segment {
                segments.append(segment)
            }
        }
        if let last = try muxer.finish() {
            segments.append(last)
        }
        #expect(segments.map(\.sequenceNumber) == [1, 2, 3])
        #expect(segments.allSatisfy { $0.trackIDs == [1, 2] && !$0.isPartial })
        #expect(segments.map { $0.trackFragments[0].sampleCount } == [15, 15, 15])
        #expect(segments.map { $0.trackFragments[1].sampleCount } == [25, 25, 25])
        #expect(segments.map { $0.trackFragments[0].baseMediaDecodeTime } == [0, 45_000, 90_000])
        #expect(segments.map { $0.trackFragments[1].baseMediaDecodeTime } == [0, 24_000, 48_000])

        var fileData = muxer.initializationSegment
        for segment in segments {
            fileData.append(segment.data)
        }
        let url = makeTempMP4URL()
        defer { try? FileManager.default.removeItem(at: url) }
        try fileData.write(to: url)

        let probe = try await probeAsset(url)
        #expect(probe.videoTracks.count == 1)
        #expect(probe.audioTracks.count == 1)
        #expect(abs(probe.duration.seconds - 1.5) < 0.05)
        let audioTrack = try #require(probe.audioTracks.first)
        let audioFormats = try await audioTrack.load(.formatDescriptions)
        #expect(audioFormats.count == 1)
        #expect(audioFormats.first.map { CMFormatDescriptionGetMediaSubType($0) } == kAudioFormatOpus)

        // AVFoundation (macOS 27) parses the Opus sample entry and decodes the track to PCM.
        let summary = try await readAsset(url)
        #expect(summary.videoSamples == 45)
        #expect(summary.videoPresentationTimesMonotonic)
        #expect(summary.audioFrames >= 70_000) // 75 packets * 960 samples at 48 kHz = 72000
        #expect(summary.status == .completed)
    }

    @Test func muxerNALUnitHelpers() throws {
        let units: [Data] = [
            Data([0x40, 0x01, 0x0C]),
            Data([0x42, 0x01, 0x01, 0x60]),
            Data([0x44, 0x01, 0xC0, 0x73]),
            Data([0x26, 0x01, 0xAF, 0x08]),
        ]
        let lengthPrefixed = MP4NALUnits.lengthPrefixedData(from: units)
        #expect(MP4NALUnits.splitLengthPrefixed(lengthPrefixed) == units)
        #expect(MP4NALUnits.splitLengthPrefixed(Data()) == [])
        // Truncated length prefix, truncated NAL, zero-length NAL and trailing garbage are malformed.
        #expect(MP4NALUnits.splitLengthPrefixed(Data([0x00, 0x00, 0x01])) == nil)
        #expect(MP4NALUnits.splitLengthPrefixed(Data([0x00, 0x00, 0x00, 0x05, 0x40, 0x01])) == nil)
        #expect(MP4NALUnits.splitLengthPrefixed(Data([0x00, 0x00, 0x00, 0x00])) == nil)
        #expect(MP4NALUnits.splitLengthPrefixed(lengthPrefixed + Data([0x00])) == nil)

        let annexB = MP4NALUnits.annexBData(from: units)
        #expect(MP4NALUnits.splitAnnexB(annexB) == units)
        // Mixed 3-byte and 4-byte start codes with zero padding between NAL units.
        var mixed = Data()
        mixed.append(contentsOf: [0x00, 0x00, 0x01])
        mixed.append(units[0])
        mixed.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        mixed.append(units[1])
        mixed.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x01])
        mixed.append(units[2])
        #expect(MP4NALUnits.splitAnnexB(mixed) == [units[0], units[1], units[2]])
        #expect(MP4NALUnits.splitAnnexB(Data([0x11, 0x22, 0x33])).isEmpty)

        // Parameter-set stripping for HEVC (32/33/34) and H.264 (7/8).
        let hevcData = MP4NALUnits.lengthPrefixedData(from: units)
        #expect(MP4NALUnits.stripParameterSets(fromLengthPrefixed: hevcData, isHEVC: true) == MP4NALUnits.lengthPrefixedData(from: [units[3]]))
        let h264Units: [Data] = [Data([0x67, 0x42, 0x00, 0x1E]), Data([0x68, 0xCE]), Data([0x65, 0x88])]
        let h264Data = MP4NALUnits.lengthPrefixedData(from: h264Units)
        #expect(MP4NALUnits.stripParameterSets(fromLengthPrefixed: h264Data, isHEVC: false) == MP4NALUnits.lengthPrefixedData(from: [Data([0x65, 0x88])]))
        #expect(MP4NALUnits.stripParameterSets(fromLengthPrefixed: MP4NALUnits.lengthPrefixedData(from: [h264Units[0]]), isHEVC: false) == nil)
        #expect(MP4NALUnits.stripParameterSets(fromLengthPrefixed: Data([0x01, 0x02]), isHEVC: false) == nil)

        // H.264 parameter set collection from CameraPipeline-style NAL arrays.
        let sets = try H264ParameterSets(nalUnits: [Data([0x09, 0xF0])] + h264Units)
        #expect(sets.sps == [h264Units[0]])
        #expect(sets.pps == [h264Units[1]])
        #expect(sets.isValid)
        #expect(throws: FragmentedMP4MuxerError.self) {
            _ = try H264ParameterSets(nalUnits: [Data([0x65, 0x88])])
        }
    }

    @Test func muxerHardCapFlushesWhenTrackStalls() throws {
        let aacConfiguration = AACAudioConfiguration(sampleRate: 48_000, channels: 2, averageBitRate: 64_000)
        let muxer = try FragmentedMP4Muxer(
            tracks: [.opus(), .aac(aacConfiguration)],
            configuration: FragmentedMP4Configuration(segmentDuration: 4.0)
        )
        // One Opus packet (20 ms) is pending and the track then stalls.
        #expect(try muxer.append(MP4Sample(
            data: Data([0x78, 0x01, 0x02]),
            presentationTimeStamp: CMTime(value: 0, timescale: 48_000),
            duration: CMTime(value: 960, timescale: 48_000)
        ), toTrack: 1) == nil)

        // AAC track (1024 samples per frame at 48 kHz): 375 frames = exactly 8.0 s, the default
        // hard cap (2 * segmentDuration) for a stalled peer track.
        var emitted: HKSVMediaSegment?
        var emittedAtIndex: Int?
        for index in 0..<375 {
            let sample = MP4Sample(
                data: Data(repeating: UInt8(truncatingIfNeeded: index), count: 16),
                presentationTimeStamp: CMTime(value: CMTimeValue(index) * 1024, timescale: 48_000),
                duration: CMTime(value: 1024, timescale: 48_000)
            )
            let segment = try muxer.append(sample, toTrack: 2)
            if let segment {
                emitted = segment
                emittedAtIndex = index
            }
        }
        #expect(emittedAtIndex == 374)
        let segment = try #require(emitted)
        #expect(segment.sequenceNumber == 1)
        #expect(segment.isPartial == true) // Opus track only contributed 20 ms
        #expect(segment.trackIDs == [1, 2])
        #expect(segment.trackFragments[0].sampleCount == 1)
        #expect(segment.trackFragments[1].sampleCount == 375)
        #expect(segment.trackFragments[0].baseMediaDecodeTime == 0)
        #expect(segment.trackFragments[1].baseMediaDecodeTime == 0)
        #expect(segment.trackFragments[1].duration == CMTime(value: 375 * 1024, timescale: 48_000))
        #expect(segment.presentationStartTime == CMTime(value: 0, timescale: 90_000))
        #expect(segment.presentationEndTime == CMTime(value: 720_000, timescale: 90_000)) // 8.0 s
        #expect(muxer.pendingSampleCount == 0)
        #expect(muxer.nextSequenceNumber == 2)
    }
}
