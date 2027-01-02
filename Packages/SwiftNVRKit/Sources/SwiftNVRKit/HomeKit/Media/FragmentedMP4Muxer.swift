import CommonCrypto
import CoreMedia
import Darwin
import Foundation

// MARK: - NAL unit helpers

/// Helpers for the two NAL unit framings used around ISO BMFF video samples.
public enum MP4NALUnits {
    /// Concatenates raw NAL units (without start codes or length prefixes) into 4-byte big-endian
    /// length-prefixed sample data (AVCC/HVCC framing, as stored in `mdat` for `avc1`/`hvc1`).
    public static func lengthPrefixedData(from nalUnits: [Data]) -> Data {
        let total = nalUnits.reduce(0) { $0 + 4 + $1.count }
        var data = Data(capacity: total)
        for nal in nalUnits {
            let length = UInt32(nal.count)
            data.append(UInt8(truncatingIfNeeded: length >> 24))
            data.append(UInt8(truncatingIfNeeded: length >> 16))
            data.append(UInt8(truncatingIfNeeded: length >> 8))
            data.append(UInt8(truncatingIfNeeded: length))
            data.append(nal)
        }
        return data
    }

    /// Splits 4-byte big-endian length-prefixed sample data into NAL units. Returns an empty
    /// array for empty input and nil when the data is malformed (truncated or zero-length NAL).
    public static func splitLengthPrefixed(_ data: Data) -> [Data]? {
        let bytes = [UInt8](data)
        if bytes.isEmpty { return [] }
        var units: [Data] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = Int(bytes[offset]) << 24
                | Int(bytes[offset + 1]) << 16
                | Int(bytes[offset + 2]) << 8
                | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, length <= bytes.count - offset else { return nil }
            units.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        guard offset == bytes.count else { return nil }
        return units
    }

    /// Joins NAL units with 4-byte Annex-B start codes (`00 00 00 01`).
    public static func annexBData(from nalUnits: [Data]) -> Data {
        var data = Data()
        for nal in nalUnits {
            data.append(contentsOf: [0, 0, 0, 1])
            data.append(nal)
        }
        return data
    }

    /// True when `data` contains an Annex-B start code (00 00 01).
    ///
    /// This runs on every RTP packet, so it scans the bytes directly: `Data.range(of:)`
    /// goes through Foundation's general-purpose search and was the hottest function in
    /// camera ingest sampling.
    static func containsStartCode(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let count = raw.count
            let rawBase = UnsafeRawPointer(base)
            var index = 0
            while index + 2 < count {
                guard let hit = memchr(base + index, 0, count - index - 2) else { return false }
                let zero = UnsafeRawPointer(hit) - rawBase
                if base[zero + 1] == 0, base[zero + 2] == 1 { return true }
                index = zero + 1
            }
            return false
        }
    }

    /// Splits Annex-B byte-stream data (3- or 4-byte start codes) into NAL units, dropping
    /// trailing zero padding bytes between start codes.
    public static func splitAnnexB(_ data: Data) -> [Data] {
        splitAnnexB([UInt8](data))
    }

    static func splitAnnexB(_ bytes: [UInt8]) -> [Data] {
        var nalStarts: [Int] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                nalStarts.append(index + 3)
                index += 3
            } else {
                index += 1
            }
        }
        guard !nalStarts.isEmpty else { return [] }
        var units: [Data] = []
        for (offset, start) in nalStarts.enumerated() {
            var end = offset + 1 < nalStarts.count ? nalStarts[offset + 1] - 3 : bytes.count
            while end > start, bytes[end - 1] == 0 {
                end -= 1
            }
            if end > start {
                units.append(Data(bytes[start..<end]))
            }
        }
        return units
    }

    /// Removes parameter-set NAL units (HEVC VPS/SPS/PPS = 32/33/34, H.264 SPS/PPS = 7/8) from
    /// 4-byte length-prefixed sample data. Returns nil if `data` is malformed or only contains
    /// parameter sets; returns `data` unchanged when no parameter sets are present.
    static func stripParameterSets(fromLengthPrefixed data: Data, isHEVC: Bool) -> Data? {
        guard !data.isEmpty else { return nil }
        let base = data.startIndex
        let end = data.endIndex
        var ranges: [(nalStart: Int, count: Int)] = []
        var needsRewrite = false
        var offset = base
        while offset + 4 <= end {
            let length = Int(data[offset]) << 24
                | Int(data[offset + 1]) << 16
                | Int(data[offset + 2]) << 8
                | Int(data[offset + 3])
            let nalStart = offset + 4
            guard length > 0, length <= end - nalStart else { return nil }
            let type = isHEVC ? Int((data[nalStart] >> 1) & 0x3F) : Int(data[nalStart] & 0x1F)
            let isParameterSet = isHEVC ? (type == 32 || type == 33 || type == 34) : (type == 7 || type == 8)
            if isParameterSet {
                needsRewrite = true
            } else {
                ranges.append((nalStart: offset, count: 4 + length))
            }
            offset = nalStart + length
        }
        guard offset == end, !ranges.isEmpty else { return nil }
        if !needsRewrite { return data }
        var output = Data(capacity: ranges.reduce(0) { $0 + $1.count })
        for range in ranges {
            output.append(data[range.nalStart..<(range.nalStart + range.count)])
        }
        return output
    }
}

// MARK: - Sample flags

/// ISO/IEC 14496-12 `trun` sample flags used by the muxer.
///
/// Layout (MSB first): reserved(4) | is_leading(2) | sample_depends_on(2) |
/// sample_is_depended_on(2) | sample_has_redundancy(2) | sample_padding_value(3) |
/// sample_is_non_sync_sample(1) | sample_degradation_priority(16).
public enum MP4SampleFlags {
    /// Independent sync sample: sample_depends_on = 2, sample_is_non_sync_sample = 0.
    public static let sync: UInt32 = 0x0200_0000
    /// Delta sample: sample_depends_on = 1, sample_is_non_sync_sample = 1.
    public static let nonSync: UInt32 = 0x0101_0000
}

// MARK: - Parameter sets / codec configuration

/// H.264 decoder configuration: one or more SPS (NAL type 7) and PPS (NAL type 8) NAL units
/// without start codes or length prefixes.
public struct H264ParameterSets: Sendable, Equatable {
    public let sps: [Data]
    public let pps: [Data]

    public init(sps: [Data], pps: [Data]) {
        // Depacketized NAL units can be slices; copies are safe to index from zero.
        self.sps = sps.map { Data($0) }
        self.pps = pps.map { Data($0) }
    }

    public init(sps: Data, pps: Data) {
        self.init(sps: [sps], pps: [pps])
    }

    /// Extracts SPS/PPS from a CoreMedia H.264 format description.
    public init(formatDescription: CMVideoFormatDescription) throws {
        var count = 0
        let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDescription,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        )
        guard countStatus == noErr, count > 0 else {
            throw FragmentedMP4MuxerError.parameterSetExtractionFailed(countStatus)
        }
        var sps: [Data] = []
        var pps: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else {
                throw FragmentedMP4MuxerError.parameterSetExtractionFailed(status)
            }
            let data = Data(bytes: pointer, count: size)
            guard let first = data.first else { continue }
            switch first & 0x1F {
            case 7: sps.append(data)
            case 8: pps.append(data)
            default: break
            }
        }
        guard !sps.isEmpty, !pps.isEmpty else {
            throw FragmentedMP4MuxerError.incompleteParameterSets("H.264 format description has no SPS/PPS")
        }
        self.init(sps: sps, pps: pps)
    }

    /// Collects SPS and PPS NAL units from a list of NAL units (for example the `nalUnits` of a
    /// camera pipeline `EncodedVideoFrame`).
    public init(nalUnits: [Data]) throws {
        let sps = nalUnits.filter { nal in
            guard let first = nal.first else { return false }
            return (first & 0x1F) == 7
        }
        let pps = nalUnits.filter { nal in
            guard let first = nal.first else { return false }
            return (first & 0x1F) == 8
        }
        guard !sps.isEmpty, !pps.isEmpty else {
            throw FragmentedMP4MuxerError.incompleteParameterSets("No H.264 SPS/PPS NAL units found")
        }
        self.init(sps: sps, pps: pps)
    }

    /// True when at least one SPS and one PPS are present and carry the right NAL unit types.
    public var isValid: Bool {
        guard !sps.isEmpty, !pps.isEmpty else { return false }
        let spsValid = sps.allSatisfy { $0.count >= 4 && ($0[0] & 0x1F) == 7 }
        let ppsValid = pps.allSatisfy { $0.count >= 2 && ($0[0] & 0x1F) == 8 }
        return spsValid && ppsValid
    }
}

/// Video sample entry four-character code for HEVC tracks.
public enum HEVCSampleEntry: String, Sendable, Equatable, CaseIterable {
    /// Parameter sets are stored out-of-band in `hvcC` only; the muxer strips VPS/SPS/PPS from
    /// `mdat` samples. This is the default and the usual HKSV/CMAF choice.
    case hvc1
    /// Parameter sets may be carried in-band; the muxer keeps all NAL units in `mdat` samples.
    case hev1
}

/// Video sample entry four-character code for H.264 tracks.
public enum AVCSampleEntry: String, Sendable, Equatable, CaseIterable {
    /// Parameter sets are stored out-of-band in `avcC` only; the muxer strips SPS/PPS from
    /// `mdat` samples. This is the default and matches classic HKSV H.264 recordings.
    case avc1
    /// Parameter sets may be carried in-band; the muxer keeps all NAL units in `mdat` samples.
    case avc3
}

/// Opus sample entry (`Opus` + `dOps`) configuration.
///
/// The Opus track media timescale is always 48000 (Opus decodes at 48 kHz; RFC 7845 / Opus in
/// ISOBMFF). `preSkip` is expressed in 48 kHz samples. `inputSampleRate` is written to the
/// `dOps` InputSampleRate field (for example 24000 when the packets come from
/// `HAPAudioEncoder` configured for 24 kHz Opus, or 48000 for native 48 kHz Opus). For
/// `channelMappingFamily == 0` only mono and stereo are allowed; non-zero mapping families
/// write an identity channel mapping.
public struct OpusAudioConfiguration: Sendable, Equatable {
    /// Original encoder input sample rate written to `dOps` (not the track timescale).
    public var inputSampleRate: Int
    /// Output channel count (1 or 2 for mapping family 0).
    public var channels: Int
    /// Number of samples at 48 kHz to discard from the start of the stream (default 312,
    /// matching the libopus encoder delay assumed by HAP RTP; AudioToolbox's exact pre-skip has
    /// not been measured here).
    public var preSkip: UInt16
    /// Output gain in Q7.8 dB (default 0).
    public var outputGain: UInt16
    /// Channel mapping family (default 0 = mono/stereo).
    public var channelMappingFamily: UInt8

    public init(
        inputSampleRate: Int = 48_000,
        channels: Int = 1,
        preSkip: UInt16 = 312,
        outputGain: UInt16 = 0,
        channelMappingFamily: UInt8 = 0
    ) {
        self.inputSampleRate = inputSampleRate
        self.channels = channels
        self.preSkip = preSkip
        self.outputGain = outputGain
        self.channelMappingFamily = channelMappingFamily
    }
}

/// AAC-LC sample entry (`mp4a` + `esds`) configuration.
///
/// When `audioSpecificConfig` is nil, a 2-byte MPEG-4 AudioSpecificConfig is generated for AAC-LC
/// (audio object type 2, 5-bit object type + 4-bit sampling frequency index + 4-bit channel
/// configuration + 3-bit GASpecificConfig flags = 0). Supplying `audioSpecificConfig` explicitly
/// allows other object types (for example AAC-ELD) to be signalled, but only AAC-LC has been
/// exercised by the tests.
public struct AACAudioConfiguration: Sendable, Equatable {
    public var sampleRate: Int
    public var channels: Int
    public var averageBitRate: Int
    /// Maximum bit rate written to `esds`; 0 means "same as averageBitRate".
    public var maxBitRate: Int
    /// Explicit MPEG-4 AudioSpecificConfig, or nil to derive an AAC-LC config.
    public var audioSpecificConfig: Data?

    public init(
        sampleRate: Int = 48_000,
        channels: Int = 1,
        averageBitRate: Int = 64_000,
        maxBitRate: Int = 0,
        audioSpecificConfig: Data? = nil
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.averageBitRate = averageBitRate
        self.maxBitRate = maxBitRate
        self.audioSpecificConfig = audioSpecificConfig
    }

    public var resolvedMaxBitRate: Int {
        maxBitRate > 0 ? maxBitRate : averageBitRate
    }

    /// Explicit `audioSpecificConfig`, or the derived 2-byte AAC-LC config. Nil when the sample
    /// rate is not one of the 13 standard MPEG-4 sampling frequencies (or channels are out of the
    /// 1...7 range) and no explicit config was supplied.
    public var resolvedAudioSpecificConfig: Data? {
        if let audioSpecificConfig, !audioSpecificConfig.isEmpty {
            return audioSpecificConfig
        }
        guard let index = Self.samplingFrequencyIndex(for: sampleRate), channels >= 1, channels <= 7 else {
            return nil
        }
        // audioObjectType(5) = 2 (AAC-LC), samplingFrequencyIndex(4), channelConfiguration(4),
        // GASpecificConfig frameLengthFlag(1)=0, dependsOnCoreCoder(1)=0, extensionFlag(1)=0.
        let value = UInt16((2 << 11) | (index << 7) | (channels << 3))
        return Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    static func samplingFrequencyIndex(for sampleRate: Int) -> Int? {
        switch sampleRate {
        case 96_000: 0
        case 88_200: 1
        case 64_000: 2
        case 48_000: 3
        case 44_100: 4
        case 32_000: 5
        case 24_000: 6
        case 22_050: 7
        case 16_000: 8
        case 12_000: 9
        case 11_025: 10
        case 8_000: 11
        case 7_350: 12
        default: nil
        }
    }
}

// MARK: - Track configuration

public enum MP4VideoCodecConfiguration: Sendable, Equatable {
    case hevc(HEVCParameterSets, sampleEntry: HEVCSampleEntry)
    case h264(H264ParameterSets, sampleEntry: AVCSampleEntry)
}

public enum MP4AudioCodecConfiguration: Sendable, Equatable {
    case opus(OpusAudioConfiguration)
    case aac(AACAudioConfiguration)
}

/// Configuration of one track in the fragmented MP4 initialization segment.
///
/// Video tracks default to a 90 kHz media timescale. Opus audio tracks must use 48000 Hz.
/// AAC audio tracks use `sampleRate` by default. Track IDs are assigned by the muxer in the
/// order tracks are passed to `FragmentedMP4Muxer.init(tracks:configuration:)` (1, 2, ...).
public enum MP4TrackConfiguration: Sendable, Equatable {
    case video(codec: MP4VideoCodecConfiguration, width: Int, height: Int, timescale: Int)
    case audio(codec: MP4AudioCodecConfiguration, timescale: Int)

