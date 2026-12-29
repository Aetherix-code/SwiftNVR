import Darwin
import Foundation
import Network
import OSLog

private let talkbackLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKitTalkback")

// MARK: - Errors and configuration

public enum ONVIFBackchannelError: Error, LocalizedError, Sendable {
    case connectionFailed(String)
    case backchannelNotSupported
    case unsupportedCodec(String)
    case rtspError(method: String, status: Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let reason):
            "Backchannel connection failed: \(reason)"
        case .backchannelNotSupported:
            "The camera did not advertise an ONVIF audio backchannel."
        case .unsupportedCodec(let codec):
            "The camera's backchannel codec is not supported: \(codec)."
        case .rtspError(let method, let status):
            "Backchannel RTSP \(method) failed with status \(status)."
        case .invalidResponse:
            "The camera returned an invalid backchannel RTSP response."
        }
    }
}

/// Negotiated ONVIF backchannel parameters.
public struct ONVIFBackchannelConfiguration: Sendable, Equatable {
    /// PCMU (μ-law) or PCMA (A-law), 8 kHz mono — the codecs Reolink and most ONVIF cameras accept.
    public var codec: RTSPAudioCodec
    public var payloadType: UInt8
    public var sampleRate: Int
    /// True when the camera accepted TCP-interleaved RTP instead of UDP.
    public var usesTCP: Bool
}

// MARK: - Session

/// Minimal RTSP client for an ONVIF Profile T audio backchannel (talkback).
///
/// Opens a separate RTSP session to the camera's stream URL with
/// `Require: www.onvif.org/ver20/backchannel`, finds the `a=sendonly` audio track in the SDP,
/// SETUPs it over UDP (falling back to TCP interleaved), PLAYs it and sends RTP audio to the
/// camera's advertised `server_port`. A `GET_PARAMETER` keepalive runs every half session timeout
/// (Reolink expires backchannel sessions after 30 s) and TEARDOWN is sent on ``stop()``.
public final class ONVIFBackchannelSession: @unchecked Sendable {
    private static let requireHeader = "www.onvif.org/ver20/backchannel"

    public let url: RTSPURL
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.swiftnvr.onvif-backchannel")

    private let stateLock = NSLock()
    private var buffer = Data()
    private var cseq = 0
    private var stopped = false
    private var active = false

    private var sessionID: String?
    private var sessionTimeout: TimeInterval = 60
    private var contentBase: String?
    private var transportUDP: BackchannelUDPSocket?
    private var usesTCP = false
    private var payloadType: UInt8 = 0
    private var rtpSSRC: UInt32 = 0
    private var rtpSequence: UInt16 = 0
    private var rtpTimestamp: UInt32 = 0
    private var firstPacket = true
    private var keepaliveTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?

    private enum AuthState {
        case none
        case basic
        case digest(DigestChallenge, nonceCount: Int)
    }
    private var authState: AuthState = .none

    public init(url: RTSPURL) {
        self.url = url
        let host = NWEndpoint.Host(url.host)
        let port = NWEndpoint.Port(rawValue: UInt16(url.port)) ?? 554
        self.connection = NWConnection(host: host, port: port, using: .tcp)
    }

    deinit {
        keepaliveTask?.cancel()
        readerTask?.cancel()
        transportUDP?.close()
        connection.cancel()
    }

    // MARK: Handshake

