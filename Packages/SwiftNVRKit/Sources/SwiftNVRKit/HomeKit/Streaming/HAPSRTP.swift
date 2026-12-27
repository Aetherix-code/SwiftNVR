import CommonCrypto
import CryptoKit
import Foundation

// MARK: - Errors

/// Errors thrown while deriving SRTP keys or protecting/unprotecting packets.
public enum HAPSRTPError: Error, Equatable, Sendable {
    /// A master or session encryption key did not have the required length.
    case invalidKeyLength(Int)
    /// A master or session salt did not have the required length.
    case invalidSaltLength(Int)
    /// HAP's combined key material (`key || salt`) did not have the required length.
    case invalidCombinedKeyMaterialLength(Int)
    /// An AES-CM IV was not 16 bytes.
    case invalidIVLength(Int)
    /// A key-derivation output length was zero or exceeded the AES-CM PRF limit (2^23 bits).
    case invalidKeyDerivationOutputLength(Int)
    /// The requested keystream exceeded RFC 3711's limit of 2^16 AES blocks per packet.
    case packetTooLarge
    /// Only ``HAPSRTPCryptoSuite/aesCM128HMACSHA1_80`` is implemented.
    case unsupportedCryptoSuite(UInt8)
    /// The packet was too short or its RTP/RTCP header was not version 2.
    case malformedPacket
    /// The RTP header used CSRCs, a header extension or padding, which HAP streams never do.
    case unsupportedRTPHeader
    /// The HMAC-SHA1-80 tag did not verify (tampered, truncated, replayed with a different key, ...).
    case authenticationFailed
    /// The packet index fell outside the replay window or was already received.
    case replayDetected
    /// The packet's SSRC differed from the one already bound to this context.
    case unexpectedSSRC(UInt32)
    /// A sender tried to protect the same sequence number twice (which would reuse keystream).
    case duplicateSequenceNumber(UInt16)
    /// CommonCrypto's AES-ECB operation failed.
    case cryptoFailure
}

// MARK: - Crypto suite

/// SRTP crypto suites defined for HomeKit IP cameras (HAP spec, "SRTP Crypto Suite").
public enum HAPSRTPCryptoSuite: UInt8, Sendable, Equatable, CaseIterable {
    /// AES-128 in counter mode with a 16-byte master key, 14-byte master salt and 80-bit HMAC-SHA1 tag.
    case aesCM128HMACSHA1_80 = 0
    /// Advertised by HAP but not implemented by ``HAPSRTP``.
    case aesCM256HMACSHA1_80 = 1
    /// SRTP disabled. The accessory sends plain RTP packets.
    case disabled = 2
}

// MARK: - Key derivation primitives

/// RFC 3711 SRTP/SRTCP cryptography for HomeKit's mandatory legacy streaming suite
/// (`AES_CM_128_HMAC_SHA1_80`).
///
/// The implementation follows RFC 3711 with a key derivation rate of zero (the only rate HAP
/// uses), default 128-bit AES-CM encryption, 32-bit HMAC-SHA1 key truncation to an 80-bit tag,
/// and a 64-packet replay window. AES is provided by Apple's CommonCrypto (`CCCrypt` in ECB mode)
/// and HMAC-SHA1 by CryptoKit; there are no third-party dependencies.
public enum HAPSRTP {
    /// Length in bytes of the HMAC-SHA1-80 authentication tag.
    public static let authenticationTagLength = HAPSRTPKeys.authenticationTagLength

    // MARK: Key derivation