    /// HEVC video track (`hvc1` by default, 90000 timescale).
    public static func hevc(
        parameterSets: HEVCParameterSets,
        width: Int,
        height: Int,
        sampleEntry: HEVCSampleEntry = .hvc1,
        timescale: Int = 90_000
    ) -> MP4TrackConfiguration {
        .video(codec: .hevc(parameterSets, sampleEntry: sampleEntry), width: width, height: height, timescale: timescale)
    }

    /// H.264 video track (`avc1` by default, 90000 timescale).
    public static func h264(
        parameterSets: H264ParameterSets,
        width: Int,
        height: Int,
        sampleEntry: AVCSampleEntry = .avc1,
        timescale: Int = 90_000
    ) -> MP4TrackConfiguration {
        .video(codec: .h264(parameterSets, sampleEntry: sampleEntry), width: width, height: height, timescale: timescale)
    }

    /// Opus audio track (`Opus` + `dOps`). The timescale must be 48000.
    public static func opus(
        _ configuration: OpusAudioConfiguration = OpusAudioConfiguration(),
        timescale: Int = 48_000
    ) -> MP4TrackConfiguration {
        .audio(codec: .opus(configuration), timescale: timescale)
    }

    /// AAC-LC audio track (`mp4a` + `esds`). Defaults to the codec sample rate as timescale.
    public static func aac(
        _ configuration: AACAudioConfiguration = AACAudioConfiguration(),
        timescale: Int? = nil
    ) -> MP4TrackConfiguration {
        .audio(codec: .aac(configuration), timescale: timescale ?? configuration.sampleRate)
    }

    public var timescale: Int {
        switch self {
        case .video(_, _, _, let timescale): timescale
        case .audio(_, let timescale): timescale
        }
    }

    public var isVideo: Bool {
        if case .video = self { return true }
        return false
    }
}

/// Public description of a track created by the muxer.
public struct MP4TrackInfo: Sendable, Equatable {
    public let trackID: UInt32
    public let configuration: MP4TrackConfiguration

    public var timescale: Int { configuration.timescale }
    public var isVideo: Bool { configuration.isVideo }
}

// MARK: - CENC sample encryption

/// CENC (ISO/IEC 23001-7) `'cenc'` sample-encryption parameters for a
/// `FragmentedMP4Muxer` / `CMAFChunkBuilder`.
///
/// Only **video** tracks are encrypted. Audio tracks always stay clear:
/// this matches the CMAF profile used here (the hub decrypts video with
/// the key-management key; audio is not protected by this muxer), and
/// it keeps the audio path byte-for-byte identical to clear mode.
///
/// Encryption is AES-128-CTR over the whole sample
/// (`cryptByteBlock = 0`, `skipByteBlock = 0`, no subsamples). Each
/// encrypted video sample carries an 8-byte per-sample IV in `senc`:
/// the track's per-sample sequence number as a big-endian 64-bit
/// counter starting at 1 (the all-zero IV is never emitted). The
/// 8-byte IV occupies bytes 0...7 of the 128-bit CTR counter block;
/// bytes 8...15 start at zero and act as the 64-bit block counter,
/// incremented per 16-byte block and reset to zero on overflow without
/// touching the IV half (ISO/IEC 23001-7 §9.1/§9.3).
public struct MP4Encryption: Sendable, Equatable {
    /// 16-byte AES-128 content-encryption key.
    public let key: Data
    /// 16-byte key identifier (KID) written to `tenc`.
    public let keyID: Data
    /// Per-sample IV size in bytes; only 8 is supported.
    public let ivSize: Int

    public init(key: Data, keyID: Data, ivSize: Int = 8) {
        self.key = key
        self.keyID = keyID
        self.ivSize = ivSize
    }

    /// 16-byte KID encoding a 17.99 key number as a big-endian UInt64
    /// preceded by eight zero bytes. This is the stable KID used for a
    /// hub-issued key: the key number is the only identifier the hub
    /// signals (Camera Key Management), and padding it to 128 bits
    /// preserves the number exactly, so the same key number always
    /// yields the same KID.
    public static func keyID(forKeyNumber keyNumber: UInt64) -> Data {
        var data = Data(repeating: 0, count: 8)
        for offset in 0..<8 {
            data.append(UInt8((keyNumber >> UInt64((7 - offset) * 8)) & 0xFF))
        }
        return data
    }
}

/// CENC box construction and AES-128-CTR via CommonCrypto.
///
/// CTR is implemented manually on top of AES-ECB block encryption
/// (`CCCrypt`, `kCCAlgorithmAES`, `kCCOptionECBMode`, no padding)
/// instead of `CCCryptorCreateWithMode(kCCModeCTR...)`: the counter
/// layout (8-byte IV in the high half, 64-bit block counter in the low
/// half, reset-on-overflow) is then explicit and testable, and the
/// cipher is a pure function of `(key, IV, plaintext)` — the same
/// function decrypts.
enum MP4CENC {
    static func validate(_ encryption: MP4Encryption) throws {
        guard encryption.key.count == 16 else {
            throw FragmentedMP4MuxerError.invalidConfiguration(
                "MP4Encryption.key must be 16 bytes (AES-128), got \(encryption.key.count)")
        }
        guard encryption.keyID.count == 16 else {
            throw FragmentedMP4MuxerError.invalidConfiguration(
                "MP4Encryption.keyID must be 16 bytes, got \(encryption.keyID.count)")
        }
        guard encryption.ivSize == 8 else {
            throw FragmentedMP4MuxerError.invalidConfiguration(
                "MP4Encryption.ivSize must be 8, got \(encryption.ivSize)")
        }
    }

    /// Encrypts one 16-byte block with AES-128-ECB (no padding).
    static func aesECBEncryptBlock(_ block: [UInt8], key: Data) throws -> Data {
        guard block.count == 16 else {
            throw FragmentedMP4MuxerError.invalidConfiguration("AES block must be 16 bytes")
        }
        guard key.count == 16 else {
            throw FragmentedMP4MuxerError.invalidConfiguration("AES-128 key must be 16 bytes")
        }
        var output = [UInt8](repeating: 0, count: 16)
        var moved: size_t = 0
        let keyCount = key.count
        let blockCount = block.count
        let outputCount = output.count
        let status: CCCryptorStatus = key.withUnsafeBytes { keyBuffer in
            block.withUnsafeBytes { inputBuffer in
                output.withUnsafeMutableBytes { outputBuffer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuffer.baseAddress,
                        keyCount,
                        nil,
                        inputBuffer.baseAddress,
                        blockCount,
                        outputBuffer.baseAddress,
                        outputCount,
                        &moved
                    )
                }
            }
        }
        guard status == kCCSuccess, moved == 16 else {
            throw FragmentedMP4MuxerError.invalidConfiguration(
                "AES-128 ECB encryption failed (status \(status))")
        }
        return Data(output)
    }

    /// Encrypts (or decrypts — CTR is symmetric) `data` under `key`
    /// with the 8-byte per-sample `iv` expanded to a 128-bit counter
    /// block: `iv` in bytes 0...7, zero block counter in bytes 8...15.
    static func xorWithKeystream(_ data: Data, key: Data, iv: Data) throws -> Data {
        guard iv.count == 8 else {
            throw FragmentedMP4MuxerError.invalidConfiguration(
                "CENC per-sample IV must be 8 bytes, got \(iv.count)")
        }
        var counter = [UInt8](repeating: 0, count: 16)
        counter.replaceSubrange(0..<8, with: [UInt8](iv))
        let bytes = [UInt8](data)
        var result = Data(capacity: data.count)
        var offset = 0
        while offset < bytes.count {
            let keystream = [UInt8](try aesECBEncryptBlock(counter, key: key))
            let chunk = min(16, bytes.count - offset)
            for index in 0..<chunk {
                result.append(bytes[offset + index] ^ keystream[index])
            }
            offset += chunk
            incrementBlockCounter(&counter)
        }
        return result
    }

    /// Increments the low 64 bits (bytes 8...15) of a CTR counter block
    /// as a big-endian integer. On overflow the low half wraps to zero
    /// without affecting the IV in bytes 0...7.
    static func incrementBlockCounter(_ counter: inout [UInt8]) {
        for index in stride(from: 15, through: 8, by: -1) {
            counter[index] &+= 1
            if counter[index] != 0 { return }
        }
    }

    /// 8-byte per-sample IV: `sequence` as a big-endian UInt64.
    static func perSampleIV(sequence: UInt64) -> Data {
        var data = Data()
        for offset in 0..<8 {
            data.append(UInt8((sequence >> UInt64((7 - offset) * 8)) & 0xFF))
        }
        return data
    }

    /// `sinf` (ISO/IEC 23001-7 §8.1) as a child of `trak`: `frma`
    /// (original sample-entry format), `schm` (`cenc`, version
    /// 0x00010000), then `schi` → `tenc` version 1 with
    /// crypt/skip byte blocks packed as 0/0, `isProtected = 1`,
    /// `Per_Sample_IV_Size = 8` and the KID. Version 1 is used (rather
    /// than 0) so the packed crypt/skip byte is present, as specified
    /// for `'cenc'` with a zero pattern.
    static func buildSinfBox(originalFormat: String, encryption: MP4Encryption) -> Data {
        let frma = MP4BoxWriter.box("frma") { $0.writeFourCC(originalFormat) }
        let schm = MP4BoxWriter.fullBox("schm", version: 0, flags: 0) { writer in
            writer.writeFourCC("cenc")
            writer.writeUInt32(0x0001_0000)
        }
        let tenc = MP4BoxWriter.fullBox("tenc", version: 1, flags: 0) { writer in
            writer.writeUInt8(0) // reserved
            writer.writeUInt8(0) // default_crypt_byte_block(4) = 0 | default_skip_byte_block(4) = 0
            writer.writeUInt8(1) // default_isProtected
            writer.writeUInt8(UInt8(encryption.ivSize)) // Per_Sample_IV_Size = 8
            writer.writeBytes(encryption.keyID)
        }
        let schi = MP4BoxWriter.box("schi") { $0.writeBytes(tenc) }
        return MP4BoxWriter.box("sinf") { writer in
            writer.writeBytes(frma)
            writer.writeBytes(schm)
            writer.writeBytes(schi)
        }
    }

    /// `senc` (version 0) for one fragment: one entry per sample with
    /// its 8-byte IV followed by a UInt16 `subsample_count = 0` (the
    /// whole sample is encrypted; flag 0x000002 marks the subsample
    /// fields as present).
    static func buildSencBox(initializationVectors: [Data]) -> Data {
        MP4BoxWriter.fullBox("senc", version: 0, flags: 0x0000_0002) { writer in
            writer.writeUInt32(UInt32(initializationVectors.count))
            for iv in initializationVectors {
                writer.writeBytes(iv)
                writer.writeUInt16(0) // subsample_count
            }
        }
    }

    /// `saio` (version 0): one entry, `offset` relative to the first
    /// byte of the enclosing `moof` box, pointing at the first byte of
    /// auxiliary information (the first IV) inside `senc`.
    static func buildSaioBox(offset: UInt32) -> Data {
        MP4BoxWriter.fullBox("saio", version: 0, flags: 0) { writer in
            writer.writeUInt32(1) // entry_count
            writer.writeUInt32(offset)
        }
    }
}

// MARK: - Samples and segments

/// One encoded media sample to be written into an `mdat` box.
///
/// - Video: `data` is an access unit of 4-byte big-endian length-prefixed NAL units (AVCC/HVCC
///   framing, for example `EncodedHEVCFrame.data` or `MP4NALUnits.lengthPrefixedData(from:)`).
///   For `hvc1`/`avc1` tracks parameter-set NAL units are stripped automatically; for
///   `hev1`/`avc3` they are kept.
/// - Audio: `data` is one raw codec packet (Opus packet or raw AAC access unit without ADTS).
///   `isSyncSample` is ignored for audio (all audio samples use `MP4SampleFlags.sync`).
public struct MP4Sample: Sendable, Equatable {
    public let data: Data
    /// Presentation timestamp on any timescale; converted to the track timescale by the muxer.
    public let presentationTimeStamp: CMTime
    /// Sample duration on any timescale; converted to the track timescale by the muxer.
    public let duration: CMTime
    /// True for keyframes (video) / sync samples. Defaults to true.
    public let isSyncSample: Bool

    public init(
        data: Data,
        presentationTimeStamp: CMTime,
        duration: CMTime,
        isSyncSample: Bool = true
    ) {
        self.data = data
        self.presentationTimeStamp = presentationTimeStamp
        self.duration = duration
        self.isSyncSample = isSyncSample
    }

    /// Builds a video sample from raw NAL units by adding 4-byte length prefixes.
    public static func video(
        nalUnits: [Data],
        presentationTimeStamp: CMTime,
        duration: CMTime,
        isSyncSample: Bool
    ) -> MP4Sample {
        MP4Sample(
            data: MP4NALUnits.lengthPrefixedData(from: nalUnits),
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            isSyncSample: isSyncSample
        )
    }

    /// Builds a video sample from an H.264 access unit tapped from `CameraPipeline`
    /// (`EncodedVideoFrame`). Parameter-set NAL units are kept here and stripped by the muxer
    /// for `avc1` tracks.
    public static func h264(from frame: EncodedVideoFrame, duration: CMTime) -> MP4Sample {
        MP4Sample(
            data: MP4NALUnits.lengthPrefixedData(from: frame.nalUnits),
            presentationTimeStamp: frame.timestamp,
            duration: duration,
            isSyncSample: frame.isKeyframe
        )
    }
}

/// Timing and size summary of one track fragment (`traf`) inside an emitted media segment.
public struct HKSVTrackFragmentInfo: Sendable, Equatable {
    public let trackID: UInt32
    public let isVideo: Bool
    public let sampleCount: Int
    /// `tfdt` baseMediaDecodeTime in the track's media timescale: the first sample's
    /// presentation timestamp minus the presentation origin (normally the earliest first
    /// timestamp across tracks in the first segment).
    public let baseMediaDecodeTime: UInt64
    /// Sum of all sample durations in the track's media timescale.
    public let duration: CMTime
    /// Presentation timestamp of the first sample in the track's media timescale.
    public let firstPresentationTimeStamp: CMTime
    /// Exclusive end presentation timestamp (last sample timestamp + duration) in the track's
    /// media timescale.
    public let endPresentationTimeStamp: CMTime
    /// Number of `mdat` payload bytes contributed by this track.
    public let dataByteCount: Int
    /// Number of samples flagged as sync samples.
    public let syncSampleCount: Int
}

