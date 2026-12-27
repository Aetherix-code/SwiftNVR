import Foundation

/// Session keys produced by a successful Pair Verify exchange.
///
/// Keys are named from the accessory's point of view: `controllerToAccessoryKey` decrypts
/// requests received from the controller, `accessoryToControllerKey` encrypts responses sent to it.
public struct HAPSessionKeys: Sendable, Equatable {
    /// HKDF-SHA512(sharedSecret, "Control-Salt", "Control-Write-Encryption-Key").
    public let controllerToAccessoryKey: Data
    /// HKDF-SHA512(sharedSecret, "Control-Salt", "Control-Read-Encryption-Key").
    public let accessoryToControllerKey: Data
    /// Pairing identifier of the verified controller.
    public let pairingIdentifier: String
    /// Whether the verified controller currently has admin permissions.
    public let isAdmin: Bool
    /// Pair Verify X25519 shared secret for this session (used to key HomeKit Data Stream).
    public let pairVerifySharedSecret: Data?

    public init(
        controllerToAccessoryKey: Data,
        accessoryToControllerKey: Data,
        pairingIdentifier: String,
        isAdmin: Bool,
        pairVerifySharedSecret: Data? = nil
    ) {
        self.controllerToAccessoryKey = controllerToAccessoryKey
        self.accessoryToControllerKey = accessoryToControllerKey
        self.pairingIdentifier = pairingIdentifier
        self.isAdmin = isAdmin
        self.pairVerifySharedSecret = pairVerifySharedSecret
    }
}

public enum HAPSessionError: Error, Equatable, Sendable {
    case invalidKeyLength
    /// A frame announced more than 1024 plaintext bytes.
    case invalidFrameLength(Int)
    /// AEAD authentication failed. The connection must be closed immediately.
    case authenticationFailed
}

/// Encrypted session framing ("session security") used after Pair Verify.
///
/// Every plaintext HTTP message is split into frames of at most 1024 bytes. Each frame is:
///
///     [2-byte little-endian plaintext length][ciphertext][16-byte Poly1305 tag]
///
/// The two-byte length is also the AEAD additional authenticated data. The 96-bit nonce is four
/// zero bytes followed by the 64-bit frame counter in little-endian order. Each direction has its
/// own key and counter; counters start at zero and increment once per frame.
///
/// A value of this type is not thread-safe; the server confines one cipher to each connection.
public struct HAPSessionCipher: Sendable {
    public static let maxFramePlaintextLength = 1024
    public static let tagLength = 16
    public static let lengthPrefixLength = 2

    private let readKey: Data
    private let writeKey: Data
    private var readCounter: UInt64 = 0
    private var writeCounter: UInt64 = 0
    private var inboundBuffer = Data()

    /// - Parameters:
    ///   - readKey: Key for frames received from the peer (accessory: controller-to-accessory key).
    ///   - writeKey: Key for frames sent to the peer (accessory: accessory-to-controller key).
    public init(readKey: Data, writeKey: Data) throws {
        guard readKey.count == 32, writeKey.count == 32 else {
            throw HAPSessionError.invalidKeyLength
        }
        self.readKey = readKey
        self.writeKey = writeKey
    }

    /// Creates an accessory-side cipher from verified session keys.
    public init(keys: HAPSessionKeys) throws {
        try self.init(readKey: keys.controllerToAccessoryKey, writeKey: keys.accessoryToControllerKey)
    }

    /// Number of frames sent so far (also the next write nonce counter).
    public var sentFrameCount: UInt64 { writeCounter }
    /// Number of frames received and authenticated so far.
    public var receivedFrameCount: UInt64 { readCounter }
    /// Bytes of an incomplete inbound frame currently buffered.
    public var bufferedInboundByteCount: Int { inboundBuffer.count }

    /// Total wire size of a frame carrying `plaintextLength` bytes (fragmented if necessary).
    public static func wireLength(forPlaintextLength plaintextLength: Int) -> Int {
        guard plaintextLength > 0 else { return 0 }
        let frames = (plaintextLength + maxFramePlaintextLength - 1) / maxFramePlaintextLength
        return plaintextLength + frames * (lengthPrefixLength + tagLength)
    }

    // MARK: - Outbound

    /// Encrypts one HTTP message into one or more frames, advancing the write counter per frame.
    public mutating func encryptMessage(_ plaintext: Data) throws -> Data {
        guard !plaintext.isEmpty else { return Data() }
        var output = Data()
        output.reserveCapacity(Self.wireLength(forPlaintextLength: plaintext.count))
        var offset = plaintext.startIndex
        let end = plaintext.endIndex
        while offset < end {
            let remaining = plaintext.distance(from: offset, to: end)
            let chunkLength = min(remaining, Self.maxFramePlaintextLength)
            let chunkEnd = plaintext.index(offset, offsetBy: chunkLength)
            let chunk = Data(plaintext[offset..<chunkEnd])

            let lengthBytes = [UInt8(chunkLength & 0xFF), UInt8((chunkLength >> 8) & 0xFF)]
            let aad = Data(lengthBytes)
            let nonce = HAPCrypto.frameNonce(counter: writeCounter)
            let sealed = try HAPCrypto.chacha20Poly1305Seal(key: writeKey, nonce: nonce, plaintext: chunk, aad: aad)
            output.append(aad)
            output.append(sealed)

            writeCounter &+= 1
            offset = chunkEnd
        }
        return output
    }

    // MARK: - Inbound

    /// Buffers raw bytes received from the network.
    public mutating func appendInbound(_ bytes: Data) {
        inboundBuffer.append(bytes)
    }

    /// Decrypts every complete frame currently buffered and returns the concatenated plaintext.
    ///
    /// Incomplete trailing frames stay buffered until more bytes arrive. On authentication
    /// failure this throws ``HAPSessionError/authenticationFailed`` without consuming the frame;
    /// the caller must close the connection.
    public mutating func decryptAvailableFrames() throws -> Data {
        var plaintext = Data()
        var consumed = 0
        let bytes = [UInt8](inboundBuffer)
        let total = bytes.count
        while total - consumed >= Self.lengthPrefixLength {
            let length = Int(bytes[consumed]) | (Int(bytes[consumed + 1]) << 8)
            guard length <= Self.maxFramePlaintextLength else {
                throw HAPSessionError.invalidFrameLength(length)
            }
            let frameLength = Self.lengthPrefixLength + length + Self.tagLength
            guard total - consumed >= frameLength else { break }

            let aad = Data(bytes[consumed..<(consumed + Self.lengthPrefixLength)])
            let ciphertextAndTag = Data(bytes[(consumed + Self.lengthPrefixLength)..<(consumed + frameLength)])
            let nonce = HAPCrypto.frameNonce(counter: readCounter)
            let opened: Data
            do {
                opened = try HAPCrypto.chacha20Poly1305Open(key: readKey, nonce: nonce, ciphertextAndTag: ciphertextAndTag, aad: aad)
            } catch {
                throw HAPSessionError.authenticationFailed
            }
            plaintext.append(opened)
            readCounter &+= 1
            consumed += frameLength
        }
        if consumed > 0 {
            inboundBuffer = consumed == total ? Data() : Data(bytes[consumed...])
        }
        return plaintext
    }
}