    /// RFC 3711 section 4.3.1 AES-CM key derivation (PRF).
    ///
    /// For a key derivation rate of zero, `r` (the key derivation index) is zero and only the
    /// label distinguishes the derived keys. Labels 0x00...0x02 derive SRTP encryption,
    /// authentication and salt keys; labels 0x03...0x05 derive the corresponding SRTCP keys.
    ///
    /// - Parameters:
    ///   - masterKey: 16-byte master key.
    ///   - masterSalt: 14-byte master salt.
    ///   - label: Key derivation label (`0x00`...`0x05`).
    ///   - outputByteCount: Number of key bytes to derive.
    ///   - r: `index DIV key_derivation_rate`, zero when the derivation rate is zero.
    public static func deriveKey(
        masterKey: Data,
        masterSalt: Data,
        label: UInt8,
        outputByteCount: Int,
        r: UInt64 = 0
    ) throws -> Data {
        guard masterKey.count == HAPSRTPKeys.masterKeyLength else { throw HAPSRTPError.invalidKeyLength(masterKey.count) }
        guard masterSalt.count == HAPSRTPKeys.masterSaltLength else { throw HAPSRTPError.invalidSaltLength(masterSalt.count) }
        guard outputByteCount > 0, outputByteCount <= (1 << 20) else {
            throw HAPSRTPError.invalidKeyDerivationOutputLength(outputByteCount)
        }
        let derived = try deriveKeyBytes(
            masterKey: [UInt8](masterKey),
            masterSalt: [UInt8](masterSalt),
            label: label,
            outputByteCount: outputByteCount,
            r: r
        )
        return Data(derived)
    }

    static func deriveKeyBytes(
        masterKey: [UInt8],
        masterSalt: [UInt8],
        label: UInt8,
        outputByteCount: Int,
        r: UInt64 = 0
    ) throws -> [UInt8] {
        // key_id = <label> || r (56 bits); x = key_id XOR master_salt (right aligned).
        var x = masterSalt
        x[7] ^= label
        x[8] ^= UInt8((r >> 40) & 0xFF)
        x[9] ^= UInt8((r >> 32) & 0xFF)
        x[10] ^= UInt8((r >> 24) & 0xFF)
        x[11] ^= UInt8((r >> 16) & 0xFF)
        x[12] ^= UInt8((r >> 8) & 0xFF)
        x[13] ^= UInt8(r & 0xFF)
        // AES-CM PRF input is x * 2^16: x followed by two zero bytes.
        var iv = x
        iv.append(0)
        iv.append(0)
        return try keystreamBytes(key: masterKey, iv: iv, byteCount: outputByteCount)
    }

    // MARK: AES-CM

    /// Generates `byteCount` bytes of AES-CM keystream starting at the 16-byte counter block `iv`.
    ///
    /// Counter block `j` is `iv + j` (full 128-bit addition), encrypted with AES-128 in ECB mode.
    /// This matches both RFC 3711 section 4.1.1 and the RFC 3711 section 4.3.3 PRF.
    ///
    /// - Parameters:
    ///   - key: 16-byte session (or master) encryption key.
    ///   - iv: Initial 16-byte counter block. Its low 16 bits are normally zero.
    ///   - byteCount: Number of keystream bytes; at most `2^16` AES blocks (1 MiB).
    public static func aesCMKeystream(key: Data, iv: Data, byteCount: Int) throws -> Data {
        guard key.count == HAPSRTPKeys.sessionEncryptionKeyLength else { throw HAPSRTPError.invalidKeyLength(key.count) }
        guard iv.count == 16 else { throw HAPSRTPError.invalidIVLength(iv.count) }
        guard byteCount >= 0 else { throw HAPSRTPError.packetTooLarge }
        let blockCount = (byteCount + 15) / 16
        guard blockCount <= 0x1_0000 else { throw HAPSRTPError.packetTooLarge }
        guard byteCount > 0 else { return Data() }
        let stream = try keystreamBytes(key: [UInt8](key), iv: [UInt8](iv), byteCount: byteCount)
        return Data(stream)
    }

    /// RFC 3711 section 4.1.1 SRTP IV for AES-CM:
    /// `IV = (k_s * 2^16) XOR (SSRC * 2^64) XOR (i * 2^16)`.
    ///
    /// - Parameters:
    ///   - salt: 14-byte session salt key.
    ///   - ssrc: RTP synchronization source.
    ///   - index: 48-bit packet index (`ROC << 16 | SEQ`) or, for SRTCP, the 31-bit SRTCP index.
    public static func makeIV(salt: Data, ssrc: UInt32, index: UInt64) throws -> Data {
        guard salt.count == HAPSRTPKeys.sessionSaltLength else { throw HAPSRTPError.invalidSaltLength(salt.count) }
        return Data(makeIVBytes(salt: [UInt8](salt), ssrc: ssrc, index: index))
    }

