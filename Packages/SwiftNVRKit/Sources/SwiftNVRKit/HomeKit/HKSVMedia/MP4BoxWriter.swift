import Foundation

// MARK: - Big-endian box writer

/// Minimal ISO BMFF box writer. Every integer is written big-endian; `box` / `fullBox` prefix the
/// body with a 32-bit size and a four-character type (plus version/flags for full boxes).
struct MP4BoxWriter {
    private(set) var data: Data

    init(capacity: Int = 0) {
        if capacity > 0 {
            data = Data()
            data.reserveCapacity(capacity)
        } else {
            data = Data()
        }
    }

    mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    mutating func writeUInt16(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func writeInt16(_ value: Int16) {
        writeUInt16(UInt16(bitPattern: value))
    }

    mutating func writeUInt32(_ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func writeInt32(_ value: Int32) {
        writeUInt32(UInt32(bitPattern: value))
    }

    mutating func writeUInt64(_ value: UInt64) {
        writeUInt32(UInt32(truncatingIfNeeded: value >> 32))
        writeUInt32(UInt32(truncatingIfNeeded: value))
    }

    mutating func writeBytes(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func writeBytes(_ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    mutating func writeZeros(_ count: Int) {
        guard count > 0 else { return }
        data.append(contentsOf: repeatElement(UInt8(0), count: count))
    }

    /// Writes exactly four ASCII bytes. Only used with compile-time constants and validated brands.
    mutating func writeFourCC(_ code: String) {
        let bytes = Array(code.utf8)
        precondition(bytes.count == 4, "FourCC must be exactly four ASCII bytes: \(code)")
        data.append(contentsOf: bytes)
    }

    static func box(_ type: String, _ build: (inout MP4BoxWriter) -> Void) -> Data {
        var body = MP4BoxWriter()
        build(&body)
        var out = MP4BoxWriter(capacity: 8 + body.data.count)
        out.writeUInt32(UInt32(8 + body.data.count))
        out.writeFourCC(type)
        out.writeBytes(body.data)
        return out.data
    }

    static func fullBox(
        _ type: String,
        version: UInt8 = 0,
        flags: UInt32 = 0,
        _ build: (inout MP4BoxWriter) -> Void
    ) -> Data {
        box(type) { writer in
            writer.writeUInt8(version)
            writer.writeUInt8(UInt8(truncatingIfNeeded: flags >> 16))
            writer.writeUInt8(UInt8(truncatingIfNeeded: flags >> 8))
            writer.writeUInt8(UInt8(truncatingIfNeeded: flags))
            build(&writer)
        }
    }
}

// MARK: - Bit reader

/// Bounds-checked MSB-first bit reader over an RBSP byte array.
struct MP4BitReader {
    private let bytes: [UInt8]
    private var bitOffset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var bitsRemaining: Int { bytes.count * 8 - bitOffset }

    mutating func readBit() throws -> UInt32 {
        guard bitOffset < bytes.count * 8 else {
            throw FragmentedMP4MuxerError.invalidParameterSets("HEVC SPS ended unexpectedly")
        }
        let byte = bytes[bitOffset >> 3]
        let shift = 7 - (bitOffset & 7)
        bitOffset += 1
        return UInt32((byte >> shift) & 1)
    }

    mutating func readBits(_ count: Int) throws -> UInt64 {
        guard count >= 0, count <= 64 else {
            throw FragmentedMP4MuxerError.invalidParameterSets("Invalid HEVC SPS bit read of \(count) bits")
        }
        var value: UInt64 = 0
        for _ in 0..<count {
            value = (value << 1) | UInt64(try readBit())
        }
        return value
    }

    mutating func skipBits(_ count: Int) throws {
        guard count >= 0, count <= bitsRemaining else {
            throw FragmentedMP4MuxerError.invalidParameterSets("HEVC SPS ended unexpectedly")
        }
        bitOffset += count
    }

    /// Unsigned Exp-Golomb code (ue(v)).
    mutating func readUE() throws -> UInt32 {
        var leadingZeros = 0
        while try readBit() == 0 {
            leadingZeros += 1
            guard leadingZeros <= 31 else {
                throw FragmentedMP4MuxerError.invalidParameterSets("Invalid Exp-Golomb code in HEVC SPS")
            }
        }
        guard leadingZeros > 0 else { return 0 }
        let suffix = try readBits(leadingZeros)
        let value = (UInt64(1) << UInt64(leadingZeros)) - 1 + suffix
        guard value <= UInt64(UInt32.max) else {
            throw FragmentedMP4MuxerError.invalidParameterSets("Exp-Golomb value overflows in HEVC SPS")
        }
        return UInt32(value)
    }
}

// MARK: - HEVC SPS

/// Fields needed for the `hvcC` HEVCDecoderConfigurationRecord and for sanity checks.
struct HEVCSPSProfileInfo: Equatable, Sendable {
    let profileSpace: UInt8
    let tierFlag: Bool
    let profileIDC: UInt8
    let compatibilityFlags: UInt32
    /// 48 bits: the four general source flags followed by the 44 constraint bits.
    let constraintIndicatorFlags: UInt64
    let levelIDC: UInt8
    let chromaFormatIDC: UInt8
    let bitDepthLumaMinus8: UInt8
    let bitDepthChromaMinus8: UInt8
    let maxSubLayersMinus1: UInt8
    let temporalIDNested: Bool
    let codedWidth: Int
    let codedHeight: Int
}

enum HEVCSPSParser {
    /// Parses the HEVC sequence parameter set (NAL unit type 33) fields required for `hvcC`.
    static func parse(sps: Data) throws -> HEVCSPSProfileInfo {
        let bytes = [UInt8](sps)
        guard bytes.count >= 4 else {
            throw FragmentedMP4MuxerError.invalidParameterSets("HEVC SPS is too short")
        }
        let nalType = (bytes[0] >> 1) & 0x3F
        guard nalType == 33 else {
            throw FragmentedMP4MuxerError.invalidParameterSets("HEVC SPS NAL unit type is \(nalType), expected 33")
        }

        let rbsp = removeEmulationPreventionBytes(Array(bytes.dropFirst(2)))
        var reader = MP4BitReader(rbsp)

        _ = try reader.readBits(4) // sps_video_parameter_set_id
        let maxSubLayersMinus1 = UInt8(try reader.readBits(3))
        let temporalIDNested = try reader.readBit() == 1

        // profile_tier_level(profilePresentFlag = 1, maxNumSubLayersMinus1)
        let profileSpace = UInt8(try reader.readBits(2))
        let tierFlag = try reader.readBit() == 1
        let profileIDC = UInt8(try reader.readBits(5))
        let compatibilityFlags = UInt32(try reader.readBits(32))
        // 4 source flags + 44 constraint bits = 48 bits (general_constraint_indicator_flags).
        let sourceFlags = try reader.readBits(4)
        let constraintBits = try reader.readBits(44)
        let constraintIndicatorFlags = (sourceFlags << 44) | constraintBits
        let levelIDC = UInt8(try reader.readBits(8))

        let subLayerCount = Int(maxSubLayersMinus1)
        var subLayerProfilePresent = [Bool](repeating: false, count: subLayerCount)
        var subLayerLevelPresent = [Bool](repeating: false, count: subLayerCount)
        for index in 0..<subLayerCount {
            subLayerProfilePresent[index] = try reader.readBit() == 1
            subLayerLevelPresent[index] = try reader.readBit() == 1
        }
        if maxSubLayersMinus1 > 0 {
            for _ in subLayerCount..<8 {
                _ = try reader.readBits(2) // reserved_zero_2bits
            }
        }
        for index in 0..<subLayerCount {
            // sub_layer profile_tier_level: 2 + 1 + 5 + 32 + 4 + 44 = 88 bits.
            if subLayerProfilePresent[index] {
                try reader.skipBits(88)
            }
            if subLayerLevelPresent[index] {
                try reader.skipBits(8) // sub_layer_level_idc
            }
        }

        _ = try reader.readUE() // sps_seq_parameter_set_id
        let chromaFormatIDC = UInt8(try reader.readUE())
        if chromaFormatIDC == 3 {
            _ = try reader.readBit() // separate_colour_plane_flag
        }
        let codedWidth = Int(try reader.readUE())
        let codedHeight = Int(try reader.readUE())
        let conformanceWindowFlag = try reader.readBit() == 1
        if conformanceWindowFlag {
            for _ in 0..<4 {
                _ = try reader.readUE() // conf_win_left/right/top/bottom_offset
            }
        }
        let bitDepthLumaMinus8 = UInt8(try reader.readUE())
        let bitDepthChromaMinus8 = UInt8(try reader.readUE())

        return HEVCSPSProfileInfo(
            profileSpace: profileSpace,
            tierFlag: tierFlag,
            profileIDC: profileIDC,
            compatibilityFlags: compatibilityFlags,
            constraintIndicatorFlags: constraintIndicatorFlags,
            levelIDC: levelIDC,
            chromaFormatIDC: chromaFormatIDC,
            bitDepthLumaMinus8: bitDepthLumaMinus8,
            bitDepthChromaMinus8: bitDepthChromaMinus8,
            maxSubLayersMinus1: maxSubLayersMinus1,
            temporalIDNested: temporalIDNested,
            codedWidth: codedWidth,
            codedHeight: codedHeight
        )
    }

    /// Removes `00 00 03` emulation prevention bytes from a NAL unit payload.
    static func removeEmulationPreventionBytes(_ payload: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(payload.count)
        var zeroCount = 0
        for byte in payload {
            if zeroCount >= 2, byte == 0x03 {
                zeroCount = 0
                continue
            }
            output.append(byte)
            if byte == 0 {
                zeroCount += 1
            } else {
                zeroCount = 0
            }
        }
        return output
    }
}
