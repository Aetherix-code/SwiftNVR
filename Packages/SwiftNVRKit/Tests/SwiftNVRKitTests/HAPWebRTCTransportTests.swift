import Darwin
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("WebRTC DTLS transport loopback")
struct HAPWebRTCTransportTests {
    private func makeSocket() throws -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw HAPWebRTCTransportError.socketFailed }
        return fd
    }

    private func send(to fd: Int32, address: String, port: UInt16, data: Data) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        precondition(inet_pton(AF_INET, address, &addr.sin_addr) == 1)
        data.withUnsafeBytes { bytes in
            _ = withUnsafePointer(to: &addr) { pointer in
                sendto(fd, bytes.baseAddress, data.count, 0, UnsafeRawPointer(pointer).assumingMemoryBound(to: sockaddr.self), socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private func receive(from fd: Int32, timeout: TimeInterval = 3) -> Data? {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = [UInt8](repeating: 0, count: 65_535)
        let count = recv(fd, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        return Data(buffer.prefix(count))
    }

    @Test("STUN Binding request arriving on the bound socket gets a Binding response")
    func stunLoopback() async throws {
        let transport = try HAPDTLSTransport(localAddress: "127.0.0.1")
        transport.configureICE(password: "test-ice-password")
        let client = try makeSocket()
        defer { close(client) }

        var request = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42])
        request.append(contentsOf: Array(repeating: 0xAB, count: 12))
        send(to: client, address: "127.0.0.1", port: transport.localPort, data: request)

        let response = receive(from: client)
        let bytes = [UInt8](try #require(response))
        #expect(UInt16(bytes[0]) << 8 | UInt16(bytes[1]) == 0x0101)
        #expect(Array(bytes[8..<20]) == Array(repeating: 0xAB, count: 12))
        await transport.stop()
    }
}
