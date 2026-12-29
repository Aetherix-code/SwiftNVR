import CoreMedia
import Darwin
import Dispatch
import Foundation
import OSLog

private let liveMediaLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKitLiveMedia")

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
    /// Releases resources. Idempotent. Called by ``HAPLegacyStreamer/stop()`` when the streamer
    /// owns the transport.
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
    /// The socket could not be connected.
    case connectFailed(Int32)
    /// The socket could not be bound to the requested local endpoint.
    case bindFailed(Int32)
}

/// Callback for SRTCP feedback datagrams received from the controller on a media stream's
/// multiplexed RTP/RTCP socket.
public typealias HAPRTCPHandler = @Sendable (_ datagram: Data, _ channel: HAPRTPChannel) -> Void

/// Sends SRTP datagrams to the controller's video and audio RTP ports over bound POSIX UDP
/// sockets (one per stream). RTP and RTCP are multiplexed on each port (RFC 5761): the sockets are
/// bound to locally assigned ports that the accessory reports in `SetupEndpoints`, and incoming
/// SRTCP feedback (PLI/FIR/TMMBR/receiver reports) is delivered to `rtcpHandler`.
///
/// The sockets are unconnected so they can receive RTCP from the controller as well as send RTP;
/// send errors are ignored like any other UDP loss.
public final class HAPUDPRTPTransport: HAPRTPDatagramTransport, @unchecked Sendable {
    public let localVideoPort: UInt16
    public let localAudioPort: UInt16

    private let lock = NSLock()
    private var videoSocket: Int32?
    private var audioSocket: Int32?
    private let videoDestination: sockaddr_storage
    private let videoDestinationLength: socklen_t
    private let audioDestination: sockaddr_storage
    private let audioDestinationLength: socklen_t
    private let readQueue = DispatchQueue(label: "com.swiftnvr.hap-udp-rtcp", qos: .userInitiated)
    private var videoSource: DispatchSourceRead?
    private var audioSource: DispatchSourceRead?
    private var rtcpHandler: HAPRTCPHandler?

    /// Creates bound UDP sockets for the controller address and optional local address.
    ///
    /// - Parameters:
    ///   - address: Numeric IPv4 or IPv6 destination address of the controller.
    ///   - videoPort: Controller's video RTP port from `SetupEndpoints`.
    ///   - audioPort: Controller's audio RTP port from `SetupEndpoints`.
    ///   - ipVersion: Address family, matching the controller address TLV.
    ///   - localAddress: Local numeric address to bind to; nil binds the wildcard address.
    ///   - localVideoPort: Local video port to bind; 0 lets the system choose one.
    ///   - localAudioPort: Local audio port to bind; 0 lets the system choose one.
    ///   - rtcpHandler: Optional callback for RTCP datagrams received on either socket.
    public init(
        address: String,
        videoPort: UInt16,
        audioPort: UInt16,
        ipVersion: HAPLegacyIPVersion = .ipv4,
        localAddress: String? = nil,
        localVideoPort: UInt16 = 0,
        localAudioPort: UInt16 = 0,
        rtcpHandler: HAPRTCPHandler? = nil
    ) throws {
        let family = ipVersion == .ipv6 ? AF_INET6 : AF_INET
        let videoDestination = try Self.resolve(address: address, port: videoPort, family: family)
        let audioDestination = try Self.resolve(address: address, port: audioPort, family: family)
        let video = try Self.makeBoundSocket(
            family: family,
            localAddress: localAddress,
            localPort: localVideoPort
        )
        let audio: (fd: Int32, port: UInt16)
        do {
            audio = try Self.makeBoundSocket(
                family: family,
                localAddress: localAddress,
                localPort: localAudioPort
            )
        } catch {
            Darwin.close(video.fd)
            throw error
        }
        self.videoSocket = video.fd
        self.audioSocket = audio.fd
        self.localVideoPort = video.port
        self.localAudioPort = audio.port
        self.videoDestination = videoDestination.address
        self.videoDestinationLength = videoDestination.length
        self.audioDestination = audioDestination.address
        self.audioDestinationLength = audioDestination.length
        self.rtcpHandler = rtcpHandler
        self.videoSource = self.makeReadSource(fd: video.fd, channel: .video)
        self.audioSource = self.makeReadSource(fd: audio.fd, channel: .audio)
    }