/// One media segment: optional `styp` + `moof` (`mfhd` + one `traf` per included track with
/// `tfhd`/`tfdt`/`trun`) + `mdat`. Ready to attach to an HDS fragment or write to disk.
public struct HKSVMediaSegment: Sendable, Equatable {
    /// `mfhd` sequence number (starts at `FragmentedMP4Configuration.firstSequenceNumber`,
    /// default 1, and increments by one per segment).
    public let sequenceNumber: UInt32
    /// Complete segment bytes (`styp` optional, `moof`, `mdat`).
    public let data: Data
    /// One entry per track that contributed samples to this segment, in `traf` order.
    public let trackFragments: [HKSVTrackFragmentInfo]
    /// Earliest sample presentation timestamp in this segment, in
    /// `FragmentedMP4Configuration.presentationTimescale`.
    public let presentationStartTime: CMTime
    /// Latest exclusive end presentation timestamp in this segment, in
    /// `FragmentedMP4Configuration.presentationTimescale`.
    public let presentationEndTime: CMTime
    /// Wall-clock time at which the muxer emitted the segment.
    public let emittedAt: Date
    /// True when at least one included track contributed less than the target segment
    /// duration (explicit `flush()`/`finish()` or the hard `maximumSegmentDuration` cap).
    public let isPartial: Bool
    /// NTP time the segment began. An HDS recording stream puts a `prft` box stating
    /// it in front of the segment (17.99 only).
    public var wallClock: UInt64? = nil

    public var trackIDs: [UInt32] { trackFragments.map(\.trackID) }
    public var byteCount: Int { data.count }
    public var sampleCount: Int { trackFragments.reduce(0) { $0 + $1.sampleCount } }
    public var containsVideo: Bool { trackFragments.contains { $0.isVideo } }
    public var containsAudio: Bool { trackFragments.contains { !$0.isVideo } }
    /// Length of the picture. Audio may run past it when a camera delivers video late.
    public var videoDuration: TimeInterval {
        trackFragments.first(where: \.isVideo).map { CMTimeGetSeconds($0.duration) } ?? 0
    }

    /// Earliest sample presentation timestamp across all tracks in this segment.
    /// The producer reference time box for this segment, once rebased to `presentationOrigin`.
    public func producerReferenceTimeBox(presentationOrigin: CMTime) -> Data? {
        guard let wallClock, let video = trackFragments.first(where: \.isVideo) else { return nil }
        let mediaTime = CMTimeConvertScale(video.firstPresentationTimeStamp - presentationOrigin, timescale: 90_000, method: .roundTowardZero)
        return MP4BoxWriter.fullBox("prft", version: 1, flags: 24) { writer in
            writer.writeUInt32(video.trackID)
            writer.writeUInt64(wallClock)
            writer.writeUInt64(UInt64(max(0, mediaTime.value)))
        }
    }

    public static func earliestPresentationTime(in segment: HKSVMediaSegment) -> CMTime? {
        segment.trackFragments
            .map(\.firstPresentationTimeStamp)
            .min { CMTimeCompare($0, $1) < 0 }
    }

    /// Returns this segment's bytes with its `mfhd` sequence number and each track fragment's
    /// `tfdt` decode time rebased so `presentationOrigin` maps to zero. The box sizes and sample
    /// payloads are unchanged, so the result can be served on a new HDS recording stream that
    /// starts from a prebuffer snapshot of a continuously running pipeline.
    public func rebased(sequenceNumber: UInt32, presentationOrigin: CMTime) -> Data {
        let base = data.startIndex
        let end = data.endIndex
        let count = end - base
        var output = Data(capacity: count)
        var index = 0
        var patched = false
        while index + 8 <= count {
            let start = base + index
            let size = Int(Self.readUInt32(data, at: start))
            guard size >= 8, index + size <= count else { return data }
            let boxType = Self.boxType(data, at: start + 4)
            if boxType == "moof",
               let moof = Self.rebasedMoof(
                   bytes: Array(data[start..<(start + size)]),
                   sequenceNumber: sequenceNumber,
                   presentationOrigin: presentationOrigin,
                   trackFragments: trackFragments
               ) {
                output.append(contentsOf: moof)
                patched = true
            } else {
                // Append the original box bytes directly; only the small `moof` box is ever
                // converted to a byte array. This avoids copying the whole mdat payload.
                output.append(data[start..<(start + size)])
            }
            index += size
        }
        return index == count && patched ? output : data
    }

    private static func readUInt32(_ data: Data, at index: Int) -> UInt32 {
        (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }

    private static func boxType(_ data: Data, at index: Int) -> String {
        String(bytes: data[index..<(index + 4)], encoding: .ascii) ?? ""
    }

    private static func readUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24)
            | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8)
            | UInt32(bytes[index + 3])
    }

    private static func writeUInt32(_ value: UInt32, into bytes: inout [UInt8], at index: Int) {
        bytes[index] = UInt8((value >> 24) & 0xFF)
        bytes[index + 1] = UInt8((value >> 16) & 0xFF)
        bytes[index + 2] = UInt8((value >> 8) & 0xFF)
        bytes[index + 3] = UInt8(value & 0xFF)
    }

    private static func writeUInt64(_ value: UInt64, into bytes: inout [UInt8], at index: Int) {
        for offset in 0..<8 {
            bytes[index + offset] = UInt8((value >> UInt64((7 - offset) * 8)) & 0xFF)
        }
    }

    private static func rebasedMoof(
        bytes: [UInt8],
        sequenceNumber: UInt32,
        presentationOrigin: CMTime,
        trackFragments: [HKSVTrackFragmentInfo]
    ) -> [UInt8]? {
        guard bytes.count >= 8, bytes[4] == 0x6D, bytes[5] == 0x6F, bytes[6] == 0x6F, bytes[7] == 0x66 else {
            return nil
        }
        var result = bytes
        var cursor = 8
        while cursor + 8 <= bytes.count {
            let boxSize = Int(readUInt32(bytes, at: cursor))
            guard boxSize >= 8, cursor + boxSize <= bytes.count else { return nil }
            let type = String(bytes: bytes[(cursor + 4)..<(cursor + 8)], encoding: .ascii)
            let payload = cursor + 8
            if type == "mfhd", boxSize >= 16 {
                writeUInt32(sequenceNumber, into: &result, at: payload + 4)
            } else if type == "traf" {
                var child = payload
                var trackID: UInt32?
                var tfdtIndex: Int?
                var tfdtVersion: UInt8?
                while child + 8 <= cursor + boxSize {
                    let childSize = Int(readUInt32(bytes, at: child))
                    guard childSize >= 8, child + childSize <= cursor + boxSize else { return nil }
                    let childType = String(bytes: bytes[(child + 4)..<(child + 8)], encoding: .ascii)
                    if childType == "tfhd", childSize >= 16 {
                        trackID = readUInt32(bytes, at: child + 12)
                    } else if childType == "tfdt", childSize >= 16 {
                        tfdtIndex = child + 12
                        tfdtVersion = bytes[child + 8]
                    }
                    child += childSize
                }
                if let trackID,
                   let info = trackFragments.first(where: { $0.trackID == trackID }),
                   let tfdtIndex,
                   let tfdtVersion {
                    let delta = CMTimeSubtract(info.firstPresentationTimeStamp, presentationOrigin)
                    let converted = CMTimeConvertScale(
                        delta,
                        timescale: info.firstPresentationTimeStamp.timescale,
                        method: .roundTowardZero
                    )
                    let ticks = max(0, converted.value)
                    if tfdtVersion == 1 {
                        guard tfdtIndex + 8 <= cursor + boxSize else { return nil }
                        writeUInt64(UInt64(ticks), into: &result, at: tfdtIndex)
                    } else if tfdtVersion == 0, ticks <= Int64(UInt32.max) {
                        guard tfdtIndex + 4 <= cursor + boxSize else { return nil }
                        writeUInt32(UInt32(ticks), into: &result, at: tfdtIndex)
                    } else {
                        return nil
                    }
                }
            }
            cursor += boxSize
        }
        return cursor == bytes.count ? result : nil
    }
}

// MARK: - Muxer configuration and errors

/// Configuration for `FragmentedMP4Muxer` / `HKSVSegmentBuilder`.
public struct FragmentedMP4Configuration: Sendable, Equatable {
    /// Target media segment duration in seconds (default 4.0, as used by HKSV/HDS fragments).
    public var segmentDuration: TimeInterval
    /// Hard upper bound on pending samples' duration before a segment is emitted even when
    /// another track has not reached `segmentDuration` (bounds memory if a track stalls).
    /// Nil selects `2 * segmentDuration`.
    public var maximumSegmentDuration: TimeInterval?
    /// Timescale used for segment-level `presentationStartTime` / `presentationEndTime`
    /// (default 90000).
    public var presentationTimescale: Int32
    /// Movie timescale written to `mvhd` (default 1000).
    public var movieTimescale: Int32
    /// Emit an `styp` box at the start of every media segment (default true).
    public var includeSegmentTypeBox: Bool
    /// `ftyp` major brand (default "iso5").
    public var ftypMajorBrand: String
    public var ftypMinorVersion: UInt32
    /// `ftyp` compatible brands. The video sample entry brand (`hvc1`/`hev1`/`avc1`/`avc3`) is
    /// appended automatically when missing.
    public var ftypCompatibleBrands: [String]
    /// `styp` major brand for media segments (default "msdh").
    public var segmentMajorBrand: String
    public var segmentMinorVersion: UInt32
    /// `styp` compatible brands (default ["msdh", "msix"]).
    public var segmentCompatibleBrands: [String]
    /// Creation/modification time written to `mvhd`/`tkhd`/`mdhd`, in seconds since
    /// 1904-01-01 (default 0 for deterministic output).
    public var creationTime: UInt32
    /// Sequence number of the first emitted segment (default 1).
    public var firstSequenceNumber: UInt32
    /// Optional explicit presentation origin used for `tfdt`. When nil, the origin is the
    /// earliest first-sample timestamp across tracks in the first emitted segment.
    public var presentationOrigin: CMTime?
    /// CENC sample encryption for video tracks, or nil for clear output.
    /// When set, video tracks get a `sinf`/`schi`/`tenc` in `trak` and
    /// per-fragment `senc`/`saio` with AES-128-CTR encrypted samples;
    /// audio tracks stay clear. Clear mode (nil) is byte-for-byte
    /// unchanged.
    public var encryption: MP4Encryption?

    public init(
        segmentDuration: TimeInterval = 4.0,
        maximumSegmentDuration: TimeInterval? = nil,
        presentationTimescale: Int32 = 90_000,
        movieTimescale: Int32 = 1_000,
        includeSegmentTypeBox: Bool = true,
        ftypMajorBrand: String = "iso5",
        ftypMinorVersion: UInt32 = 0,
        ftypCompatibleBrands: [String] = ["iso5", "iso6", "mp41"],
        segmentMajorBrand: String = "msdh",
        segmentMinorVersion: UInt32 = 0,
        segmentCompatibleBrands: [String] = ["msdh", "msix"],
        creationTime: UInt32 = 0,
        firstSequenceNumber: UInt32 = 1,
        presentationOrigin: CMTime? = nil,
        encryption: MP4Encryption? = nil
    ) {
        self.segmentDuration = segmentDuration
        self.maximumSegmentDuration = maximumSegmentDuration
        self.presentationTimescale = presentationTimescale
        self.movieTimescale = movieTimescale
        self.includeSegmentTypeBox = includeSegmentTypeBox
        self.ftypMajorBrand = ftypMajorBrand
        self.ftypMinorVersion = ftypMinorVersion
        self.ftypCompatibleBrands = ftypCompatibleBrands
        self.segmentMajorBrand = segmentMajorBrand
        self.segmentMinorVersion = segmentMinorVersion
        self.segmentCompatibleBrands = segmentCompatibleBrands
        self.creationTime = creationTime
        self.firstSequenceNumber = firstSequenceNumber
        self.presentationOrigin = presentationOrigin
        self.encryption = encryption
    }
}

public enum FragmentedMP4MuxerError: Error, LocalizedError, Sendable, Equatable {
    case noTracks
    case invalidConfiguration(String)
    case invalidBrand(String)
    case invalidTrackConfiguration(String)
    case invalidParameterSets(String)
    case invalidAudioConfiguration(String)
    case parameterSetExtractionFailed(OSStatus)
    case incompleteParameterSets(String)
    case unknownTrack(UInt32)
    case noVideoTrack
    case noAudioTrack
    case ambiguousTrack(String)
    case finished
    case emptySample
    case malformedSampleData(String)
    case invalidPresentationTime
    case invalidDuration
    case nonMonotonicPresentationTime
    case samplePrecedesPresentationOrigin
    case sampleTooLarge(Int)
    case segmentTooLarge

    public var errorDescription: String? {
        switch self {
        case .noTracks:
            "At least one track is required for a fragmented MP4 initialization segment."
        case .invalidConfiguration(let message):
            "Invalid fragmented MP4 configuration: \(message)."
        case .invalidBrand(let brand):
            "ISO BMFF brands must be exactly four printable ASCII characters: \"\(brand)\"."
        case .invalidTrackConfiguration(let message):
            "Invalid MP4 track configuration: \(message)."
        case .invalidParameterSets(let message):
            "Invalid codec parameter sets: \(message)."
        case .invalidAudioConfiguration(let message):
            "Invalid audio track configuration: \(message)."
        case .parameterSetExtractionFailed(let status):
            "Could not read H.264 parameter sets from the format description (status \(status))."
        case .incompleteParameterSets(let message):
            "Incomplete codec parameter sets: \(message)."
        case .unknownTrack(let trackID):
            "No track with ID \(trackID)."
        case .noVideoTrack:
            "The muxer has no video track."
        case .noAudioTrack:
            "The muxer has no audio track."
        case .ambiguousTrack(let kind):
            "The muxer has more than one \(kind) track; use append(_:toTrack:) with an explicit track ID."
        case .finished:
            "The muxer has been finished; call reset() before appending more samples."
        case .emptySample:
            "Samples must contain at least one byte."
        case .malformedSampleData(let message):
            "Malformed sample data: \(message)."
        case .invalidPresentationTime:
            "Sample presentation timestamps must be valid and numeric."
        case .invalidDuration:
            "Sample duration must be valid, positive and at least one tick in the track timescale."
        case .nonMonotonicPresentationTime:
            "Sample presentation timestamps must increase strictly within a track."
        case .samplePrecedesPresentationOrigin:
            "A sample presentation timestamp precedes the presentation origin; tfdt cannot be negative."
        case .sampleTooLarge(let count):
            "Sample of \(count) bytes exceeds the 32-bit sample size of an ISO BMFF trun entry."
        case .segmentTooLarge:
            "Media segment exceeds the 32-bit ISO BMFF box size limit."
        }
    }
}

