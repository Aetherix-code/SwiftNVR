import AudioToolbox
import CoreAudioTypes
import CoreMedia
import Foundation

// MARK: - Codec description

/// Audio codecs supported by HomeKit live streaming (HAP `CameraRTPStreamManagement`) that macOS
/// AudioToolbox can encode natively.
public enum HAPAudioCodec: String, Sendable, CaseIterable {
    /// Opus in 20 ms frames (RFC 6716 / RFC 7587). 320 samples at 16 kHz, 480 samples at 24 kHz.
    case opus
    /// MPEG-4 ER AAC-ELD with 480-sample frames (HAP mandates a 480-sample block size):
    /// 30 ms at 16 kHz, 20 ms at 24 kHz.
    case aacELD
    /// MPEG-4 AAC-LC with 1024-sample frames, used for classic HomeKit Secure Video recording
    /// (raw access units, one per packet, no ADTS). Supported at 8, 16, 24, 32, 44.1 and 48 kHz.
    case aacLC

    public var formatID: AudioFormatID {
        switch self {
        case .opus: kAudioFormatOpus
        case .aacELD: kAudioFormatMPEG4AAC_ELD
        case .aacLC: kAudioFormatMPEG4AAC
        }
    }

    public var displayName: String {
        switch self {
        case .opus: "Opus"
        case .aacELD: "AAC-ELD"
        case .aacLC: "AAC-LC"
        }
    }

    /// PCM samples per channel in one encoded packet at `sampleRate`.
    public func frameSampleCount(forSampleRate sampleRate: Int) -> Int {
        switch self {
        case .opus:
            // 20 ms frames: 320 @ 16 kHz, 480 @ 24 kHz.
            return max(1, sampleRate / 50)
        case .aacELD:
            // ER AAC-ELD frame length is 480 samples at both 16 kHz (30 ms) and 24 kHz (20 ms).
            return 480
        case .aacLC:
            // AAC-LC frame length is 1024 samples at every sample rate.
            return 1024
        }
    }

    /// Duration in seconds of one encoded frame at `sampleRate`.
    public func frameDuration(forSampleRate sampleRate: Int) -> TimeInterval {
        Double(frameSampleCount(forSampleRate: sampleRate)) / Double(max(1, sampleRate))
    }

    /// RTP timestamp increment per encoded frame at `sampleRate`.
    ///
    /// - Opus: RTP timestamps always use a 48 kHz clock (RFC 7587), so a 20 ms frame advances the
    ///   RTP timestamp by 960 regardless of the 16/24 kHz capture rate.
    /// - AAC-ELD: the RTP clock is the codec sample rate, so a 480-sample frame advances the
    ///   timestamp by 480 (30 ms at 16 kHz, 20 ms at 24 kHz).
    /// - AAC-LC: 1024 samples per frame at the codec sample rate. (Not used for HKSV recording,
    ///   which carries raw access units with explicit timestamps, but kept as a sane value.)
    public func rtpTimestampIncrement(forSampleRate sampleRate: Int) -> Int {
        switch self {
        case .opus:
            return frameSampleCount(forSampleRate: sampleRate) * 48_000 / max(1, sampleRate)
        case .aacELD:
            return frameSampleCount(forSampleRate: sampleRate)
        case .aacLC:
            return frameSampleCount(forSampleRate: sampleRate)
        }
    }
}

// MARK: - Configuration

/// Configuration for `HAPAudioEncoder`.
///
/// HomeKit expects Opus at 16 kHz or 24 kHz (20 ms packets) or AAC-ELD at 16 kHz (30 ms packets)
/// and 24 kHz (20 ms packets), mono or stereo, in variable bit-rate mode.
public struct HAPAudioEncoderConfiguration: Sendable, Equatable {
    /// Codec sample rates that HomeKit audio streaming can advertise (Opus / AAC-ELD).
    public static let supportedSampleRates = [16_000, 24_000]
    /// Channel counts the encoder can produce.
    public static let supportedChannelCounts = [1, 2]

