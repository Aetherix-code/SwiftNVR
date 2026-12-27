import Darwin
import Foundation
@testable import SwiftNVRKit

enum TestClientError: Error, Equatable {
    case socketFailed(Int32)
    case connectFailed(Int32)
    case sendFailed(Int32)
    case receiveFailed(Int32)
    case timedOut
    case closed
    case malformedResponse(String)
}

struct TestHTTPMessage: Equatable {
    let isEvent: Bool
    let status: Int
    let headers: [String: String]
    let body: Data

    var contentType: String? { headers["content-type"] }

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    var tlv: TLV8 {
        (try? TLV8(data: body)) ?? TLV8()
    }
}

/// Minimal blocking TCP client with HTTP/1.1 response parsing and optional HAP session encryption.
///
/// Runs on the calling thread; tests call it directly from async test functions. Sockets carry
/// receive/send timeouts so a broken server fails the test instead of hanging.
final class TestHAPClient {
    private var fd: Int32 = -1
    private var buffer = Data()
    private var cipher: HAPSessionCipher?

    init(port: UInt16, host: String = "127.0.0.1") throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestClientError.socketFailed(errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &address.sin_addr)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            fd = -1
            throw TestClientError.connectFailed(code)
        }
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    /// Switches the client to encrypted framing using the accessory-perspective keys returned by
    /// Pair Verify (the controller reads with the accessory-to-controller key and writes with the
    /// controller-to-accessory key).
    func enableEncryption(keys: HAPSessionKeys) throws {
        cipher = try HAPSessionCipher(readKey: keys.accessoryToControllerKey, writeKey: keys.controllerToAccessoryKey)
    }

    func sendRaw(_ data: Data) throws {
        guard fd >= 0 else { throw TestClientError.closed }
        var sent = 0
        try data.withUnsafeBytes { raw in
            while sent < raw.count {
                let count = send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                if count > 0 {
                    sent += count
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    throw TestClientError.sendFailed(errno)
                }
            }
        }
    }

    func receiveChunk(maxLength: Int = 65536) throws -> Data {
        guard fd >= 0 else { throw TestClientError.closed }
        var bytes = [UInt8](repeating: 0, count: maxLength)
        while true {
            let count = recv(fd, &bytes, maxLength, 0)
            if count > 0 {
                return Data(bytes[0..<count])
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { throw TestClientError.timedOut }
                throw TestClientError.receiveFailed(errno)
            }
            throw TestClientError.closed
        }
    }

    /// Reads raw bytes until the next complete HTTP response or `EVENT/1.0` message is available.
    func readMessage() throws -> TestHTTPMessage {
        while true {
            if let message = try parseMessage() {
                return message
            }
            let raw = try receiveChunk()
            if var activeCipher = cipher {
                activeCipher.appendInbound(raw)
                let plaintext = try activeCipher.decryptAvailableFrames()
                cipher = activeCipher
                buffer.append(plaintext)
            } else {
                buffer.append(raw)
            }
        }
    }

    /// Sends one HTTP request (plaintext or encrypted, depending on session state) and returns the
    /// next message read from the connection.
    func request(
        _ method: String,
        _ target: String,
        body: Data = Data(),
        headers: [String: String] = [:],
        sendContentLength: Bool? = nil
    ) throws -> TestHTTPMessage {
        var text = "\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
            text += "\(name): \(value)\r\n"
        }
        let includeLength = sendContentLength ?? (method == "POST" || method == "PUT")
        if includeLength {
            text += "Content-Length: \(body.count)\r\n"
        }
        text += "\r\n"
        var raw = Data(text.utf8)
        raw.append(body)

        let wire: Data
        if var activeCipher = cipher {
            wire = try activeCipher.encryptMessage(raw)
            cipher = activeCipher
        } else {
            wire = raw
        }
        try sendRaw(wire)
        return try readMessage()
    }

    /// Convenience for HAP TLV8 endpoints (`/pair-setup`, `/pair-verify`, `/pairings`).
    func postTLV(_ target: String, _ tlv: Data) throws -> (message: TestHTTPMessage, tlv: TLV8) {
        let message = try request("POST", target, body: tlv, headers: ["Content-Type": "application/pairing+tlv8"])
        return (message, message.tlv)
    }

    private func parseMessage() throws -> TestHTTPMessage? {
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = buffer.range(of: terminator) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<headerRange.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { throw TestClientError.malformedResponse("empty head") }
        let statusLine = lines.removeFirst()
        let parts = statusLine.split(separator: " ").map(String.init)
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw TestClientError.malformedResponse(statusLine)
        }
        let isEvent = parts[0].hasPrefix("EVENT/")
        guard parts[0].hasPrefix("HTTP/1.") || isEvent else {
            throw TestClientError.malformedResponse(statusLine)
        }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                throw TestClientError.malformedResponse("header: \(line)")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let bodyStart = buffer.index(headerRange.lowerBound, offsetBy: 4)
        let bodyStartOffset = buffer.distance(from: buffer.startIndex, to: bodyStart)
        let bodyLength: Int
        if status == 204 {
            bodyLength = 0
        } else if isEvent {
            bodyLength = Int(headers["content-length"] ?? "0") ?? 0
        } else {
            guard let length = Int(headers["content-length"] ?? "") else {
                throw TestClientError.malformedResponse("missing Content-Length")
            }
            bodyLength = length
        }
        guard buffer.count - bodyStartOffset >= bodyLength else { return nil }
        let bodyEnd = buffer.index(bodyStart, offsetBy: bodyLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer = Data(buffer.dropFirst(bodyStartOffset + bodyLength))
        return TestHTTPMessage(isEvent: isEvent, status: status, headers: headers, body: body)
    }
}

/// Runs the controller side of Pair Verify over a client connection.
func pairVerifyOverHTTP(
    client: TestHAPClient,
    identity: HAPBridgeIdentity,
    pairingIdentifier: String,
    seed: Data
) throws -> HAPSessionKeys {
    var controller = TestControllerPairVerify(
        pairingIdentifier: pairingIdentifier,
        seed: seed,
        expectedAccessoryIdentifier: identity.deviceID,
        expectedAccessoryLTPK: identity.longTermPublicKey
    )
    let (m2Message, m2) = try client.postTLV("/pair-verify", controller.makeM1())
    guard m2Message.status == 200, m2.byte(ofType: HAPTLVType.state) == 2, m2.byte(ofType: HAPTLVType.error) == nil else {
        throw TestControllerError.unexpectedTLV("M2 HTTP \(m2Message.status)")
    }
    let m3 = try controller.handleM2(m2Message.body)
    let (m4Message, m4) = try client.postTLV("/pair-verify", m3)
    guard m4Message.status == 200, m4.byte(ofType: HAPTLVType.state) == 4, m4.byte(ofType: HAPTLVType.error) == nil else {
        throw TestControllerError.unexpectedTLV("M4 HTTP \(m4Message.status)")
    }
    let keys = try controller.sessionKeys(fromM4: m4Message.body)
    try client.enableEncryption(keys: keys)
    return keys
}
