import CoreMedia
import Darwin
import Foundation

// MARK: - Transport

/// The two independent RTP streams of a HomeKit legacy camera session.
public enum HAPRTPChannel: Sendable, Hashable {
    case video
    case audio
}

/// Destination for packetized, SRTP-protected RTP datagrams.
///
/// The transport is synchronous and best-effort, mirroring UDP: it must not block for long, it
/// preserves the order in which ``HAPLegacyStreamer`` submits datagrams, and dropped datagrams
/// (send errors) are not reported. This makes the streamer deterministic inside its actor
/// (no suspension points between packets of one access unit) and lets tests substitute an
/// in-memory recorder for the real UDP socket.
public protocol HAPRTPDatagramTransport: Sendable {
    func send(_ datagram: Data, channel: HAPRTPChannel)
    /// Releases resources. Idempotent. Called by ``HAPLegacyStreamer/stop()``.
    func close()
}

public extension HAPRTPDatagramTransport {
    func close() {}
}

/// Failures while creating the UDP sockets of ``HAPUDPRTPTransport``.
public enum HAPUDPTransportError: Error, Equatable, Sendable {
    /// The address is not a numeric IPv4/IPv6 address of the requested family.
    case invalidAddress(String)
    case socketCreationFailed(Int32)
    case connectFailed(Int32)
}

/// Sends SRTP datagrams to the controller's video and audio RTP ports over connected POSIX UDP
/// sockets (one per stream).
///
/// The controller's address is always the numeric IP received in `SetupEndpoints`. The sockets
/// are connected so the kernel filters datagrams from any other peer; the local port is chosen by
/// the system. Send errors are ignored like any other UDP loss.
public final class HAPUDPRTPTransport: HAPRTPDatagramTransport, @unchecked Sendable {
    // `videoSocket`, `audioSocket` and `closed` are guarded by `lock`; that is the only reason
    // this class is `@unchecked Sendable`.
    private let lock = NSLock()
    private var videoSocket: Int32?
    private var audioSocket: Int32?

    /// Creates connected UDP sockets to `address:videoPort` and `address:audioPort`.
    ///
    /// - Parameters:
    ///   - address: Numeric IPv4 or IPv6 address of the controller (no DNS lookup is performed).
    ///   - videoPort: Controller's video RTP port from `SetupEndpoints`.
    ///   - audioPort: Controller's audio RTP port from `SetupEndpoints`.
    ///   - ipVersion: Address family, matching the controller address TLV.
    public init(address: String, videoPort: UInt16, audioPort: UInt16, ipVersion: HAPLegacyIPVersion = .ipv4) throws {
        let videoFD = try Self.makeConnectedSocket(address: address, port: videoPort, ipVersion: ipVersion)
        do {
            let audioFD = try Self.makeConnectedSocket(address: address, port: audioPort, ipVersion: ipVersion)
            self.videoSocket = videoFD
            self.audioSocket = audioFD
        } catch {
            Darwin.close(videoFD)
            throw error
        }
    }

    deinit {
        close()
    }

    public func send(_ datagram: Data, channel: HAPRTPChannel) {
        lock.lock()
        defer { lock.unlock() }
        let fd = channel == .video ? videoSocket : audioSocket
        guard let fd, fd >= 0, !datagram.isEmpty else { return }
        _ = datagram.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
            while true {
                let sent = Darwin.send(fd, raw.baseAddress, raw.count, 0)
                if sent < 0 && errno == EINTR { continue }
                return sent
            }
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let fd = videoSocket {
            Darwin.close(fd)
            videoSocket = nil
        }
        if let fd = audioSocket {
            Darwin.close(fd)
            audioSocket = nil
        }
    }

    private static func makeConnectedSocket(address: String, port: UInt16, ipVersion: HAPLegacyIPVersion) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = ipVersion == .ipv6 ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var results: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(address, String(port), &hints, &results)
        guard status == 0, let info = results else {
            throw HAPUDPTransportError.invalidAddress(address)
        }
        defer { freeaddrinfo(results) }
        let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard fd >= 0 else { throw HAPUDPTransportError.socketCreationFailed(errno) }
        guard connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw HAPUDPTransportError.connectFailed(code)
        }
        return fd
    }
}

