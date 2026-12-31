import CommonCrypto
import CryptoKit
import Foundation

// MARK: - Errors

/// Errors thrown while protecting or unprotecting SFrame media.
public enum HAPSFrameError: Error, Equatable, Sendable {
    /// A key, salt or nonce did not have the length the suite requires.
    case invalidKeyLength(Int)
    case invalidSaltLength(Int)
    case invalidNonceLength(Int)
    /// The cipher suite is not one of the implemented AES-CTR/HMAC suites.
    case unsupportedSuite(UInt8)
    /// The frame header was missing or truncated.
    case malformedHeader
    /// The authentication tag did not verify.
    case authenticationFailed
    /// The frame was too short to carry a tag.
    case truncatedTag
    /// The counter was already received or outside the replay window.
    case replayDetected
    /// No receive key is installed for the frame's KID.
    case unknownKID(UInt64)
    /// Too many receive keys would be held at once.
    case tooManyKeys
    /// The send counter reached `UInt64.max`; re-key instead of reusing a nonce.
    case counterExhausted
    /// CommonCrypto's AES-ECB operation failed.
    case cryptoFailure
    /// A payload budget was smaller than the descriptor byte.
    case invalidPayloadBudget(Int)
}

// MARK: - Suites

/// SFrame cipher suites built on AES-CTR + HMAC (RFC 9605 section 4.5.1),
/// as used by HomeKit WebRTC: suite 6 (video, 80-bit tag) and suite 8
/// (audio, 32-bit tag) are AES-256-CTR + HMAC-SHA512; suites 1-3 are the
/// RFC 9605 AES-128-CTR + HMAC-SHA256 suites kept for the Appendix C
/// test vectors.
public enum HAPSFrameSuite: UInt8, Sendable, Equatable, CaseIterable {
    case aes128CTRHMACH25680 = 1
    case aes128CTRHMACH25664 = 2
    case aes128CTRHMACH25632 = 3
    case homekitVideo = 6
    case homekitAudio = 8

    public struct Params: Sendable, Equatable {
        public let hashName: String
        public let encKeyLength: Int
        public let keyLength: Int
        public let tagLength: Int
    }

    public var params: Params {
        switch self {
        case .aes128CTRHMACH25680: return Params(hashName: "sha256", encKeyLength: 16, keyLength: 48, tagLength: 10)
        case .aes128CTRHMACH25664: return Params(hashName: "sha256", encKeyLength: 16, keyLength: 48, tagLength: 8)
        case .aes128CTRHMACH25632: return Params(hashName: "sha256", encKeyLength: 16, keyLength: 48, tagLength: 4)
        case .homekitVideo: return Params(hashName: "sha512", encKeyLength: 32, keyLength: 96, tagLength: 10)
        case .homekitAudio: return Params(hashName: "sha512", encKeyLength: 32, keyLength: 96, tagLength: 4)
        }
    }

    public var isSHA512: Bool { params.hashName == "sha512" }
}

// MARK: - Keys

/// The `sframe_key` and `sframe_salt` of one KID (RFC 9605 section 4.4.2).
public struct HAPSFrameKeys: Sendable, Equatable {
    public var key: Data
    public var salt: Data

    public init(key: Data, salt: Data) {
        self.key = key
        self.salt = salt
    }
}

// MARK: - SFrame

