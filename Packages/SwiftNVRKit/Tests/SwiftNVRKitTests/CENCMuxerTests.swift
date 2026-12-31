import CommonCrypto
import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers (independent of the muxer internals under test)

// Generic ISO BMFF box navigation over a byte array.
private struct TestBox {
    let type: String
    let start: Int
    let size: Int
    let headerSize: Int
    var end: Int { start + size }
    var payloadStart: Int { start + headerSize }
    var payloadEnd: Int { end }
}

private func testUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
    (UInt32(bytes[index]) << 24) | (UInt32(bytes[index + 1]) << 16)
        | (UInt32(bytes[index + 2]) << 8) | UInt32(bytes[index + 3])
}

private func testUInt16(_ bytes: [UInt8], at index: Int) -> UInt16 {
    (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
}

private func testBoxes(in bytes: [UInt8], range: Range<Int>) throws -> [TestBox] {
    var boxes: [TestBox] = []
    var cursor = range.lowerBound
    while cursor < range.upperBound {
        try #require(cursor + 8 <= range.upperBound)
        let sizeField = testUInt32(bytes, at: cursor)
        let type = String(decoding: bytes[(cursor + 4)..<(cursor + 8)], as: UTF8.self)
        let size: Int
        var headerSize = 8
        if sizeField == 1 {
            try #require(cursor + 16 <= range.upperBound)
            let large = (UInt64(testUInt32(bytes, at: cursor + 8)) << 32) | UInt64(testUInt32(bytes, at: cursor + 12))
            try #require(large >= 16 && large <= UInt64(range.upperBound - cursor))
            size = Int(large)
            headerSize = 16
        } else if sizeField == 0 {
            size = range.upperBound - cursor
        } else {
            try #require(sizeField >= 8 && Int(sizeField) <= range.upperBound - cursor)
            size = Int(sizeField)
        }
        boxes.append(TestBox(type: type, start: cursor, size: size, headerSize: headerSize))
        cursor += size
    }
    try #require(cursor == range.upperBound)
    return boxes
}

private func testChildren(_ bytes: [UInt8], of box: TestBox) throws -> [TestBox] {
    try testBoxes(in: bytes, range: box.payloadStart..<box.payloadEnd)
}

private func testChild(_ bytes: [UInt8], of box: TestBox, type: String) throws -> TestBox? {
    try testChildren(bytes, of: box).first { $0.type == type }
}

private func testFourCC(_ bytes: [UInt8], at index: Int) -> String {
    String(decoding: bytes[index..<(index + 4)], as: UTF8.self)
}

private func testTime(_ seconds: Double, timescale: Int32 = 90_000) -> CMTime {
    CMTime(value: Int64((seconds * Double(timescale)).rounded()), timescale: timescale)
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

/// Minimal HEVC SPS (type 33) accepted by `HEVCSPSParser` (same shape as
/// the synthetic sets in CMAFTests).
private func cencSyntheticHEVCParameterSets() -> HEVCParameterSets {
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

private func cencHEVCAccessUnit(_ sets: HEVCParameterSets, keyframe: Bool) -> [Data] {
    let slice: Data = keyframe
        ? Data([0x26, 0x01, 0xAA, 0xBB]) // IRAP, type 19
        : Data([0x02, 0x01, 0xCC, 0xDD]) // coded slice, type 1
    return keyframe ? [sets.vps, sets.sps, sets.pps, slice] : [slice]
}

/// Plaintext the muxer should store for `cencHEVCAccessUnit` on an `hvc1`
/// track: parameter sets stripped, the slice length-prefixed.
private func cencExpectedPlaintext(keyframe: Bool) -> Data {
    let slice: Data = keyframe ? Data([0x26, 0x01, 0xAA, 0xBB]) : Data([0x02, 0x01, 0xCC, 0xDD])
    return MP4NALUnits.lengthPrefixedData(from: [slice])
}

private func cencTestEncryption() -> MP4Encryption {
    MP4Encryption(
        key: Data((0..<16).map { UInt8($0) }), // 00 01 ... 0f
        keyID: MP4Encryption.keyID(forKeyNumber: 42)
    )
}

private func cencTestMuxer(
    encryption: MP4Encryption? = nil,
    segmentDuration: TimeInterval = 10
) throws -> FragmentedMP4Muxer {
    try FragmentedMP4Muxer(
        tracks: [
            .hevc(parameterSets: cencSyntheticHEVCParameterSets(), width: 64, height: 48),
            .opus(),
        ],
        configuration: FragmentedMP4Configuration(
            segmentDuration: segmentDuration,
            maximumSegmentDuration: segmentDuration * 2,
            encryption: encryption
        )
    )
}

/// Feeds 3 video samples (keyframe, delta, delta) and 2 audio packets,
/// then flushes one segment. Returns the segment and the expected
/// plaintext video payloads in order.
private func cencFeedAndFlush(_ muxer: FragmentedMP4Muxer) throws -> (HKSVMediaSegment, [Data]) {
    let sets = cencSyntheticHEVCParameterSets()
    let keyframes = [true, false, false]
    for (index, keyframe) in keyframes.enumerated() {
        _ = try muxer.appendVideo(MP4Sample.video(
            nalUnits: cencHEVCAccessUnit(sets, keyframe: keyframe),
            presentationTimeStamp: testTime(Double(index) * 0.1),
            duration: testTime(0.1),
            isSyncSample: keyframe
        ))
        if index < 2 {
            _ = try muxer.appendAudio(MP4Sample(
                data: Data([0xFF, 0xF3, 0x80, UInt8(index)]),
                presentationTimeStamp: testTime(Double(index) * 0.02, timescale: 48_000),
                duration: testTime(0.02, timescale: 48_000)
            ))
        }
    }
    let segment = try #require(try muxer.flush())
    return (segment, keyframes.map(cencExpectedPlaintext))
}

private struct ParsedTrun {
    let dataOffset: Int32
    let entries: [(duration: UInt32, size: Int, flags: UInt32)]
}

private func testFullBoxFlags(_ bytes: [UInt8], payloadStart: Int) -> UInt32 {
    // FullBox flags are the 3 bytes after the version byte.
    (UInt32(bytes[payloadStart + 1]) << 16) | (UInt32(bytes[payloadStart + 2]) << 8) | UInt32(bytes[payloadStart + 3])
}

private func parseTrun(_ bytes: [UInt8], trun: TestBox) throws -> ParsedTrun {
    let flags = testFullBoxFlags(bytes, payloadStart: trun.payloadStart)
    let count = Int(testUInt32(bytes, at: trun.payloadStart + 4))
    var cursor = trun.payloadStart + 8
    var dataOffset: Int32 = 0
    if flags & 0x0000_0001 != 0 {
        dataOffset = Int32(bitPattern: testUInt32(bytes, at: cursor)); cursor += 4
    }
    var entries: [(UInt32, Int, UInt32)] = []
    for _ in 0..<count {
        var duration: UInt32 = 0
        var size = 0
        var sampleFlags: UInt32 = 0
        if flags & 0x0000_0100 != 0 { duration = testUInt32(bytes, at: cursor); cursor += 4 }
        if flags & 0x0000_0200 != 0 { size = Int(testUInt32(bytes, at: cursor)); cursor += 4 }
        if flags & 0x0000_0400 != 0 { sampleFlags = testUInt32(bytes, at: cursor); cursor += 4 }
        if flags & 0x0000_0800 != 0 { cursor += 4 }
        entries.append((duration, size, sampleFlags))
    }
    return ParsedTrun(dataOffset: dataOffset, entries: entries)
}

/// Decrypts (CTR is symmetric) a sample with a test-side AES-ECB
/// keystream implementation, independent of `MP4CENC`: the 8-byte `iv`
/// occupies the high half of the 128-bit counter block, the low 64
/// bits are the block counter (reset on overflow, high half untouched).
private func cencTestDecrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
    try #require(iv.count == 8)
    var counter = [UInt8](repeating: 0, count: 16)
    counter.replaceSubrange(0..<8, with: [UInt8](iv))
    let bytes = [UInt8](data)
    var output = Data(capacity: data.count)
    var offset = 0
    while offset < bytes.count {
        var keystream = [UInt8](repeating: 0, count: 16)
        var moved: size_t = 0
        let keyCount = key.count
        let counterCount = counter.count
        let keystreamCount = keystream.count
        let status: CCCryptorStatus = key.withUnsafeBytes { keyBuffer in
            counter.withUnsafeBytes { inputBuffer in
                keystream.withUnsafeMutableBytes { outputBuffer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuffer.baseAddress, keyCount, nil,
                        inputBuffer.baseAddress, counterCount,
                        outputBuffer.baseAddress, keystreamCount, &moved
                    )
                }
            }
        }
        try #require(status == kCCSuccess && moved == 16)
        let chunk = min(16, bytes.count - offset)
        for index in 0..<chunk { output.append(bytes[offset + index] ^ keystream[index]) }
        offset += chunk
        for index in stride(from: 15, through: 8, by: -1) {
            counter[index] &+= 1
            if counter[index] != 0 { break }
        }
    }
    return output
}

/// Parses a version-0 `senc` box into (IV, subsample_count) pairs.
private func parseSenc(_ bytes: [UInt8], senc: TestBox) throws -> [(iv: Data, subsampleCount: UInt16)] {
    let version = bytes[senc.payloadStart]
    let flags = testFullBoxFlags(bytes, payloadStart: senc.payloadStart)
    try #require(version == 0)
    try #require(flags & 0x0000_0002 != 0, "senc must carry subsample_count fields")
    let count = Int(testUInt32(bytes, at: senc.payloadStart + 4))
    var cursor = senc.payloadStart + 8
    var entries: [(Data, UInt16)] = []
    for _ in 0..<count {
        try #require(cursor + 8 + 2 <= senc.payloadEnd)
        let iv = Data(bytes[cursor..<(cursor + 8)])
        cursor += 8
        let subsampleCount = testUInt16(bytes, at: cursor)
        cursor += 2
        entries.append((iv, subsampleCount))
    }
    try #require(cursor == senc.payloadEnd)
    return entries
}

/// Locates a `traf` by track ID and returns its parsed trun + payloads
/// (payloads are sliced from the segment at moof-relative data offsets).
private func trafPayloads(_ segmentBytes: [UInt8], moof: TestBox, trackID: UInt32) throws -> (trun: ParsedTrun, payloads: [Data], traf: TestBox) {
    for traf in try testChildren(segmentBytes, of: moof) where traf.type == "traf" {
        guard let tfhd = try testChild(segmentBytes, of: traf, type: "tfhd"),
              testUInt32(segmentBytes, at: tfhd.payloadStart + 4) == trackID,
              let trun = try testChild(segmentBytes, of: traf, type: "trun") else { continue }
        let parsed = try parseTrun(segmentBytes, trun: trun)
        var payloads: [Data] = []
        var running = moof.start + Int(parsed.dataOffset)
        for entry in parsed.entries {
            payloads.append(Data(segmentBytes[running..<(running + entry.size)]))
            running += entry.size
        }
        return (parsed, payloads, traf)
    }
    throw TestError.missingTraf(trackID)
}

private enum TestError: Error {
    case missingTraf(UInt32)
}

// MARK: - Tests

@Suite("CENC muxer")
struct CENCMuxerTests {

    @Test("AES-128 ECB matches the FIPS-197 test vector")
    func aesECBMatchesFIPS197() throws {
        let key = Data((0..<16).map { UInt8($0) })
        let plaintext: [UInt8] = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                                  0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]
        let expected: [UInt8] = [0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30,
                                 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a]
        #expect([UInt8](try MP4CENC.aesECBEncryptBlock(plaintext, key: key)) == expected)
    }

    @Test("CTR encrypt/decrypt round-trips across block boundaries")
    func ctrRoundTrip() throws {
        let encryption = cencTestEncryption()
        let plaintext = Data((0..<53).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }) // 3 full blocks + 5 bytes
        let iv = MP4CENC.perSampleIV(sequence: 7)
        let encrypted = try MP4CENC.xorWithKeystream(plaintext, key: encryption.key, iv: iv)
        #expect(encrypted.count == plaintext.count)
        #expect(encrypted != plaintext)
        // Test-side decryptor (independent code path) recovers the input.
        #expect(try cencTestDecrypt(encrypted, key: encryption.key, iv: iv) == plaintext)
    }

    @Test("clear mode has no encryption boxes and stores plaintext")
    func clearModeUnchanged() throws {
        let muxer = try cencTestMuxer()
        let initBytes = [UInt8](muxer.initializationSegment)
        let (segment, expected) = try cencFeedAndFlush(muxer)
        let segmentBytes = [UInt8](segment.data)
        #expect(!String(decoding: initBytes, as: UTF8.self).contains("sinf"))
        #expect(!String(decoding: initBytes, as: UTF8.self).contains("tenc"))
        #expect(!String(decoding: segmentBytes, as: UTF8.self).contains("senc"))
        #expect(!String(decoding: segmentBytes, as: UTF8.self).contains("saio"))
        let top = try testBoxes(in: segmentBytes, range: 0..<segmentBytes.count)
        let moof = try #require(top.first { $0.type == "moof" })
        let (_, payloads, _) = try trafPayloads(segmentBytes, moof: moof, trackID: 1)
        #expect(payloads == expected)
    }

    @Test("encrypted init segment carries sinf/schi/tenc on the video trak only")
    func encryptedInitSegment() throws {
        let encryption = cencTestEncryption()
        let muxer = try cencTestMuxer(encryption: encryption)
        let bytes = [UInt8](muxer.initializationSegment)
        let top = try testBoxes(in: bytes, range: 0..<bytes.count)
        let moov = try #require(top.first { $0.type == "moov" })
        let traks = try testChildren(bytes, of: moov).filter { $0.type == "trak" }
        try #require(traks.count == 2)

        let videoChildren = try testChildren(bytes, of: traks[0])
        let sinf = try #require(try testChild(bytes, of: traks[0], type: "sinf"))
        // sinf is a child of trak, after mdia — not nested in a sample entry.
        let mdia = try #require(videoChildren.first { $0.type == "mdia" })
        #expect(mdia.start < sinf.start)
        #expect(videoChildren.contains { $0.type == "sinf" })
        let sinfChildren = try testChildren(bytes, of: sinf)
        #expect(sinfChildren.map(\.type) == ["frma", "schm", "schi"])
        #expect(testFourCC(bytes, at: sinfChildren[0].payloadStart) == "hvc1")
        let schm = sinfChildren[1]
        #expect(testFourCC(bytes, at: schm.payloadStart + 4) == "cenc")
        #expect(testUInt32(bytes, at: schm.payloadStart + 8) == 0x0001_0000)
        let schi = sinfChildren[2]
        let tenc = try #require(try testChild(bytes, of: schi, type: "tenc"))
        #expect(bytes[tenc.payloadStart] == 1, "tenc version must be 1")
        #expect(bytes[tenc.payloadStart + 4] == 0, "tenc reserved byte")
        #expect(bytes[tenc.payloadStart + 5] == 0, "crypt_byte_block=0, skip_byte_block=0")
        #expect(bytes[tenc.payloadStart + 6] == 1, "isProtected")
        #expect(bytes[tenc.payloadStart + 7] == 8, "Per_Sample_IV_Size")
        #expect(Data(bytes[(tenc.payloadStart + 8)..<(tenc.payloadStart + 24)]) == encryption.keyID)
        try #require(tenc.payloadEnd == tenc.payloadStart + 24)

        // Audio trak stays unprotected.
        #expect(try testChild(bytes, of: traks[1], type: "sinf") == nil)
    }

    @Test("encrypted init segment uses the H.264 entry as frma")
    func encryptedInitH264() throws {
        let encryption = cencTestEncryption()
        let muxer = try FragmentedMP4Muxer(
            tracks: [.h264(parameterSets: H264ParameterSets(sps: Data([0x67, 0x42, 0x00, 0x1F]), pps: Data([0x68, 0xCE, 0x3C, 0x80])), width: 64, height: 48)],
            configuration: FragmentedMP4Configuration(encryption: encryption)
        )
        let bytes = [UInt8](muxer.initializationSegment)
        let moov = try #require(try testBoxes(in: bytes, range: 0..<bytes.count).first { $0.type == "moov" })
        let trak = try #require(try testChildren(bytes, of: moov).first { $0.type == "trak" })
        let sinf = try #require(try testChild(bytes, of: trak, type: "sinf"))
        let frma = try #require(try testChild(bytes, of: sinf, type: "frma"))
        #expect(testFourCC(bytes, at: frma.payloadStart) == "avc1")
    }

    @Test("encrypted segment: senc IVs decrypt video to the original samples, audio clear")
    func encryptedSegmentDecrypts() throws {
        let encryption = cencTestEncryption()
        let muxer = try cencTestMuxer(encryption: encryption)
        let (segment, expected) = try cencFeedAndFlush(muxer)
        let bytes = [UInt8](segment.data)
        let top = try testBoxes(in: bytes, range: 0..<bytes.count)
        try #expect(top.map(\.type) == ["styp", "moof", "mdat"])
        let moof = try #require(top.first { $0.type == "moof" })

        let (_, videoPayloads, videoTraf) = try trafPayloads(bytes, moof: moof, trackID: 1)
        let senc = try #require(try testChild(bytes, of: videoTraf, type: "senc"))
        let saio = try #require(try testChild(bytes, of: videoTraf, type: "saio"))
        _ = saio
        let sencEntries = try parseSenc(bytes, senc: senc)
        try #require(sencEntries.count == 3)
        // IVs are the per-track sample sequence, starting at 1.
        for (index, entry) in sencEntries.enumerated() {
            #expect(entry.subsampleCount == 0)
            #expect(entry.iv == MP4CENC.perSampleIV(sequence: UInt64(index + 1)))
        }
        #expect(videoPayloads.count == expected.count)
        for (index, payload) in videoPayloads.enumerated() {
            #expect(payload.count == expected[index].count)
            #expect(payload != expected[index])
            #expect(try cencTestDecrypt(payload, key: encryption.key, iv: sencEntries[index].iv) == expected[index])
        }

        // Audio: no senc/saio, payload byte-identical to the input.
        let (_, audioPayloads, audioTraf) = try trafPayloads(bytes, moof: moof, trackID: 2)
        #expect(try testChild(bytes, of: audioTraf, type: "senc") == nil)
        #expect(try testChild(bytes, of: audioTraf, type: "saio") == nil)
        #expect(audioPayloads == [Data([0xFF, 0xF3, 0x80, 0]), Data([0xFF, 0xF3, 0x80, 1])])
    }

    @Test("saio offset points at the first IV inside senc")
    func saioOffsetPointsAtSenc() throws {
        let muxer = try cencTestMuxer(encryption: cencTestEncryption())
        let (segment, _) = try cencFeedAndFlush(muxer)
        let bytes = [UInt8](segment.data)
        let moof = try #require(try testBoxes(in: bytes, range: 0..<bytes.count).first { $0.type == "moof" })
        let (_, _, videoTraf) = try trafPayloads(bytes, moof: moof, trackID: 1)
        let senc = try #require(try testChild(bytes, of: videoTraf, type: "senc"))
        let saio = try #require(try testChild(bytes, of: videoTraf, type: "saio"))
        #expect(bytes[saio.payloadStart] == 0, "saio version")
        #expect(testUInt32(bytes, at: saio.payloadStart + 4) == 1, "saio entry_count")
        let offset = Int(testUInt32(bytes, at: saio.payloadStart + 8))
        // Offset is relative to the first byte of moof and lands exactly
        // on the first IV (senc payload + version/flags + sample_count).
        #expect(moof.start + offset == senc.payloadStart + 8)
        #expect(Data(bytes[(moof.start + offset)..<(moof.start + offset + 8)]) == MP4CENC.perSampleIV(sequence: 1))
        // A second traf (audio) has no saio, so there is exactly one saio
        // in the moof.
        let allSaio = try testChildren(bytes, of: moof).flatMap { try testChildren(bytes, of: $0) }.filter { $0.type == "saio" }
        #expect(allSaio.count == 1)
    }

    @Test("IV sequence continues across segments and resets with reset()")
    func ivSequenceAcrossSegmentsAndReset() throws {
        let muxer = try cencTestMuxer(encryption: cencTestEncryption(), segmentDuration: 0.25)
        let sets = cencSyntheticHEVCParameterSets()
        var firstSegmentIVs: [Data] = []
        for index in 0..<3 {
            if let segment = try muxer.appendVideo(MP4Sample.video(
                nalUnits: cencHEVCAccessUnit(sets, keyframe: index == 0),
                presentationTimeStamp: testTime(Double(index) * 0.1),
                duration: testTime(0.1),
                isSyncSample: index == 0
            )) {
                let bytes = [UInt8](segment.data)
                let moof = try #require(try testBoxes(in: bytes, range: 0..<bytes.count).first { $0.type == "moof" })
                let (_, _, traf) = try trafPayloads(bytes, moof: moof, trackID: 1)
                let senc = try #require(try testChild(bytes, of: traf, type: "senc"))
                firstSegmentIVs.append(contentsOf: try parseSenc(bytes, senc: senc).map(\.iv))
            }
        }
        // Segment 1 emitted after sample 3 (0.3 s >= 0.25 s); IVs 1,2,3.
        #expect(firstSegmentIVs == [MP4CENC.perSampleIV(sequence: 1), MP4CENC.perSampleIV(sequence: 2), MP4CENC.perSampleIV(sequence: 3)])
        muxer.reset()
        _ = try muxer.appendVideo(MP4Sample.video(
            nalUnits: cencHEVCAccessUnit(sets, keyframe: true),
            presentationTimeStamp: testTime(0),
            duration: testTime(0.1),
            isSyncSample: true
        ))
        let segment = try #require(try muxer.flush())
        let bytes = [UInt8](segment.data)
        let moof = try #require(try testBoxes(in: bytes, range: 0..<bytes.count).first { $0.type == "moof" })
        let (_, _, traf) = try trafPayloads(bytes, moof: moof, trackID: 1)
        let senc = try #require(try testChild(bytes, of: traf, type: "senc"))
        #expect(try parseSenc(bytes, senc: senc).map(\.iv) == [MP4CENC.perSampleIV(sequence: 1)])
    }

    @Test("encryption configuration is validated")
    func encryptionValidation() throws {
        let goodKey = Data(repeating: 1, count: 16)
        let goodKID = Data(repeating: 2, count: 16)
        let tracks: [MP4TrackConfiguration] = [.hevc(parameterSets: cencSyntheticHEVCParameterSets(), width: 64, height: 48)]
        try #expect(throws: (any Error).self) {
            _ = try FragmentedMP4Muxer(tracks: tracks, configuration: FragmentedMP4Configuration(
                encryption: MP4Encryption(key: Data(repeating: 1, count: 15), keyID: goodKID)))
        }
        try #expect(throws: (any Error).self) {
            _ = try FragmentedMP4Muxer(tracks: tracks, configuration: FragmentedMP4Configuration(
                encryption: MP4Encryption(key: goodKey, keyID: Data(repeating: 2, count: 8))))
        }
        try #expect(throws: (any Error).self) {
            _ = try FragmentedMP4Muxer(tracks: tracks, configuration: FragmentedMP4Configuration(
                encryption: MP4Encryption(key: goodKey, keyID: goodKID, ivSize: 16)))
        }
        // KID encoding: key number as big-endian UInt64 after 8 zero bytes.
        #expect(MP4Encryption.keyID(forKeyNumber: 0x0102_0304_0506_0708) ==
            Data([0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]))
    }

    @Test("CMAFChunkBuilder with encryption produces an encrypted init + media; clear builder unchanged")
    func chunkBuilderEncryption() throws {
        let encryption = cencTestEncryption()
        let sets = cencSyntheticHEVCParameterSets()
        let encrypted = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: .opus(),
            encryption: encryption
        )
        try #require(encrypted.encryption == encryption)
        let initBytes = [UInt8](try #require(encrypted.initSegment))
        #expect(String(decoding: initBytes, as: UTF8.self).contains("sinf"))
        var segments: [Data] = []
        for frame in 0..<5 {
            segments.append(contentsOf: encrypted.appendVideo(
                nalUnits: cencHEVCAccessUnit(sets, keyframe: frame == 0),
                pts: testTime(Double(frame) * 0.1),
                duration: testTime(0.1),
                isKeyframe: frame == 0
            ))
        }
        segments.append(contentsOf: encrypted.finish())
        try #require(!segments.isEmpty)
        for segment in segments {
            let bytes = [UInt8](segment)
            #expect(String(decoding: bytes, as: UTF8.self).contains("senc"))
            #expect(String(decoding: bytes, as: UTF8.self).contains("saio"))
        }

        let clear = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: .opus()
        )
        try #require(clear.encryption == nil)
        #expect(!String(decoding: [UInt8](try #require(clear.initSegment)), as: UTF8.self).contains("sinf"))
        _ = clear.appendVideo(
            nalUnits: cencHEVCAccessUnit(sets, keyframe: true),
            pts: testTime(0), duration: testTime(0.1), isKeyframe: true
        )
        for segment in clear.finish() {
            #expect(!String(decoding: [UInt8](segment), as: UTF8.self).contains("senc"))
        }
    }

    @Test("encryptClip re-encrypts a clear clip and is idempotent")
    func encryptClipReencrypts() throws {
        let sets = cencSyntheticHEVCParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: .opus()
        )
        let keyframes = [true, false, false]
        for (index, keyframe) in keyframes.enumerated() {
            _ = builder.appendVideo(
                nalUnits: cencHEVCAccessUnit(sets, keyframe: keyframe),
                pts: testTime(Double(index) * 0.1), duration: testTime(0.1), isKeyframe: keyframe
            )
            _ = builder.appendAudio(data: Data([0xFF, 0xF3, 0x80, UInt8(index)]),
                                    pts: testTime(Double(index) * 0.02, timescale: 48_000),
                                    duration: testTime(0.02, timescale: 48_000))
        }
        let clearClip = CMAFClip(initSegment: try #require(builder.initSegment), mediaSegments: builder.finish())
        try #require(!clearClip.mediaSegments.isEmpty)

        let encryption = cencTestEncryption()
        let encrypted = try FragmentedMP4Muxer.encryptClip(clearClip, encryption: encryption)
        let initBytes = [UInt8](encrypted.initSegment)
        #expect(String(decoding: initBytes, as: UTF8.self).contains("sinf"))
        try #require(encrypted.mediaSegments.count == clearClip.mediaSegments.count)
        let expected = keyframes.map(cencExpectedPlaintext)
        let audioExpected = keyframes.enumerated().map { Data([0xFF, 0xF3, 0x80, UInt8($0.offset)]) }

        for segment in encrypted.mediaSegments {
            let bytes = [UInt8](segment)
            let moof = try #require(try testBoxes(in: bytes, range: 0..<bytes.count).first { $0.type == "moof" })
            let (_, videoPayloads, videoTraf) = try trafPayloads(bytes, moof: moof, trackID: 1)
            let senc = try #require(try testChild(bytes, of: videoTraf, type: "senc"))
            let sencEntries = try parseSenc(bytes, senc: senc)
            try #require(sencEntries.count == videoPayloads.count)
            for (localIndex, payload) in videoPayloads.enumerated() {
                let decrypted = try cencTestDecrypt(payload, key: encryption.key, iv: sencEntries[localIndex].iv)
                #expect(expected.contains(decrypted))
            }
            let (_, audioPayloads, _) = try trafPayloads(bytes, moof: moof, trackID: 2)
            #expect(audioPayloads.allSatisfy { audioExpected.contains($0) })
        }
        // Re-encrypting an already-encrypted clip is a no-op.
        #expect(try FragmentedMP4Muxer.encryptClip(encrypted, encryption: encryption) == encrypted)
        // The clear input is untouched.
        #expect(!String(decoding: [UInt8](clearClip.initSegment), as: UTF8.self).contains("sinf"))
    }

    @Test("handler derives MP4Encryption from the current key, clear otherwise")
    func handlerEncryptionDerivation() throws {
        var record = HKSVIngestCredentialRecord(privateKeyDER: Data([0]), publicKeySPKIDER: Data([0]))
        #expect(HKSV1799RecordingHandler.encryption(from: record) == nil)

        record.setKey(Data(repeating: 0xAB, count: 8), keyNumber: 7)
        #expect(HKSV1799RecordingHandler.encryption(from: record) == nil, "keys shorter than 16 bytes stay clear")

        record.setKey(Data(repeating: 0xAB, count: 16), keyNumber: 42)
        let encryption = try #require(HKSV1799RecordingHandler.encryption(from: record))
        #expect(encryption.key == Data(repeating: 0xAB, count: 16))
        #expect(encryption.keyID == MP4Encryption.keyID(forKeyNumber: 42))
        #expect(encryption.ivSize == 8)

        // Longer keys are truncated to the first 16 bytes.
        record.setKey(Data((0..<20).map { UInt8($0) }), keyNumber: 1)
        #expect(HKSV1799RecordingHandler.encryption(from: record)?.key == Data((0..<16).map { UInt8($0) }))
    }
}