// MARK: - Media samples

/// Cached H.264 parameter sets that can be injected ahead of keyframes missing them.
public struct HAPLegacyH264ParameterSets: Sendable, Equatable {
    public var sps: Data
    public var pps: Data

    public init(sps: Data, pps: Data) {
        self.sps = sps
        self.pps = pps
    }
}

/// One H.264 access unit: NAL units (no Annex B start codes) sharing a presentation timestamp.
public struct HAPLegacyVideoAccessUnit: Sendable, Equatable {
    public var nalUnits: [Data]
    public var timestamp: CMTime
    /// Encoder hint that this access unit is a keyframe. IDR slices (NAL type 5) are also detected
    /// automatically, so `isKeyframe` only needs to be set when the encoder knows better.
    public var isKeyframe: Bool

    public init(nalUnits: [Data], timestamp: CMTime, isKeyframe: Bool = false) {
        self.nalUnits = nalUnits
        self.timestamp = timestamp
        self.isKeyframe = isKeyframe
    }

    /// True when the access unit contains an IDR slice (NAL unit type 5).
    public var containsIDR: Bool { Self.containsIDR(nalUnits) }

    /// True when the NAL units contain both an SPS (type 7) and a PPS (type 8).
    public var containsParameterSets: Bool { Self.containsParameterSets(nalUnits) }

    public static func containsIDR(_ nalUnits: [Data]) -> Bool {
        nalUnits.contains { nal in
            guard let first = nal.first else { return false }
            return (first & 0x1F) == 5
        }
    }

    public static func containsParameterSets(_ nalUnits: [Data]) -> Bool {
        var hasSPS = false
        var hasPPS = false
        for nal in nalUnits {
            guard let first = nal.first else { continue }
            switch first & 0x1F {
            case 7: hasSPS = true
            case 8: hasPPS = true
            default: break
            }
        }
        return hasSPS && hasPPS
    }
}

/// One Opus packet (frame) for the audio RTP stream.
public struct HAPLegacyAudioFrame: Sendable, Equatable {
    public var opusFrame: Data
    /// Optional presentation timestamp; nil uses and advances the streamer's 48 kHz clock.
    public var timestamp: CMTime?

    public init(opusFrame: Data, timestamp: CMTime? = nil) {
        self.opusFrame = opusFrame
        self.timestamp = timestamp
    }
}

/// Input item for ``HAPLegacyStreamer/run(_:)``.
public enum HAPLegacyMediaSample: Sendable, Equatable {
    case video(HAPLegacyVideoAccessUnit)
    case audio(HAPLegacyAudioFrame)
}

// MARK: - Configuration and statistics

/// Configuration for one legacy RTP streaming session.
///
/// The payload types, MTU and SSRCs negotiated with the controller are taken from
/// ``make(selected:setupResponse:parameterSets:)`` or set directly. `nil` SSRC / sequence number
/// / timestamp fields are filled with random values at streamer creation; read them back from
/// ``HAPLegacyStreamer/videoSSRC``, ``HAPLegacyStreamer/audioSSRC`` and the statistics.
public struct HAPLegacyStreamerConfiguration: Sendable, Equatable {
    public var videoPayloadType: UInt8
    public var audioPayloadType: UInt8
    /// Maximum video RTP packet size in bytes including the 12-byte header. Must be 16...65_507.
    /// The HAP default MTU is 1378 bytes for IPv4 and 1228 bytes for IPv6; the streamer defaults
    /// to the more conservative 1200 bytes, and ``make(selected:setupResponse:parameterSets:)``
    /// applies the controller's requested Max MTU when it is in range.
    public var videoMaximumPacketSize: Int
    public var videoSSRC: UInt32?
    public var audioSSRC: UInt32?
    public var initialVideoSequenceNumber: UInt16?
    public var initialAudioSequenceNumber: UInt16?
    /// Random when nil.
    public var initialVideoTimestamp: UInt32?
    /// Random when nil. Also the first timestamp of the streamer's internal audio clock.
    public var initialAudioTimestamp: UInt32?
    /// Fallback Opus frame duration used when the TOC byte does not reveal the packet duration.
    public var opusFrameDurationMs: UInt32
    /// SPS/PPS to inject ahead of keyframes that do not already carry them (HAP requires SPS/PPS
    /// to be sent as STAP-A and to precede every IDR so a controller joining mid-stream decodes).
    public var parameterSets: HAPLegacyH264ParameterSets?
    public var injectParameterSetsOnKeyframe: Bool
    /// RTP ticks (90 kHz) added to the previous video timestamp when a CMTime is invalid.
    public var fallbackVideoFrameDurationTicks: UInt32