    static func makeIVBytes(salt: [UInt8], ssrc: UInt32, index: UInt64) -> [UInt8] {
        // k_s * 2^16 occupies the first 14 bytes; the last two bytes are the counter space.
        var iv = salt
        iv.append(0)
        iv.append(0)
        // SSRC * 2^64 occupies bytes 4...7.
        iv[4] ^= UInt8((ssrc >> 24) & 0xFF)
        iv[5] ^= UInt8((ssrc >> 16) & 0xFF)
        iv[6] ^= UInt8((ssrc >> 8) & 0xFF)
        iv[7] ^= UInt8(ssrc & 0xFF)
        // i * 2^16 occupies bytes 8...13 (48-bit index; SRTCP passes its 31-bit index).
        iv[8] ^= UInt8((index >> 40) & 0xFF)
        iv[9] ^= UInt8((index >> 32) & 0xFF)
        iv[10] ^= UInt8((index >> 24) & 0xFF)
        iv[11] ^= UInt8((index >> 16) & 0xFF)
        iv[12] ^= UInt8((index >> 8) & 0xFF)
        iv[13] ^= UInt8(index & 0xFF)
        return iv
    }

    // MARK: Authentication

    /// HMAC-SHA1 truncated to the leftmost 80 bits (RFC 3711 section 4.2.1).
    public static func authenticationTag(authenticationKey: Data, message: Data) -> Data {
        Data(authenticationTagBytes(key: [UInt8](authenticationKey), message: [UInt8](message)))
    }

    static func authenticationTagBytes(key: [UInt8], message: [UInt8]) -> [UInt8] {
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(message), using: SymmetricKey(data: Data(key)))
        return Array(mac.prefix(HAPSRTPKeys.authenticationTagLength))
    }

    // MARK: Internal helpers

    static func keystreamBytes(key: [UInt8], iv: [UInt8], byteCount: Int) throws -> [UInt8] {
        guard byteCount > 0 else { return [] }
        let blockCount = (byteCount + 15) / 16
        guard blockCount <= 0x1_0000 else { throw HAPSRTPError.packetTooLarge }
        var counter = iv
        var blocks = [UInt8]()
        blocks.reserveCapacity(blockCount * 16)
        for _ in 0..<blockCount {
            blocks.append(contentsOf: counter)
            increment(&counter)
        }
        let encrypted = try aesECBEncrypt(key: key, input: blocks)
        return Array(encrypted.prefix(byteCount))
    }

    /// Adds one to a 128-bit big-endian counter block.
    private static func increment(_ counter: inout [UInt8]) {
        var index = counter.count - 1
        while index >= 0 {
            if counter[index] == 0xFF {
                counter[index] = 0
                index -= 1
            } else {
                counter[index] &+= 1
                return
            }
        }
    }

    /// One-shot AES-128-ECB encryption (no padding). `input.count` must be a multiple of 16.
    static func aesECBEncrypt(key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        guard key.count == kCCKeySizeAES128, !input.isEmpty, input.count % kCCBlockSizeAES128 == 0 else {
            throw HAPSRTPError.cryptoFailure
        }
        let count = input.count
        let keyLength = key.count
        var output = [UInt8](repeating: 0, count: count)
        var moved = 0
        let status = key.withUnsafeBytes { keyPointer in
            input.withUnsafeBytes { inputPointer in
                output.withUnsafeMutableBytes { outputPointer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyPointer.baseAddress,
                        keyLength,
                        nil,
                        inputPointer.baseAddress,
                        count,
                        outputPointer.baseAddress,
                        count,
                        &moved
                    )
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess), moved == count else { throw HAPSRTPError.cryptoFailure }
        return output
    }

    static func xor(_ lhs: [UInt8], _ rhs: [UInt8]) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: lhs.count)
        for index in 0..<lhs.count {
            result[index] = lhs[index] ^ rhs[index]
        }
        return result
    }

    static func appendBigEndian(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 24) & 0xFF))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8(value & 0xFF))
    }

    static func bigEndianUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }

    static func constantTimeEquals(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<lhs.count {
            difference |= lhs[index] ^ rhs[index]
        }
        return difference == 0
    }
}

