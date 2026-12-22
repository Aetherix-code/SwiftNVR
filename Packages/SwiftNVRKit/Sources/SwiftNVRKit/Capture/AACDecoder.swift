import AVFoundation
import AudioToolbox
import CoreAudioTypes
import Foundation

/// Decoded PCM audio for one AAC access unit. Channels are non-interleaved Float32 samples.
public struct AudioChunk: Sendable, Equatable {
    public let sampleRate: Double
    public let channels: [Data]
    public let frameCount: Int

    public init(sampleRate: Double, channels: [Data], frameCount: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.frameCount = frameCount
    }

    public var channelCount: Int { channels.count }

    public var isEmpty: Bool { frameCount == 0 || channels.isEmpty }
}

/// Decodes raw AAC frames (no ADTS framing, as carried by RTP MPEG4-GENERIC) into Float32 PCM
/// using AVAudioConverter.
public final class AACDecoder: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    public let sampleRate: Double
    public let channels: Int

    /// - Parameters:
    ///   - sampleRate: Sample rate from the SDP rtpmap (e.g. 16000).
    ///   - channels: Channel count from the SDP/config.
    ///   - config: AudioSpecificConfig bytes from the SDP `config=` fmtp parameter.
    public init?(sampleRate: Int, channels: Int, config: Data?) {
        guard sampleRate > 0, channels > 0, channels <= 8 else { return nil }

        var input = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let inputFormat = AVAudioFormat(streamDescription: &input),
              let outputFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Double(sampleRate),
                  channels: AVAudioChannelCount(channels),
                  interleaved: false
              ),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            return nil
        }
        if let config, !config.isEmpty {
            converter.magicCookie = config
        }

        self.converter = converter
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.sampleRate = Double(sampleRate)
        self.channels = channels
    }

    /// Decodes a single raw AAC frame (one access unit) into PCM.
    public func decode(_ frame: Data) -> AudioChunk? {
        guard !frame.isEmpty else { return nil }
        let compressed = AVAudioCompressedBuffer(
            format: inputFormat,
            packetCapacity: 1,
            maximumPacketSize: frame.count
        )
        compressed.byteLength = UInt32(frame.count)
        compressed.packetCount = 1
        frame.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(compressed.data, base, frame.count)
            }
        }
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(frame.count)
        )

        guard let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096) else {
            return nil
        }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: pcm, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return compressed
        }
        guard status == .haveData || status == .inputRanDry, pcm.frameLength > 0,
              let channelPointers = pcm.floatChannelData else {
            return nil
        }

        let frameCount = Int(pcm.frameLength)
        let byteCount = frameCount * MemoryLayout<Float>.size
        let channelData = (0..<channels).map { channel in
            Data(bytes: channelPointers[channel], count: byteCount)
        }
        return AudioChunk(sampleRate: sampleRate, channels: channelData, frameCount: frameCount)
    }
}