    deinit {
        close()
    }

    /// Replaces the RTCP receive callback (safe to call while the transport is open).
    public func setRTCPHandler(_ handler: HAPRTCPHandler?) {
        lock.lock()
        rtcpHandler = handler
        lock.unlock()
    }

    public func send(_ datagram: Data, channel: HAPRTPChannel) {
        guard !datagram.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let fd = channel == .video ? videoSocket : audioSocket
        let destination = channel == .video ? videoDestination : audioDestination
        let length = channel == .video ? videoDestinationLength : audioDestinationLength
        guard let fd, fd >= 0 else { return }
        let sent = datagram.withUnsafeBytes { raw in
            withUnsafePointer(to: destination) { destinationPointer in
                destinationPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    while true {
                        let sent = Darwin.sendto(fd, raw.baseAddress, raw.count, 0, address, length)
                        if sent < 0 && errno == EINTR { continue }
                        return sent
                    }
                }
            }
        }
        if sent < 0 {
            liveMediaLog.debug("UDP send failed channel=\(String(describing: channel), privacy: .public) port=\(channel == .video ? self.localVideoPort : self.localAudioPort, privacy: .public) errno=\(errno, privacy: .public)")
        }
    }

    public func close() {
        lock.lock()
        let video = videoSource
        let audio = audioSource
        videoSocket = nil
        audioSocket = nil
        videoSource = nil
        audioSource = nil
        rtcpHandler = nil
        lock.unlock()
        // The dispatch sources own the descriptors while open; cancelling them runs the cancel
        // handlers on the read queue after any in-flight receive completes, so a descriptor is
        // never closed underneath a concurrent recvfrom().
        video?.cancel()
        audio?.cancel()
    }

    private func makeReadSource(fd: Int32, channel: HAPRTPChannel) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
        source.setEventHandler { [weak self] in
            self?.readDatagrams(fd: fd, channel: channel)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        return source
    }

    private func readDatagrams(fd: Int32, channel: HAPRTPChannel) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = recvfrom(fd, &buffer, buffer.count, 0, nil, nil)
            if count > 0 {
                let data = Data(buffer[0..<count])
                lock.lock()
                let handler = rtcpHandler
                lock.unlock()
                handler?(data, channel)
            } else {
                break
            }
        }
    }

    private static func resolve(
        address: String,
        port: UInt16,
        family: Int32
    ) throws -> (address: sockaddr_storage, length: socklen_t) {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var results: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(address, String(port), &hints, &results)
        guard status == 0, let info = results else {
            throw HAPUDPTransportError.invalidAddress(address)
        }
        defer { freeaddrinfo(results) }
        guard Int(info.pointee.ai_addrlen) <= MemoryLayout<sockaddr_storage>.size,
              let pointer = info.pointee.ai_addr else {
            throw HAPUDPTransportError.invalidAddress(address)
        }
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(start: pointer, count: Int(info.pointee.ai_addrlen)))
        }
        return (storage, info.pointee.ai_addrlen)
    }

    private static func makeBoundSocket(
        family: Int32,
        localAddress: String?,
        localPort: UInt16
    ) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw HAPUDPTransportError.socketCreationFailed(errno) }
        do {
            var bufferSize = Int32(1_048_576)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
            var reuse: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

            var local: sockaddr_storage
            var localLength: socklen_t
            if let localAddress {
                let resolved = try Self.resolve(address: localAddress, port: localPort, family: family)
                local = resolved.address
                localLength = resolved.length
            } else {
                local = sockaddr_storage()
                if family == AF_INET6 {
                    withUnsafeMutableBytes(of: &local) { raw in
                        let pointer = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in6.self)
                        pointer.pointee.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                        pointer.pointee.sin6_family = sa_family_t(AF_INET6)
                        pointer.pointee.sin6_port = localPort.bigEndian
                        pointer.pointee.sin6_addr = in6_addr()
                    }
                    localLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
                } else {
                    withUnsafeMutableBytes(of: &local) { raw in
                        let pointer = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                        pointer.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        pointer.pointee.sin_family = sa_family_t(AF_INET)
                        pointer.pointee.sin_port = localPort.bigEndian
                        pointer.pointee.sin_addr = in_addr(s_addr: 0)
                    }
                    localLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                }
            }
            let bindStatus = withUnsafePointer(to: &local) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, localLength)
                }
            }
            guard bindStatus == 0 else {
                throw HAPUDPTransportError.bindFailed(errno)
            }
            var actual = sockaddr_storage()
            var actualLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let nameStatus = withUnsafeMutablePointer(to: &actual) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &actualLength)
                }
            }
            guard nameStatus == 0 else {
                throw HAPUDPTransportError.bindFailed(errno)
            }
            let port: UInt16
            if family == AF_INET6 {
                port = withUnsafeBytes(of: actual) { raw in
                    let pointer = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in6.self)
                    return UInt16(bigEndian: pointer.pointee.sin6_port)
                }
            } else {
                port = withUnsafeBytes(of: actual) { raw in
                    let pointer = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                    return UInt16(bigEndian: pointer.pointee.sin_port)
                }
            }
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            return (fd, port)
        } catch {
            Darwin.close(fd)
            throw error
        }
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
    /// Opus RTP timestamp clock in Hz. Apple's HAP legacy streaming timestamps Opus audio on the
    /// controller-requested sample rate clock (16 kHz or 24 kHz), not RFC 7587's fixed 48 kHz.
    /// ``HAPLegacyStreamerConfiguration/make(selected:setupResponse:parameterSets:)`` derives it
    /// from the selected audio parameters; standalone configurations default to 16 kHz.
    public var audioClockRate: UInt32
    /// SPS/PPS to inject ahead of keyframes that do not already carry them (HAP requires SPS/PPS
    /// to be sent as STAP-A and to precede every IDR so a controller joining mid-stream decodes).
    public var parameterSets: HAPLegacyH264ParameterSets?
    public var injectParameterSetsOnKeyframe: Bool
    /// RTP ticks (90 kHz) added to the previous video timestamp when a CMTime is invalid.
    public var fallbackVideoFrameDurationTicks: UInt32
    /// Interval between RTCP Sender Reports for video (the controller's minimum RTCP interval).
    public var videoRTCPInterval: TimeInterval
    /// Interval between RTCP Sender Reports for audio.
    public var audioRTCPInterval: TimeInterval
    /// Whether to send periodic RTCP Sender Reports (enabled for negotiated HAP sessions).
    public var sendRTCPReports: Bool
    /// Whether ``HAPLegacyStreamer/stop()`` closes the transport. Production sessions keep the
    /// transport open across stream restarts and close it when the HAP session ends; tests and
    /// standalone users can let the streamer own it.
    public var closeTransportOnStop: Bool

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
        audioClockRate: UInt32 = 16_000,
        parameterSets: HAPLegacyH264ParameterSets? = nil,
        injectParameterSetsOnKeyframe: Bool = true,
        fallbackVideoFrameDurationTicks: UInt32 = 3_000,
        videoRTCPInterval: TimeInterval = 1.0,
        audioRTCPInterval: TimeInterval = 1.0,
        sendRTCPReports: Bool = false,
        closeTransportOnStop: Bool = true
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
        self.audioClockRate = audioClockRate
        self.parameterSets = parameterSets
        self.injectParameterSetsOnKeyframe = injectParameterSetsOnKeyframe
        self.fallbackVideoFrameDurationTicks = fallbackVideoFrameDurationTicks
        self.videoRTCPInterval = videoRTCPInterval
        self.audioRTCPInterval = audioRTCPInterval
        self.sendRTCPReports = sendRTCPReports
        self.closeTransportOnStop = closeTransportOnStop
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
            // HomeKit's advertised MTU is larger than what reliably traverses the many Wi-Fi /
            // hub paths Apple devices use; Scrypted likewise caps HomeKit packets at 1200 bytes.
            let requestedMTU = video.rtp.maximumMTU.map(Int.init) ?? HAPH264RTPPacketizer.defaultMaximumPacketSize
            config.videoMaximumPacketSize = min(max(16, requestedMTU), HAPH264RTPPacketizer.defaultMaximumPacketSize)
            let interval = TimeInterval(video.rtp.minimumRTCPInterval)
            if interval.isFinite, interval > 0 {
                config.videoRTCPInterval = min(max(interval, 0.2), 30)
            }
        }
        if let audio = selected.audio {
            config.audioPayloadType = audio.rtp.payloadType
            if audio.packetTime > 0, audio.packetTime <= 120 {
                config.opusFrameDurationMs = UInt32(audio.packetTime)
            }
            // HAP timestamps Opus on the requested sample-rate clock (16 kHz or 24 kHz), even
            // though RFC 7587 defines a fixed 48 kHz clock. Apple controllers rely on this.
            if let sampleRate = audio.sampleRateHertz, sampleRate == 16_000 || sampleRate == 24_000 {
                config.audioClockRate = UInt32(sampleRate)
            }
            let interval = TimeInterval(audio.rtp.minimumRTCPInterval)
            if interval.isFinite, interval > 0 {
                config.audioRTCPInterval = min(max(interval, 0.2), 30)
            }
        }
        config.videoSSRC = setupResponse.videoSSRC
        config.audioSSRC = setupResponse.audioSSRC
        config.sendRTCPReports = true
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
    public var videoGapsOver100ms: Int = 0
    public var audioGapsOver100ms: Int = 0
    public var rtcpDatagramsReceived: Int = 0
    public var rtcpDatagramsRejected: Int = 0
    /// Controller talkback Opus packets forwarded to the talkback handler.
    public var talkbackPacketsReceived: Int = 0
    public var lastVideoRTPTimestamp: UInt32?
    public var lastAudioRTPTimestamp: UInt32?

    public init() {}
}

