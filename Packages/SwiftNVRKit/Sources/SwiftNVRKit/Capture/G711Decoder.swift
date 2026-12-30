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

    private static let pcmaTable: [Float] = (0..<256).map {
        Float(linearSample(for: UInt8($0), codec: .pcma)) / 32768.0
    }
    private static let pcmuTable: [Float] = (0..<256).map {
        Float(linearSample(for: UInt8($0), codec: .pcmu)) / 32768.0
    }

    /// Decodes raw G.711 bytes into a mono Float32 AudioChunk.
    public func decode(_ payload: Data) -> AudioChunk? {
        guard codec == .pcma || codec == .pcmu, !payload.isEmpty else { return nil }
        let table = codec == .pcma ? Self.pcmaTable : Self.pcmuTable
        let decoded = payload.map { table[Int($0)] }
        let output: [Float]
        if sampleRate == inputSampleRate {
            output = decoded
        } else if sampleRate == inputSampleRate * 2, decoded.count > 1 {
            // Common 8 kHz -> 16 kHz doubling: linear midpoint interpolation without per-sample
            // floating-point divide/round.
            let last = decoded.count - 1
            var upsampled = [Float](repeating: 0, count: decoded.count * 2)
            for i in 0..<last {
                let a = decoded[i]
                let b = decoded[i + 1]
                upsampled[2 * i] = a
                upsampled[2 * i + 1] = (a + b) * 0.5
            }
            upsampled[2 * last] = decoded[last]
            upsampled[2 * last + 1] = decoded[last]
            output = upsampled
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
        case .aac, .opus:
            return 0
        }
    }
}

/// Encodes mono 16-bit linear PCM to G.711 μ-law (PCMU) bytes, the codec used by ONVIF
/// backchannels (for example Reolink doorbells: `a=rtpmap:0 PCMU/8000`).
public enum G711Encoder {
    /// Encodes one sample range-clamped to 16-bit μ-law.
    public static func muLawByte(for sample: Int16) -> UInt8 {
        let value = Int(sample)
        let sign: Int = value < 0 ? 0x80 : 0x00
        let pcm = min(abs(value), 32_635) + 0x84
        var exponent = 0
        var bit = 14
        while bit >= 7 {
            if pcm & (1 << bit) != 0 {
                exponent = bit - 7
                break
            }
            bit -= 1
        }
        let mantissa = (pcm >> (exponent + 3)) & 0x0F
        return UInt8(~(sign | (exponent << 4) | mantissa) & 0xFF)
    }

    /// Encodes PCM samples (typically 8 kHz mono, 160 samples per 20 ms packet) to μ-law.
    public static func encodeMuLaw(_ samples: [Int16]) -> Data {
        Data(samples.map { muLawByte(for: $0) })
    }
}
