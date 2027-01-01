import Foundation
import CryptoKit

// SRTP/SRTCP with AEAD_AES_128_GCM (RFC 7714), the profile WebRTC live views
// negotiate through DTLS. Session keys come from the RFC 3711 AES-CM key
// derivation, with the 12-byte master salt zero-padded to 14 bytes.

/// Master key and salt of one direction, as exported by DTLS-SRTP.
public struct HAPSRTPGCMKeys: Sendable, Equatable {
    public static let masterKeyLength = 16
    public static let masterSaltLength = 12
    public static let tagLength = 16

    public let masterKey: Data
    public let masterSalt: Data

    public init(masterKey: Data, masterSalt: Data) throws {
        guard masterKey.count == Self.masterKeyLength else { throw HAPSRTPError.invalidKeyLength(masterKey.count) }
        guard masterSalt.count == Self.masterSaltLength else { throw HAPSRTPError.invalidSaltLength(masterSalt.count) }
        self.masterKey = masterKey
        self.masterSalt = masterSalt
    }

    fileprivate func sessionKeys(keyLabel: UInt8, saltLabel: UInt8) throws -> (key: SymmetricKey, salt: [UInt8]) {
        let key = [UInt8](masterKey)
        let salt = [UInt8](masterSalt) + [0, 0]
        return (
            SymmetricKey(data: try HAPSRTP.deriveKeyBytes(masterKey: key, masterSalt: salt, label: keyLabel, outputByteCount: 16)),
            try HAPSRTP.deriveKeyBytes(masterKey: key, masterSalt: salt, label: saltLabel, outputByteCount: 12)
        )
    }
}

/// SRTP master keys for both directions of one DTLS-SRTP association.
/// `client` is the key material for packets *written by the client* (used to
/// open inbound packets) and `server` for packets written by this server.
public struct HAPSRTPGCMPair: Sendable, Equatable {
    public let client: HAPSRTPGCMKeys
    public let server: HAPSRTPGCMKeys
}

private func gcmNonce(salt: [UInt8], ssrc: [UInt8], index: UInt64) throws -> AES.GCM.Nonce {
    var nonce: [UInt8] = [0, 0] + ssrc
    for shift in stride(from: 40, through: 0, by: -8) {
        nonce.append(UInt8((index >> UInt64(shift)) & 0xff))
    }
    for position in nonce.indices { nonce[position] ^= salt[position] }
    return try AES.GCM.Nonce(data: nonce)
}

/// Protects the RTP and RTCP packets of one SSRC.
public struct HAPSRTPGCMSender: Sendable {
    private let rtp: (key: SymmetricKey, salt: [UInt8])
    private let rtcp: (key: SymmetricKey, salt: [UInt8])
    private var rolloverCounter: UInt32 = 0
    private var lastSequence: UInt16?
    private var rtcpIndex: UInt32 = 0

    public init(keys: HAPSRTPGCMKeys) throws {
        rtp = try keys.sessionKeys(keyLabel: 0x00, saltLabel: 0x02)
        rtcp = try keys.sessionKeys(keyLabel: 0x03, saltLabel: 0x05)
    }

    /// `12-byte header || payload` → `header || ciphertext || tag`.
    public mutating func protectRTP(_ packet: Data) throws -> Data {
        let bytes = [UInt8](packet)
        guard bytes.count >= 12, bytes[0] == 0x80 else { throw HAPSRTPError.malformedPacket }
        let sequence = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        if let lastSequence {
            guard sequence != lastSequence else { throw HAPSRTPError.duplicateSequenceNumber(sequence) }
            if sequence < lastSequence { rolloverCounter &+= 1 }
        }
        lastSequence = sequence
        let index = UInt64(rolloverCounter) << 16 | UInt64(sequence)
        let sealed = try AES.GCM.seal(
            bytes[12...], using: rtp.key,
            nonce: try gcmNonce(salt: rtp.salt, ssrc: Array(bytes[8..<12]), index: index),
            authenticating: bytes[0..<12]
        )
        return Data(bytes[0..<12]) + sealed.ciphertext + sealed.tag
    }

    /// Compound RTCP → `header || ciphertext || tag || E|index` (RFC 7714 §9).
    public mutating func protectRTCP(_ packet: Data) throws -> Data {
        let bytes = [UInt8](packet)
        guard bytes.count >= 8 else { throw HAPSRTPError.malformedPacket }
        rtcpIndex = (rtcpIndex &+ 1) & 0x7FFF_FFFF
        let trailer = withUnsafeBytes(of: (rtcpIndex | 0x8000_0000).bigEndian) { Array($0) }
        let sealed = try AES.GCM.seal(
            bytes[8...], using: rtcp.key,
            nonce: try gcmNonce(salt: rtcp.salt, ssrc: Array(bytes[4..<8]), index: UInt64(rtcpIndex)),
            authenticating: bytes[0..<8] + trailer[...]
        )
        return Data(bytes[0..<8]) + sealed.ciphertext + sealed.tag + Data(trailer)
    }
}

/// Opens the peer's encrypted SRTCP packets (keyframe requests, reports).
public struct HAPSRTCPGCMReceiver: Sendable {
    private let rtcp: (key: SymmetricKey, salt: [UInt8])

    public init(keys: HAPSRTPGCMKeys) throws {
        rtcp = try keys.sessionKeys(keyLabel: 0x03, saltLabel: 0x05)
    }

    public func unprotect(_ packet: Data) throws -> Data {
        let bytes = [UInt8](packet)
        guard bytes.count >= 8 + HAPSRTPGCMKeys.tagLength + 4 else { throw HAPSRTPError.malformedPacket }
        let trailer = Array(bytes[(bytes.count - 4)...])
        guard trailer[0] & 0x80 != 0 else { throw HAPSRTPError.malformedPacket }
        let index = trailer.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7FFF_FFFF
        let tagStart = bytes.count - 4 - HAPSRTPGCMKeys.tagLength
        let box = try AES.GCM.SealedBox(
            nonce: try gcmNonce(salt: rtcp.salt, ssrc: Array(bytes[4..<8]), index: UInt64(index)),
            ciphertext: bytes[8..<tagStart],
            tag: bytes[tagStart..<(bytes.count - 4)]
        )
        return Data(bytes[0..<8]) + (try AES.GCM.open(box, using: rtcp.key, authenticating: bytes[0..<8] + trailer[...]))
    }
}
