import Darwin
import Foundation
@testable import SwiftNVRKit

/// Thread-safe in-memory ``HAPRTPDatagramTransport`` that records every datagram per channel.
final class HAPStreamingRecordingTransport: HAPRTPDatagramTransport, @unchecked Sendable {
    // All mutable state is guarded by `lock`; that is the only reason this class is
    // `@unchecked Sendable`.
    private let lock = NSLock()
    private var videoStorage: [Data] = []
    private var audioStorage: [Data] = []
    private var closeCountStorage = 0

    func send(_ datagram: Data, channel: HAPRTPChannel) {
        lock.lock()
        defer { lock.unlock() }
        switch channel {
        case .video: videoStorage.append(datagram)
        case .audio: audioStorage.append(datagram)
        }
    }

    func close() {
        lock.lock()
        closeCountStorage += 1
        lock.unlock()
    }

    var video: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return videoStorage
    }

    var audio: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return audioStorage
    }

    var closeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closeCountStorage
    }

    var isClosed: Bool { closeCount > 0 }
}

/// Minimal POSIX UDP receiver bound to loopback for exercising ``HAPUDPRTPTransport``.
final class HAPStreamingUDPReceiver: @unchecked Sendable {
    struct SetupError: Error, Equatable {
        let code: Int32
    }

    let port: UInt16
    private let fd: Int32

    init(ipv6: Bool = false) throws {
        let family = ipv6 ? AF_INET6 : AF_INET
        let socketFD = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else { throw SetupError(code: errno) }
        var bound = false
        if ipv6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = 0
            address.sin6_addr = in6addr_loopback
            bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
            var actual = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            if bound {
                _ = withUnsafeMutablePointer(to: &actual) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
                }
                self.port = UInt16(bigEndian: actual.sin6_port)
            } else {
                self.port = 0
            }
        } else {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            if bound {
                _ = withUnsafeMutablePointer(to: &actual) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
                }
                self.port = UInt16(bigEndian: actual.sin_port)
            } else {
                self.port = 0
            }
        }
        guard bound else {
            let code = errno
            Darwin.close(socketFD)
            throw SetupError(code: code)
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        self.fd = socketFD
    }

    deinit {
        Darwin.close(fd)
    }

    /// Receives one datagram; returns nil when the 2-second receive timeout expires.
    func receive() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = recv(fd, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        return Data(buffer[0..<count])
    }

    /// Receives up to `count` datagrams or until the receive timeout.
    func receive(count: Int) -> [Data] {
        var packets: [Data] = []
        while packets.count < count, let packet = receive() {
            packets.append(packet)
        }
        return packets
    }
}

/// Builds a NAL unit of `size` bytes with the given type/NRI and deterministic payload bytes.
func hapStreamingTestNAL(type: UInt8, nri: UInt8 = 3, size: Int, seed: UInt8 = 0) -> Data {
    precondition(size >= 1)
    var bytes = [UInt8](repeating: 0, count: size)
    bytes[0] = (nri << 5) | (type & 0x1F)
    if size > 1 {
        for index in 1..<size {
            bytes[index] = UInt8(truncatingIfNeeded: index &* 5 &+ Int(seed) &+ Int(type))
        }
    }
    return Data(bytes)
}

/// SRTP keys with deterministic, distinct values for tests.
func hapStreamingTestKeys(_ seed: UInt8) throws -> HAPSRTPKeys {
    let masterKey = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &+ Int(seed)) })
    let masterSalt = Data((0..<14).map { UInt8(truncatingIfNeeded: $0 &+ Int(seed) &+ 0x40) })
    return try HAPSRTPKeys(masterKey: masterKey, masterSalt: masterSalt)
}
