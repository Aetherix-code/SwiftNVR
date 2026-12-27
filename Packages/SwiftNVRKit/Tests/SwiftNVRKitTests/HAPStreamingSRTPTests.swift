import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP SRTP (RFC 3711 AES_CM_128_HMAC_SHA1_80)")
struct HAPStreamingSRTPTests {
    // RFC 3711 Appendix B.3 master key and salt.
    private let masterKeyHex = "E1F97A0D3E018BE0D64FA32C06DE4139"
    private let masterSaltHex = "0EC675AD498AFEEBB6960B3AABE6"

    private func testKeys() throws -> HAPSRTPKeys {
        try HAPSRTPKeys(masterKey: hexData(masterKeyHex), masterSalt: hexData(masterSaltHex))
    }

    private func expectUnprotectThrows(_ packet: Data, _ expected: HAPSRTPError, keys: HAPSRTPKeys) {
        var context = HAPSRTPContext(keys: keys)
        #expect(throws: expected) {
            _ = try context.unprotect(packet)
        }
    }

    private func expectUnprotectRTCPThrows(_ packet: Data, _ expected: HAPSRTPError, keys: HAPSRTPKeys) {
        var context = HAPSRTPContext(keys: keys)
        #expect(throws: expected) {
            _ = try context.unprotectRTCP(packet)
        }
    }

    // MARK: RFC vectors

    @Test("RFC 3711 B.3 key derivation test vectors")
    func keyDerivationVectors() throws {
        let masterKey = hexData(masterKeyHex)
        let masterSalt = hexData(masterSaltHex)

        let cipherKey = try HAPSRTP.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x00, outputByteCount: 16)
        #expect(hexString(cipherKey) == "C61E7A93744F39EE10734AFE3FF7A087")

        let cipherSalt = try HAPSRTP.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x02, outputByteCount: 14)
        #expect(hexString(cipherSalt) == "30CBBC08863D8C85D49DB34A9AE1")

        // RFC 3711 shows a 94-byte auth key for the generic 80-bit tag example.
        let authKey = try HAPSRTP.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x01, outputByteCount: 94)
        let expectedAuthKey = "CEBE321F6FF7716B6FD4AB49AF256A15"
            + "6D38BAA48F0A0ACF3C34E2359E6CDBCE"
            + "E049646C43D9327AD175578EF7227098"
            + "6371C10C9A369AC2F94A8C5FBCDDDC25"
            + "6D6E919A48B610EF17C2041E47403576"
            + "6B68642C59BBFC2F34DB60DBDFB2"
        #expect(hexString(authKey) == expectedAuthKey)

        let keys = try testKeys()
        #expect(keys.encryptionKey == cipherKey)
        #expect(keys.authenticationKey == hexData("CEBE321F6FF7716B6FD4AB49AF256A156D38BAA4"))
        #expect(keys.salt == cipherSalt)
        #expect(keys.masterKey == masterKey)
        #expect(keys.masterSalt == masterSalt)
        // SRTCP keys use the same master key with labels 0x03...0x05.
        #expect(keys.srtcpEncryptionKey == (try HAPSRTP.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x03, outputByteCount: 16)))
        #expect(keys.srtcpAuthenticationKey == (try HAPSRTP.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x04, outputByteCount: 20)))
        #expect(keys.srtcpSalt == (try HAPSRTP.deriveKey(masterKey: masterKey, masterSalt: masterSalt, label: 0x05, outputByteCount: 14)))
        #expect(keys.srtcpEncryptionKey != keys.encryptionKey)
        #expect(keys.srtcpSalt != keys.salt)
    }

    @Test("RFC 3711 B.2 AES-CM keystream test vectors including full counter carry")
    func aesCMKeystreamVectors() throws {
        let key = hexData("2B7E151628AED2A6ABF7158809CF4F3C")
        let iv = hexData("F0F1F2F3F4F5F6F7F8F9FAFBFCFD0000")

        let prefix = try HAPSRTP.aesCMKeystream(key: key, iv: iv, byteCount: 48)
        #expect(hexString(prefix) == "E03EAD0935C95E80E166B16DD92B4EB4"
            + "D23513162B02D0F72A43A2FE4A5F97AB"
            + "41E95B3BB0A2E8DD477901E4FCA894C0")

        // 65282 AES blocks = 1,044,512 bytes: the last three blocks exercise the carry from
        // counter byte 0xFEFF into 0xFF00.
        let full = try HAPSRTP.aesCMKeystream(key: key, iv: iv, byteCount: 65_282 * 16)
        #expect(full.count == 65_282 * 16)
        let tail = full[(65_279 * 16)...]
        #expect(hexString(tail) == "EC8CDF7398607CB0F2D21675EA9EA1E4"
            + "362B7C3C6773516318A077D7FC5073AE"
            + "6A2CC3787889374FBEB4C81B17BA6C44")

        // Empty request produces nothing; oversized requests and bad IVs are rejected.
        #expect((try HAPSRTP.aesCMKeystream(key: key, iv: iv, byteCount: 0)).isEmpty)
        #expect(throws: HAPSRTPError.packetTooLarge) {
            _ = try HAPSRTP.aesCMKeystream(key: key, iv: iv, byteCount: 65_537 * 16)
        }
        #expect(throws: HAPSRTPError.invalidIVLength(15)) {
            _ = try HAPSRTP.aesCMKeystream(key: key, iv: Data(repeating: 0, count: 15), byteCount: 16)
        }
    }

    @Test("libsrtp reference SRTP packet vector (srtp_validate)")
    func srtpPacketVector() throws {
        let keys = try testKeys()
        // 0x80 0x0f = V=2, marker=0, PT=15; seq 0x1234; timestamp 0xdecafbad; SSRC 0xcafebabe.
        let rtp = hexData("800F1234DECAFBADCAFEBABE" + String(repeating: "AB", count: 16))
        let expected = hexData(
            "800F1234DECAFBADCAFEBABE"
                + "4E55DC4CE79978D88CA4D215949D2402"
                + "B78D6ACC99EA179B8DBB"
        )

        var sender = HAPSRTPContext(keys: keys)
        let protected = try sender.protect(rtp)
        #expect(protected == expected)
        #expect(protected.count == rtp.count + 10)
        // The 12-byte RTP header is authenticated but not encrypted.
        #expect(protected.prefix(12) == rtp.prefix(12))
        #expect(sender.senderRolloverCounter == 0)

        var receiver = HAPSRTPContext(keys: keys)
        let plain = try receiver.unprotect(expected)
        #expect(plain == rtp)
        #expect(receiver.receiverRolloverCounter == 0)
    }

    @Test("libsrtp reference SRTCP packet vector (srtp_validate)")
    func srtcpPacketVector() throws {
        let keys = try testKeys()
        let rtcp = hexData("81C8000BCAFEBABE" + String(repeating: "AB", count: 16))
        let expected = hexData(
            "81C8000BCAFEBABE"
                + "7128035BE487B9BDBEF89041F977A5A8"
                + "80000001"
                + "993E08CD54D6C1230798"
        )

        // The libsrtp test seeds the SRTCP index with 1.
        var sender = HAPSRTPContext(keys: keys, initialSRTCPIndex: 1)
        let protected = try sender.protectRTCP(rtcp)
        #expect(protected == expected)
        #expect(sender.nextSRTCPIndex == 2)

        var receiver = HAPSRTPContext(keys: keys)
        let plain = try receiver.unprotectRTCP(expected)
        #expect(plain == rtcp)

        // A replay of the same SRTCP packet is rejected.
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotectRTCP(expected)
        }
        // Tampering with the encrypted body or the tag fails authentication.
        var tampered = expected
        tampered[tampered.startIndex + 9] ^= 0x01
        expectUnprotectRTCPThrows(tampered, .authenticationFailed, keys: keys)

        // E-bit clear: the body stays in the clear but is still authenticated and indexed.
        var clearSender = HAPSRTPContext(keys: keys)
        let clear = try clearSender.protectRTCP(rtcp, encrypt: false)
        #expect(clear.count == rtcp.count + 4 + 10)
        #expect(clear.prefix(rtcp.count) == rtcp)
        #expect(Array(clear[(rtcp.count + 0)...(rtcp.count + 3)]) == [0x00, 0x00, 0x00, 0x00])
        #expect(clearSender.nextSRTCPIndex == 1)
        var clearReceiver = HAPSRTPContext(keys: keys)
        let opened = try clearReceiver.unprotectRTCP(clear)
        #expect(opened == rtcp)
    }

    // MARK: Round trips and rejection

    @Test("SRTP round trips across payload sizes")
    func roundTripPayloadSizes() throws {
        let keys = try testKeys()
        let payloadSizes = [0, 1, 2, 15, 16, 17, 31, 32, 33, 100, 960, 1200, 1400]
        var sender = HAPSRTPContext(keys: keys)
        var receiver = HAPSRTPContext(keys: keys)
        for (index, size) in payloadSizes.enumerated() {
            let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ index) })
            let rtp = makePlainRTP(sequence: UInt16(index), timestamp: 90_000 + UInt32(index * 3000), ssrc: 0x1122_3344, marker: index % 2 == 0, payload: payload)
            let protected = try sender.protect(rtp)
            #expect(protected.count == rtp.count + 10)
            if size > 0 {
                #expect(protected.suffix(10) != payload.suffix(10))
            }
            let plain = try receiver.unprotect(protected)
            #expect(plain == rtp)
        }
    }

    @Test("tampering with header, payload, tag or key is rejected")
    func tamperRejection() throws {
        let keys = try testKeys()
        var sender = HAPSRTPContext(keys: keys)
        let rtp = makePlainRTP(sequence: 7, timestamp: 0x01020304, ssrc: 0xAABBCCDD, marker: true, payload: Data((0..<64).map { UInt8($0) }))
        let protected = try sender.protect(rtp)

        // Flip one bit in the encrypted payload.
        var payloadFlip = protected
        payloadFlip[payloadFlip.startIndex + 12] ^= 0x80
        expectUnprotectThrows(payloadFlip, .authenticationFailed, keys: keys)
        // Flip one bit in the tag.
        var tagFlip = protected
        tagFlip[tagFlip.count - 1] ^= 0x01
        expectUnprotectThrows(tagFlip, .authenticationFailed, keys: keys)
        // Flip one bit in the timestamp (header is authenticated).
        var timestampFlip = protected
        timestampFlip[timestampFlip.startIndex + 5] ^= 0x01
        expectUnprotectThrows(timestampFlip, .authenticationFailed, keys: keys)
        // Wrong key material fails authentication.
        let wrongKeys = try HAPSRTPKeys(masterKey: hexData(masterKeyHex), masterSalt: hexData("0EC675AD498AFEEBB6960B3AABE7"))
        expectUnprotectThrows(protected, .authenticationFailed, keys: wrongKeys)
        // Truncated packets and unsupported headers are malformed.
        expectUnprotectThrows(Data(protected.prefix(21)), .malformedPacket, keys: keys)
        var badVersion = protected
        badVersion[badVersion.startIndex] = 0x40
        expectUnprotectThrows(badVersion, .malformedPacket, keys: keys)
        var withCSRC = protected
        withCSRC[withCSRC.startIndex] = 0x81
        expectUnprotectThrows(withCSRC, .unsupportedRTPHeader, keys: keys)
        // The original packet still verifies after all rejected attempts.
        var freshReceiver = HAPSRTPContext(keys: keys)
        #expect(try freshReceiver.unprotect(protected) == rtp)
    }

    @Test("sender rejects duplicate sequence numbers and SSRC changes")
    func senderSafetyChecks() throws {
        var sender = HAPSRTPContext(keys: try testKeys())
        let first = makePlainRTP(sequence: 100, timestamp: 0, ssrc: 0x01020304, payload: Data([1, 2, 3]))
        _ = try sender.protect(first)
        #expect(throws: HAPSRTPError.duplicateSequenceNumber(100)) {
            _ = try sender.protect(first)
        }
        let otherSSRC = makePlainRTP(sequence: 101, timestamp: 0, ssrc: 0x01020305, payload: Data([1]))
        #expect(throws: HAPSRTPError.unexpectedSSRC(0x01020305)) {
            _ = try sender.protect(otherSSRC)
        }
        #expect(throws: HAPSRTPError.malformedPacket) {
            _ = try sender.protect(Data([0x80, 0x63, 0, 1]))
        }
    }

    // MARK: ROC and replay

    @Test("rollover counter increments at sequence wrap and receiver tracks out-of-order packets")
    func rolloverCounterHandling() throws {
        let keys = try testKeys()
        var sender = HAPSRTPContext(keys: keys)
        let sequences: [UInt16] = [0xFFFD, 0xFFFE, 0xFFFF, 0x0000, 0x0001, 0x0002]
        let expectedROC: [UInt32] = [0, 0, 0, 1, 1, 1]
        var packets: [UInt16: Data] = [:]
        var plain: [UInt16: Data] = [:]
        for (index, sequence) in sequences.enumerated() {
            let rtp = makePlainRTP(sequence: sequence, timestamp: UInt32(index * 3000), ssrc: 0xCAFE_BABE, payload: Data("payload-\(sequence)".utf8))
            plain[sequence] = rtp
            packets[sequence] = try sender.protect(rtp)
            #expect(sender.senderRolloverCounter == expectedROC[index])
        }

        // Deliver out of order around the wrap: 0xFFFF, 0x0000, then the late 0xFFFE, then 0x0001.
        var receiver = HAPSRTPContext(keys: keys)
        #expect(try receiver.unprotect(packets[0xFFFF]!) == plain[0xFFFF]!)
        #expect(receiver.receiverRolloverCounter == 0)
        #expect(try receiver.unprotect(packets[0x0000]!) == plain[0x0000]!)
        #expect(receiver.receiverRolloverCounter == 1)
        #expect(try receiver.unprotect(packets[0xFFFE]!) == plain[0xFFFE]!)
        // A late packet from before the wrap must not move ROC or s_l backwards.
        #expect(receiver.receiverRolloverCounter == 1)
        #expect(try receiver.unprotect(packets[0x0001]!) == plain[0x0001]!)
        #expect(receiver.receiverRolloverCounter == 1)
        // Every packet decrypts exactly once.
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[0xFFFE]!)
        }
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[0x0001]!)
        }
        // The first packet of the other pre-wrap sequence range is still inside the window.
        #expect(try receiver.unprotect(packets[0xFFFD]!) == plain[0xFFFD]!)
        #expect(receiver.receiverRolloverCounter == 1)
    }

    @Test("replay window rejects duplicates and packets older than 64 indices")
    func replayWindow() throws {
        let keys = try testKeys()
        var sender = HAPSRTPContext(keys: keys)
        var packets: [Int: Data] = [:]
        for index in 0...79 {
            let rtp = makePlainRTP(sequence: UInt16(index), timestamp: UInt32(index * 3000), ssrc: 0x1234_5678, payload: Data([UInt8(index)]))
            packets[index] = try sender.protect(rtp)
        }
        var receiver = HAPSRTPContext(keys: keys)
        // Deliver 0...15, lose 16...20, then deliver 21...79.
        for index in 0...15 {
            _ = try receiver.unprotect(packets[index]!)
        }
        for index in 21...79 {
            _ = try receiver.unprotect(packets[index]!)
        }
        // 79 is the highest index; the window covers indices 16...79 (64 packets).
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[79]!)
        }
        // Index 15 (delta 64) and index 0 have fallen out of the window and are rejected.
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[15]!)
        }
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[0]!)
        }
        // Indices 16 (delta 63) and 20 (delta 59) are old but not yet received: accepted once.
        let late16 = try receiver.unprotect(packets[16]!)
        #expect(late16 == makePlainRTP(sequence: 16, timestamp: 16 * 3000, ssrc: 0x1234_5678, payload: Data([16])))
        let late20 = try receiver.unprotect(packets[20]!)
        #expect(late20 == makePlainRTP(sequence: 20, timestamp: 20 * 3000, ssrc: 0x1234_5678, payload: Data([20])))
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[16]!)
        }
        #expect(throws: HAPSRTPError.replayDetected) {
            _ = try receiver.unprotect(packets[20]!)
        }
    }

    @Test("SRTP context survives 2^16 sequence wrap with 32-bit timestamp wrap")
    func sequenceAndTimestampWrap() throws {
        let keys = try testKeys()
        var sender = HAPSRTPContext(keys: keys)
        var receiver = HAPSRTPContext(keys: keys)
        // Pick up near the end of the sequence space and wrap timestamps at the same time.
        let startSeq: UInt16 = 0xFFFC
        for offset in 0..<12 {
            let sequence = startSeq &+ UInt16(offset)
            let timestamp = UInt32(0xFFFF_8000) &+ UInt32(offset * 3000)
            let rtp = makePlainRTP(sequence: sequence, timestamp: timestamp, ssrc: 0x0BAD_F00D, payload: Data([UInt8(offset)]))
            let protected = try sender.protect(rtp)
            #expect(try receiver.unprotect(protected) == rtp)
            #expect(HAPRTPHeader(packet: protected)?.timestamp == timestamp)
        }
        #expect(sender.senderRolloverCounter == 1)
        #expect(receiver.receiverRolloverCounter == 1)
    }

    @Test("replay window helper boundary conditions")
    func replayWindowHelper() {
        var window = HAPSRTPReplayWindow(size: 64)
        #expect(window.accepts(0))
        window.record(0)
        #expect(!window.accepts(0))
        #expect(window.accepts(1))
        #expect(window.accepts(64))
        window.record(64)
        #expect(!window.accepts(64))
        #expect(window.accepts(1)) // delta 63: oldest slot in the window
        #expect(!window.accepts(0)) // delta 64: outside
        window.record(1)
        #expect(!window.accepts(1))
        window.record(200)
        #expect(window.highest == 200)
        #expect(!window.accepts(136)) // delta 64
        #expect(window.accepts(137)) // delta 63
    }

    // MARK: Keys and parameters

    @Test("combined key material and validation")
    func combinedKeyMaterial() throws {
        let keys = try testKeys()
        #expect(keys.combinedKeyMaterial == hexData(masterKeyHex + masterSaltHex))
        #expect(keys.combinedKeyMaterial.count == 30)
        let fromCombined = try HAPSRTPKeys(combinedKeyMaterial: keys.combinedKeyMaterial)
        #expect(fromCombined == keys)
        #expect(throws: HAPSRTPError.invalidCombinedKeyMaterialLength(29)) {
            _ = try HAPSRTPKeys(combinedKeyMaterial: Data(repeating: 0, count: 29))
        }
        #expect(throws: HAPSRTPError.invalidKeyLength(15)) {
            _ = try HAPSRTPKeys(masterKey: Data(repeating: 0, count: 15), masterSalt: Data(repeating: 0, count: 14))
        }
        #expect(throws: HAPSRTPError.invalidSaltLength(13)) {
            _ = try HAPSRTPKeys(masterKey: Data(repeating: 0, count: 16), masterSalt: Data(repeating: 0, count: 13))
        }
        #expect(throws: HAPSRTPError.unsupportedCryptoSuite(1)) {
            _ = try HAPSRTPKeys(masterKey: Data(repeating: 0, count: 16), masterSalt: Data(repeating: 0, count: 14), cryptoSuite: .aesCM256HMACSHA1_80)
        }
        #expect(throws: HAPSRTPError.unsupportedCryptoSuite(2)) {
            _ = try HAPSRTPKeys(masterKey: Data(), masterSalt: Data(), cryptoSuite: .disabled)
        }
        #expect(throws: HAPSRTPError.invalidKeyLength(8)) {
            _ = try HAPSRTP.deriveKey(masterKey: Data(repeating: 0, count: 8), masterSalt: Data(repeating: 0, count: 14), label: 0, outputByteCount: 16)
        }
        #expect(throws: HAPSRTPError.invalidKeyDerivationOutputLength(0)) {
            _ = try HAPSRTP.deriveKey(masterKey: Data(repeating: 0, count: 16), masterSalt: Data(repeating: 0, count: 14), label: 0, outputByteCount: 0)
        }
    }

    @Test("IV formation follows RFC 3711 section 4.1.1 bit positions")
    func ivFormation() throws {
        // RFC 3711 B.2's shifted salt with SSRC 0 and index 0.
        let salt = hexData("F0F1F2F3F4F5F6F7F8F9FAFBFCFD")
        let zeroIV = try HAPSRTP.makeIV(salt: salt, ssrc: 0, index: 0)
        #expect(hexString(zeroIV) == "F0F1F2F3F4F5F6F7F8F9FAFBFCFD0000")

        // SSRC occupies bytes 4...7, the 48-bit index occupies bytes 8...13, the low 16 bits stay 0.
        let iv = try HAPSRTP.makeIV(salt: salt, ssrc: 0x1122_3344, index: 0x1234_5678_9ABC)
        let expected = "F0F1F2F3"
            + "E5D7C5B3" // F4..F7 XOR 11 22 33 44
            + "EACDAC836641" // F8..FD XOR 12 34 56 78 9A BC
            + "0000"
        #expect(hexString(iv) == expected)
        #expect(throws: HAPSRTPError.invalidSaltLength(13)) {
            _ = try HAPSRTP.makeIV(salt: Data(repeating: 0, count: 13), ssrc: 1, index: 1)
        }
    }
}

/// Builds a plain RTP packet with a 12-byte header.
func makePlainRTP(
    payloadType: UInt8 = 99,
    sequence: UInt16,
    timestamp: UInt32,
    ssrc: UInt32,
    marker: Bool = false,
    payload: Data
) -> Data {
    HAPRTPHeader(marker: marker, payloadType: payloadType, sequenceNumber: sequence, timestamp: timestamp, ssrc: ssrc)
        .encoded(payload: [UInt8](payload))
}
