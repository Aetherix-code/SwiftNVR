import CommonCrypto
import Foundation

/// Minimal ice-lite STUN support (RFC 5389/8445): answers Binding requests
/// with XOR-MAPPED-ADDRESS, MESSAGE-INTEGRITY and FINGERPRINT. ICE
/// connectivity checks never succeed without these responses, so a hub
/// aborts WebRTC sessions before answering.
public enum HAPSTUN {
    public static let magicCookie: UInt32 = 0x2112_A442
    private static let bindingRequestType: UInt16 = 0x0001
    private static let bindingSuccessType: UInt16 = 0x0101
    private static let xorMappedAddressType: UInt16 = 0x0020
    private static let messageIntegrityType: UInt16 = 0x0008
    private static let fingerprintType: UInt16 = 0x8028
    private static let fingerprintXOR: UInt32 = 0x5511_2233

    /// Builds a Binding response for `datagram`, or nil when it is not a
    /// well-formed Binding request. `sourceAddress`/`sourcePort` are the
    /// sender's address as seen on the socket. When `icePassword` is
    /// provided, MESSAGE-INTEGRITY is included; FINGERPRINT always is.
    public static func bindingResponse(
        to datagram: Data,
        sourceAddress: String,
        sourcePort: UInt16,
        icePassword: String?
    ) -> Data? {
        guard datagram.count >= 20 else { return nil }
        let bytes = [UInt8](datagram)
        let messageType = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        let length = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let cookie = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        guard messageType == bindingRequestType, cookie == magicCookie else { return nil }
        guard Int(length) + 20 <= bytes.count else { return nil }
        let transactionID = Data(bytes[8..<20])

        var response = Data()
        response.append(contentsOf: [
            UInt8(bindingSuccessType >> 8), UInt8(bindingSuccessType & 0xFF),
            0, 0, // length, patched below
            UInt8((magicCookie >> 24) & 0xFF), UInt8((magicCookie >> 16) & 0xFF), UInt8((magicCookie >> 8) & 0xFF), UInt8(magicCookie & 0xFF),
        ])
        response.append(transactionID)

        // XOR-MAPPED-ADDRESS for the sender as seen on this socket.
        guard let sourceBytes = IPv4Bytes(string: sourceAddress) else { return nil }
        let xoredPort = sourcePort ^ UInt16(magicCookie >> 16)
        var addressValue = Data([0, 1, UInt8(xoredPort >> 8), UInt8(xoredPort & 0xFF)])
        for (index, byte) in sourceBytes.enumerated() {
            addressValue.append(byte ^ UInt8((magicCookie >> (24 - 8 * index)) & 0xFF))
        }
        appendAttribute(&response, type: xorMappedAddressType, value: addressValue)

        if let icePassword {
            // As aioice does: HMAC over the prefix only, with the header
            // Length set to include the integrity attribute (+24).
            var integrityInput = response
            let lengthIncludingIntegrity = UInt16(response.count - 20 + 24)
            integrityInput[2] = UInt8((lengthIncludingIntegrity >> 8) & 0xFF)
            integrityInput[3] = UInt8(lengthIncludingIntegrity & 0xFF)
            var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            let keyBytes = [UInt8](icePassword.utf8)
            keyBytes.withUnsafeBytes { key in
                integrityInput.withUnsafeBytes { message in
                    CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key.baseAddress, key.count, message.baseAddress, integrityInput.count, &digest)
                }
            }
            appendAttribute(&response, type: messageIntegrityType, value: Data(digest))
        }

        // FINGERPRINT covers the message up to (but excluding) the
        // attribute, with the header Length set to that prefix length.
        let prefixLength = UInt16(response.count - 20)
        response[2] = UInt8((prefixLength >> 8) & 0xFF)
        response[3] = UInt8(prefixLength & 0xFF)
        let fingerprint = crc32(response) ^ fingerprintXOR
        appendAttribute(&response, type: fingerprintType, value: Data([
            UInt8((fingerprint >> 24) & 0xFF), UInt8((fingerprint >> 16) & 0xFF), UInt8((fingerprint >> 8) & 0xFF), UInt8(fingerprint & 0xFF),
        ]))