    public init(
        videoPayloadType: UInt8 = HAPH264RTPPacketizer.defaultPayloadType,
        audioPayloadType: UInt8 = HAPOpusRTPPacketizer.defaultPayloadType,
        videoMaximumPacketSize: Int = HAPH264RTPPacketizer.defaultMaximumPacketSize,
        videoSSRC: UInt32? = nil,
        audioSSRC: UInt32? = nil,
        initialVideoSequenceNumber: UInt16? = nil,
        initialAudioSequenceNumber: UInt16? = nil,
        initialVideoTimestamp: UInt32? = nil,
        initialAudioTimestamp: UInt32? = nil,
        opusFrameDurationMs: UInt32 = HAPOpusRTPPacketizer.defaultFrameDurationMs,
        parameterSets: HAPLegacyH264ParameterSets? = nil,
        injectParameterSetsOnKeyframe: Bool = true,
        fallbackVideoFrameDurationTicks: UInt32 = 3_000
    ) {
        self.videoPayloadType = videoPayloadType
        self.audioPayloadType = audioPayloadType
        self.videoMaximumPacketSize = videoMaximumPacketSize
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
        self.initialVideoSequenceNumber = initialVideoSequenceNumber
        self.initialAudioSequenceNumber = initialAudioSequenceNumber
        self.initialVideoTimestamp = initialVideoTimestamp
        self.initialAudioTimestamp = initialAudioTimestamp
        self.opusFrameDurationMs = opusFrameDurationMs
        self.parameterSets = parameterSets
        self.injectParameterSetsOnKeyframe = injectParameterSetsOnKeyframe
        self.fallbackVideoFrameDurationTicks = fallbackVideoFrameDurationTicks
    }

    /// Derives a streamer configuration from the controller's `SelectedRTPStreamConfiguration`
    /// and the accessory's earlier `SetupEndpoints` response.
    ///
    /// Payload types, maximum MTU (when the controller requests one), Opus packet time and the
    /// SSRCs announced in the Setup Endpoints response are applied. Sequence numbers and
    /// timestamps stay random.
    public static func make(
        selected: HAPLegacySelectedStreamConfiguration,
        setupResponse: HAPLegacySetupEndpointsResponse,
        parameterSets: HAPLegacyH264ParameterSets? = nil
    ) -> HAPLegacyStreamerConfiguration {
        var config = HAPLegacyStreamerConfiguration(parameterSets: parameterSets)
        if let video = selected.video {
            config.videoPayloadType = video.rtp.payloadType
            if let mtu = video.rtp.maximumMTU, (16...65_507).contains(Int(mtu)) {
                config.videoMaximumPacketSize = Int(mtu)
            }
        }
        if let audio = selected.audio {
            config.audioPayloadType = audio.rtp.payloadType
            if audio.packetTime > 0, audio.packetTime <= 120 {
                config.opusFrameDurationMs = UInt32(audio.packetTime)
            }
        }
        config.videoSSRC = setupResponse.videoSSRC
        config.audioSSRC = setupResponse.audioSSRC
        return config
    }
}