// MARK: - Muxer

/// Pure Swift fragmented-MP4 (ISO BMFF / CMAF-style) muxer for HomeKit Secure Video.
///
/// The muxer owns the initialization segment (`ftyp` + `moov`) and accumulates encoded samples
/// per track. It emits one media segment (`styp` + `moof` + `mdat`) whenever every track that
/// has pending samples reaches `segmentDuration` (default 4 seconds), or when any track reaches
/// the hard `maximumSegmentDuration` cap, or when `flush()`/`finish()` is called.
///
/// Track setup:
/// - Video: `.hevc(parameterSets:width:height:)` → `hvc1` + `hvcC`; `.h264(parameterSets:width:height:)`
///   → `avc1` + `avcC`. Both use a 90000 media timescale and `vmhd`.
/// - Audio: `.opus(...)` → `Opus` + `dOps` with a 48000 media timescale and `smhd`;
///   `.aac(...)` → `mp4a` + `esds` (AAC-LC AudioSpecificConfig) with `sampleRate` timescale.
///
/// Timing:
/// - `tfdt` version 1 carries the 64-bit `baseMediaDecodeTime` = first sample PTS of the track
///   in that segment minus the presentation origin, in the track's media timescale. The origin
///   is `FragmentedMP4Configuration.presentationOrigin` when set, otherwise the earliest
///   first-sample PTS across tracks in the first emitted segment. This keeps audio and video
///   aligned even when their first timestamps differ, and makes the concatenated stream start
///   at decode time 0.
/// - Each `trun` carries per-sample duration, size and flags (sync = `0x02000000`, non-sync =
///   `0x01010000`); decode time advances by sample durations and no composition offsets are
///   needed because no frame reordering is assumed.
/// - `tfhd` sets `default-base-is-moof`; the first `trun` data offset points to `moof start +
///   moof size + 8` (mdat payload), later tracks follow their predecessors' payload bytes.
///
/// Format details:
/// - Initialization segment: `ftyp` (major `iso5`, minor 0, compatible `iso5`, `iso6`, `mp41`
///   plus the video sample entry brand and audio brands) and `moov` (`mvhd` version 0 with
///   duration 0 and movie timescale 1000, one `trak` per track with `tkhd`/`mdhd`/`hdlr`/
///   `minf`/`stbl` and empty `stts`/`stsc`/`stsz`/`stco` tables, then `mvex` with one `trex` per
///   track). Codec configuration lives in the sample entry's `hvcC`, `avcC`, `dOps` or `esds`
///   child box; ISO BMFF has no separate `mime` box here (the handler type `vide`/`soun` in
///   `hdlr` and the sample entry four-character code carry the media/codec type).
/// - Media segment: optional `styp` (major `msdh`, compatible `msdh`, `msix`) + `moof` +
///   `mdat`; each `traf` has one `trun` with one contiguous run of samples. Sample data for all
///   tracks is packed in `traf` order inside the single `mdat`.
/// - Timescales: video 90000 (configurable), Opus 48000 (required by the Opus-in-ISOBMFF
///   mapping), AAC `sampleRate` (default). `tfdt` is version 1 (64-bit).
///
/// Encryption (when `FragmentedMP4Configuration.encryption` is set):
/// - Video tracks only; audio stays clear. The video `trak` gets a
///   `sinf` → `schi` → `tenc` (version 1, `Per_Sample_IV_Size = 8`)
///   child after `mdia`; the sample entry itself stays `hvc1`/`avc1`
///   (no `ProtectedSampleEntry` wrapping).
/// - Each video sample is AES-128-CTR encrypted whole-sample
///   (no subsamples) and its `traf` gains `senc` (version 0, 8-byte IV
///   + UInt16 `subsample_count = 0` per sample) and `saio` (one entry,
///   offset relative to the `moof` start to the first IV). `tfhd`/
///   `tfdt`/`trun` are unchanged except for the shifted `moof` size.
///   The IV counter is per video track, starting at 1, and resets with
///   `reset()`. Clear mode (`encryption == nil`) is byte-for-byte
///   unchanged.
///
/// Limitations (deliberately out of scope):
/// - No edit lists (`elst`/`edts`), `mehd`, `sidx`, `mfra`, or negative composition
///   offsets. Samples are assumed to be in decode order with DTS == PTS and strictly increasing
///   PTS per track (no B-frame reordering).
/// - This is a multi-track HDS/HKSV-style fMP4 emitter, not a strict CMAF chunk packager: CMAF
///   chunks are single-track and use CMAF brands. For strict CMAF output, run one muxer per track
///   and set the brand fields in `FragmentedMP4Configuration`.
/// - `hvcC` is built from one VPS/SPS/PPS per track. `avcC` supports multiple SPS/PPS.
/// - AAC-LC gets a generated 2-byte AudioSpecificConfig; AAC-ELD or other object types require
///   an explicit `audioSpecificConfig` and are not covered by the AVFoundation tests here.
///
/// Thread safety: all public methods are serialized by an internal lock; the class is
/// `@unchecked Sendable` and can be used from an actor or a recording pipeline thread.
///
/// `HKSVSegmentBuilder` is a type alias for this class.
public final class FragmentedMP4Muxer: @unchecked Sendable {
    public let configuration: FragmentedMP4Configuration
    /// Tracks in initialization-segment order, with track IDs 1...n.
    public let tracks: [MP4TrackInfo]
    /// Complete initialization segment (`ftyp` + `moov`), built once at initialization.
    public let initializationSegment: Data

    private let lock = NSLock()
    private var trackStates: [MuxerTrackState]
    private var _nextSequenceNumber: UInt32
    private var _presentationOrigin: CMTime?
    private var isFinished = false

    // MARK: Init

    public init(
        tracks: [MP4TrackConfiguration],
        configuration: FragmentedMP4Configuration = FragmentedMP4Configuration()
    ) throws {
        guard !tracks.isEmpty else {
            throw FragmentedMP4MuxerError.noTracks
        }
        guard configuration.segmentDuration.isFinite, configuration.segmentDuration > 0 else {
            throw FragmentedMP4MuxerError.invalidConfiguration("segmentDuration must be greater than 0")
        }
        let resolvedMaximum = configuration.maximumSegmentDuration ?? configuration.segmentDuration * 2
        guard resolvedMaximum.isFinite, resolvedMaximum >= configuration.segmentDuration else {
            throw FragmentedMP4MuxerError.invalidConfiguration("maximumSegmentDuration must be at least segmentDuration")
        }
        guard configuration.presentationTimescale > 0 else {
            throw FragmentedMP4MuxerError.invalidConfiguration("presentationTimescale must be positive")
        }
        guard configuration.movieTimescale > 0 else {
            throw FragmentedMP4MuxerError.invalidConfiguration("movieTimescale must be positive")
        }
        if let encryption = configuration.encryption {
            try MP4CENC.validate(encryption)
        }
        var brandsToValidate = [configuration.ftypMajorBrand] + configuration.ftypCompatibleBrands
        if configuration.includeSegmentTypeBox {
            brandsToValidate.append(configuration.segmentMajorBrand)
            brandsToValidate.append(contentsOf: configuration.segmentCompatibleBrands)
        }
        for brand in brandsToValidate {
            _ = try Self.validatedBrandBytes(brand)
        }

        var infos: [MP4TrackInfo] = []
        infos.reserveCapacity(tracks.count)
        for (index, track) in tracks.enumerated() {
            let info = MP4TrackInfo(trackID: UInt32(index + 1), configuration: track)
            try Self.validateTrack(info)
            infos.append(info)
        }
        let initializationSegment = try Self.buildInitializationSegment(tracks: infos, configuration: configuration)
        self.configuration = configuration
        self.tracks = infos
        self.initializationSegment = initializationSegment
        self.trackStates = infos.map { MuxerTrackState(info: $0) }
        self._nextSequenceNumber = configuration.firstSequenceNumber
        self._presentationOrigin = configuration.presentationOrigin
    }

    // MARK: State