/// SFrame end-to-end media encryption (RFC 9605) for HomeKit WebRTC streams.
///
/// HomeKit derives each RTP stream's base key from the 32-byte HAP key with
/// the stream SSRC as HKDF salt, then derives per-KID key/salt pairs with
/// the RFC 9605 section 4.5.1 construction. A whole frame is protected at
/// once and split into RTP payloads carrying a one-byte descriptor
/// (`0x80` first, `0x40` last). AES-CTR is built on CommonCrypto AES-ECB
/// block encryption with a manual counter; HMAC uses CryptoKit.
public enum HAPSFrame {
    /// Length of a HomeKit SFrame key (32 bytes).
    public static let homekitKeyLength = 32
    /// HKDF info for per-stream base-key derivation.
    public static let streamKeyInfo = "SFrame 1.0 RTP Stream"
    /// SFrame nonce length.
    public static let nonceLength = 12
    /// Descriptor byte marking the first payload of a protected frame.
    public static let descriptorStart: UInt8 = 0x80
    /// Descriptor byte marking the last payload of a protected frame.
    public static let descriptorEnd: UInt8 = 0x40
    /// Default RTP payload budget for a protected frame chunk.
    public static let defaultMaxPayload = 1200
    /// Receiver replay window, in frames.
    public static let replayWindow = 64
    /// Maximum size of a reassembled protected frame.
    public static let maxFrame = 64 * 1024
    /// Maximum receive keys held at once.
    public static let maxReceiveKeys = 16
    /// Maximum receive streams tracked at once.
    public static let maxReceiveStreams = 16

    // MARK: Key derivation