    /// Sample rates supported by `codec`.
    ///
    /// - Opus and AAC-ELD: 16 kHz and 24 kHz (HomeKit live streaming rates).
    /// - AAC-LC: every standard MPEG-4 sampling frequency in the 8...48 kHz range, as used for
    ///   classic HomeKit Secure Video recordings.
    public static func supportedSampleRates(for codec: HAPAudioCodec) -> [Int] {
        switch codec {
        case .opus, .aacELD:
            return supportedSampleRates
        case .aacLC:
            return [8_000, 16_000, 24_000, 32_000, 44_100, 48_000]
        }
    }

    public var codec: HAPAudioCodec
    /// Encoded (codec) sample rate in Hz: 16000 or 24000. Input chunks at other rates are
    /// resampled by AudioToolbox.
    public var sampleRate: Int
    /// Encoded channel count: 1 or 2. Input chunks with other channel counts are mixed by
    /// AudioToolbox.
    public var channels: Int
    /// Average target bitrate in bits per second; 0 selects the default (Opus / AAC-ELD:
    /// 24 kbps mono, 32 kbps stereo; AAC-LC: 64 kbps mono, 96 kbps stereo; AudioToolbox may
    /// clamp lower at low sample rates). Encoding is variable bit-rate per frame around this
    /// average.
    public var bitrate: Int
    /// Opus packet duration in milliseconds. HomeKit requests 20 ms on LAN and can request
    /// 40/60 ms on remote/low-bandwidth links; AudioToolbox supports 10, 20, 40 and 60 ms.
    /// (A 30 ms HAP packet time is produced by repacketizing three 10 ms frames.)
    public var opusPacketTimeMs: Int

    public init(
        codec: HAPAudioCodec = .opus,
        sampleRate: Int = 24_000,
        channels: Int = 1,
        bitrate: Int = 0,
        opusPacketTimeMs: Int = 20
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitrate = bitrate
        self.opusPacketTimeMs = opusPacketTimeMs
    }

    public var isValid: Bool {
        guard Self.supportedSampleRates(for: codec).contains(sampleRate),
              Self.supportedChannelCounts.contains(channels) else { return false }
        if codec == .opus {
            return [10, 20, 40, 60].contains(opusPacketTimeMs)
        }
        return true
    }

    /// Bitrate passed to `kAudioConverterEncodeBitRate`.
    public var resolvedBitrate: Int {
        if bitrate > 0 { return bitrate }
        switch codec {
        case .opus, .aacELD:
            return channels > 1 ? 32_000 : 24_000
        case .aacLC:
            return channels > 1 ? 96_000 : 64_000
        }
    }

    /// PCM samples per encoded packet at `sampleRate`.
    public var frameSampleCount: Int {
        if codec == .opus {
            return max(1, sampleRate * opusPacketTimeMs / 1000)
        }
        return codec.frameSampleCount(forSampleRate: sampleRate)
    }

    /// Duration in seconds of one encoded packet.
    public var frameDuration: TimeInterval {
        Double(frameSampleCount) / Double(max(1, sampleRate))
    }
}

// MARK: - Encoded frame

/// One RTP-ready encoded audio frame (exactly one codec packet) produced by `HAPAudioEncoder`.
public struct HAPAudioFrame: Sendable, Equatable {
    /// Raw codec packet without RTP header:
    /// - Opus: one self-contained Opus packet (TOC byte + frames, RFC 6716).
    /// - AAC-ELD: one raw AAC-ELD access unit (no ADTS header).
    /// - AAC-LC: one raw AAC-LC access unit (no ADTS header), as needed by classic HKSV.
    public let data: Data
    /// Presentation timestamp of the frame's first PCM sample. Derived from the timestamp passed
    /// with the first chunk given to `encode(_:timestamp:)` and advanced by `frameDuration` per
    /// emitted frame; nil when no valid timestamp was supplied.
    public let timestamp: CMTime?
    /// PCM samples per channel represented by this packet at `sampleRate`.
    public let frameCount: Int
    /// Codec sample rate in Hz.
    public let sampleRate: Int
    public let codec: HAPAudioCodec

    public init(data: Data, timestamp: CMTime?, frameCount: Int, sampleRate: Int, codec: HAPAudioCodec) {
        self.data = data
        self.timestamp = timestamp
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.codec = codec
    }

    /// Duration of the frame in seconds.
    public var duration: TimeInterval {
        Double(frameCount) / Double(max(1, sampleRate))
    }