    /// Sequence number that the next emitted segment will carry.
    public var nextSequenceNumber: UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return _nextSequenceNumber
    }

    /// Number of samples currently buffered for the next segment.
    public var pendingSampleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return trackStates.reduce(0) { $0 + $1.pending.count }
    }

    /// Bytes of sample payload currently buffered for the next segment.
    public var pendingByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return trackStates.reduce(0) { $0 + $1.pendingBytes }
    }

    /// Presentation origin used for `tfdt`, or nil until fixed (first segment emission).
    public var presentationOrigin: CMTime? {
        lock.lock()
        defer { lock.unlock() }
        return _presentationOrigin
    }

    // MARK: Appending

    /// Appends one sample to `trackID`. Returns a media segment when this sample completes one,
    /// otherwise nil.
    public func append(_ sample: MP4Sample, toTrack trackID: UInt32) throws -> HKSVMediaSegment? {
        lock.lock()
        defer { lock.unlock() }
        return try appendLocked(sample, trackID: trackID)
    }

    /// Appends one sample to the single video track (`append(_:toTrack:)` for multiple tracks).
    public func appendVideo(_ sample: MP4Sample) throws -> HKSVMediaSegment? {
        lock.lock()
        defer { lock.unlock() }
        let videoTracks = tracks.filter(\.isVideo)
        guard let track = videoTracks.first else {
            throw FragmentedMP4MuxerError.noVideoTrack
        }
        guard videoTracks.count == 1 else {
            throw FragmentedMP4MuxerError.ambiguousTrack("video")
        }
        return try appendLocked(sample, trackID: track.trackID)
    }

    /// Appends one sample to the single audio track (`append(_:toTrack:)` for multiple tracks).
    public func appendAudio(_ sample: MP4Sample) throws -> HKSVMediaSegment? {
        lock.lock()
        defer { lock.unlock() }
        let audioTracks = tracks.filter { !$0.isVideo }
        guard let track = audioTracks.first else {
            throw FragmentedMP4MuxerError.noAudioTrack
        }
        guard audioTracks.count == 1 else {
            throw FragmentedMP4MuxerError.ambiguousTrack("audio")
        }
        return try appendLocked(sample, trackID: track.trackID)
    }

    /// Emits a partial media segment from all currently pending samples, if any. Returns nil
    /// when nothing is pending (or after `finish()`).
    public func flush() throws -> HKSVMediaSegment? {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished, trackStates.contains(where: { !$0.pending.isEmpty }) else { return nil }
        return try emitSegmentLocked()
    }

    /// Flushes any pending samples as a final (partial) segment and marks the muxer finished.
    /// Subsequent `append` calls throw `FragmentedMP4MuxerError.finished` until `reset()`.
    public func finish() throws -> HKSVMediaSegment? {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished else { return nil }
        let segment = trackStates.contains(where: { !$0.pending.isEmpty }) ? try emitSegmentLocked() : nil
        isFinished = true
        return segment
    }

    /// Clears pending samples, resets the sequence number to `firstSequenceNumber`, clears the
    /// presentation origin back to `configuration.presentationOrigin` and un-finishes the muxer.
    /// The initialization segment and track list are unchanged, so the same init segment can be
    /// reused for a new recording event.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        for index in trackStates.indices {
            trackStates[index].pending.removeAll(keepingCapacity: false)
            trackStates[index].pendingDurationTicks = 0
            trackStates[index].pendingBytes = 0
            trackStates[index].lastPresentationTimeTicks = nil
            trackStates[index].nextEncryptionIVSequence = 1
        }
        _nextSequenceNumber = configuration.firstSequenceNumber
        _presentationOrigin = configuration.presentationOrigin
        isFinished = false
    }

    // MARK: - Clip re-encryption

    /// Returns `clip` with its video samples CENC-encrypted under
    /// `encryption`, adding `sinf`/`schi`/`tenc` to each video `trak`
    /// and `senc`/`saio` to each video `traf`. Audio `traf`s are copied
    /// unchanged. Per-sample IVs are assigned per video track starting
    /// at 1, in clip order (segments in order, samples in `trun`
    /// order), matching the IV scheme of a muxer configured with the
    /// same encryption.
    ///
    /// This exists for callers that already built a clear clip (for
    /// example `HKSVBufferManager`, which has no encryption seam) and
    /// only learn the hub-issued key at publish time. It expects
    /// muxer-produced `ftyp` + `moov` / `styp` + `moof` + `mdat` boxes
    /// and throws on anything else; callers should fall back to the
    /// clear clip rather than failing the upload. A clip whose video
    /// `trak`s already carry `sinf` is returned unchanged.
    public static func encryptClip(_ clip: CMAFClip, encryption: MP4Encryption) throws -> CMAFClip {
        try MP4CENC.validate(encryption)
        guard !clip.initSegment.isEmpty else {
            throw FragmentedMP4MuxerError.invalidConfiguration("Cannot encrypt a clip with an empty init segment")
        }
        let (initSegment, videoTrackIDs, alreadyEncrypted) = try encryptInitializationSegment(
            clip.initSegment, encryption: encryption)
        guard !alreadyEncrypted else { return clip }
        guard !videoTrackIDs.isEmpty else {
            throw FragmentedMP4MuxerError.invalidConfiguration("Clip init segment has no video track to encrypt")
        }
        var ivCounters: [UInt32: UInt64] = [:]
        var encryptedSegments: [Data] = []
        encryptedSegments.reserveCapacity(clip.mediaSegments.count)
        for segment in clip.mediaSegments {
            encryptedSegments.append(try encryptMediaSegment(
                segment, encryption: encryption, videoTrackIDs: videoTrackIDs, ivCounters: &ivCounters))
        }
        return CMAFClip(initSegment: initSegment, mediaSegments: encryptedSegments)
    }

    // MARK: Appending internals

    private func appendLocked(_ sample: MP4Sample, trackID: UInt32) throws -> HKSVMediaSegment? {
        guard !isFinished else {
            throw FragmentedMP4MuxerError.finished
        }
        guard let index = trackStates.firstIndex(where: { $0.info.trackID == trackID }) else {
            throw FragmentedMP4MuxerError.unknownTrack(trackID)
        }
        let prepared = try prepareLocked(sample: sample, trackIndex: index)
        if let origin = _presentationOrigin, CMTimeCompare(prepared.presentationTime, origin) < 0 {
            throw FragmentedMP4MuxerError.samplePrecedesPresentationOrigin
        }
        // Encrypt video samples only, after every validation above, so
        // rejected samples never consume an IV sequence number. Audio
        // stays clear even when encryption is configured.
        var finalPrepared = prepared
        if let encryption = configuration.encryption, trackStates[index].info.isVideo {
            let sequence = trackStates[index].nextEncryptionIVSequence
            let iv = MP4CENC.perSampleIV(sequence: sequence)
            let encrypted = try MP4CENC.xorWithKeystream(prepared.data, key: encryption.key, iv: iv)
            finalPrepared = PendingSample(
                data: encrypted,
                presentationTime: prepared.presentationTime,
                durationTicks: prepared.durationTicks,
                sampleFlags: prepared.sampleFlags,
                encryptionIV: iv
            )
            trackStates[index].nextEncryptionIVSequence &+= 1
        }
        trackStates[index].pending.append(finalPrepared)
        trackStates[index].pendingDurationTicks += UInt64(finalPrepared.durationTicks)
        trackStates[index].pendingBytes += finalPrepared.data.count
        trackStates[index].lastPresentationTimeTicks = finalPrepared.presentationTime.value

        if shouldEmitSegmentLocked() {
            return try emitSegmentLocked()
        }
        return nil
    }

    private func prepareLocked(sample: MP4Sample, trackIndex: Int) throws -> PendingSample {
        let info = trackStates[trackIndex].info
        guard !sample.data.isEmpty else {
            throw FragmentedMP4MuxerError.emptySample
        }
        guard sample.data.count <= Int(UInt32.max) else {
            throw FragmentedMP4MuxerError.sampleTooLarge(sample.data.count)
        }
        guard sample.presentationTimeStamp.isValid, sample.presentationTimeStamp.isNumeric else {
            throw FragmentedMP4MuxerError.invalidPresentationTime
        }
        guard sample.duration.isValid, sample.duration.isNumeric, CMTimeCompare(sample.duration, .zero) > 0 else {
            throw FragmentedMP4MuxerError.invalidDuration
        }

        let timescale = CMTimeScale(info.timescale)
        let convertedPTS = CMTimeConvertScale(sample.presentationTimeStamp, timescale: timescale, method: .roundTowardZero)
        guard convertedPTS.isValid, convertedPTS.isNumeric else {
            throw FragmentedMP4MuxerError.invalidPresentationTime
        }
        let convertedDuration = CMTimeConvertScale(sample.duration, timescale: timescale, method: .roundHalfAwayFromZero)
        guard convertedDuration.isValid, convertedDuration.isNumeric,
              convertedDuration.value >= 1, convertedDuration.value <= CMTimeValue(UInt32.max) else {
            throw FragmentedMP4MuxerError.invalidDuration
        }
        if let last = trackStates[trackIndex].lastPresentationTimeTicks, convertedPTS.value <= last {
            throw FragmentedMP4MuxerError.nonMonotonicPresentationTime
        }

        let sampleFlags: UInt32
        var data = sample.data
        switch info.configuration {
        case .video(let codec, _, _, _):
            let isHEVC: Bool
            let stripParameterSets: Bool
            switch codec {
            case .hevc(_, let entry):
                isHEVC = true
                stripParameterSets = entry == .hvc1
            case .h264(_, let entry):
                isHEVC = false
                stripParameterSets = entry == .avc1
            }
            let codecName = isHEVC ? "HEVC" : "H.264"
            if stripParameterSets {
                guard let stripped = MP4NALUnits.stripParameterSets(fromLengthPrefixed: sample.data, isHEVC: isHEVC) else {
                    throw FragmentedMP4MuxerError.malformedSampleData(
                        "\(codecName) video samples must be non-empty 4-byte length-prefixed NAL units with at least one non-parameter-set NAL"
                    )
                }
                data = stripped
            } else {
                guard let units = MP4NALUnits.splitLengthPrefixed(sample.data), !units.isEmpty else {
                    throw FragmentedMP4MuxerError.malformedSampleData(
                        "\(codecName) video samples must be non-empty 4-byte length-prefixed NAL units"
                    )
                }
            }
            sampleFlags = sample.isSyncSample ? MP4SampleFlags.sync : MP4SampleFlags.nonSync
        case .audio:
            // Every audio access unit is independently decodable.
            sampleFlags = MP4SampleFlags.sync
        }

        return PendingSample(
            data: data,
            presentationTime: CMTime(value: convertedPTS.value, timescale: timescale),
            durationTicks: UInt32(convertedDuration.value),
            sampleFlags: sampleFlags
        )
    }

    private var resolvedMaximumSegmentDuration: TimeInterval {
        configuration.maximumSegmentDuration ?? configuration.segmentDuration * 2
    }

    private func shouldEmitSegmentLocked() -> Bool {
        let active = trackStates.filter { !$0.pending.isEmpty }
        guard !active.isEmpty else { return false }
        let target = configuration.segmentDuration
        let hardCap = resolvedMaximumSegmentDuration
        let epsilon = 1e-9
        var allReachedTarget = true
        var anyReachedHardCap = false
        for state in active {
            let seconds = state.pendingSeconds
            if seconds + epsilon < target {
                allReachedTarget = false
            }
            if seconds + epsilon >= hardCap {
                anyReachedHardCap = true
            }
        }
        return allReachedTarget || anyReachedHardCap
    }

    private func emitSegmentLocked() throws -> HKSVMediaSegment {
        let activeIndices = trackStates.indices.filter { !trackStates[$0].pending.isEmpty }
        guard !activeIndices.isEmpty else {
            throw FragmentedMP4MuxerError.emptySample
        }

        // Presentation origin: configured, or the earliest first-sample PTS in the first segment.
        if _presentationOrigin == nil {
            var earliest = trackStates[activeIndices[0]].pending[0].presentationTime
            for index in activeIndices.dropFirst() {
                let candidate = trackStates[index].pending[0].presentationTime
                if CMTimeCompare(candidate, earliest) < 0 {
                    earliest = candidate
                }
            }
            _presentationOrigin = earliest
        }
        guard let origin = _presentationOrigin else {
            throw FragmentedMP4MuxerError.samplePrecedesPresentationOrigin
        }

        var fragments: [FragmentBuild] = []
        var fragmentInfos: [HKSVTrackFragmentInfo] = []
        var totalPayloadBytes = 0
        for index in activeIndices {
            let state = trackStates[index]
            guard let first = state.pending.first, let last = state.pending.last else { continue }
            let timescale = CMTimeScale(state.info.timescale)
            let delta = CMTimeSubtract(first.presentationTime, origin)
            let decodeTicks = CMTimeConvertScale(delta, timescale: timescale, method: .roundTowardZero)
            guard decodeTicks.isValid, decodeTicks.isNumeric, decodeTicks.value >= 0 else {
                throw FragmentedMP4MuxerError.samplePrecedesPresentationOrigin
            }
            let baseMediaDecodeTime = UInt64(decodeTicks.value)
            let byteCount = state.pending.reduce(0) { $0 + $1.data.count }
            let syncCount = state.pending.reduce(0) { $0 + ($1.sampleFlags == MP4SampleFlags.sync ? 1 : 0) }
            // Non-nil exactly when every sample in this fragment is an
            // encrypted video sample; the IVs are in sample order.
            let encryptionIVs: [Data]?
            if state.info.isVideo, state.pending.allSatisfy({ $0.encryptionIV != nil }) {
                encryptionIVs = state.pending.compactMap(\.encryptionIV)
            } else {
                encryptionIVs = nil
            }
            fragments.append(FragmentBuild(
                trackID: state.info.trackID,
                baseMediaDecodeTime: baseMediaDecodeTime,
                samples: state.pending,
                byteCount: byteCount,
                encryptionIVs: encryptionIVs
            ))
            fragmentInfos.append(HKSVTrackFragmentInfo(
                trackID: state.info.trackID,
                isVideo: state.info.isVideo,
                sampleCount: state.pending.count,
                baseMediaDecodeTime: baseMediaDecodeTime,
                duration: CMTime(value: CMTimeValue(state.pendingDurationTicks), timescale: timescale),
                firstPresentationTimeStamp: first.presentationTime,
                endPresentationTimeStamp: last.endPresentationTime,
                dataByteCount: byteCount,
                syncSampleCount: syncCount
            ))
            totalPayloadBytes += byteCount
        }

        let mdatSize = 8 + totalPayloadBytes
        guard mdatSize <= Int(UInt32.max), totalPayloadBytes <= Int(Int32.max) else {
            throw FragmentedMP4MuxerError.segmentTooLarge
        }

        // The moof size does not depend on the data-offset values (fixed 4-byte fields), so
        // build once with placeholders to learn the size, then again with the real offsets.
        let sequenceNumber = _nextSequenceNumber
        let placeholderOffsets = [Int32](repeating: 0, count: fragments.count)
        let moofSize = Self.buildMoof(sequenceNumber: sequenceNumber, fragments: fragments, dataOffsets: placeholderOffsets).count
        guard moofSize + 8 + totalPayloadBytes <= Int(Int32.max) else {
            throw FragmentedMP4MuxerError.segmentTooLarge
        }
        var dataOffsets: [Int32] = []
        dataOffsets.reserveCapacity(fragments.count)
        var runningOffset = moofSize + 8 // first mdat payload byte (8-byte mdat header)
        for fragment in fragments {
            dataOffsets.append(Int32(runningOffset))
            runningOffset += fragment.byteCount
        }
        let moof = Self.buildMoof(sequenceNumber: sequenceNumber, fragments: fragments, dataOffsets: dataOffsets)

        var segmentData = Data(capacity: (configuration.includeSegmentTypeBox ? 32 : 0) + moof.count + mdatSize)
        if configuration.includeSegmentTypeBox {
            segmentData.append(Self.buildSegmentTypeBox(configuration: configuration))
        }
        segmentData.append(moof)
        var mdatHeader = MP4BoxWriter(capacity: 8)
        mdatHeader.writeUInt32(UInt32(mdatSize))
        mdatHeader.writeFourCC("mdat")
        segmentData.append(mdatHeader.data)
        // Append samples straight into the segment buffer instead of first building an
        // intermediate payload copy of the whole fragment.
        for fragment in fragments {
            for sample in fragment.samples {
                segmentData.append(sample.data)
            }
        }

        // Segment-level presentation span in configuration.presentationTimescale.
        var startTime = fragmentInfos[0].firstPresentationTimeStamp
        var endTime = fragmentInfos[0].endPresentationTimeStamp
        for info in fragmentInfos.dropFirst() {
            if CMTimeCompare(info.firstPresentationTimeStamp, startTime) < 0 {
                startTime = info.firstPresentationTimeStamp
            }
            if CMTimeCompare(info.endPresentationTimeStamp, endTime) > 0 {
                endTime = info.endPresentationTimeStamp
            }
        }
        let scaledStart = CMTimeConvertScale(startTime, timescale: configuration.presentationTimescale, method: .roundTowardZero)
        let scaledEnd = CMTimeConvertScale(endTime, timescale: configuration.presentationTimescale, method: .roundTowardZero)

        let epsilon = 1e-9
        let isPartial = activeIndices.contains { trackStates[$0].pendingSeconds + epsilon < configuration.segmentDuration }

        let segment = HKSVMediaSegment(
            sequenceNumber: sequenceNumber,
            data: segmentData,
            trackFragments: fragmentInfos,
            presentationStartTime: scaledStart,
            presentationEndTime: scaledEnd,
            emittedAt: Date(),
            isPartial: isPartial
        )

        _nextSequenceNumber &+= 1
        for index in activeIndices {
            trackStates[index].pending.removeAll(keepingCapacity: true)
            trackStates[index].pendingDurationTicks = 0
            trackStates[index].pendingBytes = 0
        }
        return segment
    }

    // MARK: Validation

    private static func validatedBrandBytes(_ brand: String) throws -> [UInt8] {
        let bytes = Array(brand.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            throw FragmentedMP4MuxerError.invalidBrand(brand)
        }
        return bytes
    }

    private static func validateTrack(_ info: MP4TrackInfo) throws {
        guard info.timescale > 0, info.timescale <= Int(Int32.max) else {
            throw FragmentedMP4MuxerError.invalidTrackConfiguration("timescale must be between 1 and \(Int32.max)")
        }
        switch info.configuration {
        case .video(let codec, let width, let height, _):
            guard width > 0, width <= 65_535, height > 0, height <= 65_535 else {
                throw FragmentedMP4MuxerError.invalidTrackConfiguration("video width and height must be between 1 and 65535")
            }
            switch codec {
            case .hevc(let parameterSets, _):
                guard parameterSets.isValid else {
                    throw FragmentedMP4MuxerError.invalidParameterSets("HEVC VPS/SPS/PPS must be raw NAL units of type 32/33/34")
                }
                guard parameterSets.vps.count <= 65_535, parameterSets.sps.count <= 65_535, parameterSets.pps.count <= 65_535 else {
                    throw FragmentedMP4MuxerError.invalidParameterSets("HEVC parameter set exceeds the 16-bit hvcC NAL length")
                }
                _ = try HEVCSPSParser.parse(sps: parameterSets.sps)
            case .h264(let parameterSets, _):
                guard parameterSets.isValid else {
                    throw FragmentedMP4MuxerError.invalidParameterSets("H.264 SPS/PPS must be raw NAL units of type 7/8 with at least 4 bytes for SPS")
                }
                guard parameterSets.sps.count <= 31, parameterSets.pps.count <= 255 else {
                    throw FragmentedMP4MuxerError.invalidParameterSets("H.264 avcC supports at most 31 SPS and 255 PPS entries")
                }
                guard parameterSets.sps.allSatisfy({ $0.count <= 65_535 }), parameterSets.pps.allSatisfy({ $0.count <= 65_535 }) else {
                    throw FragmentedMP4MuxerError.invalidParameterSets("H.264 parameter set exceeds the 16-bit avcC NAL length")
                }
            }
        case .audio(let codec, let timescale):
            switch codec {
            case .opus(let config):
                guard timescale == 48_000 else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("Opus media timescale must be 48000")
                }
                guard config.channels >= 1, config.channels <= 255 else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("Opus channel count must be between 1 and 255")
                }
                if config.channelMappingFamily == 0, config.channels > 2 {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("Opus channel mapping family 0 allows only mono or stereo")
                }
                guard config.inputSampleRate > 0, config.inputSampleRate <= Int(UInt32.max) else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("Opus inputSampleRate must be positive and fit in 32 bits")
                }
            case .aac(let config):
                guard config.channels >= 1, config.channels <= 7 else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("AAC channel count must be between 1 and 7")
                }
                guard config.sampleRate > 0, config.sampleRate <= 65_535 else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("AAC sampleRate must be between 1 and 65535 Hz to fit the sample entry field")
                }
                guard config.averageBitRate >= 0, config.maxBitRate >= 0 else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("AAC bit rates must not be negative")
                }
                guard config.resolvedAudioSpecificConfig != nil else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("No AAC-LC AudioSpecificConfig for sample rate \(config.sampleRate); supply audioSpecificConfig explicitly")
                }
            }
        }
    }
}