        // Patch the header length now that all attributes are known.
        let totalLength = UInt16(response.count - 20)
        response[2] = UInt8(totalLength >> 8)
        response[3] = UInt8(totalLength & 0xFF)
        return response
    }

    /// Builds a Binding request for outbound ICE connectivity checks.
    /// `username` is supplied by the caller (the relay expects
    /// `remoteUfrag:localUfrag`); the request is signed with the password
    /// the caller supplies.
    public static func bindingRequest(username: String, remotePassword: String, tieBreaker: UInt64, nominate: Bool = false) -> Data {
        var packet = Data([
            UInt8(bindingRequestType >> 8), UInt8(bindingRequestType & 0xFF),
            0, 0, // length, patched below
            UInt8((magicCookie >> 24) & 0xFF), UInt8((magicCookie >> 16) & 0xFF), UInt8((magicCookie >> 8) & 0xFF), UInt8(magicCookie & 0xFF),
        ])
        packet.append(contentsOf: HAPCrypto.randomBytes(12))
        appendAttribute(&packet, type: 0x0006, value: Data(username.utf8))
        // PRIORITY (RFC 5245 §4.1.2.1): peer-reflexive type preference
        // 110, local preference 65535, component 1, as aioice sends.
        // The relay rejects checks without it.
        let priority: UInt32 = (110 << 24) | (65535 << 13) | ((256 - 1) << 8) | 255
        appendAttribute(&packet, type: 0x0024, value: Data([
            UInt8((priority >> 24) & 0xFF), UInt8((priority >> 16) & 0xFF),
            UInt8((priority >> 8) & 0xFF), UInt8(priority & 0xFF),
        ]))
        if nominate {
            // USE-CANDIDATE: regular nomination of this pair (RFC 8445
            // §8.1.1). Against an ICE-lite peer the first check does not
            // nominate; the relay starts DTLS only after this one. The
            // relay rejects USE-CANDIDATE with ICE-CONTROLLING (565)
            // and without any role attribute (400), so the nominated
            // check carries USE-CANDIDATE with ICE-CONTROLLED.
            appendAttribute(&packet, type: 0x802a, value: Data([
                UInt8((tieBreaker >> 56) & 0xFF), UInt8((tieBreaker >> 48) & 0xFF),
                UInt8((tieBreaker >> 40) & 0xFF), UInt8((tieBreaker >> 32) & 0xFF),
                UInt8((tieBreaker >> 24) & 0xFF), UInt8((tieBreaker >> 16) & 0xFF),
                UInt8((tieBreaker >> 8) & 0xFF), UInt8(tieBreaker & 0xFF),
            ]))
            appendAttribute(&packet, type: 0x0025, value: Data())
        } else {
            // ICE-CONTROLLING (RFC 8445): the camera is the controlling
            // agent; the relay requires one of ICE-CONTROLLING /
            // ICE-CONTROLLED on plain checks.
            appendAttribute(&packet, type: 0x8029, value: Data([
                UInt8((tieBreaker >> 56) & 0xFF), UInt8((tieBreaker >> 48) & 0xFF),
                UInt8((tieBreaker >> 40) & 0xFF), UInt8((tieBreaker >> 32) & 0xFF),
                UInt8((tieBreaker >> 24) & 0xFF), UInt8((tieBreaker >> 16) & 0xFF),
                UInt8((tieBreaker >> 8) & 0xFF), UInt8(tieBreaker & 0xFF),
            ]))
        }
        // As aioice does: HMAC over the prefix only, with the header
        // Length set to include the integrity attribute (+24).
        var integrityInput = packet
        let lengthIncludingIntegrity = UInt16(packet.count - 20 + 24)
        integrityInput[2] = UInt8((lengthIncludingIntegrity >> 8) & 0xFF)
        integrityInput[3] = UInt8(lengthIncludingIntegrity & 0xFF)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        let keyBytes = [UInt8](remotePassword.utf8)
        keyBytes.withUnsafeBytes { key in
            integrityInput.withUnsafeBytes { message in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key.baseAddress, key.count, message.baseAddress, integrityInput.count, &digest)
            }
        }
        appendAttribute(&packet, type: messageIntegrityType, value: Data(digest))
        // No FINGERPRINT: the relay rejects both fingerprint conventions
        // with 400 "bad fingerprint", and FINGERPRINT is optional in
        // requests. Responses still carry it.
        let totalLength = UInt16(packet.count - 20)
        packet[2] = UInt8((totalLength >> 8) & 0xFF)
        packet[3] = UInt8(totalLength & 0xFF)
        return packet
    }

    static func appendAttribute(_ packet: inout Data, type: UInt16, value: Data) {
        packet.append(UInt8(type >> 8))
        packet.append(UInt8(type & 0xFF))
        packet.append(UInt8(value.count >> 8))
        packet.append(UInt8(value.count & 0xFF))
        packet.append(value)
        while packet.count % 4 != 0 { packet.append(0) }
    }

    private static func IPv4Bytes(string: String) -> [UInt8]? {
        let parts = string.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    /// IEEE CRC-32 (polynomial 0xEDB88320), as used by STUN FINGERPRINT.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
