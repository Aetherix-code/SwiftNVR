import CryptoKit
import Foundation
import Network
import Security

/// Controls TLS certificate verification for `rtsps://` connections.
public enum RTSPTLSTrustPolicy: Sendable, Hashable, Codable {
    /// Standard system TLS trust evaluation (default).
    case system
    /// Trusts only a server whose leaf certificate SHA-256 DER digest matches the given bytes.
    /// Useful for local LAN cameras/NVRs using self-signed certificates.
    case pinnedSHA256(Data)
    /// Accepts any server certificate without verification. Only use for explicit local testing.
    case allowUntrusted

    /// Stable string form persisted in the camera database: `system`, `untrusted` or
    /// `pinned:<lowercase sha-256 hex>`.
    public var storedValue: String {
        switch self {
        case .system:
            "system"
        case .allowUntrusted:
            "untrusted"
        case .pinnedSHA256(let digest):
            "pinned:" + digest.hexString
        }
    }

    /// Rebuilds a policy from ``storedValue``; returns `.system` for anything unrecognized so
    /// an older database or a hand-edited value never disables verification.
    public static func fromStoredValue(_ stored: String?) -> RTSPTLSTrustPolicy {
        guard let stored, !stored.isEmpty else { return .system }
        if stored == "untrusted" { return .allowUntrusted }
        if stored.hasPrefix("pinned:"),
           let digest = Data(hexString: String(stored.dropFirst("pinned:".count))),
           digest.count == 32 {
            return .pinnedSHA256(digest)
        }
        return .system
    }
}

/// Minimal RTSP client for H.264/H.265 cameras over TCP-interleaved RTP.
/// Uses Network.framework directly — no ffmpeg, go2rtc or other helpers.
///
/// Typical use:
/// ```swift
/// let client = RTSPClient(url: try RTSPURL("rtsp://user:pass@192.168.1.42/stream"))
/// let info = try await client.start()
/// while let packet = try await client.nextPacket() { ... }
/// ```
public struct RTSPMediaPacket: Sendable, Hashable {
    public let channel: Int
    public let payload: Data

    public init(channel: Int, payload: Data) {
        self.channel = channel
        self.payload = payload
    }
}

public final class RTSPClient: @unchecked Sendable {
    public let url: RTSPURL
    public let tlsTrustPolicy: RTSPTLSTrustPolicy

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.swiftnvr.rtsp")
    private let stateLock = NSLock()
    private var buffer = Data()
    private var queuedRTP: [RTSPMediaPacket] = []
    private var cseq = 0
    private var sessionID: String?
    private var contentBase: String?
    private var isConnected = false
    /// SSRC of the camera's video RTP stream, learned from arriving packets. Used as the
    /// media source in RTCP feedback (PLI key-frame requests).
    private var videoSSRC: UInt32?
    /// SSRC this client reports in its RTCP feedback packets.
    private let localSSRC: UInt32 = UInt32.random(in: 1...UInt32.max)
    private var isStopped = false

    private enum AuthState {
        case none
        case basic
        case digest(challenge: DigestChallenge, nonceCount: Int)
    }
    private var authState: AuthState = .none

    public init(url: RTSPURL, tlsTrustPolicy: RTSPTLSTrustPolicy = .system) {
        self.url = url
        self.tlsTrustPolicy = tlsTrustPolicy
        let host = NWEndpoint.Host(url.host)
        let defaultPort: NWEndpoint.Port = url.isTLS ? 322 : 554
        let port = NWEndpoint.Port(rawValue: UInt16(url.port)) ?? defaultPort
        let parameters = Self.makeParameters(isTLS: url.isTLS, trustPolicy: tlsTrustPolicy)
        self.connection = NWConnection(host: host, port: port, using: parameters)
    }