/// `HKSVSegmentBuilder` is the HKSV-facing name for `FragmentedMP4Muxer`.
public typealias HKSVSegmentBuilder = FragmentedMP4Muxer

// MARK: - Internal muxer state

private struct PendingSample {
    let data: Data
    /// Presentation timestamp in the track's media timescale.
    let presentationTime: CMTime
    let durationTicks: UInt32
    let sampleFlags: UInt32
    /// 8-byte CENC IV for this sample, or nil when clear (audio, or
    /// encryption disabled). Non-nil exactly for encrypted video.
    let encryptionIV: Data?

    init(data: Data, presentationTime: CMTime, durationTicks: UInt32, sampleFlags: UInt32, encryptionIV: Data? = nil) {
        self.data = data
        self.presentationTime = presentationTime
        self.durationTicks = durationTicks
        self.sampleFlags = sampleFlags
        self.encryptionIV = encryptionIV
    }

    var duration: CMTime {
        CMTime(value: CMTimeValue(durationTicks), timescale: presentationTime.timescale)
    }

    var endPresentationTime: CMTime {
        CMTimeAdd(presentationTime, duration)
    }
}

private struct FragmentBuild {
    let trackID: UInt32
    let baseMediaDecodeTime: UInt64
    let samples: [PendingSample]
    let byteCount: Int
    /// Per-sample CENC IVs in sample order, or nil for clear fragments.
    let encryptionIVs: [Data]?

    init(trackID: UInt32, baseMediaDecodeTime: UInt64, samples: [PendingSample], byteCount: Int, encryptionIVs: [Data]? = nil) {
        self.trackID = trackID
        self.baseMediaDecodeTime = baseMediaDecodeTime
        self.samples = samples
        self.byteCount = byteCount
        self.encryptionIVs = encryptionIVs
    }
}

private struct MuxerTrackState {
    let info: MP4TrackInfo
    var pending: [PendingSample] = []
    var pendingDurationTicks: UInt64 = 0
    var pendingBytes: Int = 0
    var lastPresentationTimeTicks: Int64?
    /// Next CENC per-sample IV sequence for this track (starts at 1,
    /// so the all-zero IV is never emitted). Only advances for
    /// accepted encrypted video samples.
    var nextEncryptionIVSequence: UInt64 = 1

    var pendingSeconds: Double {
        Double(pendingDurationTicks) / Double(info.timescale)
    }
}

// MARK: - ISO BMFF box construction

private extension FragmentedMP4Muxer {
    static let identityMatrix: [UInt32] = [
        0x0001_0000, 0, 0,
        0, 0x0001_0000, 0,
        0, 0, 0x4000_0000,
    ]

    // MARK: Initialization segment

    static func buildInitializationSegment(
        tracks: [MP4TrackInfo],
        configuration: FragmentedMP4Configuration
    ) throws -> Data {
        var compatibleBrands = configuration.ftypCompatibleBrands
        for track in tracks {
            switch track.configuration {
            case .video(let codec, _, _, _):
                switch codec {
                case .hevc(_, let entry): appendBrandIfMissing(entry.rawValue, to: &compatibleBrands)
                case .h264(_, let entry): appendBrandIfMissing(entry.rawValue, to: &compatibleBrands)
                }
            case .audio(let codec, _):
                switch codec {
                case .opus: appendBrandIfMissing("Opus", to: &compatibleBrands)
                case .aac: appendBrandIfMissing("mp4a", to: &compatibleBrands)
                }
            }
        }

        let ftyp = MP4BoxWriter.box("ftyp") { writer in
            writer.writeFourCC(configuration.ftypMajorBrand)
            writer.writeUInt32(configuration.ftypMinorVersion)
            for brand in compatibleBrands {
                writer.writeFourCC(brand)
            }
        }

        var moovBody = MP4BoxWriter()
        moovBody.writeBytes(buildMovieHeader(tracks: tracks, configuration: configuration))
        for track in tracks {
            moovBody.writeBytes(try buildTrackBox(track: track, configuration: configuration))
        }
        moovBody.writeBytes(buildMovieExtendsBox(tracks: tracks))
        let moov = MP4BoxWriter.box("moov") { $0.writeBytes(moovBody.data) }
        return ftyp + moov
    }

    static func appendBrandIfMissing(_ brand: String, to brands: inout [String]) {
        if !brands.contains(brand) {
            brands.append(brand)
        }
    }

    static func buildMovieHeader(tracks: [MP4TrackInfo], configuration: FragmentedMP4Configuration) -> Data {
        MP4BoxWriter.fullBox("mvhd", version: 0, flags: 0) { writer in
            writer.writeUInt32(configuration.creationTime) // creation_time
            writer.writeUInt32(configuration.creationTime) // modification_time
            writer.writeUInt32(UInt32(configuration.movieTimescale))
            writer.writeUInt32(0) // duration (fragmented: unknown / signalled by fragments)
            writer.writeUInt32(0x0001_0000) // rate 1.0
            writer.writeUInt16(0x0100) // volume 1.0
            writer.writeUInt16(0) // reserved
            writer.writeUInt32(0) // reserved
            writer.writeUInt32(0) // reserved
            for value in identityMatrix {
                writer.writeUInt32(value)
            }
            for _ in 0..<6 {
                writer.writeUInt32(0) // pre_defined
            }
            writer.writeUInt32(UInt32(tracks.count) + 1) // next_track_ID
        }
    }

    static func buildTrackBox(track: MP4TrackInfo, configuration: FragmentedMP4Configuration) throws -> Data {
        let isVideo = track.isVideo
        let handlerType = isVideo ? "vide" : "soun"
        let handlerName = isVideo ? "VideoHandler" : "SoundHandler"
        var width: UInt32 = 0
        var height: UInt32 = 0
        if case .video(_, let trackWidth, let trackHeight, _) = track.configuration {
            width = UInt32(trackWidth) << 16
            height = UInt32(trackHeight) << 16
        }

        let tkhd = MP4BoxWriter.fullBox("tkhd", version: 0, flags: 0x0000_0007) { writer in
            writer.writeUInt32(configuration.creationTime) // creation_time
            writer.writeUInt32(configuration.creationTime) // modification_time
            writer.writeUInt32(track.trackID)
            writer.writeUInt32(0) // reserved
            writer.writeUInt32(0) // duration
            writer.writeUInt32(0) // reserved
            writer.writeUInt32(0) // reserved
            writer.writeInt16(0) // layer
            writer.writeInt16(0) // alternate_group
            writer.writeUInt16(isVideo ? 0 : 0x0100) // volume (1.0 for audio)
            writer.writeUInt16(0) // reserved
            for value in identityMatrix {
                writer.writeUInt32(value)
            }
            writer.writeUInt32(width) // width 16.16
            writer.writeUInt32(height) // height 16.16
        }

        let mdhd = MP4BoxWriter.fullBox("mdhd", version: 0, flags: 0) { writer in
            writer.writeUInt32(configuration.creationTime) // creation_time
            writer.writeUInt32(configuration.creationTime) // modification_time
            writer.writeUInt32(UInt32(track.timescale))
            writer.writeUInt32(0) // duration (fragmented)
            writer.writeUInt16(0x55C4) // language "und"
            writer.writeUInt16(0) // pre_defined
        }

        let hdlr = MP4BoxWriter.fullBox("hdlr", version: 0, flags: 0) { writer in
            writer.writeUInt32(0) // pre_defined
            writer.writeFourCC(handlerType)
            writer.writeUInt32(0) // reserved
            writer.writeUInt32(0)
            writer.writeUInt32(0)
            writer.writeBytes(Array(handlerName.utf8))
            writer.writeUInt8(0) // null-terminated name
        }

        let mediaHeader: Data
        if isVideo {
            mediaHeader = MP4BoxWriter.fullBox("vmhd", version: 0, flags: 1) { writer in
                writer.writeUInt16(0) // graphicsmode
                writer.writeUInt16(0) // opcolor[0]
                writer.writeUInt16(0) // opcolor[1]
                writer.writeUInt16(0) // opcolor[2]
            }
        } else {
            mediaHeader = MP4BoxWriter.fullBox("smhd", version: 0, flags: 0) { writer in
                writer.writeInt16(0) // balance
                writer.writeUInt16(0) // reserved
            }
        }

        let dinf = MP4BoxWriter.box("dinf") { writer in
            writer.writeBytes(MP4BoxWriter.fullBox("dref", version: 0, flags: 0) { dref in
                dref.writeUInt32(1) // entry_count
                // "url " with flags = 1: self-contained (no location string).
                dref.writeBytes(MP4BoxWriter.fullBox("url ", version: 0, flags: 1) { _ in })
            })
        }

        let sampleEntry = try buildSampleEntry(track: track)
        let stsd = MP4BoxWriter.fullBox("stsd", version: 0, flags: 0) { writer in
            writer.writeUInt32(1) // entry_count
            writer.writeBytes(sampleEntry)
        }
        let stts = MP4BoxWriter.fullBox("stts", version: 0, flags: 0) { $0.writeUInt32(0) }
        let stsc = MP4BoxWriter.fullBox("stsc", version: 0, flags: 0) { $0.writeUInt32(0) }
        let stsz = MP4BoxWriter.fullBox("stsz", version: 0, flags: 0) { writer in
            writer.writeUInt32(0) // sample_size
            writer.writeUInt32(0) // sample_count
        }
        let stco = MP4BoxWriter.fullBox("stco", version: 0, flags: 0) { $0.writeUInt32(0) }
        let stbl = MP4BoxWriter.box("stbl") { writer in
            writer.writeBytes(stsd)
            writer.writeBytes(stts)
            writer.writeBytes(stsc)
            writer.writeBytes(stsz)
            writer.writeBytes(stco)
        }
        let minf = MP4BoxWriter.box("minf") { writer in
            writer.writeBytes(mediaHeader)
            writer.writeBytes(dinf)
            writer.writeBytes(stbl)
        }
        let mdia = MP4BoxWriter.box("mdia") { writer in
            writer.writeBytes(mdhd)
            writer.writeBytes(hdlr)
            writer.writeBytes(minf)
        }
        // CENC: `sinf` is a child of `trak` (after `mdia`), not nested
        // in the sample entry, which stays plain `hvc1`/`avc1`.
        let sinf: Data?
        if isVideo, let encryption = configuration.encryption {
            switch track.configuration {
            case .video(let codec, _, _, _):
                switch codec {
                case .hevc(_, let entry): sinf = MP4CENC.buildSinfBox(originalFormat: entry.rawValue, encryption: encryption)
                case .h264(_, let entry): sinf = MP4CENC.buildSinfBox(originalFormat: entry.rawValue, encryption: encryption)
                }
            case .audio:
                sinf = nil
            }
        } else {
            sinf = nil
        }
        return MP4BoxWriter.box("trak") { writer in
            writer.writeBytes(tkhd)
            writer.writeBytes(mdia)
            if let sinf { writer.writeBytes(sinf) }
        }
    }

    static func buildMovieExtendsBox(tracks: [MP4TrackInfo]) -> Data {
        MP4BoxWriter.box("mvex") { writer in
            for track in tracks {
                writer.writeBytes(MP4BoxWriter.fullBox("trex", version: 0, flags: 0) { trex in
                    trex.writeUInt32(track.trackID)
                    trex.writeUInt32(1) // default_sample_description_index
                    trex.writeUInt32(0) // default_sample_duration
                    trex.writeUInt32(0) // default_sample_size
                    trex.writeUInt32(0) // default_sample_flags
                })
            }
        }
    }

    // MARK: Sample entries

    static func buildSampleEntry(track: MP4TrackInfo) throws -> Data {
        switch track.configuration {
        case .video(let codec, let width, let height, _):
            switch codec {
            case .hevc(let parameterSets, let entry):
                let spsInfo = try HEVCSPSParser.parse(sps: parameterSets.sps)
                let hvcc = buildHEVCDecoderConfigurationRecord(parameterSets: parameterSets, spsInfo: spsInfo)
                return visualSampleEntry(
                    fourCC: entry.rawValue,
                    width: width,
                    height: height,
                    compressorName: "SwiftNVR HEVC",
                    childBoxes: [hvcc]
                )
            case .h264(let parameterSets, let entry):
                let avcc = try buildAVCDecoderConfigurationRecord(parameterSets: parameterSets)
                return visualSampleEntry(
                    fourCC: entry.rawValue,
                    width: width,
                    height: height,
                    compressorName: "SwiftNVR H.264",
                    childBoxes: [avcc]
                )
            }
        case .audio(let codec, _):
            switch codec {
            case .opus(let config):
                let dops = buildOpusSpecificBox(configuration: config)
                return audioSampleEntry(
                    fourCC: "Opus",
                    channels: config.channels,
                    sampleRate: 48_000,
                    childBoxes: [dops]
                )
            case .aac(let config):
                guard let asc = config.resolvedAudioSpecificConfig else {
                    throw FragmentedMP4MuxerError.invalidAudioConfiguration("No AAC AudioSpecificConfig for sample rate \(config.sampleRate)")
                }
                let esds = buildESDSBox(trackID: track.trackID, configuration: config, audioSpecificConfig: asc)
                return audioSampleEntry(
                    fourCC: "mp4a",
                    channels: config.channels,
                    sampleRate: config.sampleRate,
                    childBoxes: [esds]
                )
            }
        }
    }

