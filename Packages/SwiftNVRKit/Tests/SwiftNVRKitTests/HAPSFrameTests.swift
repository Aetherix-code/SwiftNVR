import Foundation
import Testing

@testable import SwiftNVRKit

@Suite("HAP SFrame (RFC 9605)")
struct HAPSFrameTests {
    private func hex(_ string: String) -> Data {
        guard let data = Data(hexString: string) else {
            Issue.record("bad hex fixture: \(string)")
            return Data()
        }
        return data
    }

    // MARK: Header (RFC 9605 Appendix C.1, sample)

    @Test("header encoding matches Appendix C.1 cases")
    func headerVectors() {
        let cases: [(UInt64, UInt64, String)] = [
            (0, 0, "00"),
            (0, 1, "01"),
            (0, 0xff, "08ff"),
            (0, 0x100, "090100"),
            (0, 0xffff_ffff, "0bffffffff"),
            (0x123, 0x4567, "9901234567"),
            (0x100, 0x100, "9901000100"),
            (0xffff, 0xffff_ffff_ffff_ffff, "9fffffffffffffffffffff"),
            (0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_ffff, "ffffffffffffffffffffffffffffffffff"),
        ]
        for (kid, counter, expected) in cases {
            #expect(HAPSFrame.encodeHeader(kid: kid, counter: counter) == hex(expected))
            let decoded = try! HAPSFrame.decodeHeader(hex(expected))
            #expect(decoded.kid == kid)
            #expect(decoded.counter == counter)
            #expect(decoded.headerLength == expected.count / 2)
        }
    }

    // MARK: AEAD (RFC 9605 Appendix C.2)

    @Test("AEAD suites 1-3 match Appendix C.2 test vectors")
    func aeadVectors() throws {
        let key = hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f")
        let nonce = hex("101112131415161718191a1b")
        let aad = hex("4945544620534672616d65205747")
        let plaintext = hex("64726166742d696574662d736672616d652d656e63")
        let vectors: [(HAPSFrameSuite, String)] = [
            (.aes128CTRHMACH25680, "6339af04ada1d064688a442b8dc69d5b6bfa40f4bef0583e8081069cc60705"),
            (.aes128CTRHMACH25664, "6339af04ada1d064688a442b8dc69d5b6bfa40f4be6e93b7da076927bb"),
            (.aes128CTRHMACH25632, "6339af04ada1d064688a442b8dc69d5b6bfa40f4be09480509"),
        ]
        for (suite, expectedCT) in vectors {
            #expect(try HAPSFrame.aeadEncrypt(suite: suite, key: key, nonce: nonce, aad: aad, plaintext: plaintext) == hex(expectedCT))
            #expect(try HAPSFrame.aeadDecrypt(suite: suite, key: key, nonce: nonce, aad: aad, ciphertextAndTag: hex(expectedCT)) == plaintext)
        }
    }

    // MARK: SFrame (RFC 9605 Appendix C.3)

    @Test("SFrame suites 1-3 match Appendix C.3 test vectors")
    func sframeVectors() throws {
        let baseKey = hex("000102030405060708090a0b0c0d0e0f")
        let metadata = hex("4945544620534672616d65205747")
        let plaintext = hex("64726166742d696574662d736672616d652d656e63")
        let vectors: [(HAPSFrameSuite, String, String, String)] = [
            // suite, sframe_key, sframe_salt, ct
            (.aes128CTRHMACH25680,
             "3f7d9a7c83ae8e1c8a11ae695ab59314b367e359fadac7b9c46b2bc6f81f46e16b96f0811868d59402b7e870102720b3",
             "50b29329a04dc0f184ac3168",
             "9901234567449408b6f490086165b9d6f62b24ae1a59a56486b4ae8ed036b88912e24f11"),
            (.aes128CTRHMACH25664,
             "e2ec5c797540310483b16bf6e7a570d2a27d192fe869c7ccd8584a8d9dab91549fbe553f5113461ec6aa83bf3865553e",
             "e68ac8dd3d02fbcd368c5577",
             "99012345673f31438db4d09434e43afa0f8a2f00867a2be085046a9f5cb4f101d607"),
            (.aes128CTRHMACH25632,
             "2c5703089cbb8c583475e4fc461d97d18809df79b6d550f78eb6d50ffa80d89211d57909934f46f5405e38cd583c69fe",
             "38c16e4f5159700c00c7f350",
             "990123456717fc8af28a5a695afcfc6c8df6358a17e26b2fcb3bae32e443"),
        ]
        for (suite, expectedKey, expectedSalt, expectedCT) in vectors {
            let keys = try HAPSFrame.deriveKeySalt(baseKey: baseKey, kid: 0x123, suite: suite)
            #expect(keys.key == hex(expectedKey))
            #expect(keys.salt == hex(expectedSalt))
            let protected = try HAPSFrame.protect(
                keys: keys, suite: suite, kid: 0x123, counter: 0x4567, plaintext: plaintext, metadata: metadata
            )
            #expect(protected == hex(expectedCT))
            #expect(try HAPSFrame.unprotect(keys: keys, suite: suite, frame: hex(expectedCT), metadata: metadata) == plaintext)
        }
    }