    /// RTP payload for one packet carrying this frame (without RTP header).
    ///
    /// - Opus (HAP codec type 3): the payload is the Opus packet itself (RFC 7587). One Opus
    ///   packet per RTP packet; no length prefix, no OpusHead in-band (OpusHead/pre-skip is not
    ///   signaled in HAP RTP; decoders assume the default pre-skip of 312 samples @ 48 kHz).
    ///   RTP clock is 48 kHz: a 20 ms packet advances the timestamp by 960.
    /// - AAC-ELD (HAP codec type 2): HAP 11.9 references RFC 3640 §3.3.6 "High Bit-rate AAC"
    ///   (AAC-hbr): 16-bit `AU-headers-length` (0x0010), one 16-bit AU header (13-bit AU size
    ///   followed by 3-bit AU index 0), then the raw AAC-ELD access unit. No ADTS header. The
    ///   AudioSpecificConfig is out-of-band (not in the RTP payload); see
    ///   `HAPAudioEncoder.audioSpecificConfig`. RTP clock is the codec sample rate: a 480-sample
    ///   packet advances the timestamp by 480.
    public var rtpPayload: Data {
        switch codec {
        case .opus:
            return data
        case .aacELD, .aacLC:
            let size = data.count
            var payload = Data(capacity: 4 + size)
            payload.append(0x00)
            payload.append(0x10)
            payload.append(UInt8((size >> 5) & 0xFF))
            payload.append(UInt8((size << 3) & 0xFF))
            payload.append(data)
            return payload
        }
    }
}

// MARK: - Errors

public enum HAPAudioEncoderError: Error, LocalizedError, Sendable {
    case unsupportedConfiguration(String)
    case converterCreationFailed(OSStatus)
    case encodingFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unsupportedConfiguration(let message):
            message
        case .converterCreationFailed(let status):
            "Could not create the audio encoder (AudioConverter status \(status))."
        case .encodingFailed(let status):
            "Audio encoding failed (AudioConverter status \(status))."
        }
    }
}

// MARK: - Encoder

/// Combines single-frame Opus packets (for example three 10 ms packets) into one RFC 6716
/// code-3 VBR packet carrying `framesPerPacket` frames. HAP supports packet times of 20, 40,
/// 60 ms directly in AudioToolbox; a 30 ms HAP packet time is represented by three 10 ms frames.
public struct HAPOpusPacketRepacketizer: Sendable {
    public let framesPerPacket: Int
    private var pending: [Data] = []

    public init(framesPerPacket: Int) {
        self.framesPerPacket = max(1, framesPerPacket)
    }

    /// Adds one complete single-frame Opus packet and returns a combined packet when enough
    /// frames have accumulated.
    public mutating func push(_ packet: Data) -> Data? {
        guard framesPerPacket > 1 else { return packet }
        guard !packet.isEmpty else { return nil }
        pending.append(packet)
        guard pending.count >= framesPerPacket else { return nil }
        let group = Array(pending.prefix(framesPerPacket))
        pending.removeFirst(framesPerPacket)
        return Self.combine(group)
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: false)
    }

    static func combine(_ packets: [Data]) -> Data {
        guard let first = packets.first, let firstTOC = first.first, packets.count > 1 else {
            return packets.first ?? Data()
        }
        // Every input packet is a single-frame Opus packet (TOC code bits 0). Keep its config
        // and stereo bit, switch to code 3, and emit a VBR frame-count packet.
        let toc = (firstTOC & 0xFC) | 0x03
        var output = Data([toc, 0x80 | UInt8(min(packets.count, 63))])
        let frames = packets.map { Data($0.dropFirst()) }
        for frame in frames.dropLast() {
            let length = frame.count
            if length < 252 {
                output.append(UInt8(length))
            } else {
                // RFC 6716 section 3.2.1: byte 0 is 252...255, byte 1 carries the
                // remaining length in units of four bytes: length = byte0 + byte1 * 4.
                let extra = min(length, 1_275) - 252
                output.append(UInt8(252 + (extra & 0x03)))
                output.append(UInt8(extra >> 2))
            }
        }
        for frame in frames {
            output.append(frame)
        }
        return output
    }
}