// MARK: - Session keys

/// Master and derived session keys for one SRTP/SRTCP stream (AES_CM_128_HMAC_SHA1_80).
///
/// Derivation follows RFC 3711 section 4.3 with a key derivation rate of zero: the master key
/// and salt are expanded once into the SRTP encryption key (`k_e`), authentication key (`k_a`)
/// and salt (`k_s`), plus the three SRTCP equivalents.
public struct HAPSRTPKeys: Sendable, Equatable {
    public static let masterKeyLength = 16
    public static let masterSaltLength = 14
    public static let sessionEncryptionKeyLength = 16
    public static let sessionAuthenticationKeyLength = 20
    public static let sessionSaltLength = 14
    /// HMAC-SHA1 truncated to 80 bits, as required by the `_80` suite.
    public static let authenticationTagLength = 10
    /// HAP's base64 key material is the master key immediately followed by the master salt.
    public static let combinedKeyMaterialLength = masterKeyLength + masterSaltLength

    private enum Label {
        static let srtpEncryption: UInt8 = 0x00
        static let srtpAuthentication: UInt8 = 0x01
        static let srtpSalt: UInt8 = 0x02
        static let srtcpEncryption: UInt8 = 0x03
        static let srtcpAuthentication: UInt8 = 0x04
        static let srtcpSalt: UInt8 = 0x05
    }

    public let cryptoSuite: HAPSRTPCryptoSuite
    public let masterKey: Data
    public let masterSalt: Data
    /// SRTP session encryption key `k_e` (16 bytes, label 0x00).
    public let encryptionKey: Data
    /// SRTP session authentication key `k_a` (20 bytes, label 0x01).
    public let authenticationKey: Data
    /// SRTP session salt `k_s` (14 bytes, label 0x02).
    public let salt: Data
    /// SRTCP session encryption key (16 bytes, label 0x03).
    public let srtcpEncryptionKey: Data
    /// SRTCP session authentication key (20 bytes, label 0x04).
    public let srtcpAuthenticationKey: Data
    /// SRTCP session salt (14 bytes, label 0x05).
    public let srtcpSalt: Data

    /// Derives SRTP and SRTCP session keys from a master key and salt.
    public init(
        masterKey: Data,
        masterSalt: Data,
        cryptoSuite: HAPSRTPCryptoSuite = .aesCM128HMACSHA1_80
    ) throws {
        guard cryptoSuite == .aesCM128HMACSHA1_80 else {
            throw HAPSRTPError.unsupportedCryptoSuite(cryptoSuite.rawValue)
        }
        guard masterKey.count == Self.masterKeyLength else { throw HAPSRTPError.invalidKeyLength(masterKey.count) }
        guard masterSalt.count == Self.masterSaltLength else { throw HAPSRTPError.invalidSaltLength(masterSalt.count) }

        let key = [UInt8](masterKey)
        let saltBytes = [UInt8](masterSalt)
        let srtcpIndex: UInt64 = 0 // 0 || SRTCP index, zero for a zero key derivation rate

        self.cryptoSuite = cryptoSuite
        self.masterKey = masterKey
        self.masterSalt = masterSalt
        self.encryptionKey = Data(try HAPSRTP.deriveKeyBytes(
            masterKey: key, masterSalt: saltBytes, label: Label.srtpEncryption, outputByteCount: Self.sessionEncryptionKeyLength))
        self.authenticationKey = Data(try HAPSRTP.deriveKeyBytes(
            masterKey: key, masterSalt: saltBytes, label: Label.srtpAuthentication, outputByteCount: Self.sessionAuthenticationKeyLength))
        self.salt = Data(try HAPSRTP.deriveKeyBytes(
            masterKey: key, masterSalt: saltBytes, label: Label.srtpSalt, outputByteCount: Self.sessionSaltLength))
        self.srtcpEncryptionKey = Data(try HAPSRTP.deriveKeyBytes(
            masterKey: key, masterSalt: saltBytes, label: Label.srtcpEncryption, outputByteCount: Self.sessionEncryptionKeyLength, r: srtcpIndex))
        self.srtcpAuthenticationKey = Data(try HAPSRTP.deriveKeyBytes(
            masterKey: key, masterSalt: saltBytes, label: Label.srtcpAuthentication, outputByteCount: Self.sessionAuthenticationKeyLength, r: srtcpIndex))
        self.srtcpSalt = Data(try HAPSRTP.deriveKeyBytes(
            masterKey: key, masterSalt: saltBytes, label: Label.srtcpSalt, outputByteCount: Self.sessionSaltLength, r: srtcpIndex))
    }

