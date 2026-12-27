import Foundation

/// Reassembles G.711 RTP audio (PCMA / PCMU) from TP-Link / Tapo cameras. Each RTP packet
/// carries raw 8-bit samples directly after the 12-byte RTP header — no payload descriptor.
public struct G711Depacketizer: Sendable {
    public struct Packet: Sendable {
        public let payload: Data
        public let timestamp: UInt32
    }

    private let payloadType: Int
    private let codec: RTSPAudioCodec

    public init(payloadType: Int, codec: RTSPAudioCodec) {
        self.payloadType = payloadType
        self.codec = codec
    }

    public mutating func push(_ packet: Data) -> Packet? {
        guard let rtp = RTPParser.parse(packet) else { return nil }
        guard Int(rtp.payloadType) == payloadType else { return nil }
        guard !rtp.payload.isEmpty else { return nil }
        return Packet(payload: rtp.payload, timestamp: rtp.timestamp)
    }
}

/// Decodes G.711 A-law (PCMA) and µ-law (PCMU) to mono Float32 PCM AudioChunks.
/// G.711 is 8 kHz; output is linearly upsampled to 16 kHz (the rate used by the rest of the
/// audio pipeline and accepted by AVAssetWriter's AAC encoder).
public struct G711Decoder: Sendable {
    public static let upsampledRate = 16_000
    public let codec: RTSPAudioCodec
    public let inputSampleRate: Int
    public let sampleRate: Int
    public let channels: Int

    public init(codec: RTSPAudioCodec, sampleRate: Int = 8000, channels: Int = 1, outputSampleRate: Int = G711Decoder.upsampledRate) {
        self.codec = codec
        self.inputSampleRate = max(1, sampleRate)
        self.sampleRate = max(self.inputSampleRate, outputSampleRate)
        self.channels = max(1, channels)
    }

    /// Decodes raw G.711 bytes into a mono Float32 AudioChunk.
    public func decode(_ payload: Data) -> AudioChunk? {
        guard codec == .pcma || codec == .pcmu, !payload.isEmpty else { return nil }
        let decoded = payload.map { Float(Self.linearSample(for: $0, codec: codec)) / 32768.0 }
        let output: [Float]
        if sampleRate == inputSampleRate {
            output = decoded
        } else {
            let ratio = Double(sampleRate) / Double(inputSampleRate)
            let count = max(1, Int((Double(decoded.count) * ratio).rounded()))
            var upsampled = [Float](repeating: 0, count: count)
            let lastIndex = decoded.count - 1
            for i in 0..<count {
                let position = Double(i) / ratio
                let i0 = min(lastIndex, Int(position))
                let i1 = min(lastIndex, i0 + 1)
                let fraction = Float(position - Double(i0))
                upsampled[i] = decoded[i0] * (1 - fraction) + decoded[i1] * fraction
            }
            output = upsampled
        }
        let data = output.withUnsafeBufferPointer { Data(buffer: $0) }
        return AudioChunk(sampleRate: Double(sampleRate), channels: [data], frameCount: output.count)
    }

    /// One G.711 byte to a signed 16-bit linear PCM sample.
    static func linearSample(for byte: UInt8, codec: RTSPAudioCodec) -> Int16 {
        switch codec {
        case .pcma:
            let a = Int(byte) ^ 0x55
            let sign = (a & 0x80) != 0
            let segment = (a & 0x70) >> 4
            var t = (a & 0x0F) << 4
            switch segment {
            case 0:
                t += 8
            case 1:
                t += 0x108
            default:
                t += 0x108
                t <<= segment - 1
            }
            return Int16(clamping: sign ? t : -t)
        case .pcmu:
            let u = (~Int(byte)) & 0xFF
            let sign = (u & 0x80) != 0
            var t = ((u & 0x0F) << 3) + 0x84
            t <<= (u & 0x70) >> 4
            let sample = sign ? (0x84 - t) : (t - 0x84)
            return Int16(clamping: sample)
        case .aac:
            return 0
        }
    }
}
