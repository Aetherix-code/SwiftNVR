import CryptoKit
import Foundation
import Security

public enum HAPCryptoError: Error, Equatable, Sendable {
    /// A key or nonce did not have the length required by the algorithm.
    case invalidKeyLength
    case invalidNonceLength
    /// AEAD authentication failed (tampered ciphertext, wrong key, wrong AAD or nonce).
    case authenticationFailed
    /// X25519 key agreement failed (invalid or low-order public key).
    case keyAgreementFailed
    /// Ed25519 signing or verification failed.
    case signingFailed
    case invalidSignature
}

/// Cryptographic primitives used by HAP, implemented only with Apple's CryptoKit and Security
/// frameworks: HKDF-SHA512, ChaCha20-Poly1305, X25519, Ed25519 and SHA-512.
public enum HAPCrypto {
    // MARK: - Randomness and hashing

    /// Cryptographically secure random bytes.
    public static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if count > 0 {
            let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
            if status != errSecSuccess {
                // Practically unreachable; fall back to the system RNG rather than returning zeros.
                var generator = SystemRandomNumberGenerator()
                for index in 0..<count {
                    bytes[index] = UInt8.random(in: 0...255, using: &generator)
                }
            }
        }
        return Data(bytes)
    }

    /// Uniform random integer in `0..<upperBound` (rejection sampling over secure random bytes).
    public static func randomIndex(upperBound: Int) -> Int {
        precondition(upperBound > 0 && upperBound <= 256, "upperBound must be in 1...256")
        let limit = 256 - (256 % upperBound)
        while true {
            let byte = Int(randomBytes(1)[0])
            if byte < limit { return byte % upperBound }
        }
    }

    /// A string of `count` uniformly random decimal digits.
    public static func randomDecimalDigits(_ count: Int) -> String {
        var result = ""
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(Character(UnicodeScalar(48 + UInt8(randomIndex(upperBound: 10)))))
        }
        return result
    }

    /// SHA-512 digest.
    public static func sha512(_ data: Data) -> Data {
        var hasher = SHA512()
        hasher.update(data: data)
        return Data(hasher.finalize())
    }

    /// Constant-time comparison of two byte strings.
    public static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) {
            difference |= left ^ right
        }
        return difference == 0
    }

    // MARK: - HKDF-SHA512

    /// HKDF-SHA512 key derivation as used by HAP for Pair-Setup encryption keys, Pair-Verify
    /// encryption keys, and the session read/write keys.
    public static func hkdfSHA512(inputKey: Data, salt: Data, info: Data, outputByteCount: Int) -> Data {
        let key = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: inputKey),
            salt: Data(salt),
            info: Data(info),
            outputByteCount: outputByteCount
        )
        return key.withUnsafeBytes { Data($0) }
    }

    // MARK: - ChaCha20-Poly1305

    /// Encrypts with ChaCha20-Poly1305 and returns `ciphertext || 16-byte tag`.
    public static func chacha20Poly1305Seal(key: Data, nonce: Data, plaintext: Data, aad: Data = Data()) throws -> Data {
        guard key.count == 32 else { throw HAPCryptoError.invalidKeyLength }
        guard nonce.count == 12 else { throw HAPCryptoError.invalidNonceLength }
        let symmetricKey = SymmetricKey(data: key)
        let box: ChaChaPoly.SealedBox
        do {
            box = try ChaChaPoly.seal(
                plaintext,
                using: symmetricKey,
                nonce: try ChaChaPoly.Nonce(data: nonce),
                authenticating: aad
            )
        } catch {
            throw HAPCryptoError.authenticationFailed
        }
        return Data(box.ciphertext) + Data(box.tag)
    }

    /// Decrypts `ciphertext || 16-byte tag` with ChaCha20-Poly1305.
    public static func chacha20Poly1305Open(key: Data, nonce: Data, ciphertextAndTag: Data, aad: Data = Data()) throws -> Data {
        guard key.count == 32 else { throw HAPCryptoError.invalidKeyLength }
        guard nonce.count == 12 else { throw HAPCryptoError.invalidNonceLength }
        guard ciphertextAndTag.count >= 16 else { throw HAPCryptoError.authenticationFailed }
        let bytes = Data(ciphertextAndTag)
        let ciphertext = bytes.prefix(bytes.count - 16)
        let tag = bytes.suffix(16)
        let box = try ChaChaPoly.SealedBox(
            nonce: try ChaChaPoly.Nonce(data: nonce),
            ciphertext: ciphertext,
            tag: tag
        )
        do {
            return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw HAPCryptoError.authenticationFailed
        }
    }

    /// The 96-bit nonce used by HAP for pairing TLVs: four zero bytes followed by the eight-byte
    /// ASCII label (for example `PS-Msg05`, `PS-Msg06`, `PV-Msg02`, `PV-Msg03`).
    public static func pairingNonce(_ label: String) -> Data {
        let labelBytes = Data(label.utf8)
        precondition(labelBytes.count == 8, "HAP pairing nonce labels are exactly 8 ASCII bytes")
        return Data(repeating: 0, count: 4) + labelBytes
    }

    /// The 96-bit nonce for an encrypted session frame: four zero bytes followed by the 64-bit
    /// frame counter in little-endian byte order.
    public static func frameNonce(counter: UInt64) -> Data {
        var nonce = Data(repeating: 0, count: 4)
        var littleEndian = counter.littleEndian
        withUnsafeBytes(of: &littleEndian) { nonce.append(contentsOf: $0) }
        return nonce
    }

    // MARK: - X25519

    /// Generates an ephemeral X25519 key pair. Both keys are 32 raw bytes.
    public static func x25519GenerateKeyPair() -> (privateKey: Data, publicKey: Data) {
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        return (privateKey.rawRepresentation, privateKey.publicKey.rawRepresentation)
    }

    /// Derives the X25519 public key for a 32-byte private key.
    public static func x25519PublicKey(forPrivateKey privateKey: Data) -> Data? {
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey) else { return nil }
        return key.publicKey.rawRepresentation
    }

    /// X25519 Diffie-Hellman shared secret (32 bytes).
    public static func x25519SharedSecret(privateKey: Data, publicKey: Data) throws -> Data {
        guard privateKey.count == 32, publicKey.count == 32 else { throw HAPCryptoError.invalidKeyLength }
        let privateKeyObject: Curve25519.KeyAgreement.PrivateKey
        let publicKeyObject: Curve25519.KeyAgreement.PublicKey
        do {
            privateKeyObject = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
            publicKeyObject = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        } catch {
            throw HAPCryptoError.keyAgreementFailed
        }
        do {
            let secret = try privateKeyObject.sharedSecretFromKeyAgreement(with: publicKeyObject)
            return secret.withUnsafeBytes { Data($0) }
        } catch {
            throw HAPCryptoError.keyAgreementFailed
        }
    }

    // MARK: - Ed25519

    /// Derives the 32-byte Ed25519 public key for a 32-byte seed (the HAP long-term secret key).
    public static func ed25519PublicKey(forSeed seed: Data) -> Data? {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        return key.publicKey.rawRepresentation
    }

    /// Signs `message` with a 32-byte Ed25519 seed and returns the 64-byte signature.
    public static func ed25519Sign(message: Data, seed: Data) throws -> Data {
        guard seed.count == 32 else { throw HAPCryptoError.invalidKeyLength }
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        } catch {
            throw HAPCryptoError.signingFailed
        }
        do {
            return try key.signature(for: message)
        } catch {
            throw HAPCryptoError.signingFailed
        }
    }

    /// Verifies a 64-byte Ed25519 signature against a 32-byte public key.
    public static func ed25519Verify(signature: Data, message: Data, publicKey: Data) -> Bool {
        guard signature.count == 64, publicKey.count == 32 else { return false }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: message)
    }
}