    // MARK: HomeKit suites

    @Test("suite 6 and 8 round-trip with per-SSRC stream keys")
    func homekitRoundTrip() throws {
        let key = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })
        var video = try HAPSFrameSender(key: key, kid: 42, ssrc: 0x1111_2222, suite: .homekitVideo)
        var audio = try HAPSFrameSender(key: key, kid: 42, ssrc: 0x3333_4444, suite: .homekitAudio)
        let videoPlain = Data([0x65, 0x00, 1, 2, 3, 4])
        let audioPlain = Data([0xF8, 9, 8, 7])
        let videoProtected = try video.protect(videoPlain)
        let audioProtected = try audio.protect(audioPlain)
        #expect(videoProtected != videoPlain)
        #expect(audioProtected != audioPlain)

        var receiver = HAPSFrameReceiver(suite: .homekitVideo)
        try receiver.updateKeys(add: [(key: key, kid: 42)], remove: [])
        #expect(try receiver.unprotect(videoProtected, ssrc: 0x1111_2222) == videoPlain)
        // A different SSRC derives a different stream key, so the same bytes fail.
        #expect(throws: HAPSFrameError.self) { _ = try receiver.unprotect(videoProtected, ssrc: 0x9999_9999) }
        // Replay of an accepted frame is rejected.
        #expect(throws: HAPSFrameError.self) { _ = try receiver.unprotect(videoProtected, ssrc: 0x1111_2222) }
        // Audio uses suite 8, not the receiver's suite 6.
        #expect(throws: HAPSFrameError.self) { _ = try receiver.unprotect(audioProtected, ssrc: 0x3333_4444) }

        var audioReceiver = HAPSFrameReceiver(suite: .homekitAudio)
        try audioReceiver.updateKeys(add: [(key: key, kid: 42)], remove: [])
        #expect(try audioReceiver.unprotect(audioProtected, ssrc: 0x3333_4444) == audioPlain)
    }

    @Test("tampering with a protected frame is rejected")
    func tamperRejection() throws {
        let key = Data(repeating: 0x5A, count: 32)
        var sender = try HAPSFrameSender(key: key, kid: 7, ssrc: 1234, suite: .homekitVideo)
        var protected = try sender.protect(Data([1, 2, 3, 4, 5, 6, 7, 8]))
        protected[protected.count - 1] ^= 0x01
        var receiver = HAPSFrameReceiver(suite: .homekitVideo)
        try receiver.updateKeys(add: [(key: key, kid: 7)], remove: [])
        #expect(throws: HAPSFrameError.authenticationFailed) {
            _ = try receiver.unprotect(protected, ssrc: 1234)
        }
    }

    @Test("updateKeys enforces the 32-byte key length and the 16-key cap")
    func receiveKeyValidation() {
        var receiver = HAPSFrameReceiver()
        #expect(throws: HAPSFrameError.self) {
            try receiver.updateKeys(add: [(key: Data(repeating: 1, count: 16), kid: 1)], remove: [])
        }
        let keys = (0..<16).map { (key: Data(repeating: UInt8($0 + 1), count: 32), kid: UInt64($0)) }
        try! receiver.updateKeys(add: keys, remove: [])
        #expect(receiver.keyCount == 16)
        #expect(throws: HAPSFrameError.tooManyKeys) {
            try receiver.updateKeys(add: [(key: Data(repeating: 9, count: 32), kid: 99)], remove: [])
        }
        try! receiver.updateKeys(add: [], remove: [1])
        #expect(receiver.keyCount == 15)
    }

    @Test("stream base key derivation rejects a non-32-byte key")
    func streamBaseKeyLength() {
        #expect(throws: HAPSFrameError.self) {
            _ = try HAPSFrame.deriveStreamBaseKey(key: Data(count: 16), ssrc: 1)
        }
    }

    // MARK: Packetization

    @Test("packetize splits with 0x80 first / 0x40 last descriptors and depacketizes")
    func packetizeDepacketize() throws {
        let frame = Data((0..<2500).map { UInt8($0 & 0xFF) })
        let payloads = try HAPSFrame.packetize(frame: frame, maxPayload: 1200)
        #expect(payloads.count == 3)
        #expect(payloads[0].first == 0x80)
        #expect(payloads[1].first == 0x00)
        #expect(payloads[2].first == 0x40)
        #expect(payloads.allSatisfy { $0.count <= 1200 })
        var depacketizer = HAPSFrameDepacketizer()
        var reassembled: Data?
        for (index, payload) in payloads.enumerated() {
            if let done = depacketizer.push(sequence: UInt16(index), payload: payload) {
                reassembled = done
            }
        }
        #expect(reassembled == frame)

        let single = try HAPSFrame.packetize(frame: Data([1, 2, 3]), maxPayload: 1200)
        #expect(single == [Data([0xC0, 1, 2, 3])])
    }

    @Test("packetize rejects a payload budget below 2")
    func packetizeBudget() {
        #expect(throws: HAPSFrameError.invalidPayloadBudget(1)) {
            _ = try HAPSFrame.packetize(frame: Data([1]), maxPayload: 1)
        }
    }
}