    /// Builds TCP or TLS network parameters for RTSP/RTSPS.
    ///
    /// Defaults to standard system trust evaluation. Self-signed LAN cameras should opt into
    /// `.pinnedSHA256(_:)` rather than disabling verification globally.
    static func makeParameters(isTLS: Bool, trustPolicy: RTSPTLSTrustPolicy = .system) -> NWParameters {
        guard isTLS else { return .tcp }
        let tlsOptions = NWProtocolTLS.Options()
        switch trustPolicy {
        case .system:
            break
        case .pinnedSHA256(let expectedDigest):
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, secTrust, completion in
                    let trust = sec_trust_copy_ref(secTrust).takeUnretainedValue()
                    guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                          let leaf = chain.first else {
                        completion(false)
                        return
                    }
                    let certData = SecCertificateCopyData(leaf) as Data
                    let digest = Data(SHA256.hash(data: certData))
                    completion(digest == expectedDigest)
                },
                DispatchQueue.global(qos: .userInitiated)
            )
        case .allowUntrusted:
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, _, completion in
                    completion(true)
                },
                DispatchQueue.global(qos: .userInitiated)
            )
        }
        return NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
    }

    /// Connects once over TLS without verifying the certificate and returns the SHA-256 digest
    /// of the leaf certificate the camera presented. Used by the UI to fill in a pin for
    /// self-signed LAN cameras: the pin is captured, the connection is dropped, and the actual
    /// stream then connects with `.pinnedSHA256(_:)` verification.
    public static func captureTLSPin(url: RTSPURL, timeout: TimeInterval = 10) async throws -> Data {
        let box = TLSLeafHashBox()
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, secTrust, completion in
                let trust = sec_trust_copy_ref(secTrust).takeUnretainedValue()
                if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                   let leaf = chain.first {
                    let certData = SecCertificateCopyData(leaf) as Data
                    box.set(Data(SHA256.hash(data: certData)))
                }
                completion(true)
            },
            DispatchQueue.global(qos: .userInitiated)
        )
        let parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let host = NWEndpoint.Host(url.host)
        let port = NWEndpoint.Port(rawValue: UInt16(url.port)) ?? 322
        let connection = NWConnection(host: host, port: port, using: parameters)
        defer { connection.cancel() }
        let once = OnceContinuation()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.resume()
            case .failed(let error):
                once.resume(throwing: error)
            case .waiting(let error):
                once.resume(throwing: error)
            case .cancelled:
                once.resume(throwing: CaptureError.connectionClosed)
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "app.swiftnvr.rtsp.pin"))
        try await Self.withTimeout(seconds: timeout, error: CaptureError.rtspTimeout(method: "TLS probe")) {
            try await withTaskCancellationHandler {
                try await once.wait()
            } onCancel: {
                once.resume(throwing: CancellationError())
            }
        }
        guard let pin = box.current() else { throw CaptureError.tlsCertificateCaptureFailed }
        return pin
    }

    deinit {
        stop()
    }

    public func stop() {
        let shouldCancel: Bool
        stateLock.lock()
        isConnected = false
        shouldCancel = !isStopped
        isStopped = true
        stateLock.unlock()
        if shouldCancel {
            connection.cancel()
        }
    }

    private func setConnected(_ connected: Bool) {
        stateLock.lock()
        isConnected = connected && !isStopped
        stateLock.unlock()
    }

    private func setSessionID(_ id: String?) {
        stateLock.lock()
        sessionID = id
        stateLock.unlock()
    }

    private func currentSessionID() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionID
    }

    private func keepAliveSnapshot() -> (connected: Bool, sessionID: String?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (isConnected && !isStopped, sessionID)
    }

    private func nextCSeq() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        cseq += 1
        return cseq
    }

    // MARK: - Handshake

    /// Connects and performs OPTIONS → DESCRIBE → SETUP → PLAY. Returns the video track details.
    /// Every request carries a timeout so a camera that accepts TCP but stops answering RTSP
    /// fails the pipeline (and schedules a reconnect) instead of hanging in `.connecting` forever.
    public func start() async throws -> RTSPStreamInfo {
        // SRTP (a=crypto / ?enableSrtp) is not supported: rejecting it here gives a clear error
        // instead of a connected stream whose RTP payloads are undecodable ciphertext.
        if url.path.lowercased().contains("enablesrtp") {
            throw CaptureError.unsupportedStream(
                "The URL requests SRTP-encrypted media (?enableSrtp), which SwiftNVR does not support. Remove ?enableSrtp from the URL or disable SRTP on the camera."
            )
        }
        try await Self.withTimeout(seconds: 10, error: CaptureError.rtspTimeout(method: "connect")) {
            try await self.connect()
        }

        let options = try await request("OPTIONS")
        guard options.statusCode == 200 else { throw CaptureError.rtspError(method: "OPTIONS", status: options.statusCode) }

        let describe = try await request("DESCRIBE", headers: ["Accept": "application/sdp"])
        guard describe.statusCode == 200 else { throw CaptureError.rtspError(method: "DESCRIBE", status: describe.statusCode) }
        if let base = describe.headers["content-base"] ?? describe.headers["content-location"],
           !base.trimmingCharacters(in: .whitespaces).isEmpty {
            contentBase = base.trimmingCharacters(in: .whitespaces)
        }
        let sdpText = String(decoding: describe.body, as: UTF8.self)
        if Self.advertisesSRTP(sdpText) {
            throw CaptureError.unsupportedStream(
                "The camera's stream uses SRTP encryption (a=crypto), which SwiftNVR does not support. Disable SRTP on the camera or use a non-encrypted stream."
            )
        }
        guard var info = SDPParser.parse(sdpText) else {
            throw CaptureError.unsupportedStream("The camera's SDP has no H.264 or H.265 video track.")
        }

        let setup = try await request("SETUP", url: resolveControl(info.control), headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"])
        guard setup.statusCode == 200 else { throw CaptureError.rtspError(method: "SETUP", status: setup.statusCode) }
        if let header = setup.headers["session"] {
            setSessionID(header.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) })
        }

        // Optional audio track (AAC, Opus or G.711) on interleaved channels 2-3; Opus is
        // forwarded on channel 2 for CMAF pass-through even though it is not decoded here.
        // If the camera rejects the audio SETUP the video still plays, just without sound.
        if let audio = info.audio {
            let audioSetup = try await request("SETUP", url: resolveControl(audio.control), headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=2-3"])
            if audioSetup.statusCode == 200 {
                if let header = audioSetup.headers["session"], currentSessionID() == nil {
                    setSessionID(header.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) })
                }
            } else {
                info.audio = nil
            }
        }

        let play = try await request("PLAY", url: contentBase ?? url.baseURL, headers: ["Range": "npt=0.000-"])
        guard play.statusCode == 200 else { throw CaptureError.rtspError(method: "PLAY", status: play.statusCode) }
        return info
    }

    /// True when the SDP negotiates SRTP media encryption (`a=crypto:` attributes).
    private static func advertisesSRTP(_ sdp: String) -> Bool {
        sdp.components(separatedBy: .newlines).contains { line in
            line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("a=crypto")
        }
    }

    /// Races an operation against a timeout so a silent camera cannot block a pipeline forever.
    private static func withTimeout<T: Sendable>(seconds: TimeInterval, error: any Error & Sendable, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw error
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw error }
            return first
        }
    }

    private func resolveControl(_ control: String?) -> String {
        Self.resolveControl(control, baseURL: url.baseURL, contentBase: contentBase)
    }

    /// Resolves an SDP `a=control:` value against `contentBase` (from `DESCRIBE`'s
    /// `Content-Base`/`Content-Location`) or the request's `baseURL` per RFC 2326 §C.1.1.
    /// Query strings and fragments are stripped from the base before appending relative paths so
    /// query-bearing URLs like `rtsps://host:7441/stream?token=1` resolve `trackID=0` correctly.
    static func resolveControl(_ control: String?, baseURL: String, contentBase: String? = nil) -> String {
        let trimmedBase = (contentBase?.trimmingCharacters(in: .whitespaces)).flatMap { $0.isEmpty ? nil : $0 } ?? baseURL
        guard let rawControl = control?.trimmingCharacters(in: .whitespaces),
              !rawControl.isEmpty,
              rawControl != "*" else {
            return trimmedBase
        }
        let lower = rawControl.lowercased()
        if lower.hasPrefix("rtsp://") || lower.hasPrefix("rtsps://") {
            return rawControl
        }
        let withoutFragment = trimmedBase.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let withoutQuery = String(withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
        if rawControl.hasPrefix("/") {
            if let schemeRange = withoutQuery.range(of: "://") {
                let afterScheme = withoutQuery[schemeRange.upperBound...]
                if let slash = afterScheme.firstIndex(of: "/") {
                    return String(withoutQuery[..<slash]) + rawControl
                }
            }
            return withoutQuery + rawControl
        }
        return withoutQuery.hasSuffix("/") ? withoutQuery + rawControl : withoutQuery + "/" + rawControl
    }

    // MARK: - Streaming

    /// Returns the next video RTP packet (interleaved channel 0), skipping audio packets, or
    /// `nil` when the connection closes.
    public func nextPacket() async throws -> Data? {
        while let packet = try await nextMediaPacket() {
            if packet.channel == 0 { return packet.payload }
        }
        return nil
    }

    /// Returns the next media RTP packet from channel 0 (video) or channel 2 (audio), or `nil`
    /// when the connection closes.
    public func nextMediaPacket() async throws -> RTSPMediaPacket? {
        while true {
            if !queuedRTP.isEmpty {
                return queuedRTP.removeFirst()
            }
            if let frame = parseInterleaved() {
                if frame.channel == 0 || frame.channel == 2 {
                    return RTSPMediaPacket(channel: frame.channel, payload: frame.payload)
                }
                continue
            }
            if buffer.first == 0x24 {
                // An interleaved frame header arrived in pieces.
                guard let chunk = try await receiveOnce() else { return nil }
                buffer.append(chunk)
                continue
            }
            if buffer.starts(with: Data("RTSP/".utf8)) {
                // A server message (e.g. keep-alive response) — consume it when complete.
                if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let headText = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                    let head = RTSPMessage.parseHead(headText)
                    let contentLength = Int(head.headers["content-length"] ?? "") ?? 0
                    let total = (range.upperBound - buffer.startIndex) + contentLength
                    if buffer.count >= total {
                        Self.consume(total, from: &buffer)
                        continue
                    }
                }
                guard let chunk = try await receiveOnce() else { return nil }
                buffer.append(chunk)
                continue
            }
            guard let chunk = try await receiveOnce() else { return nil }
            if chunk.isEmpty { continue }
            buffer.append(chunk)
        }
    }

    // MARK: - Connection plumbing

    private func connect() async throws {
        if keepAliveSnapshot().connected { return }
        let once = OnceContinuation()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.resume()
            case .failed(let error):
                once.resume(throwing: error)
            case .waiting(let error):
                once.resume(throwing: error)
            case .cancelled:
                once.resume(throwing: CaptureError.connectionClosed)
            default:
                break
            }
        }
        connection.start(queue: queue)
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await once.wait()
        } onCancel: {
            once.resume(throwing: CancellationError())
        }
        setConnected(true)
        // Keep the handler so a later failure is visible through receive errors; no continuation left.
    }

    private func send(_ data: Data) async throws {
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

    /// Sends an RTSP keep-alive (`GET_PARAMETER` with the `Session` header) so the camera keeps
    /// streaming past its session timeout. Safe to call while `nextPacket()` is running: it only
    /// writes to the connection; the server's reply is consumed by `nextPacket()`.
    public func sendKeepAlive() async throws {
        let state = keepAliveSnapshot()
        guard state.connected, let activeSessionID = state.sessionID else { return }
        let seq = nextCSeq()
        let target = contentBase ?? url.baseURL
        let authorization = authorizationHeader(method: "GET_PARAMETER", uri: target)
        let message = RTSPMessage.request(
            method: "GET_PARAMETER",
            url: target,
            cseq: seq,
            headers: ["Session": activeSessionID],
            authorization: authorization
        )
        try await send(message)
    }

    /// Asks the camera for an immediate IDR key frame via an RTCP PLI (Picture Loss Indication)
    /// on the video RTCP interleaved channel. Used when a HomeKit live view starts or the
    /// controller requests a key frame, so live view does not wait for the camera's next
    /// natural key frame (GOP intervals of 2–8 s are common). Cameras that do not honor RTCP
    /// feedback simply ignore the packet. Best-effort: failures are silently dropped.
    public func requestVideoKeyFrame() async {
        guard isConnected, let videoSSRC else { return }
        // RTCP PSFB-PLI: V=2, P=0, FMT=1, PT=206, length=1 (2 words incl. header), then the
        // sender SSRC and the media source SSRC (RFC 4585 §6.3.1).
        var packet = Data()
        packet.append(contentsOf: [0x81, 0xCE, 0x00, 0x01])
        var local = localSSRC.bigEndian
        var media = videoSSRC.bigEndian
        withUnsafeBytes(of: &local) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &media) { packet.append(contentsOf: $0) }
        // TCP-interleaved frame on channel 1 (video RTCP per the SETUP negotiation).
        var frame = Data([0x24, 0x01, UInt8(packet.count >> 8), UInt8(packet.count & 0xFF)])
        frame.append(packet)
        try? await send(frame)
    }

    /// Network.framework can report a peer's graceful half-close as a POSIX error (e.g. ENODATA)
    /// instead of a clean EOF. Treat those as the end of the stream.
    private static let closedStreamCodes: Set<Int32> = [
        Int32(ENODATA), Int32(ENOTCONN), Int32(ECONNRESET), Int32(ECONNABORTED),
        Int32(EPIPE), Int32(ECANCELED), Int32(EBADF),
    ]

    private static func isClosedStreamError(_ error: Error) -> Bool {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return closedStreamCodes.contains(code.rawValue)
        }
        if let posix = error as? POSIXError {
            return closedStreamCodes.contains(posix.code.rawValue)
        }
        return false
    }

    private func receiveOnce() async throws -> Data? {
        let box = ContinuationBox<Data?>()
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
            // The NWConnection completion does not fire on task cancellation; resume the
            // continuation ourselves so a cancelled request task can actually finish
            // (otherwise a timeout racing a receive would deadlock the task group).
            box.resume(throwing: CancellationError())
        }
    }

    /// Sends a request and transparently handles 401 challenges: Digest is preferred when offered,
    /// Basic is used when that is all the camera supports. A stale nonce gets one extra retry.
    private func request(_ method: String, url requestURL: String? = nil, headers: [String: String] = [:]) async throws -> RTSPResponse {
        let target = requestURL ?? url.baseURL
        var response = try await Self.withTimeout(seconds: 10, error: CaptureError.rtspTimeout(method: method)) {
            try await self.sendRequest(method, url: target, headers: headers)
        }
        guard response.statusCode == 401 else { return response }

        for _ in 0..<2 {
            guard let challenge = bestChallenge(from: response) else { break }
            switch challenge {
            case .digest(let digest):
                authState = .digest(challenge: digest, nonceCount: 0)
            case .basic:
                if case .digest = authState {
                    // The camera already told us Digest is what it wants; don't downgrade.
                } else {
                    authState = .basic
                }
            }
            response = try await Self.withTimeout(seconds: 10, error: CaptureError.rtspTimeout(method: method)) {
                try await self.sendRequest(method, url: target, headers: headers)
            }
            if response.statusCode != 401 { break }
        }
        return response
    }

    private enum AuthChallenge {
        case digest(DigestChallenge)
        case basic
    }

    /// Picks the strongest challenge a camera offered (Digest over Basic).
    private func bestChallenge(from response: RTSPResponse) -> AuthChallenge? {
        for header in response.authenticateChallenges {
            if let digest = RTSPAuth.parseDigestChallenge(header) {
                return .digest(digest)
            }
        }
        for header in response.authenticateChallenges where header.lowercased().hasPrefix("basic") {
            return .basic
        }
        return nil
    }

    private func sendRequest(_ method: String, url target: String, headers: [String: String]) async throws -> RTSPResponse {
        let seq = nextCSeq()
        var merged = headers
        if let activeSessionID = currentSessionID() {
            merged["Session"] = activeSessionID
        }
        let message = RTSPMessage.request(
            method: method,
            url: target,
            cseq: seq,
            headers: merged,
            authorization: authorizationHeader(method: method, uri: target)
        )
        try await send(message)
        return try await readResponse()
    }

    private var basicAuthorization: String? {
        guard let username = url.username else { return nil }
        let credentials = "\(username):\(url.password ?? "")"
        return "Basic " + Data(credentials.utf8).base64EncodedString()
    }

    private func authorizationHeader(method: String, uri: String) -> String? {
        switch authState {
        case .digest(let challenge, let count):
            guard let username = url.username else { return nil }
            let nextCount = count + 1
            authState = .digest(challenge: challenge, nonceCount: nextCount)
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
            // First attempt: try preemptive Basic when credentials exist. Cameras that want Digest
            // answer 401 with a challenge, which switches the auth state above.
            return basicAuthorization
        }
    }

    private func readResponse() async throws -> RTSPResponse {
        while true {
            if let frame = parseInterleaved() {
                if frame.channel == 0 || frame.channel == 2 {
                    queuedRTP.append(RTSPMediaPacket(channel: frame.channel, payload: frame.payload))
                }
                continue
            }
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headText = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                let head = RTSPMessage.parseHead(headText)
                let contentLength = Int(head.headers["content-length"] ?? "") ?? 0
                let total = (range.upperBound - buffer.startIndex) + contentLength
                if buffer.count < total {
                    guard let chunk = try await receiveOnce() else { throw CaptureError.connectionClosed }
                    buffer.append(chunk)
                    continue
                }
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
            guard let chunk = try await receiveOnce() else { throw CaptureError.connectionClosed }
            buffer.append(chunk)
        }
    }

    /// Consumes bytes from the receive buffer and periodically compacts its storage.
    /// `Data.removeFirst` only advances `startIndex` and keeps the old backing allocation;
    /// repeatedly appending after it grew the buffer to hundreds of MB per camera stream.
    static func consume(_ count: Int, from buffer: inout Data) {
        buffer.removeFirst(count)
        if buffer.isEmpty {
            buffer = Data()
        } else if buffer.startIndex >= bufferCompactionThreshold {
            buffer = Data(buffer)
        }
    }

    static let bufferCompactionThreshold = 256 * 1024

    /// Removes and returns one complete `$<channel><length><payload>` frame, if buffered.
    private func parseInterleaved() -> (channel: Int, payload: Data)? {
        guard buffer.count >= 4 else { return nil }
        let start = buffer.startIndex
        guard buffer[start] == 0x24 else { return nil }
        let channel = Int(buffer[start + 1])
        let length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
        guard buffer.count >= 4 + length else { return nil }
        let payload = Data(buffer[(start + 4)..<(start + 4 + length)])
        Self.consume(4 + length, from: &buffer)
        if channel == 0, payload.count >= 12, videoSSRC == nil {
            // RTP header: SSRC is the 32-bit word at offset 8.
            videoSSRC = payload[8..<12].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        return (channel, payload)
    }
}

/// Captures the SHA-256 digest of a leaf certificate from a TLS verify callback.
private final class TLSLeafHashBox: @unchecked Sendable {
    private let lock = NSLock()
    private var digest: Data?

    func set(_ digest: Data) {
        lock.lock()
        self.digest = digest
        lock.unlock()
    }

    func current() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return digest
    }
}

/// Resumes a continuation at most once, from any thread, with a value or an error.
/// Used for NWConnection callbacks whose completion never fires on task cancellation.
private final class ContinuationBox<T: Sendable>: @unchecked Sendable {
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

/// Resumes a continuation at most once, storing an early result if the state callback fires
/// before `wait()` installs the continuation.
private final class OnceContinuation: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?
    private var completed = false
    private let lock = NSLock()

    func resume() {
        resolve(.success(()))
    }

    func resume(throwing error: Error) {
        resolve(.failure(error))
    }

    private func resolve(_ result: Result<Void, Error>) {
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
            if Task.isCancelled {
                // Cancellation raced ahead of the handler installation; resume immediately.
                self.resume(throwing: CancellationError())
            }
        }
    }
}