/// Counters describing what a streamer has sent so far.
public struct HAPLegacyStreamerStatistics: Sendable, Equatable {
    public var videoAccessUnitsSent: Int = 0
    public var videoKeyframesSent: Int = 0
    public var videoNALUnitsSent: Int = 0
    public var videoPacketsSent: Int = 0
    public var audioFramesSent: Int = 0
    public var audioPacketsSent: Int = 0
    /// Total bytes of protected RTP datagrams handed to the transport.
    public var bytesSent: Int = 0
    /// Samples ignored because they were empty, invalid or sent after ``HAPLegacyStreamer/stop()``.
    public var droppedSamples: Int = 0
    /// Packets that could not be protected (for example a repeated sequence number).
    public var protectionFailures: Int = 0
    public var lastVideoRTPTimestamp: UInt32?
    public var lastAudioRTPTimestamp: UInt32?

    public init() {}
}

// MARK: - Streamer

/// Legacy HomeKit RTP streaming engine for one controller session.
///
/// Feed it H.264 access units (``sendVideo(_:)``) and Opus packets (``sendAudio(_:)``), or let
/// ``run(_:)`` consume a stream of ``HAPLegacyMediaSample`` values until the sequence ends or the
/// task is cancelled. Each call packetizes with RFC 6184 / RFC 7587, protects the packets with
/// the negotiated SRTP keys (AES_CM_128_HMAC_SHA1_80) and hands them to the transport in order.
/// All state is actor-isolated, so the streamer is safe to share across tasks and every access
/// unit is sent atomically (no packets of one access unit interleave with another call).
///
/// Timestamps:
/// - Video: `CMTime` is converted exactly to 90 kHz RTP ticks and offset by a random (or
///   configured) base timestamp; `UInt32` wrap-around is preserved.
/// - Audio: Opus always uses a 48 kHz RTP clock. With a timestamp, `CMTime` is converted at
///   48 kHz; without one, the internal clock starts at ``HAPLegacyStreamerConfiguration/initialAudioTimestamp``
///   and advances by the duration encoded in the Opus TOC byte (default 20 ms = 960 ticks).
///
/// Parameter sets: when ``HAPLegacyStreamerConfiguration/parameterSets`` is set and a keyframe
/// access unit (flag or IDR NAL type 5) does not contain both SPS and PPS, the cached SPS/PPS are
/// prepended so the packetizer emits them as a STAP-A ahead of the IDR. HAP requires a keyframe
/// at least every 5 seconds; the encoder owns that cadence (this engine sends IDRs whenever the
/// app provides them).
public actor HAPLegacyStreamer {
    public nonisolated let configuration: HAPLegacyStreamerConfiguration
    /// Video SSRC actually used (configured value or a random one).
    public nonisolated let videoSSRC: UInt32
    /// Audio SSRC actually used (configured value or a random one).
    public nonisolated let audioSSRC: UInt32

    private let transport: any HAPRTPDatagramTransport
    private var videoPacketizer: HAPH264RTPPacketizer
    private var audioPacketizer: HAPOpusRTPPacketizer
    private var videoSRTP: HAPSRTPContext
    private var audioSRTP: HAPSRTPContext
    private let videoTimestampBase: UInt32
    private let audioTimestampBase: UInt32
    private var nextAutoAudioTimestamp: UInt32
    private var audioMarkerPending = true
    private var statistics = HAPLegacyStreamerStatistics()
    private var stopped = false

    /// - Parameters:
    ///   - configuration: Negotiated payload types, MTU, SSRCs, cached parameter sets, ...
    ///   - videoSRTPKeys: Keys derived from the video master key/salt negotiated in Setup Endpoints.
    ///   - audioSRTPKeys: Keys derived from the audio master key/salt negotiated in Setup Endpoints.
    ///   - transport: Destination for protected RTP datagrams (``HAPUDPRTPTransport`` in production).
    public init(
        configuration: HAPLegacyStreamerConfiguration = HAPLegacyStreamerConfiguration(),
        videoSRTPKeys: HAPSRTPKeys,
        audioSRTPKeys: HAPSRTPKeys,
        transport: any HAPRTPDatagramTransport
    ) {
        self.configuration = configuration
        self.transport = transport
        let videoSSRC = configuration.videoSSRC ?? HAPRTPRandom.uint32()
        let audioSSRC = configuration.audioSSRC ?? HAPRTPRandom.uint32()
        let videoTimestampBase = configuration.initialVideoTimestamp ?? HAPRTPRandom.uint32()
        let audioTimestampBase = configuration.initialAudioTimestamp ?? HAPRTPRandom.uint32()
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
        self.videoTimestampBase = videoTimestampBase
        self.audioTimestampBase = audioTimestampBase
        self.nextAutoAudioTimestamp = audioTimestampBase
        self.videoPacketizer = HAPH264RTPPacketizer(
            ssrc: videoSSRC,
            payloadType: configuration.videoPayloadType,
            maximumPacketSize: configuration.videoMaximumPacketSize,
            initialSequenceNumber: configuration.initialVideoSequenceNumber
        )
        self.audioPacketizer = HAPOpusRTPPacketizer(
            ssrc: audioSSRC,
            payloadType: configuration.audioPayloadType,
            initialSequenceNumber: configuration.initialAudioSequenceNumber,
            initialTimestamp: audioTimestampBase,
            defaultFrameDurationMs: configuration.opusFrameDurationMs
        )
        self.videoSRTP = HAPSRTPContext(keys: videoSRTPKeys)
        self.audioSRTP = HAPSRTPContext(keys: audioSRTPKeys)
    }

    public var isStopped: Bool { stopped }

    public func currentStatistics() -> HAPLegacyStreamerStatistics { statistics }

    // MARK: Video

    /// Packetizes, protects and sends one H.264 access unit. Returns the number of RTP packets sent.
    @discardableResult
    public func sendVideo(_ accessUnit: HAPLegacyVideoAccessUnit) -> Int {
        sendVideo(nalUnits: accessUnit.nalUnits, timestamp: accessUnit.timestamp, isKeyframe: accessUnit.isKeyframe)
    }

    /// Packetizes, protects and sends one H.264 access unit given its NAL units.
    ///
    /// - Parameters:
    ///   - nalUnits: NAL units of the access unit (no Annex B start codes).
    ///   - timestamp: Presentation time; converted to 90 kHz RTP ticks.
    ///   - isKeyframe: Marks the access unit as a keyframe for statistics and parameter-set
    ///     injection. An IDR slice (NAL type 5) is detected automatically.
    /// - Returns: Number of RTP packets sent (0 when stopped or empty).
    @discardableResult
    public func sendVideo(nalUnits: [Data], timestamp: CMTime, isKeyframe: Bool = false) -> Int {
        guard !stopped else {
            statistics.droppedSamples += 1
            return 0
        }
        var units = nalUnits.filter { !$0.isEmpty }
        guard !units.isEmpty else {
            statistics.droppedSamples += 1
            return 0
        }

        let keyframe = isKeyframe || HAPLegacyVideoAccessUnit.containsIDR(units)
        if keyframe, configuration.injectParameterSetsOnKeyframe, let sets = configuration.parameterSets,
           !HAPLegacyVideoAccessUnit.containsParameterSets(units) {
            units.insert(contentsOf: [sets.sps, sets.pps], at: 0)
        }

        let rtpTimestamp = videoRTPTimestamp(for: timestamp)
        let packets = videoPacketizer.packetize(nalUnits: units, timestamp: rtpTimestamp, marker: true)
        guard !packets.isEmpty else {
            statistics.droppedSamples += 1
            return 0
        }

        var sent = 0
        for packet in packets {
            do {
                let protected = try videoSRTP.protect(packet)
                transport.send(protected, channel: .video)
                sent += 1
                statistics.bytesSent += protected.count
            } catch {
                statistics.protectionFailures += 1
            }
        }
        statistics.videoAccessUnitsSent += 1
        if keyframe { statistics.videoKeyframesSent += 1 }
        statistics.videoNALUnitsSent += units.count
        statistics.videoPacketsSent += sent
        statistics.lastVideoRTPTimestamp = rtpTimestamp
        return sent
    }

    // MARK: Audio

    /// Packetizes, protects and sends one Opus packet. Returns the number of RTP packets sent
    /// (0 or 1).
    @discardableResult
    public func sendAudio(_ frame: HAPLegacyAudioFrame) -> Int {
        guard !stopped else {
            statistics.droppedSamples += 1
            return 0
        }
        guard !frame.opusFrame.isEmpty else {
            statistics.droppedSamples += 1
            return 0
        }

        let duration = HAPOpusPacketDuration.sampleCount(forOpusPacket: frame.opusFrame)
            ?? Int(configuration.opusFrameDurationMs * HAPOpusPacketDuration.rtpClockRate / 1000)
        let rtpTimestamp: UInt32
        if let time = frame.timestamp {
            guard let mapped = Self.mapTimestamp(time, clockRate: HAPOpusPacketDuration.rtpClockRate, base: audioTimestampBase) else {
                statistics.droppedSamples += 1
                return 0
            }
            rtpTimestamp = mapped
            nextAutoAudioTimestamp = mapped &+ UInt32(duration)
        } else {
            rtpTimestamp = nextAutoAudioTimestamp
            nextAutoAudioTimestamp &+= UInt32(duration)
        }

        let marker = audioMarkerPending
        let packet = audioPacketizer.packetize(frame.opusFrame, timestamp: rtpTimestamp, marker: marker)
        let protected: Data
        do {
            protected = try audioSRTP.protect(packet)
        } catch {
            statistics.protectionFailures += 1
            return 0
        }
        transport.send(protected, channel: .audio)
        audioMarkerPending = false
        statistics.audioFramesSent += 1
        statistics.audioPacketsSent += 1
        statistics.bytesSent += protected.count
        statistics.lastAudioRTPTimestamp = rtpTimestamp
        return 1
    }

    // MARK: Lifecycle

    /// Stops the session: further samples are dropped and the transport is closed. Idempotent.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        transport.close()
    }

    /// Sender loop: consumes video/audio samples until the sequence ends, the enclosing task is
    /// cancelled, or ``stop()`` is called, then calls ``stop()`` to close the transport.
    public func run<S: AsyncSequence & Sendable>(_ samples: S) async where S.Element == HAPLegacyMediaSample, S.Failure == Never {
        for await sample in samples {
            if Task.isCancelled || stopped { break }
            switch sample {
            case .video(let accessUnit):
                sendVideo(accessUnit)
            case .audio(let audioFrame):
                sendAudio(audioFrame)
            }
        }
        stop()
    }

    // MARK: Timestamp mapping

    /// Converts a presentation time to RTP ticks at `clockRate`, offset by `base`.
    /// Returns nil when `time` is invalid or non-numeric.
    static func mapTimestamp(_ time: CMTime, clockRate: UInt32, base: UInt32) -> UInt32? {
        guard time.isValid, time.isNumeric else { return nil }
        let converted = CMTimeConvertScale(time, timescale: CMTimeScale(clockRate), method: .roundTowardZero)
        guard converted.isValid, converted.isNumeric else { return nil }
        if converted.value <= 0 { return base }
        return base &+ UInt32(truncatingIfNeeded: converted.value)
    }

    private func videoRTPTimestamp(for timestamp: CMTime) -> UInt32 {
        if let mapped = Self.mapTimestamp(timestamp, clockRate: HAPH264RTPPacketizer.clockRate, base: videoTimestampBase) {
            return mapped
        }
        let previous = statistics.lastVideoRTPTimestamp ?? videoTimestampBase
        return previous &+ configuration.fallbackVideoFrameDurationTicks
    }
}
