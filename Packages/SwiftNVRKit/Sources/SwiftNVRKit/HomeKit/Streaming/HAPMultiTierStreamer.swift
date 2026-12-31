import CoreMedia
import CoreVideo
import Foundation

// MARK: - Configuration and statistics

/// Configuration for one multi-tier RTP streaming session (service `00008031`).
public struct HAPMultiTierStreamerConfiguration: Sendable, Equatable {
    public var videoTier: HKSV1799VideoStreamTier
    public var audioTier: HKSV1799AudioStreamTier?
    /// Codec of every video tier for this camera (all tiers share one codec).
    public var codec: HKSV1799VideoCodec
    /// Native capture size used to decide native pass-through.
    public var nativeWidth: Int
    public var nativeHeight: Int
    public var nativeCodec: HKSV1799VideoCodec
    public var videoSSRC: UInt32
    public var audioSSRC: UInt32
    public var videoMaximumPacketSize: Int
    public var closeTransportOnStop: Bool
    /// Interval between RTCP Sender Reports.
    public var rtcpInterval: TimeInterval

    public init(
        videoTier: HKSV1799VideoStreamTier,
        audioTier: HKSV1799AudioStreamTier? = nil,
        codec: HKSV1799VideoCodec,
        nativeWidth: Int,
        nativeHeight: Int,
        nativeCodec: HKSV1799VideoCodec,
        videoSSRC: UInt32,
        audioSSRC: UInt32,
        videoMaximumPacketSize: Int = 1200,
        closeTransportOnStop: Bool = true,
        rtcpInterval: TimeInterval = 1.0
    ) {
        self.videoTier = videoTier
        self.audioTier = audioTier
        self.codec = codec
        self.nativeWidth = nativeWidth
        self.nativeHeight = nativeHeight
        self.nativeCodec = nativeCodec
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
        self.videoMaximumPacketSize = videoMaximumPacketSize
        self.closeTransportOnStop = closeTransportOnStop
        self.rtcpInterval = rtcpInterval
    }

    /// Native pass-through when the tier resolution equals the native size and the
    /// tier codec matches the native capture codec.
    public var isPassThrough: Bool {
        videoTier.width == nativeWidth && videoTier.height == nativeHeight && codec == nativeCodec
    }
}

/// Counters describing what a multi-tier streamer has sent so far.
public struct HAPMultiTierStreamerStatistics: Sendable, Equatable {
    public var videoAccessUnitsSent: Int = 0
    public var videoKeyframesSent: Int = 0
    public var videoPacketsSent: Int = 0
    public var audioFramesSent: Int = 0
    public var audioPacketsSent: Int = 0
    public var bytesSent: Int = 0
    public var droppedSamples: Int = 0
    public var protectionFailures: Int = 0
    public var rtcpDatagramsReceived: Int = 0
    public var rtcpDatagramsRejected: Int = 0
    public var lastVideoRTPTimestamp: UInt32?
    public var lastAudioRTPTimestamp: UInt32?

    public init() {}
}

// MARK: - Transcoder

/// Real-time transcoder for non-native multi-tier tiers, mirroring
/// `HAPLegacyVideoTranscoder`: decoded camera frames are scaled with
/// `HKSVFrameScaler` and encoded with `H264Encoder` or `HEVCEncoder` at the tier
/// resolution, frame rate and target bitrate. Frames are processed in order on a
/// dedicated serial queue with a bounded pending queue.
public final class HAPMultiTierTranscoder: @unchecked Sendable {
    public private(set) var codec: HKSV1799VideoCodec

    private let queue = DispatchQueue(label: "com.swiftnvr.hap-multitier-transcode", qos: .userInitiated)
    private let lock = NSLock()
    private var scaler: HKSVFrameScaler?
    private var encoder: Encoder
    private var width: Int
    private var height: Int
    private var framesPerSecond: Double
    private var pending: [PendingFrame] = []
    private var scheduled = false
    private var stopped = false
    private var lastVideoPTS: CMTime?
    private var lastKeyFramePTS: CMTime?
    private var hasRequestedInitialKeyFrame = false
    private let maximumPendingFrames = 12

    private enum Encoder {
        case h264(H264Encoder)
        case hevc(HEVCEncoder)
    }