    /// Derives keys from HAP's combined key material: `masterKey (16 bytes) || masterSalt (14 bytes)`.
    public init(combinedKeyMaterial: Data, cryptoSuite: HAPSRTPCryptoSuite = .aesCM128HMACSHA1_80) throws {
        guard combinedKeyMaterial.count == Self.combinedKeyMaterialLength else {
            throw HAPSRTPError.invalidCombinedKeyMaterialLength(combinedKeyMaterial.count)
        }
        let bytes = [UInt8](combinedKeyMaterial)
        try self.init(
            masterKey: Data(bytes[0..<Self.masterKeyLength]),
            masterSalt: Data(bytes[Self.masterKeyLength...]),
            cryptoSuite: cryptoSuite
        )
    }

    /// `masterKey || masterSalt`, i.e. the 30 bytes HAP cameras exchange Base64-encoded.
    public var combinedKeyMaterial: Data { masterKey + masterSalt }
}

// MARK: - Replay window

/// Sliding replay window over packet indices (RFC 3711 section 3.3.2). Indices are 48-bit SRTP
/// packet indices or explicit 31-bit SRTCP indices.
struct HAPSRTPReplayWindow: Sendable, Equatable {
    private let size: UInt64
    private(set) var highest: UInt64?
    private var bitmap: UInt64 = 0

    init(size: UInt64 = 64) {
        self.size = min(max(size, 1), 64)
    }

    /// Whether `index` is ahead of the window or inside it and not yet received.
    func accepts(_ index: UInt64) -> Bool {
        guard let highest else { return true }
        if index > highest { return true }
        let delta = highest - index
        guard delta < size else { return false }
        return (bitmap & (UInt64(1) << delta)) == 0
    }

    /// Marks `index` as received and advances the window if needed.
    mutating func record(_ index: UInt64) {
        guard let current = highest else {
            highest = index
            bitmap = 1
            return
        }
        if index > current {
            let shift = index - current
            bitmap = shift >= 64 ? 1 : ((bitmap << shift) | 1)
            highest = index
        } else {
            let delta = current - index
            if delta < 64 {
                bitmap |= UInt64(1) << delta
            }
        }
    }
}

// MARK: - SRTP / SRTCP context

/// Stateful SRTP/SRTCP protection context for one stream in one direction.
///
/// A value of this type is a `Sendable` struct: the sender keeps one context for the outgoing
/// stream (``protect(_:)``) and a receiver keeps another for the incoming stream
/// (``unprotect(_:)``). HAP streams are unidirectional for media, so a send-only context never
/// needs receiver state.
///
/// SRTP packets must carry a standard 12-byte RTP header (version 2, no CSRC list, no header
/// extension, no padding), which is exactly what ``HAPH264RTPPacketizer`` and
/// ``HAPOpusRTPPacketizer`` emit.
///
/// Sender: `protect` assumes RTP packets are submitted in increasing sequence-number order
/// (wrapping 65535 -> 0 increments the 32-bit rollover counter). Receiver: `unprotect` estimates
/// the rollover counter per RFC 3711 Appendix A, verifies the tag in constant time, rejects
/// duplicates/old packets with a 64-packet replay window and only then updates its state.
public struct HAPSRTPContext: Sendable, Equatable {
    /// Sliding replay window size in packets (RFC 3711 requires at least 64).
    public static let replayWindowSize = 64
    /// Standard RTP header length assumed by the context.
    public static let rtpHeaderLength = 12

    public let keys: HAPSRTPKeys