/// Encodes decoded PCM `AudioChunk`s (non-interleaved Float32) into RTP-ready Opus or AAC-ELD
/// frames, or raw AAC-LC access units for classic HomeKit Secure Video recording, using
/// AudioToolbox's `AudioConverter`.
///
/// AudioToolbox resamples from the chunk's sample rate and channel layout to the configured codec
/// format in the same conversion, so 16 kHz, 24 kHz or 48 kHz camera audio (mono or stereo) can be
/// fed directly. Output packets are variable length. Codec priming/delay is handled inside the
/// converter: the first packet(s) carry encoder lookahead and `flush()` emits the remaining
/// delayed packet(s) at the end of a stream, so N frames of input yield N (+1 priming) packets.
///
/// Packet layout:
/// - Opus: frames of the configured packet time (10/20/40/60 ms, i.e. 160/320/640/960 samples at
///   16 kHz); one Opus packet per frame, no length prefix. No AudioSpecificConfig is needed
///   in-band or out-of-band for RTP (OpusHead is a container concept). `magicCookie` holds
///   AudioToolbox's 28-byte Opus configuration for decoder verification.
/// - AAC-ELD: 480-sample ER AAC-ELD frames (30 ms @ 16 kHz, 20 ms @ 24 kHz); one raw access unit
///   per frame without ADTS. Use `HAPAudioFrame.rtpPayload` for the RFC 3640 AAC-hbr framing.
///   `audioSpecificConfig` provides the 3-byte MPEG-4 AudioSpecificConfig out-of-band (e.g. SDP
///   `config=`), while `magicCookie` holds AudioToolbox's decoder cookie.
/// - AAC-LC: 1024-sample MPEG-4 AAC-LC frames; one raw access unit per frame without ADTS.
///   `audioSpecificConfig` provides the 2-byte MPEG-4 AudioSpecificConfig (object type 2).
///
/// The class is thread-safe (`@unchecked Sendable` with an internal lock); `encode`, `flush` and
/// `reset` may be called from any thread, but calls are serialized.
public final class HAPAudioEncoder: @unchecked Sendable {
    public let configuration: HAPAudioEncoderConfiguration
    /// Opaque AudioToolbox codec configuration (`kAudioConverterCompressionMagicCookie`) captured
    /// from the encoder. For AAC-ELD this is the cookie an AudioToolbox decoder needs via
    /// `kAudioConverterDecompressionMagicCookie`; for Opus it is CoreAudio's 28-byte Opus config
    /// (not an RFC 7845 OpusHead). Not transmitted in RTP.
    public let magicCookie: Data
    /// MPEG-4 AudioSpecificConfig:
    /// - AAC-ELD: 3 bytes (audio object type 39 = ER AAC-ELD, sampling-frequency index,
    ///   channel configuration, frameLengthFlag 0 = 480 samples).
    /// - AAC-LC: 2 bytes (audio object type 2, sampling-frequency index, channel configuration,
    ///   GASpecificConfig flags 0), matching `AACAudioConfiguration.resolvedAudioSpecificConfig`.
    /// - Opus: nil.
    /// Out-of-band only; never inside the RTP payload.
    public let audioSpecificConfig: Data?

    public var codec: HAPAudioCodec { configuration.codec }
    /// Codec sample rate in Hz.
    public var sampleRate: Int { configuration.sampleRate }
    /// Encoded channel count.
    public var channels: Int { configuration.channels }
    /// PCM samples per channel in each encoded packet.
    public var frameSampleCount: Int { configuration.frameSampleCount }
    /// Packet duration in seconds (packet time).
    public var frameDuration: TimeInterval { configuration.frameDuration }
    /// RTP timestamp step per packet (960 for Opus 20 ms on the 48 kHz RTP clock, 480 for AAC-ELD).
    public var rtpTimestampIncrement: Int {
        if configuration.codec == .opus {
            return configuration.frameSampleCount * 48_000 / max(1, configuration.sampleRate)
        }
        return configuration.codec.rtpTimestampIncrement(forSampleRate: configuration.sampleRate)
    }