    /// Derives the SFrame key and salt for a base key and KID (RFC 9605
    /// section 4.4.2 / 4.5.1): HKDF over the label
    /// `"SFrame 1.0 Secret key "` / `"SFrame 1.0 Secret salt "` followed by
    /// the KID as big-endian u64 and the suite as big-endian u16.
    public static func deriveKeySalt(baseKey: Data, kid: UInt64, suite: HAPSFrameSuite) throws -> HAPSFrameKeys {
        let params = suite.params
        var suffix = Data()
        var kidBE = kid.bigEndian
        var suiteBE = UInt16(suite.rawValue).bigEndian
        withUnsafeBytes(of: &kidBE) { suffix.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBE) { suffix.append(contentsOf: $0) }

        func derive(label: String, length: Int) -> Data {
            // RFC 5869: a missing salt is HashLen zero bytes.
            if suite.isSHA512 {
                let key = HKDF<SHA512>.deriveKey(
                    inputKeyMaterial: SymmetricKey(data: baseKey),
                    salt: Data(count: 64),
                    info: Data(label.utf8) + suffix,
                    outputByteCount: length
                )
                return key.withUnsafeBytes { Data($0) }
            }
            let key = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: baseKey),
                salt: Data(count: 32),
                info: Data(label.utf8) + suffix,
                outputByteCount: length
            )
            return key.withUnsafeBytes { Data($0) }
        }

        return HAPSFrameKeys(
            key: derive(label: "SFrame 1.0 Secret key ", length: params.keyLength),
            salt: derive(label: "SFrame 1.0 Secret salt ", length: nonceLength)
        )
    }

    /// Derives the per-RTP-stream base key from a 32-byte HomeKit key:
    /// HKDF-SHA512, salt = SSRC (big-endian u32), info = `SFrame 1.0 RTP Stream`,
    /// 64-byte output.
    public static func deriveStreamBaseKey(key: Data, ssrc: UInt32) throws -> Data {
        guard key.count == homekitKeyLength else { throw HAPSFrameError.invalidKeyLength(key.count) }
        var ssrcBE = ssrc.bigEndian
        let salt = withUnsafeBytes(of: &ssrcBE) { Data($0) }
        let derived = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key),
            salt: salt,
            info: Data(streamKeyInfo.utf8),
            outputByteCount: 64
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Derives the SFrame key and salt of one RTP stream.
    public static func deriveStreamKeys(key: Data, kid: UInt64, ssrc: UInt32, suite: HAPSFrameSuite) throws -> HAPSFrameKeys {
        try deriveKeySalt(baseKey: deriveStreamBaseKey(key: key, ssrc: ssrc), kid: kid, suite: suite)
    }

    // MARK: Header

    /// Encodes an SFrame header (RFC 9605 section 4.3): one config byte with
    /// the KID in the high nibble and the counter in the low nibble, each
    /// inline when `<= 7`, otherwise extended with a big-endian value.
    public static func encodeHeader(kid: UInt64, counter: UInt64) -> Data {
        var config: UInt8 = 0
        var fields: [UInt8] = []
        for (value, isKID) in [(kid, true), (counter, false)] {
            if value <= 7 {
                config |= UInt8(value) << (isKID ? 4 : 0)
            } else {
                let length = (value.bitWidth - value.leadingZeroBitCount + 7) / 8
                config |= UInt8(8 | (length - 1)) << (isKID ? 4 : 0)
                var shifted = value.bigEndian
                fields.append(contentsOf: withUnsafeBytes(of: &shifted) { Array($0).suffix(length) })
            }
        }
        return Data([config] + fields)
    }

    /// Decodes an SFrame header, returning `(kid, counter, headerLength)`.
    public static func decodeHeader(_ frame: Data) throws -> (kid: UInt64, counter: UInt64, headerLength: Int) {
        let bytes = [UInt8](frame)
        guard let first = bytes.first else { throw HAPSFrameError.malformedHeader }
        var offset = 1
        var values: [UInt64] = []
        for nibble in [first >> 4, first & 0x0F] {
            if (nibble & 8) == 0 {
                values.append(UInt64(nibble))
            } else {
                let length = Int(nibble & 7) + 1
                guard offset + length <= bytes.count else { throw HAPSFrameError.malformedHeader }
                var value: UInt64 = 0
                for byte in bytes[offset..<(offset + length)] {
                    value = (value << 8) | UInt64(byte)
                }
                values.append(value)
                offset += length
            }
        }
        return (values[0], values[1], offset)
    }

    // MARK: AEAD (RFC 9605 section 4.5.1)

    /// AES-CTR + HMAC AEAD encryption.
    public static func aeadEncrypt(suite: HAPSFrameSuite, key: Data, nonce: Data, aad: Data, plaintext: Data) throws -> Data {
        let params = suite.params
        guard key.count == params.keyLength else { throw HAPSFrameError.invalidKeyLength(key.count) }
        guard nonce.count == nonceLength else { throw HAPSFrameError.invalidNonceLength(nonce.count) }
        let encKey = Data(key.prefix(params.encKeyLength))
        let authKey = Data(key.dropFirst(params.encKeyLength))
        let ciphertext = try aesCTR(key: encKey, nonce: nonce, data: plaintext)
        let authenticationTag = try tag(suite: suite, authKey: authKey, nonce: nonce, aad: aad, ciphertext: ciphertext)
        return ciphertext + authenticationTag
    }

    /// AES-CTR + HMAC AEAD decryption; verifies the tag before decrypting.
    public static func aeadDecrypt(suite: HAPSFrameSuite, key: Data, nonce: Data, aad: Data, ciphertextAndTag: Data) throws -> Data {
        let params = suite.params
        guard key.count == params.keyLength else { throw HAPSFrameError.invalidKeyLength(key.count) }
        guard nonce.count == nonceLength else { throw HAPSFrameError.invalidNonceLength(nonce.count) }
        guard ciphertextAndTag.count >= params.tagLength else { throw HAPSFrameError.truncatedTag }
        let ciphertext = Data(ciphertextAndTag.prefix(ciphertextAndTag.count - params.tagLength))
        let receivedTag = Data(ciphertextAndTag.suffix(params.tagLength))
        let encKey = Data(key.prefix(params.encKeyLength))
        let authKey = Data(key.dropFirst(params.encKeyLength))
        let expectedTag = try tag(suite: suite, authKey: authKey, nonce: nonce, aad: aad, ciphertext: ciphertext)
        guard constantTimeEquals(expectedTag, receivedTag) else { throw HAPSFrameError.authenticationFailed }
        return try aesCTR(key: encKey, nonce: nonce, data: ciphertext)
    }

    /// Protects one frame into `header || ciphertext || tag`.
    public static func protect(keys: HAPSFrameKeys, suite: HAPSFrameSuite, kid: UInt64, counter: UInt64, plaintext: Data, metadata: Data = Data()) throws -> Data {
        let header = encodeHeader(kid: kid, counter: counter)
        let sealed = try aeadEncrypt(
            suite: suite,
            key: keys.key,
            nonce: nonce(salt: keys.salt, counter: counter),
            aad: header + metadata,
            plaintext: plaintext
        )
        return header + sealed
    }

    /// Unprotects one SFrame ciphertext, returning the plaintext.
    public static func unprotect(keys: HAPSFrameKeys, suite: HAPSFrameSuite, frame: Data, metadata: Data = Data()) throws -> Data {
        let decoded = try decodeHeader(frame)
        guard frame.count >= decoded.headerLength else { throw HAPSFrameError.malformedHeader }
        return try aeadDecrypt(
            suite: suite,
            key: keys.key,
            nonce: nonce(salt: keys.salt, counter: decoded.counter),
            aad: Data(frame.prefix(decoded.headerLength)) + metadata,
            ciphertextAndTag: Data(frame.dropFirst(decoded.headerLength))
        )
    }

    /// The 12-byte AEAD nonce: the salt (as a 96-bit big-endian integer)
    /// XORed with the counter.
    public static func nonce(salt: Data, counter: UInt64) throws -> Data {
        guard salt.count == nonceLength else { throw HAPSFrameError.invalidSaltLength(salt.count) }
        var bytes = [UInt8](salt)
        var counterBE = counter.bigEndian
        let counterBytes = withUnsafeBytes(of: &counterBE) { Array($0) }
        for index in 0..<8 {
            bytes[nonceLength - 8 + index] ^= counterBytes[index]
        }
        return Data(bytes)
    }

    // MARK: Packetization

    /// Splits a protected frame into RTP payloads, each prefixed with a
    /// descriptor byte (`0x80` first, `0x40` last, both on a single payload).
    public static func packetize(frame: Data, maxPayload: Int = defaultMaxPayload) throws -> [Data] {
        guard maxPayload >= 2 else { throw HAPSFrameError.invalidPayloadBudget(maxPayload) }
        let chunk = maxPayload - 1
        let bytes = [UInt8](frame)
        var payloads: [Data] = []
        var offset = 0
        while offset < max(bytes.count, 1) {
            var descriptor: UInt8 = 0
            if offset == 0 { descriptor |= descriptorStart }
            if offset + chunk >= bytes.count { descriptor |= descriptorEnd }
            let end = min(offset + chunk, bytes.count)
            payloads.append(Data([descriptor]) + Data(bytes[offset..<end]))
            offset = end
        }
        return payloads
    }

    // MARK: Internals

    private static func tag(suite: HAPSFrameSuite, authKey: Data, nonce: Data, aad: Data, ciphertext: Data) throws -> Data {
        let params = suite.params
        var lengths = Data()
        for length in [aad.count, ciphertext.count, params.tagLength] {
            var value = UInt64(length).bigEndian
            lengths.append(contentsOf: withUnsafeBytes(of: &value) { Array($0) })
        }
        let message = lengths + nonce + aad + ciphertext
        if suite.isSHA512 {
            let mac = HMAC<SHA512>.authenticationCode(for: message, using: SymmetricKey(data: authKey))
            return Data(mac.prefix(params.tagLength))
        }
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: authKey))
        return Data(mac.prefix(params.tagLength))
    }

    /// AES-CTR: the counter block is the 12-byte nonce followed by four zero
    /// bytes, incremented as a 128-bit big-endian integer per block.
    private static func aesCTR(key: Data, nonce: Data, data: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256 else {
            throw HAPSFrameError.invalidKeyLength(key.count)
        }
        guard nonce.count == nonceLength else { throw HAPSFrameError.invalidNonceLength(nonce.count) }
        guard !data.isEmpty else { return Data() }
        var counter = [UInt8](nonce) + [UInt8](repeating: 0, count: 4)
        var blocks: [UInt8] = []
        let blockCount = (data.count + 15) / 16
        blocks.reserveCapacity(blockCount * 16)
        for _ in 0..<blockCount {
            blocks.append(contentsOf: counter)
            increment128(&counter)
        }
        let keystream = try aesECBEncrypt(key: [UInt8](key), input: blocks)
        return Data(zip([UInt8](data), keystream).map { $0 ^ $1 })
    }

    private static func increment128(_ counter: inout [UInt8]) {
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

    /// One-shot AES-ECB encryption (no padding). `input.count` must be a
    /// multiple of 16; key must be 16 or 32 bytes.
    private static func aesECBEncrypt(key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        guard key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256,
              !input.isEmpty, input.count % kCCBlockSizeAES128 == 0 else {
            throw HAPSFrameError.cryptoFailure
        }
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = key.withUnsafeBytes { keyPointer in
            input.withUnsafeBytes { inputPointer in
                output.withUnsafeMutableBytes { outputPointer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyPointer.baseAddress,
                        key.count,
                        nil,
                        inputPointer.baseAddress,
                        input.count,
                        outputPointer.baseAddress,
                        input.count,
                        &moved
                    )
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess), moved == input.count else { throw HAPSFrameError.cryptoFailure }
        return output
    }

    private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) { difference |= left ^ right }
        return difference == 0
    }
}