    private struct PendingFrame {
        let pixelBuffer: CVPixelBuffer
        let timestamp: CMTime
    }

    public init(width: Int, height: Int, framesPerSecond: Double, averageBitRate: Int, codec: HKSV1799VideoCodec) throws {
        self.codec = codec
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.scaler = try? HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: width, height: height, mode: .letterbox))
        self.encoder = try Self.makeEncoder(codec: codec, width: width, height: height, framesPerSecond: framesPerSecond, averageBitRate: averageBitRate)
    }

    private static func makeEncoder(codec: HKSV1799VideoCodec, width: Int, height: Int, framesPerSecond: Double, averageBitRate: Int) throws -> Encoder {
        switch codec {
        case .h264:
            return .h264(try H264Encoder(configuration: H264EncoderConfiguration(
                width: width, height: height, framesPerSecond: framesPerSecond, averageBitRate: averageBitRate,
                keyFrameIntervalDuration: 4.0, profile: .high, preferHardwareAcceleration: true,
                requireHardwareAcceleration: false, prependParameterSetsToKeyFrames: true,
                prioritizeEncodingSpeedOverQuality: true
            )))
        case .h265:
            return .hevc(try HEVCEncoder(configuration: HEVCEncoderConfiguration(
                width: width, height: height, framesPerSecond: framesPerSecond, averageBitRate: averageBitRate,
                keyFrameIntervalDuration: 4.0, profile: .main, preferHardwareAcceleration: true,
                requireHardwareAcceleration: false, prependParameterSetsToKeyFrames: true,
                prioritizeEncodingSpeedOverQuality: true
            )))
        case .unknownValue:
            throw HAPMultiTierStreamerError.unsupportedCodec(codec.rawValue)
        }
    }

    public func requestKeyFrame() {
        lock.lock()
        switch encoder {
        case .h264(let encoder): encoder.forceKeyFrame()
        case .hevc(let encoder): encoder.forceKeyFrame()
        }
        lock.unlock()
    }

    /// Applies a new tier in place. Same codec and size: bitrate only (plus a keyframe
    /// request). Different size or codec: the encoder/scaler are replaced on the queue.
    public func reconfigure(width: Int, height: Int, framesPerSecond: Double, averageBitRate: Int, codec: HKSV1799VideoCodec) {
        queue.async { [weak self] in
            guard let self else { return }
            lock.lock()
            guard !stopped else {
                lock.unlock()
                return
            }
            let oldEncoder = encoder
            let sameTarget = codec == self.codec && width == self.width && height == self.height
            lock.unlock()
            if sameTarget {
                switch oldEncoder {
                case .h264(let encoder): _ = encoder.setAverageBitRate(averageBitRate); encoder.forceKeyFrame()
                case .hevc(let encoder): _ = encoder.setAverageBitRate(averageBitRate); encoder.forceKeyFrame()
                }
                return
            }
            switch oldEncoder {
            case .h264(let encoder): encoder.invalidate()
            case .hevc(let encoder): encoder.invalidate()
            }
            guard let newEncoder = try? Self.makeEncoder(codec: codec, width: width, height: height, framesPerSecond: framesPerSecond, averageBitRate: averageBitRate),
                  let newScaler = try? HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(width: width, height: height, mode: .letterbox)) else { return }
            lock.lock()
            guard !stopped else {
                lock.unlock()
                switch newEncoder {
                case .h264(let encoder): encoder.invalidate()
                case .hevc(let encoder): encoder.invalidate()
                }
                return
            }
            self.codec = codec
            self.width = width
            self.height = height
            self.framesPerSecond = framesPerSecond
            self.encoder = newEncoder
            self.scaler = newScaler
            self.lastVideoPTS = nil
            self.lastKeyFramePTS = nil
            self.hasRequestedInitialKeyFrame = false
            self.pending.removeAll()
            lock.unlock()
        }
    }

    /// Enqueues one decoded camera frame. `output` is called on the serial queue with
    /// each encoded access unit in presentation order.
    public func enqueue(pixelBuffer: CVPixelBuffer, timestamp: CMTime, output: @escaping @Sendable ([Data], CMTime, Bool) -> Void) {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        if pending.count >= maximumPendingFrames { pending.removeFirst() }
        pending.append(PendingFrame(pixelBuffer: pixelBuffer, timestamp: timestamp))
        let shouldSchedule = !scheduled
        if shouldSchedule { scheduled = true }
        lock.unlock()
        guard shouldSchedule else { return }
        queue.async { [weak self] in self?.drain(output: output) }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            lock.lock()
            let wasStopped = stopped
            stopped = true
            pending.removeAll()
            let encoder = self.encoder
            lock.unlock()
            guard !wasStopped else { return }
            switch encoder {
            case .h264(let encoder): encoder.invalidate()
            case .hevc(let encoder): encoder.invalidate()
            }
        }
    }

    private func drain(output: @escaping @Sendable ([Data], CMTime, Bool) -> Void) {
        while true {
            lock.lock()
            if stopped || pending.isEmpty {
                scheduled = false
                lock.unlock()
                return
            }
            let item = pending.removeFirst()
            lock.unlock()
            process(item: item, output: output)
        }
    }

    private func process(item: PendingFrame, output: @escaping @Sendable ([Data], CMTime, Bool) -> Void) {
        let timestamp = item.timestamp
        guard timestamp.isValid, timestamp.isNumeric else { return }
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        if let last = lastVideoPTS, CMTimeCompare(timestamp, last) <= 0 {
            // Duplicate or rewound timestamp: drop (encoder sessions reset on restart
            // via the transcoder being recreated on reconfigure).
            lock.unlock()
            return
        }
        let currentEncoder = encoder
        let currentScaler = scaler
        let currentWidth = width
        let currentHeight = height
        var forceKeyFrame = false
        if !hasRequestedInitialKeyFrame {
            hasRequestedInitialKeyFrame = true
            forceKeyFrame = true
        } else if let lastKey = lastKeyFramePTS, CMTimeGetSeconds(CMTimeSubtract(timestamp, lastKey)) >= 3.95 {
            forceKeyFrame = true
        }
        lock.unlock()

        let prepared: CVPixelBuffer
        if CVPixelBufferGetWidth(item.pixelBuffer) == currentWidth, CVPixelBufferGetHeight(item.pixelBuffer) == currentHeight {
            prepared = item.pixelBuffer
        } else if let currentScaler, let scaled = try? currentScaler.scale(item.pixelBuffer) {
            prepared = scaled
        } else {
            return
        }
        let encoded: [(nalUnits: [Data], timestamp: CMTime, isKeyframe: Bool)]
        do {
            switch currentEncoder {
            case .h264(let encoder):
                encoded = try encoder.encode(prepared, presentationTimestamp: timestamp, forceKeyFrame: forceKeyFrame)
                    .map { (nalUnits: $0.nalUnits, timestamp: $0.presentationTimestamp, isKeyframe: $0.isSyncSample) }
            case .hevc(let encoder):
                encoded = try encoder.encode(prepared, presentationTimestamp: timestamp, forceKeyFrame: forceKeyFrame)
                    .map { (nalUnits: $0.nalUnits, timestamp: $0.presentationTimestamp, isKeyframe: $0.isSyncSample) }
            }
        } catch {
            return
        }
        lock.lock()
        for frame in encoded where frame.isKeyframe { lastKeyFramePTS = frame.timestamp }
        if let last = encoded.last { lastVideoPTS = last.timestamp }
        lock.unlock()
        for frame in encoded {
            output(frame.nalUnits, frame.timestamp, frame.isKeyframe)
        }
    }
}