    private let lock = NSLock()
    private var converter: AudioConverterRef?
    private var inputSampleRate: Double = 0
    private var inputChannels: Int = 0
    /// Pending PCM in the converter's input format (non-interleaved, one array per channel).
    private var pending: [[Float]] = []
    /// Frames already consumed by the converter from the front of `pending`.
    private var pendingOffset = 0
    /// Reusable per-channel scratch buffers handed to the input callback.
    private var scratch: [UnsafeMutablePointer<Float>] = []
    private var scratchCapacity = 0
    /// Reused packet output buffer for AudioConverterFillComplexBuffer (guarded by `lock`).
    private var outputBuffer = [UInt8](repeating: 0, count: 4_096)
    private var timelineStart: CMTime?
    private var framesEmitted = 0
    private var hasSuppliedInput = false
    /// True only while draining at end-of-stream so the input callback signals EOF (zero padding)
    /// instead of "need more input".
    private var isFlushing = false

    // MARK: Init

    public init?(configuration: HAPAudioEncoderConfiguration) {
        guard configuration.isValid,
              let created = try? Self.makeConverter(
                  configuration: configuration,
                  inputSampleRate: Double(configuration.sampleRate),
                  inputChannels: configuration.channels
              ) else {
            return nil
        }
        self.configuration = configuration
        self.magicCookie = Self.magicCookie(from: created)
        switch configuration.codec {
        case .opus:
            self.audioSpecificConfig = nil
        case .aacELD:
            self.audioSpecificConfig = Self.aacEldAudioSpecificConfig(
                sampleRate: configuration.sampleRate,
                channels: configuration.channels
            )
        case .aacLC:
            self.audioSpecificConfig = Self.aacLCAudioSpecificConfig(
                sampleRate: configuration.sampleRate,
                channels: configuration.channels
            )
        }
        self.converter = created
        self.inputSampleRate = Double(configuration.sampleRate)
        self.inputChannels = configuration.channels
    }

    public convenience init?(
        codec: HAPAudioCodec = .opus,
        sampleRate: Int = 24_000,
        channels: Int = 1,
        bitrate: Int = 0
    ) {
        self.init(configuration: HAPAudioEncoderConfiguration(
            codec: codec,
            sampleRate: sampleRate,
            channels: channels,
            bitrate: bitrate
        ))
    }

    deinit {
        if let converter {
            AudioConverterDispose(converter)
        }
        scratch.forEach { $0.deallocate() }
    }

    // MARK: Capabilities

    /// Whether AudioToolbox on this Mac can create an encoder for `codec` with the given format.
    public static func isCodecAvailable(_ codec: HAPAudioCodec, sampleRate: Int = 24_000, channels: Int = 1) -> Bool {
        let configuration = HAPAudioEncoderConfiguration(codec: codec, sampleRate: sampleRate, channels: channels)
        guard configuration.isValid,
              let created = try? makeConverter(
                  configuration: configuration,
                  inputSampleRate: Double(configuration.sampleRate),
                  inputChannels: configuration.channels
              ) else {
            return false
        }
        AudioConverterDispose(created)
        return true
    }

    /// Codecs whose native encoder AudioToolbox provides (typically both `.opus` and `.aacELD`).
    public static func availableCodecs() -> [HAPAudioCodec] {
        HAPAudioCodec.allCases.filter { isCodecAvailable($0) }
    }

    // MARK: Encoding

    /// Encodes a decoded PCM chunk. Returns zero or more complete encoded frames (a chunk of one
    /// packet time can produce one frame once the converter has enough input; larger chunks may
    /// emit several frames).
    ///
    /// - Parameters:
    ///   - chunk: Non-interleaved Float32 PCM. Its sample rate and channel count may differ from
    ///     the codec configuration; AudioToolbox resamples and mixes as needed. A change of input
    ///     format resets the encoder state.
    ///   - timestamp: Presentation timestamp of the chunk's first sample. The first valid
    ///     timestamp anchors all emitted frame timestamps, which then advance by `frameDuration`.
    public func encode(_ chunk: AudioChunk, timestamp: CMTime? = nil) throws -> [HAPAudioFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard !chunk.isEmpty, chunk.channelCount > 0, chunk.sampleRate > 0 else { return [] }

        let channels = chunk.channelCount
        var frames = chunk.frameCount
        for channel in chunk.channels {
            frames = min(frames, channel.count / MemoryLayout<Float>.size)
        }
        guard frames > 0 else { return [] }

        try prepareInputLocked(sampleRate: chunk.sampleRate, channels: channels)
        appendLocked(chunk, frames: frames, channels: channels)
        hasSuppliedInput = true
        if timelineStart == nil, let timestamp, timestamp.isValid {
            timelineStart = timestamp
        }
        do {
            return try drainLocked(flush: false)
        } catch {
            // Drop any partially consumed PCM/codec state so the next call starts cleanly.
            resetLocked()
            throw error
        }
    }

