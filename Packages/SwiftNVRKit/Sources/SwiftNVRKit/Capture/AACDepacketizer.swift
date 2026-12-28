import Foundation

/// Reassembles raw AAC access units from RTP packets using the RFC 3640 `AAC-hbr` /
/// `MPEG4-GENERIC` payload format used by IP cameras.
public struct AACDepacketizer: Sendable {
    public struct Result: Sendable {
        public let frames: [Data]
        public let timestamp: UInt32
    }

    private let payloadType: Int?
    private let sizeLength: Int
    private let indexLength: Int
    private let indexDeltaLength: Int

    public init(
        payloadType: Int? = nil,
        sizeLength: Int = 13,
        indexLength: Int = 3,
        indexDeltaLength: Int = 3
    ) {
        self.payloadType = payloadType
        self.sizeLength = max(1, sizeLength)
        self.indexLength = max(0, indexLength)
        self.indexDeltaLength = max(0, indexDeltaLength)
    }

    public mutating func push(_ packet: Data) -> Result? {
        guard let rtp = RTPParser.parse(packet) else { return nil }
        if let payloadType, Int(rtp.payloadType) != payloadType { return nil }

        // Rebase the payload view to a zero-based Data (copy-on-write) for the
        // relative indexing below.
        let payload = Data(rtp.payload)
        guard payload.count >= 2 else { return nil }
        let auHeadersLength = Int(payload[0]) << 8 | Int(payload[1])
        guard auHeadersLength > 0 else { return nil }
        let headerBytes = (auHeadersLength + 7) / 8
        guard 2 + headerBytes <= payload.count else { return nil }

        var bitOffset = 0
        var dataOffset = 2 + headerBytes
        var frames: [Data] = []

        while bitOffset + sizeLength <= auHeadersLength {
            guard let size = Self.readBits(payload, byteOffset: 2, bitOffset: bitOffset, count: sizeLength) else { break }
            bitOffset += sizeLength

            if indexLength > 0 {
                guard let index = Self.readBits(payload, byteOffset: 2, bitOffset: bitOffset, count: indexLength) else { break }
                bitOffset += indexLength
                // AU-Index != 0 carries index-delta / CTS fields; not used by single-AU
                // camera payloads, so stop after consuming this frame rather than misparse.
                if index != 0, indexDeltaLength > 0, bitOffset + indexDeltaLength <= auHeadersLength {
                    bitOffset += indexDeltaLength
                }
            }

            guard size > 0, dataOffset + size <= payload.count else { break }
            frames.append(payload[dataOffset..<(dataOffset + size)])
            dataOffset += size
        }

        guard !frames.isEmpty else { return nil }
        return Result(frames: frames, timestamp: rtp.timestamp)
    }

    private static func readBits(_ bytes: Data, byteOffset: Int, bitOffset: Int, count: Int) -> Int? {
        var value = 0
        for index in 0..<count {
            let position = bitOffset + index
            let byteIndex = byteOffset + position / 8
            guard byteIndex < bytes.count else { return nil }
            let bit = (Int(bytes[byteIndex]) >> (7 - position % 8)) & 1
            value = (value << 1) | bit
        }
        return value
    }
}
