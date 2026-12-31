import CommonCrypto
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("STUN Binding responses")
struct HAPSTUNTests {
    private func bindingRequest(transactionID: [UInt8]) -> Data {
        var packet = Data([
            0x00, 0x01, 0x00, 0x00,
            0x21, 0x12, 0xA4, 0x42,
        ])
        packet.append(contentsOf: transactionID)
        return packet
    }

    private func attributes(_ packet: Data) -> [(type: UInt16, value: Data)] {
        var result: [(UInt16, Data)] = []
        var offset = 20
        while offset + 4 <= packet.count {
            let bytes = [UInt8](packet)
            let type = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            let length = Int(UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3]))
            result.append((type, packet[(offset + 4)..<(offset + 4 + length)]))
            offset += 4 + ((length + 3) & ~3)
        }
        return result
    }

    @Test("Binding request gets XOR-MAPPED-ADDRESS, integrity and fingerprint")
    func bindingResponse() throws {
        let transactionID: [UInt8] = Array(0..<12)
        let response = try #require(HAPSTUN.bindingResponse(
            to: bindingRequest(transactionID: transactionID),
            sourceAddress: "192.168.0.191", sourcePort: 54321, icePassword: "ice-password"
        ))
        let bytes = [UInt8](response)
        #expect(UInt16(bytes[0]) << 8 | UInt16(bytes[1]) == 0x0101)
        #expect(Array(response[8..<20]) == transactionID)
        let attrs = attributes(response)
        let mapped = [UInt8](try #require(attrs.first(where: { $0.type == 0x0020 })?.value))
        #expect(mapped.count == 8)
        #expect(mapped[1] == 1) // IPv4 family
        let xoredPort = UInt16(mapped[2]) << 8 | UInt16(mapped[3])
        #expect(xoredPort ^ UInt16(0x2112) == 54321)
        let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
        let decodedAddress = (0..<4).map { mapped[4 + $0] ^ cookie[$0] }
        #expect(decodedAddress == [192, 168, 0, 191])

        // MESSAGE-INTEGRITY verifies over the header (length adjusted) plus
        // the preceding attributes, keyed with the ICE password.
        let integrity = try #require(attrs.first(where: { $0.type == 0x0008 })?.value)
        #expect(integrity.count == 20)
        // The integrity input is the header (length adjusted to the preceding
        // attributes) plus everything before the MESSAGE-INTEGRITY attribute.
        var offset = 20
        var integrityOffset = response.count
        for (type, value) in attrs {
            if type == 0x0008 { integrityOffset = offset; break }
            offset += 4 + ((value.count + 3) & ~3)
        }
        var input = Data([UInt8](response.prefix(integrityOffset)))
        let lengthIncludingIntegrity = UInt16(input.count - 20 + 24)
        input[2] = UInt8((lengthIncludingIntegrity >> 8) & 0xFF)
        input[3] = UInt8(lengthIncludingIntegrity & 0xFF)
        var expected = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        let keyBytes = [UInt8]("ice-password".utf8)
        keyBytes.withUnsafeBytes { key in
            input.withUnsafeBytes { message in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key.baseAddress, key.count, message.baseAddress, input.count, &expected)
            }
        }
        #expect(integrity == Data(expected))

        let fingerprint = [UInt8](try #require(attrs.first(where: { $0.type == 0x8028 })?.value))
        let fingerprintValue = UInt32(fingerprint[0]) << 24 | UInt32(fingerprint[1]) << 16 | UInt32(fingerprint[2]) << 8 | UInt32(fingerprint[3])
        var fingerprintInput = Data(response.prefix(response.count - 8))
        let prefixLength = UInt16(fingerprintInput.count - 20)
        fingerprintInput[2] = UInt8((prefixLength >> 8) & 0xFF)
        fingerprintInput[3] = UInt8(prefixLength & 0xFF)
        #expect(fingerprintValue == (HAPSTUN.crc32(fingerprintInput) ^ 0x55112233))
    }

    @Test("Binding request carries USERNAME and remote-keyed integrity, no fingerprint")
    func bindingRequest() throws {
        let packet = [UInt8](HAPSTUN.bindingRequest(username: "localU:remoteU", remotePassword: "remote-secret", tieBreaker: 0x0102030405060708))
        #expect(UInt16(packet[0]) << 8 | UInt16(packet[1]) == 0x0001)
        #expect(UInt16(packet[2]) << 8 | UInt16(packet[3]) == UInt16(packet.count - 20))
        let attrs = attributes(Data(packet))
        let username = try #require(attrs.first(where: { $0.type == 0x0006 })?.value)
        #expect(String(decoding: username, as: UTF8.self) == "localU:remoteU")
        let priority = [UInt8](try #require(attrs.first(where: { $0.type == 0x0024 })?.value))
        #expect(priority.count == 4)
        let priorityValue = UInt32(priority[0]) << 24 | UInt32(priority[1]) << 16 | UInt32(priority[2]) << 8 | UInt32(priority[3])
        #expect(priorityValue == ((110 << 24) | (65535 << 13) | ((256 - 1) << 8) | 255))
        let controlling = [UInt8](try #require(attrs.first(where: { $0.type == 0x8029 })?.value))
        #expect(controlling.count == 8)
        #expect(controlling == [1, 2, 3, 4, 5, 6, 7, 8])
        let integrity = try #require(attrs.first(where: { $0.type == 0x0008 })?.value)
        #expect(integrity.count == 20)
        var offset = 20
        var integrityOffset = packet.count
        for (type, value) in attrs {
            if type == 0x0008 { integrityOffset = offset; break }
            offset += 4 + ((value.count + 3) & ~3)
        }
        var input = Array(packet[..<integrityOffset])
        let lengthIncludingIntegrity = UInt16(input.count - 20 + 24)
        input[2] = UInt8((lengthIncludingIntegrity >> 8) & 0xFF)
        input[3] = UInt8(lengthIncludingIntegrity & 0xFF)
        var expected = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        let keyBytes = [UInt8]("remote-secret".utf8)
        keyBytes.withUnsafeBytes { key in
            input.withUnsafeBytes { message in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key.baseAddress, key.count, message.baseAddress, input.count, &expected)
            }
        }
        #expect(integrity == Data(expected))
        #expect(!attrs.contains { $0.type == 0x8028 })
    }

    @Test("Nominated request carries empty USE-CANDIDATE with ICE-CONTROLLED")
    func nominatedRequest() throws {
        let plain = [UInt8](HAPSTUN.bindingRequest(username: "remoteU:localU", remotePassword: "secret", tieBreaker: 1))
        #expect(!attributes(Data(plain)).contains { $0.type == 0x0025 })
        #expect(attributes(Data(plain)).contains { $0.type == 0x8029 })
        let nominated = [UInt8](HAPSTUN.bindingRequest(username: "remoteU:localU", remotePassword: "secret", tieBreaker: 1, nominate: true))
        let useCandidate = try #require(attributes(Data(nominated)).first(where: { $0.type == 0x0025 })?.value)
        #expect(useCandidate.isEmpty)
        #expect(!attributes(Data(nominated)).contains { $0.type == 0x8029 })
        let controlled = [UInt8](try #require(attributes(Data(nominated)).first(where: { $0.type == 0x802a })?.value))
        #expect(controlled == [0, 0, 0, 0, 0, 0, 0, 1])
    }

    @Test("CRC-32 matches the standard check value for \"123456789\"")
    func crc32CheckValue() {
        #expect(HAPSTUN.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
    }

    @Test("Non-Binding and malformed datagrams get no response")
    func ignoresOtherDatagrams() {
        #expect(HAPSTUN.bindingResponse(to: Data([0x00, 0x01]), sourceAddress: "192.168.0.191", sourcePort: 1, icePassword: "x") == nil)
        var notBinding = bindingRequest(transactionID: Array(0..<12))
        notBinding[1] = 0x02 // Binding indication, not a request
        #expect(HAPSTUN.bindingResponse(to: notBinding, sourceAddress: "192.168.0.191", sourcePort: 1, icePassword: "x") == nil)
        #expect(HAPSTUN.bindingResponse(to: Data([1, 2, 3]), sourceAddress: "192.168.0.191", sourcePort: 1, icePassword: "x") == nil)
    }

    @Test("Response without a password omits MESSAGE-INTEGRITY but keeps the fingerprint")
    func noPassword() throws {
        let response = try #require(HAPSTUN.bindingResponse(
            to: bindingRequest(transactionID: Array(repeating: 7, count: 12)),
            sourceAddress: "10.0.0.2", sourcePort: 3478, icePassword: nil
        ))
        let types = attributes(response).map(\.type)
        #expect(types.contains(0x0020))
        #expect(!types.contains(0x0008))
        #expect(types.contains(0x8028))
    }
}