    /// Finishes the current stream: encodes any buffered PCM (the converter zero-pads the final
    /// partial frame at end-of-stream) and returns the remaining delayed packet(s). The encoder is
    /// reset afterwards and can be reused; `flush()` on a freshly created or already flushed
    /// encoder returns no frames.
    public func flush() throws -> [HAPAudioFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard converter != nil, hasSuppliedInput else {
            resetLocked()
            return []
        }
        do {
            let frames = try drainLocked(flush: true)
            resetLocked()
            return frames
        } catch {
            resetLocked()
            throw error
        }
    }

    /// Discards buffered PCM and codec state (e.g. after a stream discontinuity or before reusing
    /// the encoder for a new session). The next `encode` call re-anchors timestamps.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    // MARK: Converter setup

    private static func makeConverter(
        configuration: HAPAudioEncoderConfiguration,
        inputSampleRate: Double,
        inputChannels: Int
    ) throws -> AudioConverterRef {
        let floatSize = UInt32(MemoryLayout<Float>.size)
        var input = AudioStreamBasicDescription(
            mSampleRate: inputSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: floatSize,
            mFramesPerPacket: 1,
            mBytesPerFrame: floatSize,
            mChannelsPerFrame: UInt32(inputChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(configuration.sampleRate),
            mFormatID: configuration.codec.formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(configuration.frameSampleCount),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(configuration.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var created: AudioConverterRef?
        let status = AudioConverterNew(&input, &output, &created)
        guard status == noErr, let created else {
            throw HAPAudioEncoderError.converterCreationFailed(status)
        }
        // Best-effort average bitrate. AudioToolbox rejects bitrates outside the encoder's
        // supported range for a given sample rate / channel count (e.g. AAC-LC at 16 kHz mono
        // rejects 64 kbps, 8 kHz mono rejects 32 kbps), so step down by halving until accepted.
        // If nothing is accepted the codec default bitrate remains.
        var bitrate = UInt32(clamping: max(configuration.resolvedBitrate, 1))
        while true {
            var candidate = bitrate
            let status = AudioConverterSetProperty(
                created,
                kAudioConverterEncodeBitRate,
                UInt32(MemoryLayout<UInt32>.size),
                &candidate
            )
            if status == noErr || bitrate <= 8_000 {
                break
            }
            bitrate /= 2
        }
        return created
    }

    private static func magicCookie(from converter: AudioConverterRef) -> Data {
        var size: UInt32 = 0
        guard AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &size, nil) == noErr,
              size > 0 else {
            return Data()
        }
        var cookie = Data(count: Int(size))
        let status = cookie.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &size, base)
        }
        guard status == noErr, size > 0 else { return Data() }
        return Data(cookie.prefix(Int(size)))
    }

    /// MPEG-4 AudioSpecificConfig for ER AAC-ELD (object type 39, 480-sample frames):
    /// 5-bit escape 31 + 6-bit (39 - 32) = 7, 4-bit samplingFrequencyIndex (6 = 24 kHz,
    /// 8 = 16 kHz), 4-bit channelConfiguration (1 or 2), frameLengthFlag 0 (480),
    /// dependsOnCoreCoder 0, extensionFlag 0 -> 22 bits, padded to 3 bytes.
    private static func aacEldAudioSpecificConfig(sampleRate: Int, channels: Int) -> Data? {
        let frequencyIndex: UInt32
        switch sampleRate {
        case 16_000: frequencyIndex = 8
        case 24_000: frequencyIndex = 6
        default: return nil
        }
        guard channels == 1 || channels == 2 else { return nil }
        var bits: UInt32 = 31
        bits = (bits << 6) | 7
        bits = (bits << 4) | frequencyIndex
        bits = (bits << 4) | UInt32(channels)
        bits = bits << 3
        bits = bits << 2
        return Data([
            UInt8((bits >> 16) & 0xFF),
            UInt8((bits >> 8) & 0xFF),
            UInt8(bits & 0xFF),
        ])
    }

