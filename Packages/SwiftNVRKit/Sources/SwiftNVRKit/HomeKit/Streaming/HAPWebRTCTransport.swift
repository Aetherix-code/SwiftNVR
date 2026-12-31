import Foundation
import Darwin
import os

public enum HAPWebRTCTransportError: Error, Sendable {
    case socketFailed
}

/// DTLS-SRTP transport for one WebRTC session: a single bound UDP socket
/// carrying DTLS (handshake + application data), with outbound RTP protected
/// by SRTP using the server-side keys derived by `HAPDTLSServer` (RFC 5764
/// exporter). Inbound application data (peer SRTP, e.g. talkback) is
/// decrypted by the DTLS layer and currently dropped — talkback receive is
/// out of scope for this send-only live-view implementation.
public final class HAPDTLSTransport: HAPWebRTCTransport, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")
    public let fingerprintSHA256: String
    public let localAddress: String
    public let localPort: UInt16

    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let dtls: HAPDTLSServer
    private var srtp: HAPSRTPContext?
    private var destination: (address: String, port: UInt16)?
    private var started = false
    private var icePassword: String?
    private var iceCheckTask: Task<Void, Never>?
    private var iceConnected = false
    private var iceNominatedSent = false
    private var iceLocalUfrag: String?
    private var iceRemoteUfrag: String?
    private var iceRemotePassword: String?
    private var iceTieBreaker: UInt64 = 0
    private var loggedFirstRequest = false

    public func configureICE(password: String) {
        lock.withLock { icePassword = password }
    }

    /// Starts outbound ICE connectivity checks to the peer. The camera is
    /// the controlling (ice-lite) agent, and the relay's public address
    /// cannot reach the camera's LAN candidate, so the camera must check
    /// out first; the relay answers Binding requests and then initiates
    /// DTLS. Checks repeat until a Binding response arrives.
    public func beginICEChecks(localUfrag: String, remoteUfrag: String, remotePassword: String) {
        let tieBreaker = HAPCrypto.randomBytes(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        lock.withLock {
            iceCheckTask?.cancel()
            iceConnected = false
            iceNominatedSent = false
            iceLocalUfrag = localUfrag
            iceRemoteUfrag = remoteUfrag
            iceRemotePassword = remotePassword
            iceTieBreaker = tieBreaker
            iceCheckTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled {
                    let done = self.lock.withLock { self.iceConnected }
                    guard !done, let destination = self.lock.withLock({ self.destination }) else {
                        if done { return }
                        try? await Task.sleep(for: .milliseconds(200))
                        continue
                    }
                    // Awaiting the nominated check's response; it is
                    // sent once, from the Binding success handler.
                    if self.lock.withLock({ self.iceNominatedSent }) {
                        try? await Task.sleep(for: .milliseconds(200))
                        continue
                    }
                    let request = HAPSTUN.bindingRequest(
                        username: "\(remoteUfrag):\(localUfrag)",
                        remotePassword: remotePassword,
                        tieBreaker: tieBreaker
                    )
                    let shouldLog = self.lock.withLock {
                        if self.loggedFirstRequest { return false }
                        self.loggedFirstRequest = true
                        return true
                    }
                    if shouldLog {
                        Self.log.notice("WebRTC first ICE check hex=\([UInt8](request).map { String(format: "%02x", $0) }.joined(), privacy: .public) localUfrag=\(localUfrag, privacy: .public) remoteUfrag=\(remoteUfrag, privacy: .public) password=\(remotePassword, privacy: .public)")
                    }
                    self.sendRaw(request, to: destination)
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
    }

    public init(localAddress: String) throws {
        let dtls = try HAPDTLSServer()
        self.dtls = dtls
        self.fingerprintSHA256 = dtls.fingerprintSHA256
        self.localAddress = localAddress
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw HAPWebRTCTransportError.socketFailed }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        guard inet_pton(AF_INET, localAddress, &addr.sin_addr) == 1 else {
            close(fd)
            throw HAPWebRTCTransportError.socketFailed
        }
        guard bind(fd, withUnsafePointer(to: &addr) { UnsafeRawPointer($0).assumingMemoryBound(to: sockaddr.self) }, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 else {
            close(fd)
            throw HAPWebRTCTransportError.socketFailed
        }
        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard getsockname(fd, withUnsafeMutablePointer(to: &bound) { UnsafeMutableRawPointer($0).assumingMemoryBound(to: sockaddr.self) }, &boundLength) == 0 else {
            close(fd)
            throw HAPWebRTCTransportError.socketFailed
        }
        self.socketFD = fd
        self.localPort = UInt16(bigEndian: bound.sin_port)
        // Start reading immediately: ICE connectivity checks (STUN) arrive
        // right after the offer, before Provide Answer installs the peer.
        beginReading()
    }

    private func beginReading() {
        guard readSource == nil else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: .global(qos: .userInitiated))
        lock.withLock { readSource = source }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 65_535)
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = recvfrom(
                socketFD, &buffer, buffer.count, 0,
                withUnsafeMutablePointer(to: &sender) { UnsafeMutableRawPointer($0).assumingMemoryBound(to: sockaddr.self) },
                &senderLength
            )
            guard count > 0 else { return }
            var sourceAddress = ""
            var sourcePort: UInt16 = 0
            var addressBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &sender.sin_addr, &addressBuffer, socklen_t(addressBuffer.count)) != nil {
                sourceAddress = String(cString: addressBuffer)
            }
            sourcePort = UInt16(bigEndian: sender.sin_port)
            let datagram = Data(buffer.prefix(count))
            Task { await self.handleInbound(datagram, source: (address: sourceAddress, port: sourcePort)) }
        }
        source.resume()
    }

    deinit {
        stopSync()
    }

    public func start(peer: HAPWebRTCPeer) async throws {
        lock.withLock {
            guard !started else { return }
            started = true
            // Peer destination: first host candidate in the answer.
            if let candidate = peer.candidates.first(where: { $0.candidate.contains(" typ host") }) ?? peer.candidates.first {
                let parts = candidate.candidate.split(separator: " ").map(String.init)
                if parts.count >= 6, let port = UInt16(parts[5]) {
                    destination = (parts[4], port)
                }
            }
        }
        // Reading already began in init; start only records the peer.
        beginReading()
        let dest = lock.withLock { destination }
        if let dest {
            Self.log.notice("WebRTC transport peer set to \(dest.address, privacy: .public):\(dest.port, privacy: .public) local=\(self.localAddress, privacy: .public):\(self.localPort, privacy: .public)")
        } else {
            Self.log.error("WebRTC transport peer unset: no host candidate in answer local=\(self.localAddress, privacy: .public):\(self.localPort, privacy: .public)")
        }
    }

    private func handleInbound(_ datagram: Data, source: (address: String, port: UInt16)) async {
        let head = datagram.prefix(4).map { String(format: "%02x", $0) }.joined()
        Self.log.notice("WebRTC inbound from \(source.address, privacy: .public):\(source.port, privacy: .public) bytes=\(datagram.count, privacy: .public) head=\(head, privacy: .public)")
        if datagram.count >= 15, datagram[0] == 21 {
            let alertHex = [UInt8](datagram).map { String(format: "%02x", $0) }.joined()
            Self.log.error("WebRTC DTLS alert level=\(datagram[13], privacy: .public) description=\(datagram[14], privacy: .public) hex=\(alertHex, privacy: .public)")
        }
        // A Binding *error* response: the relay rejected our check.
        if datagram.count >= 20, datagram[0] == 0x01, datagram[1] == 0x11,
           datagram[4] == 0x21, datagram[5] == 0x12, datagram[6] == 0xA4, datagram[7] == 0x42 {
            let hex = [UInt8](datagram).map { String(format: "%02x", $0) }.joined()
            Self.log.error("WebRTC STUN binding error from \(source.address, privacy: .public):\(source.port, privacy: .public) hex=\(hex, privacy: .public)")
            return
        }
        // A Binding *response* to our own check. The first success only
        // proves reachability; against an ICE-lite peer the pair is not
        // selected until a nominated check (USE-CANDIDATE) succeeds, so
        // send one now and let DTLS proceed after its response.
        if datagram.count >= 20, datagram[0] == 0x01, datagram[1] == 0x01,
           datagram[4] == 0x21, datagram[5] == 0x12, datagram[6] == 0xA4, datagram[7] == 0x42 {
            let nominatedSent = lock.withLock {
                if iceNominatedSent { return true }
                iceNominatedSent = true
                return false
            }
            if !nominatedSent {
                let credentials = lock.withLock { (iceLocalUfrag, iceRemoteUfrag, iceRemotePassword, iceTieBreaker) }
                if let localUfrag = credentials.0, let remoteUfrag = credentials.1, let remotePassword = credentials.2 {
                    let request = HAPSTUN.bindingRequest(
                        username: "\(remoteUfrag):\(localUfrag)",
                        remotePassword: remotePassword,
                        tieBreaker: credentials.3,
                        nominate: true
                    )
                    Self.log.notice("WebRTC ICE nominating pair via \(source.address, privacy: .public):\(source.port, privacy: .public)")
                    sendRaw(request, to: source)
                }
                return
            }
            let wasConnected = lock.withLock { iceConnected }
            if !wasConnected {
                lock.withLock { iceConnected = true }
                Self.log.notice("WebRTC ICE connected via \(source.address, privacy: .public):\(source.port, privacy: .public)")
            }
            return
        }
        // ICE connectivity checks arrive as STUN Binding requests; answer
        // them before anything reaches the DTLS layer.
        if !source.address.isEmpty, let password = lock.withLock({ icePassword }),
           let response = HAPSTUN.bindingResponse(to: datagram, sourceAddress: source.address, sourcePort: source.port, icePassword: password) {
            Self.log.notice("WebRTC STUN binding response to \(source.address, privacy: .public):\(source.port, privacy: .public) local=\(self.localAddress, privacy: .public):\(self.localPort, privacy: .public)")
            sendRaw(response, to: source)
            return
        }
        // DTLS may arrive before Provide Answer sets the peer; remember
        // the first non-STUN sender so replies have somewhere to go.
        if !source.address.isEmpty {
            lock.withLock { if destination == nil { destination = source } }
        }
        let wasComplete = await dtls.isHandshakeComplete
        let outgoing: [Data]
        do {
            outgoing = try await dtls.handleDatagram(datagram)
        } catch {
            Self.log.error("WebRTC DTLS datagram rejected error=\(String(describing: error), privacy: .public) head=\(head, privacy: .public)")
            return
        }
        if wasComplete {
            // Decrypted inbound SRTP (talkback receive is out of scope).
            return
        }
        for packet in outgoing {
            sendRaw(packet)
        }
        if !wasComplete, await dtls.isHandshakeComplete, let pair = await dtls.srtpKeys {
            Self.log.notice("WebRTC DTLS handshake complete from \(source.address, privacy: .public):\(source.port, privacy: .public)")
            lock.withLock {
                srtp = HAPSRTPContext(keys: pair.server)
            }
        }
    }

    public func send(_ datagram: Data) async {
        let (fd, destination) = lock.withLock { (socketFD, destination) }
        guard fd >= 0, let destination else { return }
        let protected: Data
        do {
            protected = try lock.withLock { () throws -> Data in
                guard var context = srtp else { throw HAPDTLSError.handshakeNotComplete }
                let out = try context.protect(datagram)
                srtp = context
                return out
            }
        } catch {
            return
        }
        guard let record = try? await dtls.sendApplicationData(protected) else { return }
        sendRaw(record, to: destination, fd: fd)
    }

    public func stop() async {
        stopSync()
    }

    private func stopSync() {
        lock.withLock {
            iceCheckTask?.cancel()
            iceCheckTask = nil
            readSource?.cancel()
            readSource = nil
            if socketFD >= 0 {
                close(socketFD)
                socketFD = -1
            }
            started = false
        }
    }

    private func sendRaw(_ data: Data, to destination: (address: String, port: UInt16)? = nil, fd: Int32? = nil) {
        let (target, descriptor) = lock.withLock { (destination ?? self.destination, fd ?? socketFD) }
        guard let target, descriptor >= 0 else { return }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = target.port.bigEndian
        guard inet_pton(AF_INET, target.address, &addr.sin_addr) == 1 else { return }
        data.withUnsafeBytes { bytes in
            _ = withUnsafePointer(to: &addr) { pointer in
                sendto(descriptor, bytes.baseAddress, data.count, 0, UnsafeRawPointer(pointer).assumingMemoryBound(to: sockaddr.self), socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}