    private var senderROC: UInt32 = 0
    private var senderLastSequence: UInt16?
    private var senderSSRC: UInt32?

    private var receiverInitialized = false
    private var receiverROC: UInt32 = 0
    private var receiverHighestSequence: UInt16 = 0
    private var receiverSSRC: UInt32?
    private var receiverReplay = HAPSRTPReplayWindow(size: UInt64(HAPSRTPContext.replayWindowSize))

    private var srtcpSenderIndex: UInt32
    private var srtcpSenderSSRC: UInt32?
    private var srtcpReceiverSSRC: UInt32?
    private var srtcpReplay = HAPSRTPReplayWindow(size: UInt64(HAPSRTPContext.replayWindowSize))

    public init(keys: HAPSRTPKeys, initialSRTCPIndex: UInt32 = 0) {
        self.keys = keys
        self.srtcpSenderIndex = initialSRTCPIndex & 0x7FFF_FFFF
    }

    /// Rollover counter used for the last protected SRTP packet.
    public var senderRolloverCounter: UInt32 { senderROC }
    /// Rollover counter estimated for the last unprotected SRTP packet.
    public var receiverRolloverCounter: UInt32 { receiverROC }
    /// SRTCP index that will be used for the next protected RTCP packet.
    public var nextSRTCPIndex: UInt32 { srtcpSenderIndex }

    // MARK: SRTP sender

    /// Encrypts the RTP payload and appends the 10-byte HMAC-SHA1-80 tag.
    ///
    /// - Parameter rtpPacket: Plain RTP packet (`12-byte header || payload`).
    /// - Returns: SRTP packet (`header || encrypted payload || tag`).
    public mutating func protect(_ rtpPacket: Data) throws -> Data {
        let bytes = [UInt8](rtpPacket)
        guard bytes.count >= Self.rtpHeaderLength else { throw HAPSRTPError.malformedPacket }
        try Self.validateRTPHeader(bytes)
        let sequence = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let ssrc = HAPSRTP.bigEndianUInt32(bytes, at: 8)

        if let senderSSRC, senderSSRC != ssrc { throw HAPSRTPError.unexpectedSSRC(ssrc) }
        var roc = senderROC
        if let last = senderLastSequence {
            if sequence == last { throw HAPSRTPError.duplicateSequenceNumber(sequence) }
            if sequence < last { roc &+= 1 }
        }

        let index = UInt64(roc) << 16 | UInt64(sequence)
        let payload = Array(bytes[Self.rtpHeaderLength...])
        let iv = HAPSRTP.makeIVBytes(salt: [UInt8](keys.salt), ssrc: ssrc, index: index)
        let keystream = try HAPSRTP.keystreamBytes(key: [UInt8](keys.encryptionKey), iv: iv, byteCount: payload.count)
        let ciphertext = HAPSRTP.xor(payload, keystream)

        var authenticated = Array(bytes[0..<Self.rtpHeaderLength])
        authenticated.append(contentsOf: ciphertext)
        HAPSRTP.appendBigEndian(roc, to: &authenticated)
        let tag = HAPSRTP.authenticationTagBytes(key: [UInt8](keys.authenticationKey), message: authenticated)

        // Commit sender state only after the packet was protected successfully.
        senderSSRC = ssrc
        senderLastSequence = sequence
        senderROC = roc

        var output = Array(bytes[0..<Self.rtpHeaderLength])
        output.append(contentsOf: ciphertext)
        output.append(contentsOf: tag)
        return Data(output)
    }

    // MARK: SRTP receiver