    /// MPEG-4 AudioSpecificConfig for AAC-LC (audio object type 2):
    /// 5-bit audioObjectType (2), 4-bit samplingFrequencyIndex, 4-bit channelConfiguration,
    /// GASpecificConfig frameLengthFlag 0 (1024 samples), dependsOnCoreCoder 0, extensionFlag 0
    /// -> 16 bits = 2 bytes.
    private static func aacLCAudioSpecificConfig(sampleRate: Int, channels: Int) -> Data? {
        let frequencyIndex: UInt16
        switch sampleRate {
        case 48_000: frequencyIndex = 3
        case 44_100: frequencyIndex = 4
        case 32_000: frequencyIndex = 5
        case 24_000: frequencyIndex = 6
        case 16_000: frequencyIndex = 8
        case 8_000: frequencyIndex = 11
        default: return nil
        }
        guard channels == 1 || channels == 2 else { return nil }
        let value = UInt16((2 << 11) | (Int(frequencyIndex) << 7) | (channels << 3))
        return Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    private func prepareInputLocked(sampleRate: Double, channels: Int) throws {
        if converter != nil, inputSampleRate == sampleRate, inputChannels == channels {
            return
        }
        disposeConverterLocked()
        converter = try Self.makeConverter(
            configuration: configuration,
            inputSampleRate: sampleRate,
            inputChannels: channels
        )
        inputSampleRate = sampleRate
        inputChannels = channels
        pending = Array(repeating: [Float](), count: channels)
        pendingOffset = 0
        timelineStart = nil
        framesEmitted = 0
        hasSuppliedInput = false
    }

    private func disposeConverterLocked() {
        if let converter {
            AudioConverterDispose(converter)
        }
        converter = nil
        inputSampleRate = 0
        inputChannels = 0
    }

    private func resetLocked() {
        disposeConverterLocked()
        pending = []
        pendingOffset = 0
        timelineStart = nil
        framesEmitted = 0
        hasSuppliedInput = false
        isFlushing = false
    }

    // MARK: PCM buffering

    private var pendingFrameCount: Int {
        let total = pending.first?.count ?? 0
        return max(0, total - pendingOffset)
    }

    private func appendLocked(_ chunk: AudioChunk, frames: Int, channels: Int) {
        if pending.count != channels {
            pending = Array(repeating: [Float](), count: channels)
            pendingOffset = 0
        }
        // Drop a large consumed prefix so the arrays stay bounded for long-running streams.
        let shouldCompact = pendingFrameCount == 0 || pendingOffset >= 8_192
        if pendingOffset > 0, shouldCompact {
            for channel in pending.indices {
                pending[channel].removeFirst(pendingOffset)
            }
            pendingOffset = 0
        }
        let byteCount = frames * MemoryLayout<Float>.size
        for channel in 0..<channels {
            guard chunk.channels[channel].count >= byteCount else { continue }
            let start = pending[channel].count
            pending[channel].append(contentsOf: repeatElement(Float(0), count: frames))
            chunk.channels[channel].withUnsafeBytes { raw in
                guard let source = raw.baseAddress else { return }
                pending[channel].withUnsafeMutableBufferPointer { destination in
                    guard let base = destination.baseAddress else { return }
                    memcpy(base + start, source, byteCount)
                }
            }
        }
    }

    private func ensureScratchLocked(frames: Int, channels: Int) {
        if scratch.count != channels || scratchCapacity < frames {
            scratch.forEach { $0.deallocate() }
            let capacity = max(frames, 2_048)
            scratch = (0..<channels).map { _ in
                UnsafeMutablePointer<Float>.allocate(capacity: capacity)
            }
            scratchCapacity = capacity
        }
    }

    // MARK: Converter draining

    /// Sentinel returned from the input callback when no PCM is pending but the stream is not
    /// being flushed. Returning `noErr` with zero packets instead would put AudioConverter into
    /// end-of-stream (zero padding) mode, after which it stops accepting new input.
    private static let needMoreInputStatus: OSStatus = -12345

    fileprivate func provideInput(
        ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
        ioData: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let requested = Int(ioNumberDataPackets.pointee)
        let available = pendingFrameCount
        guard requested > 0, available > 0 else {
            ioNumberDataPackets.pointee = 0
            return isFlushing ? noErr : Self.needMoreInputStatus
        }
        let count = min(requested, available)
        let channels = pending.count
        ensureScratchLocked(frames: count, channels: channels)
        for channel in 0..<channels {
            pending[channel].withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                scratch[channel].update(from: base + pendingOffset, count: count)
            }
        }
        ioData.pointee.mNumberBuffers = UInt32(channels)
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        for channel in 0..<channels {
            buffers[channel].mNumberChannels = 1
            buffers[channel].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            buffers[channel].mData = UnsafeMutableRawPointer(scratch[channel])
        }
        ioNumberDataPackets.pointee = UInt32(count)
        pendingOffset += count
        if pendingOffset >= (pending.first?.count ?? 0) {
            for channel in pending.indices {
                pending[channel].removeAll(keepingCapacity: true)
            }
            pendingOffset = 0
        }
        return noErr
    }