// MARK: - Sender

/// Protects the frames of one outgoing RTP stream. The counter starts at
/// zero and increments per frame; reaching `UInt64.max` throws instead of
/// reusing a nonce with the same key.
public struct HAPSFrameSender: Sendable {
    public let key: Data
    public let kid: UInt64
    public let ssrc: UInt32
    public let suite: HAPSFrameSuite
    public private(set) var counter: UInt64

    private let keys: HAPSFrameKeys

    public init(key: Data, kid: UInt64, ssrc: UInt32, suite: HAPSFrameSuite) throws {
        self.keys = try HAPSFrame.deriveStreamKeys(key: key, kid: kid, ssrc: ssrc, suite: suite)
        self.key = key
        self.kid = kid
        self.ssrc = ssrc
        self.suite = suite
        self.counter = 0
    }

    /// Protects the next frame.
    public mutating func protect(_ plaintext: Data) throws -> Data {
        guard counter != UInt64.max else { throw HAPSFrameError.counterExhausted }
        let frame = try HAPSFrame.protect(
            keys: keys, suite: suite, kid: kid, counter: counter, plaintext: plaintext
        )
        counter &+= 1
        return frame
    }
}

// MARK: - Receiver

/// Unprotects incoming frames with the controller's receive keys. State is
/// kept per `(kid, ssrc)` with a 64-frame replay window, so an already
/// accepted or too-old frame is rejected. At most `maxReceiveKeys` keys
/// and `maxReceiveStreams` streams are held; the least recently used stream
/// is forgotten first.
public struct HAPSFrameReceiver: Sendable {
    public let suite: HAPSFrameSuite
    private var keysByKID: [UInt64: Data] = [:]
    private struct StreamState: Sendable {
        var key: Data
        var keys: HAPSFrameKeys
        var highest: UInt64?
        var received: UInt64 = 0
    }
    private var streams: [UInt64: StreamState] = [:] // key: kid << 32 | ssrc
    private var streamOrder: [UInt64] = [] // least recently used first