    /// Verifies and decrypts an SRTP packet.
    ///
    /// Throws ``HAPSRTPError/authenticationFailed`` for a bad tag, ``HAPSRTPError/replayDetected``
    /// for duplicates and packets older than the replay window, and
    /// ``HAPSRTPError/malformedPacket``/``unsupportedRTPHeader`` for invalid input. State is only
    /// advanced after successful authentication.
    public mutating func unprotect(_ srtpPacket: Data) throws -> Data {
        let bytes = [UInt8](srtpPacket)
        guard bytes.count >= Self.rtpHeaderLength + HAPSRTPKeys.authenticationTagLength else {
            throw HAPSRTPError.malformedPacket
        }
        try Self.validateRTPHeader(bytes)
        let sequence = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let ssrc = HAPSRTP.bigEndianUInt32(bytes, at: 8)
        if let receiverSSRC, receiverSSRC != ssrc { throw HAPSRTPError.unexpectedSSRC(ssrc) }

        let roc: UInt32
        let index: UInt64
        if receiverInitialized {
            roc = Self.estimateROC(roc: receiverROC, highest: receiverHighestSequence, sequence: sequence)
            index = UInt64(roc) << 16 | UInt64(sequence)
        } else {
            // RFC 3711 section 3.3.1: ROC starts at zero and s_l is the first observed sequence.
            roc = 0
            index = UInt64(sequence)
        }
        guard receiverReplay.accepts(index) else { throw HAPSRTPError.replayDetected }

        let tagStart = bytes.count - HAPSRTPKeys.authenticationTagLength
        let receivedTag = Array(bytes[tagStart...])
        var authenticated = Array(bytes[0..<tagStart])
        HAPSRTP.appendBigEndian(roc, to: &authenticated)
        let expectedTag = HAPSRTP.authenticationTagBytes(key: [UInt8](keys.authenticationKey), message: authenticated)
        guard HAPSRTP.constantTimeEquals(expectedTag, receivedTag) else { throw HAPSRTPError.authenticationFailed }

        let ciphertext = Array(bytes[Self.rtpHeaderLength..<tagStart])
        let iv = HAPSRTP.makeIVBytes(salt: [UInt8](keys.salt), ssrc: ssrc, index: index)
        let keystream = try HAPSRTP.keystreamBytes(key: [UInt8](keys.encryptionKey), iv: iv, byteCount: ciphertext.count)
        let plaintext = HAPSRTP.xor(ciphertext, keystream)

        // Authenticated: update replay state and ROC/s_l (RFC 3711 section 3.3.1).
        receiverReplay.record(index)
        receiverSSRC = ssrc
        if !receiverInitialized {
            receiverInitialized = true
            receiverROC = 0
            receiverHighestSequence = sequence
        } else if roc == receiverROC &+ 1 {
            receiverROC = roc
            receiverHighestSequence = sequence
        } else if roc == receiverROC, sequence > receiverHighestSequence {
            receiverHighestSequence = sequence
        }
        // roc == receiverROC - 1 is a late packet from before a wrap: s_l and ROC stay unchanged.

        var output = Array(bytes[0..<Self.rtpHeaderLength])
        output.append(contentsOf: plaintext)
        return Data(output)
    }

    /// RFC 3711 Appendix A index estimation: choose `v` from {ROC-1, ROC, ROC+1} so that
    /// `v << 16 | sequence` is closest to `ROC << 16 | highest`.
    static func estimateROC(roc: UInt32, highest: UInt16, sequence: UInt16) -> UInt32 {
        if highest < 32_768 {
            if Int(sequence) - Int(highest) > 32_768 { return roc &- 1 }
            return roc
        } else {
            if Int(highest) - 32_768 > Int(sequence) { return roc &+ 1 }
            return roc
        }
    }

    // MARK: SRTCP