    /// Connects, negotiates the backchannel track and starts it. Returns the negotiated codec.
    public func start() async throws -> ONVIFBackchannelConfiguration {
        try await connect()

        let options = try await request("OPTIONS")
        guard options.statusCode == 200 else {
            throw ONVIFBackchannelError.rtspError(method: "OPTIONS", status: options.statusCode)
        }

        let describe = try await request("DESCRIBE", headers: ["Accept": "application/sdp"], includeRequire: true)
        guard describe.statusCode == 200 else {
            throw ONVIFBackchannelError.rtspError(method: "DESCRIBE", status: describe.statusCode)
        }
        if let base = describe.headers["content-base"] ?? describe.headers["content-location"],
           !base.trimmingCharacters(in: .whitespaces).isEmpty {
            contentBase = base.trimmingCharacters(in: .whitespaces)
        }
        let sdp = String(decoding: describe.body, as: UTF8.self)
        guard let track = Self.parseBackchannelTrack(sdp: sdp) else {
            throw ONVIFBackchannelError.backchannelNotSupported
        }
        let controlURL = RTSPClient.resolveControl(
            track.control,
            baseURL: url.baseURL,
            contentBase: contentBase
        )

        // Try UDP first (the usual ONVIF backchannel transport), then TCP interleaved.
        var setupResponse: RTSPResponse?
        var udpFailed = false
        if let socket = try? BackchannelUDPSocket(host: url.host) {
            transportUDP = socket
            let transport = "RTP/AVP;unicast;client_port=\(socket.localPort)-\(socket.localPort + 1)"
            let response = try await request(
                "SETUP",
                url: controlURL,
                headers: ["Transport": transport],
                includeRequire: true
            )
            if response.statusCode == 200,
               let serverPort = Self.serverRTPPort(fromTransport: response.headers["transport"]),
               (try? socket.setDestination(port: serverPort)) != nil {
                setupResponse = response
                usesTCP = false
            } else {
                // Camera rejected UDP or did not name a server port; fall back to TCP.
                socket.close()
                transportUDP = nil
                udpFailed = true
            }
        } else {
            udpFailed = true
        }
        if setupResponse == nil, udpFailed {
            let response = try await request(
                "SETUP",
                url: controlURL,
                headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"],
                includeRequire: true
            )
            guard response.statusCode == 200 else {
                throw ONVIFBackchannelError.rtspError(method: "SETUP", status: response.statusCode)
            }
            setupResponse = response
            usesTCP = true
        }
        guard let setupResponse else { throw ONVIFBackchannelError.backchannelNotSupported }
        if let header = setupResponse.headers["session"] {
            sessionID = header.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) }
            sessionTimeout = Self.sessionTimeout(fromSessionHeader: header)
        }
        if let ssrcText = Self.headerParameter("ssrc", in: setupResponse.headers["transport"]),
           let ssrc = UInt32(ssrcText.trimmingCharacters(in: CharacterSet(charactersIn: "\"")), radix: 16) {
            rtpSSRC = ssrc
        } else {
            rtpSSRC = HAPRTPRandom.uint32()
        }

        let play = try await request("PLAY", headers: [:], includeRequire: true)
        guard play.statusCode == 200 else {
            throw ONVIFBackchannelError.rtspError(method: "PLAY", status: play.statusCode)
        }

        stateLock.withLock {
            payloadType = track.payloadType
            rtpSequence = UInt16.random(in: 0...UInt16.max)
            rtpTimestamp = HAPRTPRandom.uint32()
            firstPacket = true
            active = true
        }

        startKeepalive()
        startReader()
        return ONVIFBackchannelConfiguration(
            codec: track.codec,
            payloadType: track.payloadType,
            sampleRate: track.sampleRate,
            usesTCP: usesTCP
        )
    }

    // MARK: Sending

    /// Packetizes `payload` (μ-law bytes, one byte per 8 kHz sample) into an RTP packet and sends
    /// it to the camera. Thread-safe; no-op before ``start()`` or after ``stop()``.
    public func send(payload: Data) {
        guard !payload.isEmpty else { return }
        stateLock.lock()
        guard active, !stopped else {
            stateLock.unlock()
            return
        }
        let sequence = rtpSequence
        rtpSequence &+= 1
        let timestamp = rtpTimestamp
        rtpTimestamp &+= UInt32(payload.count)
        let marker = firstPacket
        firstPacket = false
        let packet = Self.rtpPacket(
            payloadType: payloadType,
            ssrc: rtpSSRC,
            sequence: sequence,
            timestamp: timestamp,
            marker: marker,
            payload: payload
        )
        let tcp = usesTCP
        let socket = transportUDP
        stateLock.unlock()

        if tcp {
            var frame = Data([
                0x24, 0x00,
                UInt8((packet.count >> 8) & 0xFF), UInt8(packet.count & 0xFF),
            ])
            frame.append(packet)
            connection.send(content: frame, completion: .contentProcessed { _ in })
        } else {
            socket?.send(packet)
        }
    }

    /// Tears the session down (TEARDOWN when active) and closes the sockets. Idempotent.
    public func stop() async {
        let previous: (wasActive: Bool, session: String?)? = stateLock.withLock {
            if stopped { return nil }
            stopped = true
            let snapshot = (active, sessionID)
            active = false
            return snapshot
        }
        guard let previous else { return }

        keepaliveTask?.cancel()
        keepaliveTask = nil
        readerTask?.cancel()
        readerTask = nil

        if previous.wasActive, let session = previous.session {
            let target = contentBase ?? url.baseURL
            let seq = nextCSeq()
            let message = RTSPMessage.request(
                method: "TEARDOWN",
                url: target,
                cseq: seq,
                headers: ["Session": session],
                authorization: authorizationHeader(method: "TEARDOWN", uri: target)
            )
            try? await sendData(message)
            try? await Task.sleep(for: .milliseconds(120))
        }
        connection.cancel()
        transportUDP?.close()
        transportUDP = nil
    }

    private func startKeepalive() {
        let interval = max(sessionTimeout / 2, 1)
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { break }
                await self.sendKeepAlive()
            }
        }
    }

    private func sendKeepAlive() async {
        let running = stateLock.withLock { active && !stopped }
        guard running else { return }
        let target = contentBase ?? url.baseURL
        let seq = nextCSeq()
        var headers: [String: String] = [:]
        let session = sessionID
        if let session { headers["Session"] = session }
        let message = RTSPMessage.request(
            method: "GET_PARAMETER",
            url: target,
            cseq: seq,
            headers: headers,
            authorization: authorizationHeader(method: "GET_PARAMETER", uri: target)
        )
        try? await sendData(message)
    }

    private func startReader() {
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if !(await self.drainOneMessage()) { break }
            }
        }
    }

    /// Consumes one RTSP response (keepalive replies) or interleaved frame from the camera.
    private func drainOneMessage() async -> Bool {
        while !Task.isCancelled {
            let firstByte = stateLock.withLock { buffer.first }
            if firstByte == 0x24 {
                let complete: Bool = stateLock.withLock {
                    let hasHeader = buffer.count >= 4
                    let length = hasHeader
                        ? Int(buffer[buffer.startIndex + 2]) << 8 | Int(buffer[buffer.startIndex + 3])
                        : 0
                    let done = hasHeader && buffer.count >= 4 + length
                    if done { Self.consume(4 + length, from: &buffer) }
                    return done
                }
                if complete { continue }
                if !(await receiveIntoBuffer()) { return false }
                continue
            }
            guard (try? await readResponse()) != nil else { return false }
            if stateLock.withLock({ stopped }) { return false }
        }
        return false
    }

    // MARK: RTSP plumbing

    private func connect() async throws {
        let once = BackchannelOnce()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.resume(.success(()))
            case .failed(let error):
                once.resume(.failure(error))
            case .waiting(let error):
                once.resume(.failure(error))
            case .cancelled:
                once.resume(.failure(ONVIFBackchannelError.connectionFailed("Cancelled")))
            default:
                break
            }
        }
        connection.start(queue: queue)
        try await withTaskCancellationHandler {
            try await once.wait()
        } onCancel: {
            once.resume(.failure(CancellationError()))
        }
    }

    private func request(
        _ method: String,
        url requestURL: String? = nil,
        headers: [String: String] = [:],
        includeRequire: Bool = false
    ) async throws -> RTSPResponse {
        let target = requestURL ?? contentBase ?? url.baseURL
        var attempt = 0
        while true {
            var merged = headers
            if includeRequire {
                merged["Require"] = Self.requireHeader
            }
            let session = sessionID
            if let session, method != "SETUP" {
                merged["Session"] = session
            }
            let seq = nextCSeq()
            let message = RTSPMessage.request(
                method: method,
                url: target,
                cseq: seq,
                headers: merged,
                authorization: authorizationHeader(method: method, uri: target)
            )
            try await sendData(message)
            let response = try await readResponse()
            if response.statusCode == 401, attempt < 2 {
                attempt += 1
                guard applyChallenge(from: response) else { return response }
                continue
            }
            return response
        }
    }

    private func nextCSeq() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        cseq += 1
        return cseq
    }

    private func sendData(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func receiveIntoBuffer() async -> Bool {
        guard let chunk = try? await receiveChunk(), !chunk.isEmpty else { return false }
        stateLock.withLock { buffer.append(chunk) }
        return true
    }

    private func receiveChunk() async throws -> Data? {
        let box = BackchannelBox<Data?>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                box.set(continuation)
                if Task.isCancelled {
                    box.resume(throwing: CancellationError())
                    return
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    if let error {
                        if Self.isClosedStreamError(error) {
                            box.resume(returning: nil)
                        } else {
                            box.resume(throwing: error)
                        }
                    } else if let data, !data.isEmpty {
                        box.resume(returning: data)
                    } else if isComplete {
                        box.resume(returning: nil)
                    } else {
                        box.resume(returning: Data())
                    }
                }
            }
        } onCancel: {
            box.resume(throwing: CancellationError())
        }
    }

    private func readResponse() async throws -> RTSPResponse {
        while true {
            let parsed: RTSPResponse? = stateLock.withLock {
                guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
                let headText = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                let head = RTSPMessage.parseHead(headText)
                let contentLength = Int(head.headers["content-length"] ?? "") ?? 0
                let total = (range.upperBound - buffer.startIndex) + contentLength
                guard buffer.count >= total else { return nil }
                let bodyStart = range.upperBound - buffer.startIndex
                let body = Data(buffer[(buffer.startIndex + bodyStart)..<(buffer.startIndex + total)])
                Self.consume(total, from: &buffer)
                return RTSPResponse(
                    statusCode: head.statusCode,
                    headers: head.headers,
                    authenticateChallenges: head.authenticateChallenges,
                    body: body
                )
            }
            if let parsed { return parsed }
            guard let chunk = try await receiveChunk(), !chunk.isEmpty else {
                throw ONVIFBackchannelError.connectionFailed("The camera closed the RTSP connection.")
            }
            stateLock.withLock { buffer.append(chunk) }
        }
    }

    // MARK: Auth

    private func applyChallenge(from response: RTSPResponse) -> Bool {
        for header in response.authenticateChallenges {
            if let digest = RTSPAuth.parseDigestChallenge(header) {
                authState = .digest(digest, nonceCount: 0)
                return true
            }
        }
        for header in response.authenticateChallenges where header.lowercased().hasPrefix("basic") {
            authState = .basic
            return true
        }
        return false
    }

    private func authorizationHeader(method: String, uri: String) -> String? {
        switch authState {
        case .digest(let challenge, let count):
            guard let username = url.username else { return nil }
            let nextCount = count + 1
            authState = .digest(challenge, nonceCount: nextCount)
            return RTSPAuth.digestAuthorization(
                challenge: challenge,
                username: username,
                password: url.password ?? "",
                method: method,
                uri: uri,
                nonceCount: nextCount
            )
        case .basic:
            return basicAuthorization
        case .none:
            return basicAuthorization
        }
    }

    private var basicAuthorization: String? {
        guard let username = url.username else { return nil }
        return "Basic " + Data("\(username):\(url.password ?? "")".utf8).base64EncodedString()
    }

    // MARK: Helpers

    private static func isClosedStreamError(_ error: Error) -> Bool {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return [Int32(ENODATA), Int32(ENOTCONN), Int32(ECONNRESET), Int32(ECANCELED)].contains(code.rawValue)
        }
        return false
    }

    private static func consume(_ count: Int, from buffer: inout Data) {
        buffer.removeFirst(count)
        if buffer.isEmpty {
            buffer = Data()
        }
    }

    private static func rtpPacket(
        payloadType: UInt8,
        ssrc: UInt32,
        sequence: UInt16,
        timestamp: UInt32,
        marker: Bool,
        payload: Data
    ) -> Data {
        var packet = Data(capacity: 12 + payload.count)
        packet.append(0x80)
        packet.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        packet.append(UInt8(sequence >> 8))
        packet.append(UInt8(sequence & 0xFF))
        packet.append(UInt8((timestamp >> 24) & 0xFF))
        packet.append(UInt8((timestamp >> 16) & 0xFF))
        packet.append(UInt8((timestamp >> 8) & 0xFF))
        packet.append(UInt8(timestamp & 0xFF))
        packet.append(UInt8((ssrc >> 24) & 0xFF))
        packet.append(UInt8((ssrc >> 16) & 0xFF))
        packet.append(UInt8((ssrc >> 8) & 0xFF))
        packet.append(UInt8(ssrc & 0xFF))
        packet.append(payload)
        return packet
    }

    private static func serverRTPPort(fromTransport header: String?) -> UInt16? {
        guard let value = headerParameter("server_port", in: header) else { return nil }
        let first = value.split(separator: "-").first.map(String.init) ?? value
        return UInt16(first.trimmingCharacters(in: .whitespaces))
    }

    private static func headerParameter(_ name: String, in header: String?) -> String? {
        guard let header else { return nil }
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let equal = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
            if key == name {
                return String(trimmed[trimmed.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func sessionTimeout(fromSessionHeader header: String) -> TimeInterval {
        guard let raw = headerParameter("timeout", in: header), let seconds = TimeInterval(raw), seconds > 0 else {
            return 60
        }
        return seconds
    }

    // MARK: SDP

    private struct BackchannelTrack {
        var payloadType: UInt8
        var codec: RTSPAudioCodec
        var sampleRate: Int
        var control: String?
    }

    /// Finds the `sendonly` audio m-section (audio the camera receives) and its PCMU/PCMA codec.
    static func parseBackchannelTrack(sdp: String) -> (payloadType: UInt8, codec: RTSPAudioCodec, sampleRate: Int, control: String?)? {
        struct Section {
            var payloadType: UInt8?
            var codec: RTSPAudioCodec?
            var sampleRate: Int = 8_000
            var control: String?
            var sendOnly = false
        }
        var sessionControl: String?
        var inMedia = false
        var inAudio = false
        var current = Section()
        var tracks: [(payloadType: UInt8, codec: RTSPAudioCodec, sampleRate: Int, control: String?)] = []

        func finishSection() {
            guard inAudio, current.sendOnly, let codec = current.codec, let payloadType = current.payloadType else { return }
            tracks.append((payloadType, codec, current.sampleRate, current.control ?? sessionControl))
        }

        for rawLine in sdp.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("m=") {
                finishSection()
                inMedia = true
                inAudio = line.hasPrefix("m=audio")
                current = Section()
                if inAudio {
                    // m=audio <port> RTP/AVP <payload types...>
                    let parts = line.split(separator: " ").map(String.init)
                    if let firstPT = parts.dropFirst(3).first, let value = UInt8(firstPT) {
                        current.payloadType = value
                        // RFC 3551 static payload types: 0 = PCMU, 8 = PCMA (8 kHz).
                        if value == 0 {
                            current.codec = .pcmu
                        } else if value == 8 {
                            current.codec = .pcma
                        }
                    }
                }
                continue
            }
            if !inMedia {
                if line.hasPrefix("a=control:") {
                    sessionControl = String(line.dropFirst("a=control:".count))
                }
                continue
            }
            guard inAudio else { continue }
            if line == "a=sendonly" {
                current.sendOnly = true
            } else if line.hasPrefix("a=rtpmap:") {
                let value = String(line.dropFirst("a=rtpmap:".count))
                let parts = value.split(separator: " ")
                guard parts.count >= 2, let pt = UInt8(parts[0]) else { continue }
                let codecParts = parts[1].split(separator: "/")
                guard let name = codecParts.first?.uppercased() else { continue }
                let rate = codecParts.count >= 2 ? Int(codecParts[1]) ?? 8_000 : 8_000
                if name == "PCMU" {
                    current.codec = .pcmu
                    current.payloadType = pt
                    current.sampleRate = rate
                } else if name == "PCMA" {
                    current.codec = .pcma
                    current.payloadType = pt
                    current.sampleRate = rate
                } else if current.payloadType == pt {
                    // The m-line's payload type maps to an unsupported codec.
                    current.codec = nil
                }
            } else if line.hasPrefix("a=control:") {
                current.control = String(line.dropFirst("a=control:".count))
            }
        }
        finishSection()
        guard let first = tracks.first else { return nil }
        return (payloadType: first.payloadType, codec: first.codec, sampleRate: first.sampleRate, control: first.control)
    }
}

// MARK: - UDP socket

/// Bound UDP socket used as the backchannel RTP source port announced in RTSP SETUP.
private final class BackchannelUDPSocket: @unchecked Sendable {
    private var fd: Int32 = -1
    let localPort: UInt16
    private var destination: sockaddr_storage
    private var destinationLength: socklen_t
    private var family: Int32
    private let lock = NSLock()

    init(host: String) throws {
        let resolved = try Self.resolve(host: host, port: 0, type: SOCK_DGRAM)
        let socketFD = Darwin.socket(resolved.family, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else {
            throw ONVIFBackchannelError.connectionFailed("Could not create the backchannel UDP socket.")
        }
        var bindAddress = sockaddr_storage()
        var bindLength: socklen_t
        if resolved.family == AF_INET6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = 0
            addr.sin6_addr = in6addr_any
            withUnsafeMutableBytes(of: &bindAddress) { destination in
                withUnsafeBytes(of: &addr) { source in
                    destination.copyMemory(from: source)
                }
            }
            bindLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
            withUnsafeMutableBytes(of: &bindAddress) { destination in
                withUnsafeBytes(of: &addr) { source in
                    destination.copyMemory(from: source)
                }
            }
            bindLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        }
        let bindResult = withUnsafePointer(to: &bindAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(socketFD, sockaddrPointer, bindLength)
            }
        }
        guard bindResult == 0 else {
            Darwin.close(socketFD)
            throw ONVIFBackchannelError.connectionFailed("Could not bind the backchannel UDP socket.")
        }
        var bound = sockaddr_storage()
        var boundLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(socketFD, sockaddrPointer, &boundLength)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(socketFD)
            throw ONVIFBackchannelError.connectionFailed("Could not read the backchannel UDP port.")
        }
        // Both sockaddr_in and sockaddr_in6 store the port in network byte order at offset 2.
        var port: UInt16 = 0
        withUnsafeBytes(of: &bound) { raw in
            port = UInt16(bigEndian: raw.load(fromByteOffset: 2, as: UInt16.self))
        }
        self.fd = socketFD
        self.localPort = port
        self.destination = resolved.address
        self.destinationLength = resolved.length
        self.family = resolved.family
        self.host = host
    }

    deinit {
        close()
    }

    /// Resolves `host` with the camera's advertised RTP server port.
    func setDestination(port: UInt16) throws {
        let resolved = try Self.resolve(host: host, port: port, type: SOCK_DGRAM)
        lock.lock()
        destination = resolved.address
        destinationLength = resolved.length
        lock.unlock()
    }

    // Host is kept separately for re-resolution once SETUP reports the server port.
    private var host: String = ""

    func close() {
        lock.lock()
        let fd = self.fd
        self.fd = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    func send(_ data: Data) {
        lock.lock()
        let fd = self.fd
        var target = self.destination
        let length = self.destinationLength
        lock.unlock()
        guard fd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    sendto(fd, base, data.count, 0, sockaddrPointer, length)
                }
            }
        }
    }

    private static func resolve(host: String, port: UInt16, type: Int32) throws -> (family: Int32, address: sockaddr_storage, length: socklen_t) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = type
        hints.ai_protocol = type == SOCK_DGRAM ? IPPROTO_UDP : IPPROTO_TCP
        var results: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &results)
        guard status == 0, let info = results else {
            throw ONVIFBackchannelError.connectionFailed("Could not resolve \(host).")
        }
        defer { freeaddrinfo(results) }
        var current: UnsafeMutablePointer<addrinfo>? = info
        while let pointer = current {
            let candidate = pointer.pointee
            if candidate.ai_family == AF_INET || candidate.ai_family == AF_INET6 {
                guard Int(candidate.ai_addrlen) <= MemoryLayout<sockaddr_storage>.size,
                      let addr = candidate.ai_addr else {
                    current = candidate.ai_next
                    continue
                }
                var storage = sockaddr_storage()
                withUnsafeMutableBytes(of: &storage) { destination in
                    destination.copyMemory(from: UnsafeRawBufferPointer(start: addr, count: Int(candidate.ai_addrlen)))
                }
                return (candidate.ai_family, storage, candidate.ai_addrlen)
            }
            current = candidate.ai_next
        }
        throw ONVIFBackchannelError.connectionFailed("Could not resolve \(host).")
    }
}