    static func visualSampleEntry(
        fourCC: String,
        width: Int,
        height: Int,
        compressorName: String,
        childBoxes: [Data]
    ) -> Data {
        MP4BoxWriter.box(fourCC) { writer in
            writer.writeZeros(6) // reserved
            writer.writeUInt16(1) // data_reference_index
            writer.writeUInt16(0) // pre_defined
            writer.writeUInt16(0) // reserved
            writer.writeZeros(12) // pre_defined[3]
            writer.writeUInt16(UInt16(width))
            writer.writeUInt16(UInt16(height))
            writer.writeUInt32(0x0048_0000) // horizresolution 72 dpi
            writer.writeUInt32(0x0048_0000) // vertresolution 72 dpi
            writer.writeUInt32(0) // reserved
            writer.writeUInt16(1) // frame_count
            // compressorname: 32 bytes, first byte is length, max 31 characters.
            var nameField = [UInt8](repeating: 0, count: 32)
            let nameBytes = Array(compressorName.utf8.prefix(31))
            nameField[0] = UInt8(nameBytes.count)
            for (index, byte) in nameBytes.enumerated() {
                nameField[index + 1] = byte
            }
            writer.writeBytes(nameField)
            writer.writeUInt16(0x0018) // depth
            writer.writeUInt16(0xFFFF) // pre_defined = -1
            for child in childBoxes {
                writer.writeBytes(child)
            }
        }
    }

    static func audioSampleEntry(
        fourCC: String,
        channels: Int,
        sampleRate: Int,
        childBoxes: [Data]
    ) -> Data {
        MP4BoxWriter.box(fourCC) { writer in
            writer.writeZeros(6) // reserved
            writer.writeUInt16(1) // data_reference_index
            writer.writeUInt16(0) // version
            writer.writeUInt16(0) // revision
            writer.writeUInt32(0) // vendor
            writer.writeUInt16(UInt16(channels))
            writer.writeUInt16(16) // samplesize
            writer.writeUInt16(0) // pre_defined
            writer.writeUInt16(0) // reserved
            writer.writeUInt32(UInt32(sampleRate) << 16) // samplerate 16.16
            for child in childBoxes {
                writer.writeBytes(child)
            }
        }
    }

    /// HEVCDecoderConfigurationRecord (`hvcC`, ISO/IEC 14496-15 8.3.3.1.2) with all three
    /// parameter-set arrays marked complete and a 4-byte NAL unit length field.
    static func buildHEVCDecoderConfigurationRecord(
        parameterSets: HEVCParameterSets,
        spsInfo: HEVCSPSProfileInfo
    ) -> Data {
        var payload = MP4BoxWriter(capacity: 128)
        payload.writeUInt8(1) // configurationVersion
        payload.writeUInt8((spsInfo.profileSpace << 6) | (spsInfo.tierFlag ? 0x20 : 0) | (spsInfo.profileIDC & 0x1F))
        payload.writeUInt32(spsInfo.compatibilityFlags)
        // general_constraint_indicator_flags: 48 bits = 4 source flags + 44 constraint bits.
        payload.writeUInt16(UInt16((spsInfo.constraintIndicatorFlags >> 32) & 0xFFFF))
        payload.writeUInt32(UInt32(spsInfo.constraintIndicatorFlags & 0xFFFF_FFFF))
        payload.writeUInt8(spsInfo.levelIDC)
        payload.writeUInt16(0xF000) // reserved(4) = 1111 | min_spatial_segmentation_idc(12) = 0
        payload.writeUInt8(0xFC) // reserved(6) = 111111 | parallelismType(2) = 0
        payload.writeUInt8(0xFC | (spsInfo.chromaFormatIDC & 0x03)) // reserved(6) | chromaFormat
        payload.writeUInt8(0xF8 | (spsInfo.bitDepthLumaMinus8 & 0x07)) // reserved(5) | bitDepthLumaMinus8
        payload.writeUInt8(0xF8 | (spsInfo.bitDepthChromaMinus8 & 0x07)) // reserved(5) | bitDepthChromaMinus8
        payload.writeUInt16(0) // avgFrameRate
        let temporalLayers = min(7, UInt8(spsInfo.maxSubLayersMinus1) + 1)
        let nested: UInt8 = spsInfo.temporalIDNested ? 0x02 : 0
        // constantFrameRate(2)=0 | numTemporalLayers(3) | temporalIdNested(1) | lengthSizeMinusOne(2)=3
        payload.writeUInt8((temporalLayers << 3) | nested | 0x03)
        payload.writeUInt8(3) // numOfArrays: VPS, SPS, PPS
        let arrays: [(UInt8, Data)] = [(32, parameterSets.vps), (33, parameterSets.sps), (34, parameterSets.pps)]
        for (nalType, nal) in arrays {
            payload.writeUInt8(0x80 | nalType) // array_completeness=1 | reserved=0 | NAL_unit_type
            payload.writeUInt16(1) // numNalus
            payload.writeUInt16(UInt16(nal.count))
            payload.writeBytes(nal)
        }
        return MP4BoxWriter.box("hvcC") { $0.writeBytes(payload.data) }
    }

    /// AVCDecoderConfigurationRecord (`avcC`, ISO/IEC 14496-15 5.2.4.1.1) with a 4-byte NAL
    /// unit length field.
    static func buildAVCDecoderConfigurationRecord(parameterSets: H264ParameterSets) throws -> Data {
        guard let firstSPS = parameterSets.sps.first, firstSPS.count >= 4 else {
            throw FragmentedMP4MuxerError.invalidParameterSets("H.264 SPS must be at least 4 bytes")
        }
        var payload = MP4BoxWriter()
        payload.writeUInt8(1) // configurationVersion
        payload.writeUInt8(firstSPS[1]) // AVCProfileIndication
        payload.writeUInt8(firstSPS[2]) // profile_compatibility
        payload.writeUInt8(firstSPS[3]) // AVCLevelIndication
        payload.writeUInt8(0xFF) // reserved(6) = 111111 | lengthSizeMinusOne(2) = 3
        payload.writeUInt8(0xE0 | UInt8(parameterSets.sps.count)) // reserved(3) | numOfSequenceParameterSets(5)
        for sps in parameterSets.sps {
            payload.writeUInt16(UInt16(sps.count))
            payload.writeBytes(sps)
        }
        payload.writeUInt8(UInt8(parameterSets.pps.count))
        for pps in parameterSets.pps {
            payload.writeUInt16(UInt16(pps.count))
            payload.writeBytes(pps)
        }
        return MP4BoxWriter.box("avcC") { $0.writeBytes(payload.data) }
    }

    /// Opus-specific box (`dOps`, "Encapsulation of Opus in ISO Base Media File Format"):
    /// Version(8)=0, OutputChannelCount(8), PreSkip(16, 48 kHz samples), InputSampleRate(32),
    /// OutputGain(16, Q7.8 dB), ChannelMappingFamily(8), and for non-zero mapping families
    /// StreamCount(8), CoupledCount(8), ChannelMapping(8 * channels).
    static func buildOpusSpecificBox(configuration: OpusAudioConfiguration) -> Data {
        MP4BoxWriter.box("dOps") { writer in
            writer.writeUInt8(0) // version
            writer.writeUInt8(UInt8(configuration.channels))
            writer.writeUInt16(configuration.preSkip)
            writer.writeUInt32(UInt32(configuration.inputSampleRate))
            writer.writeUInt16(configuration.outputGain)
            writer.writeUInt8(configuration.channelMappingFamily)
            if configuration.channelMappingFamily != 0 {
                writer.writeUInt8(UInt8(configuration.channels)) // stream count
                writer.writeUInt8(0) // coupled count
                for channel in 0..<configuration.channels {
                    writer.writeUInt8(UInt8(channel)) // identity channel mapping
                }
            }
        }
    }

    /// `esds` full box carrying an ES_Descriptor (tag 3) → DecoderConfigDescriptor (tag 4,
    /// objectTypeIndication 0x40 MPEG-4 Audio, streamType 0x15 audio) → DecoderSpecificInfo
    /// (tag 5, AudioSpecificConfig) + SLConfigDescriptor (tag 6, predefined 2).
    static func buildESDSBox(
        trackID: UInt32,
        configuration: AACAudioConfiguration,
        audioSpecificConfig: Data
    ) -> Data {
        let averageBitRate = UInt32(clamping: max(0, configuration.averageBitRate))
        let maximumBitRate = UInt32(clamping: max(0, configuration.resolvedMaxBitRate))
        let esID = UInt16(clamping: trackID)

        var decoderSpecificInfo = Data([0x05])
        decoderSpecificInfo.append(contentsOf: descriptorLengthBytes(audioSpecificConfig.count))
        decoderSpecificInfo.append(audioSpecificConfig)

        var decoderConfigPayload = Data([0x40, 0x15, 0x00, 0x00, 0x00])
        appendUInt32(&decoderConfigPayload, maximumBitRate)
        appendUInt32(&decoderConfigPayload, averageBitRate)
        decoderConfigPayload.append(decoderSpecificInfo)

        var decoderConfig = Data([0x04])
        decoderConfig.append(contentsOf: descriptorLengthBytes(decoderConfigPayload.count))
        decoderConfig.append(decoderConfigPayload)

        var esPayload = Data([UInt8(esID >> 8), UInt8(esID & 0xFF), 0x00])
        esPayload.append(decoderConfig)
        esPayload.append(Data([0x06, 0x01, 0x02])) // SLConfigDescriptor, predefined = 2

        var esDescriptor = Data([0x03])
        esDescriptor.append(contentsOf: descriptorLengthBytes(esPayload.count))
        esDescriptor.append(esPayload)

        return MP4BoxWriter.fullBox("esds", version: 0, flags: 0) { writer in
            writer.writeBytes(esDescriptor)
        }
    }

    /// MPEG-4 descriptor length: 7-bit groups, most significant first, with the high bit set on
    /// every byte except the last.
    static func descriptorLengthBytes(_ length: Int) -> [UInt8] {
        var groups: [UInt8] = [UInt8(truncatingIfNeeded: length & 0x7F)]
        var remaining = length >> 7
        while remaining > 0 {
            groups.insert(UInt8(truncatingIfNeeded: remaining & 0x7F) | 0x80, at: 0)
            remaining >>= 7
        }
        return groups
    }

    static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    // MARK: Media segments

    static func buildSegmentTypeBox(configuration: FragmentedMP4Configuration) -> Data {
        MP4BoxWriter.box("styp") { writer in
            writer.writeFourCC(configuration.segmentMajorBrand)
            writer.writeUInt32(configuration.segmentMinorVersion)
            for brand in configuration.segmentCompatibleBrands {
                writer.writeFourCC(brand)
            }
        }
    }

    /// Builds a `moof` with `mfhd`, then one `traf` (`tfhd` with default-base-is-moof, `tfdt`
    /// version 1 with 64-bit baseMediaDecodeTime, `trun` with data offset, per-sample duration,
    /// size and flags) per fragment. Encrypted fragments additionally get `senc` (after `trun`)
    /// and a one-entry `saio` whose offset is relative to the first byte of this `moof` and
    /// points at the first IV inside `senc` (senc header 8 + version/flags 4 + sample_count 4).
    /// The offset depends only on preceding box sizes, not on the `trun` data-offset values,
    /// so the placeholder two-pass sizing in `emitSegmentLocked` stays valid.
    static func buildMoof(
        sequenceNumber: UInt32,
        fragments: [FragmentBuild],
        dataOffsets: [Int32]
    ) -> Data {
        let mfhd = MP4BoxWriter.fullBox("mfhd", version: 0, flags: 0) { writer in
            writer.writeUInt32(sequenceNumber)
        }
        var moofBody = MP4BoxWriter()
        moofBody.writeBytes(mfhd)
        // Offset of the next child within the moof box (header included).
        var moofOffset = 8 + mfhd.count
        for (index, fragment) in fragments.enumerated() {
            let tfhd = MP4BoxWriter.fullBox("tfhd", version: 0, flags: 0x0002_0000) { writer in
                writer.writeUInt32(fragment.trackID) // default-base-is-moof: no base_data_offset
            }
            let tfdt = MP4BoxWriter.fullBox("tfdt", version: 1, flags: 0) { writer in
                writer.writeUInt64(fragment.baseMediaDecodeTime)
            }
            let trun = MP4BoxWriter.fullBox("trun", version: 0, flags: 0x0000_0701) { writer in
                // flags: data-offset-present | sample-duration-present | sample-size-present |
                // sample-flags-present (no composition time offsets: CT = DT, no reordering).
                writer.writeUInt32(UInt32(fragment.samples.count))
                writer.writeInt32(dataOffsets[index])
                for sample in fragment.samples {
                    writer.writeUInt32(sample.durationTicks)
                    writer.writeUInt32(UInt32(sample.data.count))
                    writer.writeUInt32(sample.sampleFlags)
                }
            }
            let trafStart = moofOffset
            var trafChildren = [tfhd, tfdt, trun]
            if let encryptionIVs = fragment.encryptionIVs {
                let senc = MP4CENC.buildSencBox(initializationVectors: encryptionIVs)
                // traf header (8) + preceding children + senc header (8)
                // + senc full-box header (version/flags 4 + sample_count 4).
                let saioOffset = UInt32(trafStart + 8 + tfhd.count + tfdt.count + trun.count + 16)
                trafChildren.append(senc)
                trafChildren.append(MP4CENC.buildSaioBox(offset: saioOffset))
            }
            let traf = MP4BoxWriter.box("traf") { writer in
                for child in trafChildren { writer.writeBytes(child) }
            }
            moofOffset += traf.count
            moofBody.writeBytes(traf)
        }
        return MP4BoxWriter.box("moof") { $0.writeBytes(moofBody.data) }
    }

    // MARK: - Clip re-encryption helpers (encryptClip)

    private struct CENCBoxInfo {
        let type: String
        let start: Int
        let size: Int
        let headerSize: Int
        var end: Int { start + size }
        var payloadStart: Int { start + headerSize }
        var payloadEnd: Int { end }
    }