public enum HAPMultiTierStreamerError: Error, Sendable, Equatable {
    case unsupportedCodec(UInt8)
}

// MARK: - Streamer

/// Multi-tier RTP streaming engine for one `00008031` session.
///
/// Video is packetized with `HAPH264RTPPacketizer` or `HAPHEVCRTPPacketizer` (payload
/// type 99), audio with `HAPOpusRTPPacketizer` (payload type 110, 48 kHz RTP clock,
/// 20 ms packets), both protected with `HAPSRTPContext` (AES_CM_128_HMAC_SHA1_80) and
/// sent over the session's bound UDP transport. Native tiers pass the camera's encoded
/// access units through unchanged; other tiers are transcoded from decoded frames.
///
/// Deltas are dropped until the first keyframe of the session, parameter sets are
/// cached from earlier access units and prepended to keyframes that lack them, and
/// RTCP Sender Reports are sent on the first packet and then once per second.
/// `reconfigure` preserves SSRCs, packetizer sequence numbers and SRTP state; `stop`
/// tears the transport down.
public actor HAPMultiTierStreamer {
    public nonisolated let videoSSRC: UInt32
    public nonisolated let audioSSRC: UInt32

    private var configuration: HAPMultiTierStreamerConfiguration
    private let transport: any HAPRTPDatagramTransport
    private var videoPacketizer: VideoPacketizer
    private var audioPacketizer: HAPOpusRTPPacketizer
    private var videoSRTP: HAPSRTPContext
    private var audioSRTP: HAPSRTPContext
    private var controllerVideoSRTP: HAPSRTPContext?
    private var controllerAudioSRTP: HAPSRTPContext?
    private var audioEncoder: HAPAudioEncoder?
    private var transcoder: HAPMultiTierTranscoder?
    private var stopped = false
    private var hasSentKeyframe = false
    private var hasSentAudio = false
    private var cachedParameterSets: [Data] = []
    private var statistics = HAPMultiTierStreamerStatistics()
    private let videoTimestampBase: UInt32
    private var lastVideoTimestamp: UInt32?

    private enum VideoPacketizer {
        case h264(HAPH264RTPPacketizer)
        case hevc(HAPHEVCRTPPacketizer)

        mutating func packetize(nalUnits: [Data], timestamp: UInt32) -> [Data] {
            switch self {
            case .h264(var packetizer):
                let packets = packetizer.packetize(nalUnits: nalUnits, timestamp: timestamp, marker: true)
                self = .h264(packetizer)
                return packets
            case .hevc(var packetizer):
                let packets = packetizer.packetize(nalUnits: nalUnits, timestamp: timestamp)
                self = .hevc(packetizer)
                return packets
            }
        }
    }

    private struct SenderReportState {
        var packetCount: UInt32 = 0
        var octetCount: UInt32 = 0
        var lastRTPTimestamp: UInt32 = 0
        var lastNTPSeconds: UInt32 = 0
        var lastNTPFraction: UInt32 = 0
        var hasSentPackets = false
        var lastReportTime: TimeInterval = 0
    }
    private var videoReportState = SenderReportState()
    private var audioReportState = SenderReportState()

    public init(
        configuration: HAPMultiTierStreamerConfiguration,
        videoSRTPKeys: HAPSRTPKeys,
        audioSRTPKeys: HAPSRTPKeys,
        transport: any HAPRTPDatagramTransport,
        controllerVideoSRTPKeys: HAPSRTPKeys? = nil,
        controllerAudioSRTPKeys: HAPSRTPKeys? = nil
    ) {
        self.configuration = configuration
        self.transport = transport
        self.videoSSRC = configuration.videoSSRC
        self.audioSSRC = configuration.audioSSRC
        self.videoTimestampBase = HAPRTPRandom.uint32()
        switch configuration.codec {
        case .h264:
            self.videoPacketizer = .h264(HAPH264RTPPacketizer(
                ssrc: configuration.videoSSRC,
                payloadType: 99,
                maximumPacketSize: configuration.videoMaximumPacketSize
            ))
        case .h265:
            self.videoPacketizer = .hevc(HAPHEVCRTPPacketizer(
                ssrc: configuration.videoSSRC,
                payloadType: 99,
                maximumPacketSize: configuration.videoMaximumPacketSize
            ))
        case .unknownValue:
            self.videoPacketizer = .h264(HAPH264RTPPacketizer(
                ssrc: configuration.videoSSRC,
                payloadType: 99,
                maximumPacketSize: configuration.videoMaximumPacketSize
            ))
        }
        self.audioPacketizer = HAPOpusRTPPacketizer(
            ssrc: configuration.audioSSRC,
            payloadType: 110,
            defaultFrameDurationMs: 20,
            clockRate: 48_000
        )
        self.videoSRTP = HAPSRTPContext(keys: videoSRTPKeys)
        self.audioSRTP = HAPSRTPContext(keys: audioSRTPKeys)
        self.controllerVideoSRTP = controllerVideoSRTPKeys.map { HAPSRTPContext(keys: $0) }
        self.controllerAudioSRTP = controllerAudioSRTPKeys.map { HAPSRTPContext(keys: $0) }
    }

    public var isStopped: Bool { stopped }
    public var isPassThrough: Bool { configuration.isPassThrough }

    public func currentStatistics() -> HAPMultiTierStreamerStatistics { statistics }

    // MARK: Feeds

    /// Pass-through input: the camera's encoded access units. Ignored when the
    /// active tier is transcoded (decoded frames drive that path instead).
    public func feedVideo(_ frame: EncodedVideoFrame) {
        guard !stopped, configuration.isPassThrough else { return }
        sendEncodedVideo(nalUnits: frame.nalUnits, timestamp: frame.timestamp, isKeyframe: frame.isKeyframe, codec: frame.codec)
    }

    /// Transcode input: one decoded camera frame. Ignored in pass-through mode.
    public func feedDecodedVideo(_ frame: DecodedVideoFrame) {
        guard !stopped, !configuration.isPassThrough else { return }
        if transcoder == nil {
            transcoder = try? HAPMultiTierTranscoder(
                width: Int(configuration.videoTier.width),
                height: Int(configuration.videoTier.height),
                framesPerSecond: Double(max(1, configuration.videoTier.frameRate)),
                averageBitRate: max(1, Int(configuration.videoTier.targetBitrateKbps) * 1000),
                codec: configuration.codec
            )
            guard transcoder != nil else { return }
        }
        let expectedCodec: EncodedVideoFrame.Codec = configuration.codec == .h265 ? .hevc : .h264
        transcoder?.enqueue(pixelBuffer: frame.pixelBuffer, timestamp: frame.timestamp) { [weak self] nalUnits, outputTimestamp, isKeyframe in
            guard let self else { return }
            Task { await self.sendTranscodedVideo(nalUnits: nalUnits, timestamp: outputTimestamp, isKeyframe: isKeyframe, codec: expectedCodec) }
        }
    }

    /// Audio input: decoded PCM tap chunks, encoded to Opus at 24 kHz (the highest
    /// rate `HAPAudioEncoder` supports) and reported on the 48 kHz RTP clock.
    public func feedAudio(_ tap: AudioTapChunk) {
        guard !stopped else { return }
        if audioEncoder == nil {
            audioEncoder = HAPAudioEncoder(configuration: HAPAudioEncoderConfiguration(
                codec: .opus, sampleRate: 24_000, channels: 1, bitrate: 24_000, opusPacketTimeMs: 20
            ))
        }
        guard let audioEncoder, let frames = try? audioEncoder.encode(tap.chunk, timestamp: tap.timestamp) else { return }
        for frame in frames where !frame.data.isEmpty {
            sendAudio(frame.data)
        }
    }

    // MARK: Lifecycle

    /// Reconfigures the session to a new tier in place. SSRCs, packetizer sequence
    /// numbers, timestamp bases and SRTP state are preserved.
    public func reconfigure(videoTier: HKSV1799VideoStreamTier, audioTier: HKSV1799AudioStreamTier?) {
        guard !stopped else { return }
        configuration.videoTier = videoTier
        configuration.audioTier = audioTier
        if configuration.isPassThrough {
            if let transcoder {
                transcoder.stop()
                self.transcoder = nil
            }
            return
        }
        // Transcode tiers: adjust the encoder when one exists; otherwise the
        // transcoder is created lazily on the first decoded frame.
        transcoder?.reconfigure(
            width: Int(videoTier.width), height: Int(videoTier.height),
            framesPerSecond: Double(max(1, videoTier.frameRate)),
            averageBitRate: max(1, Int(videoTier.targetBitrateKbps) * 1000),
            codec: configuration.codec
        )
    }

    /// Stops the session: further samples are dropped and the transport is closed
    /// unless `closeTransportOnStop` is false. Idempotent.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        transcoder?.stop()
        transcoder = nil
        if configuration.closeTransportOnStop {
            transport.close()
        }
    }

    // MARK: Video

    private func sendTranscodedVideo(nalUnits: [Data], timestamp: CMTime, isKeyframe: Bool, codec: EncodedVideoFrame.Codec) {
        sendEncodedVideo(nalUnits: nalUnits, timestamp: timestamp, isKeyframe: isKeyframe, codec: codec)
    }

    private func sendEncodedVideo(nalUnits input: [Data], timestamp: CMTime, isKeyframe: Bool, codec: EncodedVideoFrame.Codec) -> Int {
        guard !stopped else {
            statistics.droppedSamples += 1
            return 0
        }
        var units = input.filter { !$0.isEmpty }
        guard !units.isEmpty else {
            statistics.droppedSamples += 1
            return 0
        }
        let expectedCodec: EncodedVideoFrame.Codec = configuration.codec == .h265 ? .hevc : .h264
        guard codec == expectedCodec else {
            statistics.droppedSamples += 1
            return 0
        }
        let keyframe = isKeyframe || units.contains { EncodedVideoFrame.isKeyframeNal($0, codec: codec) }
        if !hasSentKeyframe && !keyframe {
            statistics.droppedSamples += 1
            return 0
        }
        cacheParameterSets(from: units, codec: codec)
        if keyframe, !units.contains(where: { EncodedVideoFrame.isParameterSet($0, codec: codec) }), cachedParameterSets.count == expectedParameterSetCount(codec) {
            units = cachedParameterSets + units
        }
        let rtpTimestamp = videoRTPTimestamp(for: timestamp)
        let packets = videoPacketizer.packetize(nalUnits: units, timestamp: rtpTimestamp)
        guard !packets.isEmpty else {
            statistics.droppedSamples += 1
            return 0
        }
        var sent = 0
        var payloadBytes = 0
        for packet in packets {
            do {
                let protected = try videoSRTP.protect(packet)
                transport.send(protected, channel: .video)
                sent += 1
                payloadBytes += max(0, packet.count - HAPSRTPContext.rtpHeaderLength)
                statistics.bytesSent += protected.count
            } catch {
                statistics.protectionFailures += 1
            }
        }
        guard sent > 0 else { return 0 }
        hasSentKeyframe = true
        statistics.videoAccessUnitsSent += 1
        if keyframe { statistics.videoKeyframesSent += 1 }
        statistics.videoPacketsSent += sent
        statistics.lastVideoRTPTimestamp = rtpTimestamp
        lastVideoTimestamp = rtpTimestamp
        let now = ProcessInfo.processInfo.systemUptime
        let wasFirst = !videoReportState.hasSentPackets
        videoReportState.packetCount &+= UInt32(sent)
        videoReportState.octetCount &+= UInt32(payloadBytes)
        videoReportState.lastRTPTimestamp = rtpTimestamp
        let ntp = HAPRTCP.ntpTimestamp()
        videoReportState.lastNTPSeconds = ntp.seconds
        videoReportState.lastNTPFraction = ntp.fraction
        videoReportState.hasSentPackets = true
        if wasFirst || now - videoReportState.lastReportTime >= configuration.rtcpInterval {
            sendSenderReport(channel: .video)
        }
        return sent
    }

    private func cacheParameterSets(from units: [Data], codec: EncodedVideoFrame.Codec) {
        for nal in units where EncodedVideoFrame.isParameterSet(nal, codec: codec) {
            let type = EncodedVideoFrame.nalType(of: nal, codec: codec)
            guard let type else { continue }
            if let index = cachedParameterSets.firstIndex(where: { EncodedVideoFrame.nalType(of: $0, codec: codec) == type }) {
                cachedParameterSets[index] = nal
            } else {
                cachedParameterSets.append(nal)
            }
        }
    }

    private func expectedParameterSetCount(_ codec: EncodedVideoFrame.Codec) -> Int {
        codec == .hevc ? 3 : 2
    }

    private func videoRTPTimestamp(for timestamp: CMTime) -> UInt32 {
        guard timestamp.isValid, timestamp.isNumeric else {
            return (lastVideoTimestamp ?? videoTimestampBase) &+ 3_000
        }
        let converted = CMTimeConvertScale(timestamp, timescale: 90_000, method: .roundTowardZero)
        guard converted.isValid, converted.isNumeric else {
            return (lastVideoTimestamp ?? videoTimestampBase) &+ 3_000
        }
        return converted.value <= 0 ? videoTimestampBase : videoTimestampBase &+ UInt32(truncatingIfNeeded: converted.value)
    }

    // MARK: Audio

    private func sendAudio(_ opusFrame: Data) {
        let usedTimestamp = audioPacketizer.nextTimestamp
        let packet = audioPacketizer.packetize(opusFrame, marker: !hasSentAudio)
        let protected: Data
        do {
            protected = try audioSRTP.protect(packet)
        } catch {
            statistics.protectionFailures += 1
            return
        }
        transport.send(protected, channel: .audio)
        hasSentAudio = true
        statistics.audioFramesSent += 1
        statistics.audioPacketsSent += 1
        statistics.bytesSent += protected.count
        statistics.lastAudioRTPTimestamp = usedTimestamp
        let now = ProcessInfo.processInfo.systemUptime
        let wasFirst = !audioReportState.hasSentPackets
        audioReportState.packetCount &+= 1
        audioReportState.octetCount &+= UInt32(opusFrame.count)
        audioReportState.lastRTPTimestamp = statistics.lastAudioRTPTimestamp ?? 0
        let ntp = HAPRTCP.ntpTimestamp()
        audioReportState.lastNTPSeconds = ntp.seconds
        audioReportState.lastNTPFraction = ntp.fraction
        audioReportState.hasSentPackets = true
        if wasFirst || now - audioReportState.lastReportTime >= configuration.rtcpInterval {
            sendSenderReport(channel: .audio)
        }
    }

    // MARK: RTCP

    private func sendSenderReport(channel: HAPRTPChannel) {
        let state = channel == .video ? videoReportState : audioReportState
        guard state.hasSentPackets else { return }
        let report = HAPRTCPSenderReport(
            ssrc: channel == .video ? videoSSRC : audioSSRC,
            ntpSeconds: state.lastNTPSeconds,
            ntpFraction: state.lastNTPFraction,
            rtpTimestamp: state.lastRTPTimestamp,
            packetCount: state.packetCount,
            octetCount: state.octetCount
        )
        do {
            let protected = channel == .video ? try videoSRTP.protectRTCP(HAPRTCP.senderReportData(report)) : try audioSRTP.protectRTCP(HAPRTCP.senderReportData(report))
            transport.send(protected, channel: channel)
            statistics.bytesSent += protected.count
            if channel == .video {
                videoReportState.lastReportTime = ProcessInfo.processInfo.systemUptime
            } else {
                audioReportState.lastReportTime = ProcessInfo.processInfo.systemUptime
            }
        } catch {
            statistics.protectionFailures += 1
        }
    }

    /// Processes one SRTCP datagram received from the controller. PLI/FIR requests a
    /// keyframe from the transcoder (pass-through relies on the camera's own cadence).
    public func handleRTCP(_ datagram: Data, channel: HAPRTPChannel) {
        guard !stopped else { return }
        statistics.rtcpDatagramsReceived += 1
        let plaintext: Data
        do {
            if channel == .video, var context = controllerVideoSRTP, let plain = try? context.unprotectRTCP(datagram) {
                controllerVideoSRTP = context
                plaintext = plain
            } else if channel == .audio, var context = controllerAudioSRTP, let plain = try? context.unprotectRTCP(datagram) {
                controllerAudioSRTP = context
                plaintext = plain
            } else if channel == .video {
                plaintext = try videoSRTP.unprotectRTCP(datagram)
            } else {
                plaintext = try audioSRTP.unprotectRTCP(datagram)
            }
        } catch {
            statistics.rtcpDatagramsRejected += 1
            return
        }
        let expectedSSRC = channel == .video ? videoSSRC : audioSSRC
        for packet in HAPRTCP.parse(plaintext) {
            switch packet {
            case .pictureLossIndication(_, let mediaSSRC) where mediaSSRC == 0 || mediaSSRC == expectedSSRC:
                transcoder?.requestKeyFrame()
            case .fullIntraRequest(_, let targets) where targets.isEmpty || targets.contains(expectedSSRC):
                transcoder?.requestKeyFrame()
            default:
                break
            }
        }
    }
}