    /// Protects an RTCP packet as SRTCP (RFC 3711 section 3.4).
    ///
    /// The first eight bytes of the RTCP header stay in the clear. When `encrypt` is true the
    /// remaining bytes are encrypted with the SRTCP keys using the 31-bit SRTCP index as `i`.
    /// The E-bit/SRTCP index word and the 10-byte HMAC-SHA1 tag are appended; the tag
    /// authenticates the whole packet including the E-bit and index.
    ///
    /// - Parameters:
    ///   - rtcpPacket: A plain RTCP packet, at least 8 bytes long.
    ///   - encrypt: Whether to encrypt the RTCP payload (the E-bit).
    public mutating func protectRTCP(_ rtcpPacket: Data, encrypt: Bool = true) throws -> Data {
        let bytes = [UInt8](rtcpPacket)
        guard bytes.count >= 8, (bytes[0] >> 6) == 2 else { throw HAPSRTPError.malformedPacket }
        let ssrc = HAPSRTP.bigEndianUInt32(bytes, at: 4)
        if let srtcpSenderSSRC, srtcpSenderSSRC != ssrc { throw HAPSRTPError.unexpectedSSRC(ssrc) }

        let index = srtcpSenderIndex & 0x7FFF_FFFF
        let header = Array(bytes[0..<8])
        let body = Array(bytes[8...])
        let protectedBody: [UInt8]
        if encrypt {
            let iv = HAPSRTP.makeIVBytes(salt: [UInt8](keys.srtcpSalt), ssrc: ssrc, index: UInt64(index))
            let keystream = try HAPSRTP.keystreamBytes(key: [UInt8](keys.srtcpEncryptionKey), iv: iv, byteCount: body.count)
            protectedBody = HAPSRTP.xor(body, keystream)
        } else {
            protectedBody = body
        }

        var authenticated = header
        authenticated.append(contentsOf: protectedBody)
        HAPSRTP.appendBigEndian((encrypt ? 0x8000_0000 : 0) | index, to: &authenticated)
        let tag = HAPSRTP.authenticationTagBytes(key: [UInt8](keys.srtcpAuthenticationKey), message: authenticated)
        authenticated.append(contentsOf: tag)

        srtcpSenderSSRC = ssrc
        srtcpSenderIndex = (index &+ 1) & 0x7FFF_FFFF
        return Data(authenticated)
    }

    /// Verifies and decrypts an SRTCP packet, returning the plain RTCP packet.
    public mutating func unprotectRTCP(_ srtcpPacket: Data) throws -> Data {
        let bytes = [UInt8](srtcpPacket)
        guard bytes.count >= 8 + 4 + HAPSRTPKeys.authenticationTagLength, (bytes[0] >> 6) == 2 else {
            throw HAPSRTPError.malformedPacket
        }
        let tagStart = bytes.count - HAPSRTPKeys.authenticationTagLength
        let fieldStart = tagStart - 4
        let field = HAPSRTP.bigEndianUInt32(bytes, at: fieldStart)
        let encrypted = (field & 0x8000_0000) != 0
        let index = field & 0x7FFF_FFFF
        guard srtcpReplay.accepts(UInt64(index)) else { throw HAPSRTPError.replayDetected }

        let receivedTag = Array(bytes[tagStart...])
        let expectedTag = HAPSRTP.authenticationTagBytes(
            key: [UInt8](keys.srtcpAuthenticationKey),
            message: Array(bytes[0..<tagStart])
        )
        guard HAPSRTP.constantTimeEquals(expectedTag, receivedTag) else { throw HAPSRTPError.authenticationFailed }

        let ssrc = HAPSRTP.bigEndianUInt32(bytes, at: 4)
        if let srtcpReceiverSSRC, srtcpReceiverSSRC != ssrc { throw HAPSRTPError.unexpectedSSRC(ssrc) }
        let body = Array(bytes[8..<fieldStart])
        var plaintext = body
        if encrypted {
            let iv = HAPSRTP.makeIVBytes(salt: [UInt8](keys.srtcpSalt), ssrc: ssrc, index: UInt64(index))
            let keystream = try HAPSRTP.keystreamBytes(key: [UInt8](keys.srtcpEncryptionKey), iv: iv, byteCount: body.count)
            plaintext = HAPSRTP.xor(body, keystream)
        }

        srtcpReplay.record(UInt64(index))
        srtcpReceiverSSRC = ssrc
        var output = Array(bytes[0..<8])
        output.append(contentsOf: plaintext)
        return Data(output)
    }

    // MARK: Header validation

    /// Requires RTP version 2 with no padding, no extension and no CSRC list (12-byte header).
    private static func validateRTPHeader(_ bytes: [UInt8]) throws {
        guard bytes.count >= rtpHeaderLength else { throw HAPSRTPError.malformedPacket }
        guard (bytes[0] >> 6) == 2 else { throw HAPSRTPError.malformedPacket }
        guard (bytes[0] & 0x3F) == 0 else { throw HAPSRTPError.unsupportedRTPHeader }
    }
}