    private static func cencReadUInt32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24) | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8) | UInt32(bytes[index + 3])
    }

    private static func cencReadUInt64(_ bytes: [UInt8], at index: Int) -> UInt64 {
        (UInt64(cencReadUInt32(bytes, at: index)) << 32) | UInt64(cencReadUInt32(bytes, at: index + 4))
    }

    private static func cencBoxBytes(_ bytes: [UInt8], _ box: CENCBoxInfo) -> Data {
        Data(bytes[box.start..<box.end])
    }

    private static func cencParseBoxes(_ bytes: [UInt8], in range: Range<Int>) throws -> [CENCBoxInfo] {
        var boxes: [CENCBoxInfo] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            guard cursor + 8 <= range.upperBound else {
                throw FragmentedMP4MuxerError.invalidConfiguration("Truncated ISO BMFF box header")
            }
            let sizeField = cencReadUInt32(bytes, at: cursor)
            guard let type = String(bytes: bytes[(cursor + 4)..<(cursor + 8)], encoding: .ascii),
                  type.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
                throw FragmentedMP4MuxerError.invalidConfiguration("Non-ASCII ISO BMFF box type")
            }
            let size: Int
            var headerSize = 8
            if sizeField == 1 {
                guard cursor + 16 <= range.upperBound else {
                    throw FragmentedMP4MuxerError.invalidConfiguration("Truncated large ISO BMFF box")
                }
                let large = cencReadUInt64(bytes, at: cursor + 8)
                guard large >= 16, large <= UInt64(range.upperBound - cursor) else {
                    throw FragmentedMP4MuxerError.invalidConfiguration("Invalid large ISO BMFF box size")
                }
                size = Int(large)
                headerSize = 16
            } else if sizeField == 0 {
                size = range.upperBound - cursor
            } else {
                guard sizeField >= 8, Int(sizeField) <= range.upperBound - cursor else {
                    throw FragmentedMP4MuxerError.invalidConfiguration("Invalid ISO BMFF box size")
                }
                size = Int(sizeField)
            }
            guard size >= headerSize else {
                throw FragmentedMP4MuxerError.invalidConfiguration("ISO BMFF box smaller than its header")
            }
            boxes.append(CENCBoxInfo(type: type, start: cursor, size: size, headerSize: headerSize))
            cursor += size
        }
        guard cursor == range.upperBound else {
            throw FragmentedMP4MuxerError.invalidConfiguration("ISO BMFF box sequence does not end cleanly")
        }
        return boxes
    }

    private static func cencChild(_ bytes: [UInt8], of parent: CENCBoxInfo, type: String) throws -> CENCBoxInfo? {
        for child in try cencParseBoxes(bytes, in: parent.payloadStart..<parent.payloadEnd) where child.type == type {
            return child
        }
        return nil
    }

    /// First sample-entry four-character code under `mdia`/`minf`/`stbl`/`stsd`, if present.
    private static func cencSampleEntryFormat(_ bytes: [UInt8], trak: CENCBoxInfo) throws -> String? {
        guard let mdia = try cencChild(bytes, of: trak, type: "mdia"),
              let minf = try cencChild(bytes, of: mdia, type: "minf"),
              let stbl = try cencChild(bytes, of: minf, type: "stbl"),
              let stsd = try cencChild(bytes, of: stbl, type: "stsd"),
              stsd.payloadEnd - stsd.payloadStart >= 8 else { return nil }
        let entryStart = stsd.payloadStart + 8 // version/flags + entry_count
        guard entryStart + 8 <= stsd.payloadEnd,
              let format = String(bytes: bytes[(entryStart + 4)..<(entryStart + 8)], encoding: .ascii) else { return nil }
        return format
    }

    private static func cencTrackID(_ bytes: [UInt8], trak: CENCBoxInfo) throws -> UInt32? {
        guard let tkhd = try cencChild(bytes, of: trak, type: "tkhd"),
              tkhd.payloadEnd - tkhd.payloadStart >= 12 else { return nil }
        // FullBox header (4) + creation/modification (8 each for v1, 4 each for v0).
        let offset = tkhd.payloadStart + 4 + (bytes[tkhd.payloadStart] == 1 ? 16 : 8)
        guard offset + 4 <= tkhd.payloadEnd else { return nil }
        return cencReadUInt32(bytes, at: offset)
    }

    private static func encryptInitializationSegment(
        _ initSegment: Data,
        encryption: MP4Encryption
    ) throws -> (initSegment: Data, videoTrackIDs: Set<UInt32>, alreadyEncrypted: Bool) {
        let bytes = [UInt8](initSegment)
        let top = try cencParseBoxes(bytes, in: 0..<bytes.count)
        guard top.count >= 2, top[0].type == "ftyp", top[1].type == "moov" else {
            throw FragmentedMP4MuxerError.invalidConfiguration("Init segment must start with ftyp + moov")
        }
        var videoTrackIDs: Set<UInt32> = []
        var sawVideoTrak = false
        var allVideoEncrypted = true
        var rebuiltMoovChildren: [Data] = []
        for child in try cencParseBoxes(bytes, in: top[1].payloadStart..<top[1].payloadEnd) {
            guard child.type == "trak" else {
                rebuiltMoovChildren.append(cencBoxBytes(bytes, child))
                continue
            }
            let format = try cencSampleEntryFormat(bytes, trak: child)
            let isVideo = ["hvc1", "hev1", "avc1", "avc3", "mp4v", "encv", "enct"].contains(format)
            guard isVideo, let format, let trackID = try cencTrackID(bytes, trak: child) else {
                rebuiltMoovChildren.append(cencBoxBytes(bytes, child))
                continue
            }
            sawVideoTrak = true
            videoTrackIDs.insert(trackID)
            let trakChildren = try cencParseBoxes(bytes, in: child.payloadStart..<child.payloadEnd)
            if trakChildren.contains(where: { $0.type == "sinf" }) {
                rebuiltMoovChildren.append(cencBoxBytes(bytes, child))
                continue
            }
            allVideoEncrypted = false
            let sinf = MP4CENC.buildSinfBox(originalFormat: format, encryption: encryption)
            rebuiltMoovChildren.append(MP4BoxWriter.box("trak") { writer in
                for trakChild in trakChildren { writer.writeBytes(cencBoxBytes(bytes, trakChild)) }
                writer.writeBytes(sinf)
            })
        }
        guard sawVideoTrak else {
            return (initSegment: initSegment, videoTrackIDs: [], alreadyEncrypted: false)
        }
        if allVideoEncrypted {
            return (initSegment: initSegment, videoTrackIDs: videoTrackIDs, alreadyEncrypted: true)
        }
        let moov = MP4BoxWriter.box("moov") { writer in
            for childBytes in rebuiltMoovChildren { writer.writeBytes(childBytes) }
        }
        var result = cencBoxBytes(bytes, top[0])
        result.append(moov)
        return (initSegment: result, videoTrackIDs: videoTrackIDs, alreadyEncrypted: false)
    }

    private struct CENCTrunEntry {
        let durationTicks: UInt32
        let size: Int
        let sampleFlags: UInt32
        let compositionOffset: Int32
    }

    private static func encryptMediaSegment(
        _ segment: Data,
        encryption: MP4Encryption,
        videoTrackIDs: Set<UInt32>,
        ivCounters: inout [UInt32: UInt64]
    ) throws -> Data {
        let bytes = [UInt8](segment)
        let top = try cencParseBoxes(bytes, in: 0..<bytes.count)
        guard let moofIndex = top.firstIndex(where: { $0.type == "moof" }),
              let mdatIndex = top.firstIndex(where: { $0.type == "mdat" }),
              moofIndex < mdatIndex else {
            throw FragmentedMP4MuxerError.invalidConfiguration("Media segment must contain moof before mdat")
        }
        let moof = top[moofIndex]
        guard let mfhd = try cencChild(bytes, of: moof, type: "mfhd") else {
            throw FragmentedMP4MuxerError.invalidConfiguration("moof without mfhd")
        }
        struct TrafBuild {
            let tfhd: Data
            let tfdt: Data
            let trunFlags: UInt32
            let entries: [CENCTrunEntry]
            let payloads: [Data]
            let initializationVectors: [Data]?
        }
        var trafs: [TrafBuild] = []
        for child in try cencParseBoxes(bytes, in: moof.payloadStart..<moof.payloadEnd) where child.type == "traf" {
            let trafChildren = try cencParseBoxes(bytes, in: child.payloadStart..<child.payloadEnd)
            guard let tfhd = trafChildren.first(where: { $0.type == "tfhd" }),
                  let tfdt = trafChildren.first(where: { $0.type == "tfdt" }),
                  let trun = trafChildren.first(where: { $0.type == "trun" }),
                  tfhd.payloadEnd - tfhd.payloadStart >= 8 else {
                throw FragmentedMP4MuxerError.invalidConfiguration("traf without tfhd/tfdt/trun")
            }
            guard !trafChildren.contains(where: { $0.type == "senc" || $0.type == "saio" }) else {
                throw FragmentedMP4MuxerError.invalidConfiguration("Media segment already carries senc/saio")
            }
            let trackID = cencReadUInt32(bytes, at: tfhd.payloadStart + 4)
            guard trun.payloadEnd - trun.payloadStart >= 8 else {
                throw FragmentedMP4MuxerError.invalidConfiguration("Truncated trun")
            }
            // FullBox flags are the 3 bytes after the version byte.
            let flags = (UInt32(bytes[trun.payloadStart + 1]) << 16)
                | (UInt32(bytes[trun.payloadStart + 2]) << 8)
                | UInt32(bytes[trun.payloadStart + 3])
            let sampleCount = Int(cencReadUInt32(bytes, at: trun.payloadStart + 4))
            var cursor = trun.payloadStart + 8
            guard flags & 0x0000_0001 != 0, cursor + 4 <= trun.payloadEnd else {
                throw FragmentedMP4MuxerError.invalidConfiguration("trun without a data offset")
            }
            let dataOffset = Int32(bitPattern: cencReadUInt32(bytes, at: cursor))
            cursor += 4
            var entries: [CENCTrunEntry] = []
            for _ in 0..<sampleCount {
                var duration: UInt32 = 0
                var size = 0
                var sampleFlags: UInt32 = MP4SampleFlags.sync
                var compositionOffset: Int32 = 0
                if flags & 0x0000_0100 != 0 {
                    guard cursor + 4 <= trun.payloadEnd else { throw FragmentedMP4MuxerError.invalidConfiguration("Truncated trun") }
                    duration = cencReadUInt32(bytes, at: cursor); cursor += 4
                }
                if flags & 0x0000_0200 != 0 {
                    guard cursor + 4 <= trun.payloadEnd else { throw FragmentedMP4MuxerError.invalidConfiguration("Truncated trun") }
                    size = Int(cencReadUInt32(bytes, at: cursor)); cursor += 4
                }
                if flags & 0x0000_0400 != 0 {
                    guard cursor + 4 <= trun.payloadEnd else { throw FragmentedMP4MuxerError.invalidConfiguration("Truncated trun") }
                    sampleFlags = cencReadUInt32(bytes, at: cursor); cursor += 4
                }
                if flags & 0x0000_0800 != 0 {
                    guard cursor + 4 <= trun.payloadEnd else { throw FragmentedMP4MuxerError.invalidConfiguration("Truncated trun") }
                    compositionOffset = Int32(bitPattern: cencReadUInt32(bytes, at: cursor)); cursor += 4
                }
                entries.append(CENCTrunEntry(durationTicks: duration, size: size, sampleFlags: sampleFlags, compositionOffset: compositionOffset))
            }
            // Payloads are contiguous, starting at moof start + data_offset.
            var payloads: [Data] = []
            var ivs: [Data]? = videoTrackIDs.contains(trackID) ? [] : nil
            var running = moof.start + Int(dataOffset)
            for entry in entries {
                guard running + entry.size <= bytes.count else {
                    throw FragmentedMP4MuxerError.invalidConfiguration("trun sample extends past the segment")
                }
                let payload = Data(bytes[running..<(running + entry.size)])
                running += entry.size
                if videoTrackIDs.contains(trackID) {
                    let sequence = ivCounters[trackID] ?? 1
                    ivCounters[trackID] = sequence &+ 1
                    let iv = MP4CENC.perSampleIV(sequence: sequence)
                    payloads.append(try MP4CENC.xorWithKeystream(payload, key: encryption.key, iv: iv))
                    ivs?.append(iv)
                } else {
                    payloads.append(payload)
                }
            }
            trafs.append(TrafBuild(
                tfhd: cencBoxBytes(bytes, tfhd),
                tfdt: cencBoxBytes(bytes, tfdt),
                trunFlags: flags,
                entries: entries,
                payloads: payloads,
                initializationVectors: ivs
            ))
        }
        func buildMoof(dataOffsets: [Int32]) -> Data {
            let mfhdData = cencBoxBytes(bytes, mfhd)
            var body = MP4BoxWriter()
            body.writeBytes(mfhdData)
            var moofOffset = 8 + mfhdData.count
            for (index, traf) in trafs.enumerated() {
                let realTrun = MP4BoxWriter.fullBox("trun", version: 0, flags: traf.trunFlags) { writer in
                    writer.writeUInt32(UInt32(traf.entries.count))
                    writer.writeInt32(dataOffsets[index])
                    for (entryIndex, entry) in traf.entries.enumerated() {
                        if traf.trunFlags & 0x0000_0100 != 0 { writer.writeUInt32(entry.durationTicks) }
                        if traf.trunFlags & 0x0000_0200 != 0 { writer.writeUInt32(UInt32(traf.payloads[entryIndex].count)) }
                        if traf.trunFlags & 0x0000_0400 != 0 { writer.writeUInt32(entry.sampleFlags) }
                        if traf.trunFlags & 0x0000_0800 != 0 { writer.writeInt32(entry.compositionOffset) }
                    }
                }
                var trafChildren = [traf.tfhd, traf.tfdt, realTrun]
                if let ivs = traf.initializationVectors {
                    let senc = MP4CENC.buildSencBox(initializationVectors: ivs)
                    let saioOffset = UInt32(moofOffset + 8 + traf.tfhd.count + traf.tfdt.count + realTrun.count + 16)
                    trafChildren.append(senc)
                    trafChildren.append(MP4CENC.buildSaioBox(offset: saioOffset))
                }
                let trafBox = MP4BoxWriter.box("traf") { writer in
                    for childBytes in trafChildren { writer.writeBytes(childBytes) }
                }
                moofOffset += trafBox.count
                body.writeBytes(trafBox)
            }
            return MP4BoxWriter.box("moof") { $0.writeBytes(body.data) }
        }
        let placeholder = buildMoof(dataOffsets: [Int32](repeating: 0, count: trafs.count))
        var realOffsets: [Int32] = []
        var runningOffset = placeholder.count + 8
        for traf in trafs {
            realOffsets.append(Int32(runningOffset))
            runningOffset += traf.payloads.reduce(0) { $0 + $1.count }
        }
        let newMoof = buildMoof(dataOffsets: realOffsets)
        var result = Data()
        for box in top[0..<moofIndex] { result.append(cencBoxBytes(bytes, box)) }
        result.append(newMoof)
        result.append(MP4BoxWriter.box("mdat") { writer in
            for traf in trafs {
                for payload in traf.payloads { writer.writeBytes(payload) }
            }
        })
        return result
    }
}