    public init(suite: HAPSFrameSuite = .homekitAudio) {
        self.suite = suite
    }

    public var hasKeys: Bool { !keysByKID.isEmpty }
    public var keyCount: Int { keysByKID.count }

    /// Removes then adds receive keys. Everything is validated first; on an
    /// error no key changes.
    public mutating func updateKeys(add: [(key: Data, kid: UInt64)], remove: [UInt64]) throws {
        for entry in add {
            guard entry.key.count == HAPSFrame.homekitKeyLength else {
                throw HAPSFrameError.invalidKeyLength(entry.key.count)
            }
        }
        let kept = Set(keysByKID.keys).subtracting(remove)
        let newKIDs = Set(add.map(\.kid))
        guard kept.union(newKIDs).count <= HAPSFrame.maxReceiveKeys else {
            throw HAPSFrameError.tooManyKeys
        }
        for kid in remove { keysByKID.removeValue(forKey: kid) }
        streams = streams.filter { !remove.contains(($0.key >> 32)) }
        streamOrder.removeAll { remove.contains(($0 >> 32)) }
        for entry in add { keysByKID[entry.kid] = entry.key }
    }

    public mutating func clear() {
        keysByKID.removeAll()
        streams.removeAll()
        streamOrder.removeAll()
    }

    /// Authenticate and decrypt one frame of the given RTP stream.
    public mutating func unprotect(_ frame: Data, ssrc: UInt32) throws -> Data {
        let decoded = try HAPSFrame.decodeHeader(frame)
        guard let key = keysByKID[decoded.kid] else { throw HAPSFrameError.unknownKID(decoded.kid) }
        let streamKey = (UInt64(decoded.kid) << 32) | UInt64(ssrc)
        var stream: StreamState
        if let existing = streams[streamKey], existing.key == key {
            stream = existing
        } else {
            stream = StreamState(
                key: key,
                keys: try HAPSFrame.deriveStreamKeys(key: key, kid: decoded.kid, ssrc: ssrc, suite: suite),
                highest: nil,
                received: 0
            )
        }
        if let highest = stream.highest {
            let age = Int64(bitPattern: highest) - Int64(bitPattern: decoded.counter)
            if age >= HAPSFrame.replayWindow || (age >= 0 && (stream.received & (UInt64(1) << UInt64(age))) != 0) {
                throw HAPSFrameError.replayDetected
            }
        }
        let plaintext = try HAPSFrame.unprotect(keys: stream.keys, suite: suite, frame: frame)
        if let highest = stream.highest, decoded.counter > highest {
            let shift = decoded.counter - highest
            stream.received = shift >= HAPSFrame.replayWindow ? 1 : ((stream.received << shift) | 1) & UInt64.max
            stream.highest = decoded.counter
        } else if let highest = stream.highest {
            stream.received |= UInt64(1) << UInt64(highest - decoded.counter)
        } else {
            stream.highest = decoded.counter
            stream.received = 1
        }
        streams[streamKey] = stream
        streamOrder.removeAll { $0 == streamKey }
        streamOrder.append(streamKey)
        while streamOrder.count > HAPSFrame.maxReceiveStreams {
            let evicted = streamOrder.removeFirst()
            streams.removeValue(forKey: evicted)
        }
        return plaintext
    }
}

