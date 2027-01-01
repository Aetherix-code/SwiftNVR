import Foundation
import Testing
@testable import SwiftNVRKit

// Expected packets were produced by libsrtp (AEAD_AES_128_GCM).
@Suite("SRTP AEAD_AES_128_GCM")
struct HAPSRTPGCMTests {
    private func keys() throws -> HAPSRTPGCMKeys {
        try HAPSRTPGCMKeys(masterKey: Data((0..<16).map { UInt8($0) }), masterSalt: Data((16..<28).map { UInt8($0) }))
    }

    private func hex(_ text: String) -> Data {
        let characters = Array(text)
        return Data(stride(from: 0, to: characters.count, by: 2).map { UInt8(String(characters[$0...($0 + 1)]), radix: 16)! })
    }

    @Test("RTP matches libsrtp")
    func rtp() throws {
        var sender = try HAPSRTPGCMSender(keys: keys())
        let packet = Data([0x80, 99, 0x12, 0x34, 0, 0, 0x0b, 0xb8, 0x11, 0x22, 0x33, 0x44]) + Data("swiftnvr".utf8)
        #expect(try sender.protectRTP(packet) == hex("8063123400000bb8112233441764e4d5911c643fbf8910b81d98b7c248d0ad6f8adde552"))
    }

    @Test("RTCP matches libsrtp")
    func rtcp() throws {
        var sender = try HAPSRTPGCMSender(keys: keys())
        let packet = Data([0x80, 200, 0, 6, 0x11, 0x22, 0x33, 0x44]) + Data((0..<20).map { UInt8($0) })
        #expect(try sender.protectRTCP(packet) == hex("80c8000611223344d5718a2b33988f91114913539d5033b1d86f7c5cbddc5248544a693cb6246770582e844780000001"))
    }

    @Test("a libsrtp Full Intra Request opens and asks for a keyframe")
    func fullIntraRequest() throws {
        let receiver = try HAPSRTCPGCMReceiver(keys: keys())
        var packet = hex("84ce0004aabbccdd3ba7ea439aa750f9d9ad32d701b96298f6bab03fe790193ae3996e6d80000001")
        #expect(HAPRTCP.requestsKeyFrame(try receiver.unprotect(packet)))
        packet[10] ^= 1
        #expect(throws: (any Error).self) { _ = try receiver.unprotect(packet) }
    }
}