// MARK: - Streamer

/// Feedback received from the HomeKit controller over RTCP.
public enum HAPRTCPFeedback: Sendable, Equatable {
    /// PLI/FIR: the controller wants a new H.264 IDR as soon as possible.
    case keyFrameRequested(channel: HAPRTPChannel)
    /// Receiver report indicates packet loss on a stream.
    case packetLoss(channel: HAPRTPChannel, fractionLost: Double)
    /// TMMBR: the controller requests a maximum media bitrate in bits per second.
    case bitrateLimit(channel: HAPRTPChannel, bitrateBps: Int)
}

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
/// - Audio: Opus uses ``HAPLegacyStreamerConfiguration/audioClockRate`` (the HAP-negotiated
///   sample rate, 16 kHz or 24 kHz; 16 kHz by default). With a timestamp, `CMTime` is converted
///   at that clock rate; without one, the internal clock starts at
///   ``HAPLegacyStreamerConfiguration/initialAudioTimestamp`` and advances by the duration
///   encoded in the Opus TOC byte scaled to the clock rate (20 ms = 320 ticks at 16 kHz).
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
    private let feedbackHandler: (@Sendable (HAPRTCPFeedback) -> Void)?
    private var videoPacketizer: HAPH264RTPPacketizer
    private var audioPacketizer: HAPOpusRTPPacketizer
    private var videoSRTP: HAPSRTPContext
    private var audioSRTP: HAPSRTPContext
    /// SRTP receivers for inbound controller traffic (talkback and RTCP). Controllers protect
    /// packets they send to the accessory with the SRTP keys they supplied in SetupEndpoints
    /// (the controller's request keys), not the accessory's response keys.
    private var controllerVideoSRTP: HAPSRTPContext?
    private var controllerAudioSRTP: HAPSRTPContext?
    /// Talkback SRTP receiver: controller keys when provided, else the accessory keys.
    private var talkbackSRTP: HAPSRTPContext
    /// Fallback talkback receiver using the accessory's own keys, for controllers that encrypt
    /// talkback with the keys from the SetupEndpoints response.
    private var accessoryTalkbackSRTP: HAPSRTPContext?
    private var talkbackHandler: (@Sendable (Data) -> Void)?
    private let videoTimestampBase: UInt32
    private let audioTimestampBase: UInt32
    private var nextAutoAudioTimestamp: UInt32
    private var audioMarkerPending = true
    private var statistics = HAPLegacyStreamerStatistics()
    private var stopped = false

    private struct SenderReportState {
        var packetCount: UInt32 = 0
        var octetCount: UInt32 = 0
        var lastRTPTimestamp: UInt32 = 0
        var lastNTPSECONDS: UInt32 = 0
        var lastNTPFraction: UInt32 = 0
        var hasSentPackets = false
        var lastReportTime: TimeInterval = 0
        var lastMediaSendTime: TimeInterval?

        mutating func recordMediaSend(at now: TimeInterval) -> Bool {
            defer { lastMediaSendTime = now }
            guard let lastMediaSendTime else { return false }
            return now - lastMediaSendTime > 0.1
        }
    }
    private var videoReportState = SenderReportState()
    private var audioReportState = SenderReportState()

    /// - Parameters:
    ///   - configuration: Negotiated payload types, MTU, SSRCs, cached parameter sets, ...
    ///   - videoSRTPKeys: Keys derived from the video master key/salt negotiated in Setup Endpoints.
    ///   - audioSRTPKeys: Keys derived from the audio master key/salt negotiated in Setup Endpoints.
    ///   - transport: Destination for protected RTP datagrams (``HAPUDPRTPTransport`` in production).
    public init(
        configuration: HAPLegacyStreamerConfiguration = HAPLegacyStreamerConfiguration(),
        videoSRTPKeys: HAPSRTPKeys,
        audioSRTPKeys: HAPSRTPKeys,
        transport: any HAPRTPDatagramTransport,
        feedbackHandler: (@Sendable (HAPRTCPFeedback) -> Void)? = nil,
        controllerVideoSRTPKeys: HAPSRTPKeys? = nil,
        controllerAudioSRTPKeys: HAPSRTPKeys? = nil
    ) {
        self.configuration = configuration
        self.transport = transport
        self.feedbackHandler = feedbackHandler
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
            defaultFrameDurationMs: configuration.opusFrameDurationMs,
            clockRate: configuration.audioClockRate
        )
        self.videoSRTP = HAPSRTPContext(keys: videoSRTPKeys)
        self.audioSRTP = HAPSRTPContext(keys: audioSRTPKeys)
        self.controllerVideoSRTP = controllerVideoSRTPKeys.map { HAPSRTPContext(keys: $0) }
        self.controllerAudioSRTP = controllerAudioSRTPKeys.map { HAPSRTPContext(keys: $0) }
        if let controllerAudioSRTPKeys {
            self.talkbackSRTP = HAPSRTPContext(keys: controllerAudioSRTPKeys)
            self.accessoryTalkbackSRTP = controllerAudioSRTPKeys == audioSRTPKeys
                ? nil
                : HAPSRTPContext(keys: audioSRTPKeys)
        } else {
            self.talkbackSRTP = HAPSRTPContext(keys: audioSRTPKeys)
            self.accessoryTalkbackSRTP = nil
        }
    }

    public var isStopped: Bool { stopped }

    public func currentStatistics() -> HAPLegacyStreamerStatistics { statistics }

    /// Installs the callback that receives Opus payloads the controller sends as talkback on the
    /// audio port. Returning packets are raw Opus frames; nil disables talkback handling.
    public func setTalkbackHandler(_ handler: (@Sendable (Data) -> Void)?) {
        talkbackHandler = handler
    }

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
        statistics.videoAccessUnitsSent += 1
        if keyframe { statistics.videoKeyframesSent += 1 }
        statistics.videoNALUnitsSent += units.count
        statistics.videoPacketsSent += sent
        statistics.lastVideoRTPTimestamp = rtpTimestamp
        if sent > 0 {
            let now = ProcessInfo.processInfo.systemUptime
            if videoReportState.recordMediaSend(at: now) { statistics.videoGapsOver100ms += 1 }
            let wasFirst = !videoReportState.hasSentPackets
            videoReportState.packetCount &+= UInt32(sent)
            videoReportState.octetCount &+= UInt32(payloadBytes)
            videoReportState.lastRTPTimestamp = rtpTimestamp
            let ntp = HAPRTCP.ntpTimestamp()
            videoReportState.lastNTPSECONDS = ntp.seconds
            videoReportState.lastNTPFraction = ntp.fraction
            videoReportState.hasSentPackets = true
            if configuration.sendRTCPReports {
                if wasFirst || now - videoReportState.lastReportTime >= configuration.videoRTCPInterval {
                    sendSenderReport(channel: .video, time: now)
                }
            }
        }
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

        let samples48k = HAPOpusPacketDuration.sampleCount(forOpusPacket: frame.opusFrame)
            ?? Int(configuration.opusFrameDurationMs * HAPOpusPacketDuration.rtpClockRate / 1000)
        let duration = max(
            1,
            (samples48k * Int(configuration.audioClockRate)) / Int(HAPOpusPacketDuration.rtpClockRate)
        )
        let rtpTimestamp: UInt32
        if let time = frame.timestamp {
            guard let mapped = Self.mapTimestamp(time, clockRate: configuration.audioClockRate, base: audioTimestampBase) else {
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
        let now = ProcessInfo.processInfo.systemUptime
        if audioReportState.recordMediaSend(at: now) { statistics.audioGapsOver100ms += 1 }
        audioMarkerPending = false
        statistics.audioFramesSent += 1
        statistics.audioPacketsSent += 1
        statistics.bytesSent += protected.count
        statistics.lastAudioRTPTimestamp = rtpTimestamp
        let wasFirst = !audioReportState.hasSentPackets
        audioReportState.packetCount &+= 1
        audioReportState.octetCount &+= UInt32(frame.opusFrame.count)
        audioReportState.lastRTPTimestamp = rtpTimestamp
        let ntp = HAPRTCP.ntpTimestamp()
        audioReportState.lastNTPSECONDS = ntp.seconds
        audioReportState.lastNTPFraction = ntp.fraction
        audioReportState.hasSentPackets = true
        if configuration.sendRTCPReports {
            if wasFirst || now - audioReportState.lastReportTime >= configuration.audioRTCPInterval {
                sendSenderReport(channel: .audio, time: now)
            }
        }
        return 1
    }

    // MARK: RTCP

    private func sendSenderReport(channel: HAPRTPChannel, time: TimeInterval) {
        let state = channel == .video ? videoReportState : audioReportState
        guard state.hasSentPackets else { return }
        let report = HAPRTCPSenderReport(
            ssrc: channel == .video ? videoSSRC : audioSSRC,
            ntpSeconds: state.lastNTPSECONDS,
            ntpFraction: state.lastNTPFraction,
            rtpTimestamp: state.lastRTPTimestamp,
            packetCount: state.packetCount,
            octetCount: state.octetCount
        )
        let raw = HAPRTCP.senderReportData(report)
        do {
            let protected: Data
            if channel == .video {
                protected = try videoSRTP.protectRTCP(raw)
                videoReportState.lastReportTime = time
            } else {
                protected = try audioSRTP.protectRTCP(raw)
                audioReportState.lastReportTime = time
            }
            transport.send(protected, channel: channel)
            statistics.bytesSent += protected.count
        } catch {
            statistics.protectionFailures += 1
        }
    }

    /// Processes one SRTCP datagram (or controller talkback SRTP packet on the audio port)
    /// received from the controller on `channel`'s multiplexed RTP/RTCP port.
    public func handleRTCP(_ datagram: Data, channel: HAPRTPChannel) {
        guard !stopped else { return }
        if channel == .audio, let talkbackHandler {
            // Talkback from the controller is SRTP (not SRTCP) on the multiplexed audio port,
            // protected with the controller's SetupEndpoints audio keys.
            if let plain = decryptTalkback(datagram), let rtp = RTPParser.parse(plain), !rtp.payload.isEmpty {
                statistics.talkbackPacketsReceived += 1
                talkbackHandler(rtp.payload)
                return
            }
        }
        statistics.rtcpDatagramsReceived += 1
        let plaintext: Data
        do {
            plaintext = try decryptRTCP(datagram, channel: channel)
        } catch {
            statistics.rtcpDatagramsRejected += 1
            return
        }
        let expectedSSRC = channel == .video ? videoSSRC : audioSSRC
        let packets = HAPRTCP.parse(plaintext)
        // HAP 11.4.1: TMMBR takes priority over PLI when compounded; apply the bitrate cap
        // before requesting the refresh keyframe.
        var keyFrameRequested = false
        for packet in packets {
            switch packet {
            case .temporaryMaximumBitrateRequest(let senderSSRC, let entries):
                for entry in entries where entry.ssrc == 0 || entry.ssrc == expectedSSRC {
                    feedbackHandler?(.bitrateLimit(channel: channel, bitrateBps: entry.bitrateBps))
                    let raw = HAPRTCP.temporaryMaximumBitrateNotification(
                        senderSSRC: expectedSSRC,
                        ownerSSRC: senderSSRC,
                        bitrateBps: entry.bitrateBps,
                        overheadBytes: entry.overheadBytes
                    )
                    do {
                        let protected = channel == .video
                            ? try videoSRTP.protectRTCP(raw)
                            : try audioSRTP.protectRTCP(raw)
                        transport.send(protected, channel: channel)
                        statistics.bytesSent += protected.count
                        // Sending TMMBN resets this stream's RTCP reporting interval.
                        let now = ProcessInfo.processInfo.systemUptime
                        if channel == .video {
                            videoReportState.lastReportTime = now
                        } else {
                            audioReportState.lastReportTime = now
                        }
                    } catch {
                        statistics.protectionFailures += 1
                    }
                }
            case .receiverReport(_, let reports):
                if let report = reports.first(where: { $0.ssrc == expectedSSRC }) ?? reports.first {
                    liveMediaLog.debug("Receiver report channel=\(String(describing: channel), privacy: .public) ssrc=\(report.ssrc, privacy: .public) lossFraction=\(report.fractionLost, privacy: .public) totalLost=\(report.cumulativePacketsLost, privacy: .public) jitterTicks=\(report.interarrivalJitter, privacy: .public)")
                    if report.fractionLost > 0.01 {
                        feedbackHandler?(.packetLoss(channel: channel, fractionLost: report.fractionLost))
                    }
                }
            case .pictureLossIndication(_, let mediaSSRC):
                if mediaSSRC == 0 || mediaSSRC == expectedSSRC {
                    keyFrameRequested = true
                }
            case .fullIntraRequest(_, let targets):
                if targets.isEmpty || targets.contains(expectedSSRC) {
                    keyFrameRequested = true
                }
            default:
                break
            }
        }
        if keyFrameRequested {
            feedbackHandler?(.keyFrameRequested(channel: channel))
        }
    }

    /// Decrypts controller talkback: controller (SetupEndpoints request) keys first, then the
    /// accessory's response keys as a fallback.
    private func decryptTalkback(_ datagram: Data) -> Data? {
        var primary = talkbackSRTP
        if let plain = try? primary.unprotect(datagram) {
            talkbackSRTP = primary
            return plain
        }
        if var fallback = accessoryTalkbackSRTP {
            if let plain = try? fallback.unprotect(datagram) {
                accessoryTalkbackSRTP = fallback
                return plain
            }
        }
        return nil
    }

    /// Decrypts inbound RTCP using the controller's SetupEndpoints keys when available, falling
    /// back to the accessory keys (some controllers echo the same key material in both directions).
    private func decryptRTCP(_ datagram: Data, channel: HAPRTPChannel) throws -> Data {
        if channel == .video {
            if var context = controllerVideoSRTP, let plain = try? context.unprotectRTCP(datagram) {
                controllerVideoSRTP = context
                return plain
            }
            return try videoSRTP.unprotectRTCP(datagram)
        }
        if var context = controllerAudioSRTP, let plain = try? context.unprotectRTCP(datagram) {
            controllerAudioSRTP = context
            return plain
        }
        return try audioSRTP.unprotectRTCP(datagram)
    }

    // MARK: Lifecycle

    /// Stops the session: further samples are dropped and, unless
    /// ``HAPLegacyStreamerConfiguration/closeTransportOnStop`` is false, the transport is closed.
    /// Idempotent.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        if configuration.closeTransportOnStop {
            transport.close()
        }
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