// MARK: - Depacketizer

/// Reassembles protected frames from descriptor-prefixed RTP payloads.
/// A frame over `maxFrame` bytes is dropped.
public struct HAPSFrameDepacketizer: Sendable {
    public let maxFrame: Int
    private var parts: [Data] = []
    private var size = 0
    private var lastSequence: UInt16?

    public init(maxFrame: Int = HAPSFrame.maxFrame) {
        self.maxFrame = maxFrame
    }

    /// Adds one RTP payload; returns the reassembled frame once its last
    /// part arrived.
    public mutating func push(sequence: UInt16, payload: Data) -> Data? {
        let inOrder = lastSequence.map { sequence == $0 &+ 1 } ?? false
        lastSequence = sequence
        guard let first = payload.first else {
            parts = []
            size = 0
            return nil
        }
        if (first & HAPSFrame.descriptorStart) != 0 {
            parts = []
            size = 0
        } else if parts.isEmpty || !inOrder {
            parts = []
            size = 0
            return nil
        }
        size += payload.count - 1
        if size > maxFrame {
            parts = []
            size = 0
            return nil
        }
        parts.append(Data(payload.dropFirst()))
        if (first & HAPSFrame.descriptorEnd) == 0 { return nil }
        let frame = parts.reduce(into: Data(), { $0.append($1) })
        parts = []
        size = 0
        return frame
    }
}