// MARK: - Talkback bridge

/// Bridges HomeKit talkback Opus packets to a camera's ONVIF backchannel.
///
/// Created per active HomeKit live stream for doorbell cameras. The backchannel RTSP session is
/// opened lazily on the first talkback packet, kept alive while audio flows and closed after
/// `idleTimeout` without packets so the camera's backchannel is released between bursts.
public actor ONVIFTalkbackBridge {
    private let url: RTSPURL
    private let audio: HAPTalkbackAudio?
    private let idleTimeout: Duration
    private var session: ONVIFBackchannelSession?
    private var starting = false
    private var stopped = false
    private var idleTask: Task<Void, Never>?
    private var packetsSeen = 0
    private var packetsForwarded = 0

    /// True when the HomeKit Opus format could be decoded on this machine.
    public nonisolated let isSupported: Bool

    public init(
        url: RTSPURL,
        sampleRate: Int = 16_000,
        packetTimeMs: Int = 20,
        idleTimeout: Duration = .seconds(2)
    ) {
        self.url = url
        self.audio = HAPTalkbackAudio(sampleRate: sampleRate, channels: 1, packetTimeMs: max(10, packetTimeMs))
        self.isSupported = self.audio != nil
        self.idleTimeout = idleTimeout
    }

    /// Handles one Opus packet received from the HomeKit controller on the live audio port.
    public func handleOpusPacket(_ packet: Data) async {
        guard !stopped, let audio, !packet.isEmpty else { return }
        packetsSeen += 1
        if packetsSeen == 1 || packetsSeen % 250 == 0 {
            talkbackLog.notice("Talkback packets received=\(self.packetsSeen, privacy: .public) bytes=\(packet.count, privacy: .public)")
        }
        guard let payload = audio.transcode(opusPacket: packet), !payload.isEmpty else {
            if packetsSeen <= 3 || packetsSeen % 250 == 0 {
                talkbackLog.error("Talkback Opus decode failed packets=\(self.packetsSeen, privacy: .public) bytes=\(packet.count, privacy: .public)")
            }
            return
        }
        scheduleIdleStop()
        if session == nil {
            if starting { return }
            starting = true
            let candidate = ONVIFBackchannelSession(url: url)
            do {
                let configuration = try await candidate.start()
                if stopped {
                    await candidate.stop()
                    starting = false
                    return
                }
                session = candidate
                starting = false
                talkbackLog.notice("Backchannel opened codec=\(configuration.codec.rawValue, privacy: .public) payloadType=\(configuration.payloadType, privacy: .public) rate=\(configuration.sampleRate, privacy: .public) tcp=\(configuration.usesTCP, privacy: .public)")
            } catch {
                starting = false
                talkbackLog.error("Backchannel failed url=\(self.url.host, privacy: .public) error=\(String(describing: error), privacy: .public)")
                return
            }
        }
        session?.send(payload: payload)
        packetsForwarded += 1
        if packetsForwarded == 1 || packetsForwarded % 250 == 0 {
            talkbackLog.notice("Talkback forwarding packets=\(self.packetsForwarded, privacy: .public) bytes=\(payload.count, privacy: .public)")
        }
    }

    /// Stops the backchannel immediately (live stream ended or camera changed).
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        idleTask?.cancel()
        idleTask = nil
        let active = session
        session = nil
        await active?.stop()
    }

    private func scheduleIdleStop() {
        idleTask?.cancel()
        let interval = idleTimeout
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            await self?.closeForIdle()
        }
    }

    private func closeForIdle() async {
        guard !stopped else { return }
        idleTask = nil
        let active = session
        session = nil
        if active != nil {
            talkbackLog.notice("Backchannel closed after idle")
        }
        await active?.stop()
    }
}

// MARK: - Continuation helpers

/// Resumes a continuation at most once, storing an early result.
private final class BackchannelOnce: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?
    private var completed = false
    private let lock = NSLock()

    func resume(_ result: Result<Void, Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let current = continuation
        continuation = nil
        if current == nil {
            pendingResult = result
        }
        lock.unlock()
        current?.resume(with: result)
    }

    func wait() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let result = pendingResult {
                pendingResult = nil
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }
}

/// Resumes a continuation at most once with a value or an error.
private final class BackchannelBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    func set(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resume(returning value: T) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(throwing: error)
    }
}