    private func drainLocked(flush: Bool) throws -> [HAPAudioFrame] {
        guard let converter else { return [] }
        isFlushing = flush
        defer { isFlushing = false }

        var frames: [HAPAudioFrame] = []
        // 4 KiB is comfortably above the largest 60 ms Opus / 480-sample AAC-ELD packet at the
        // bitrates used for HomeKit audio (tens of kbps).
        let outputCapacity = 4_096

        while true {
            var ioPackets: UInt32 = 1
            let (status, packets, byteCount) = outputBuffer.withUnsafeMutableBytes { raw -> (OSStatus, UInt32, Int) in
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress
                    )
                )
                let status = AudioConverterFillComplexBuffer(
                    converter,
                    hapAudioEncoderInputProc,
                    Unmanaged.passUnretained(self).toOpaque(),
                    &ioPackets,
                    &bufferList,
                    nil
                )
                return (status, ioPackets, Int(bufferList.mBuffers.mDataByteSize))
            }

            if status == Self.needMoreInputStatus {
                // The converter wants more PCM than is buffered; no packet was produced.
                break
            }
            guard status == noErr else {
                throw HAPAudioEncoderError.encodingFailed(status)
            }
            guard packets > 0, byteCount > 0 else {
                // Flush complete (or nothing more can be produced from the current PCM).
                break
            }
            guard byteCount <= outputCapacity else {
                throw HAPAudioEncoderError.encodingFailed(-1)
            }
            let data = outputBuffer.withUnsafeBytes { raw -> Data in
                guard let base = raw.baseAddress else { return Data() }
                return Data(bytes: base, count: byteCount)
            }
            frames.append(makeFrameLocked(data: data))
        }
        return frames
    }

    private func makeFrameLocked(data: Data) -> HAPAudioFrame {
        let timestamp: CMTime?
        if let timelineStart {
            let offset = CMTime(
                value: CMTimeValue(framesEmitted) * CMTimeValue(configuration.frameSampleCount),
                timescale: CMTimeScale(configuration.sampleRate)
            )
            timestamp = CMTimeAdd(timelineStart, offset)
        } else {
            timestamp = nil
        }
        framesEmitted += 1
        return HAPAudioFrame(
            data: data,
            timestamp: timestamp,
            frameCount: configuration.frameSampleCount,
            sampleRate: configuration.sampleRate,
            codec: configuration.codec
        )
    }
}

/// C input callback for `AudioConverterFillComplexBuffer`; forwards to the encoder instance
/// passed as `inUserData`. `AudioConverterFillComplexBuffer` invokes it synchronously while the
/// encoder lock is held, so the unretained reference is valid for the call.
private func hapAudioEncoderInputProc(
    _ converter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else { return noErr }
    let encoder = Unmanaged<HAPAudioEncoder>.fromOpaque(inUserData).takeUnretainedValue()
    return encoder.provideInput(ioNumberDataPackets: ioNumberDataPackets, ioData: ioData)
}
