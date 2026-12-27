import Foundation

/// HAP's SRP-6a variant, used by Pair Setup.
///
/// HAP uses the 3072-bit group of RFC 5054 with generator 5, SHA-512 as the hash, and the
/// non-standard key derivation function `x = SHA512(salt | SHA512(username | ":" | password))`.
/// Both ephemeral private keys (`a`, `b`) are 32 random bytes; all public values and the premaster
/// secret are transmitted/used as 384-byte big-endian integers.
///
/// The helper functions are split into the accessory side (`serverPublicKey`,
/// `serverPremasterSecret`) and the controller side (`clientPublicKey`, `clientPremasterSecret`)
/// so tests can act as a controller. The proof formulas are symmetric:
/// `M1 = H(H(N) xor H(g) | H(I) | s | A | B | K)`, `M2 = H(A | M1 | K)`.
public enum HAPSRP {
    public static let groupByteCount = 384
    public static let saltByteCount = 16
    public static let privateKeyByteCount = 32
    public static let publicKeyByteCount = 384
    public static let proofByteCount = 64
    public static let sessionKeyByteCount = 64
    public static let username = "Pair-Setup"

    /// RFC 5054 3072-bit group modulus (also listed in the HAP specification's SRP test vector).
    public static let modulusHex =
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74" +
        "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437" +
        "4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
        "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05" +
        "98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB" +
        "9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B" +
        "E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718" +
        "3995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D04507A33" +
        "A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7" +
        "ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864" +
        "D87602733EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E2" +
        "08E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF"

    public static let modulus: HAPBigUInt = HAPBigUInt(hex: modulusHex)!
    public static let generator = HAPBigUInt(5)

    /// Montgomery context for the SRP modulus, shared by all SRP operations.
    private static let montgomery: HAPMontgomery = HAPMontgomery(modulus: modulus)!

    /// k = SHA512(N | PAD(g)), interpreted as a big-endian integer.
    private static let multiplierK: HAPBigUInt = {
        let n = modulus.bigEndianBytes(paddedTo: groupByteCount)
        let g = generator.bigEndianBytes(paddedTo: groupByteCount)
        return HAPBigUInt(bigEndianBytes: HAPCrypto.sha512(n + g))
    }()

    /// H(N) xor H(g) over the 384-byte N and the one-byte g, used in the M1 proof.
    private static let hashedGroup: Data = {
        let hn = HAPCrypto.sha512(modulus.bigEndianBytes(paddedTo: groupByteCount))
        let hg = HAPCrypto.sha512(Data([0x05]))
        return Data(zip(hn, hg).map { $0 ^ $1 })
    }()

    /// True when `data` can be an SRP public key from a TLV (1...384 bytes).
    public static func isValidPublicKey(_ data: Data) -> Bool {
        !data.isEmpty && data.count <= groupByteCount
    }

    // MARK: - Verifier

    /// `x = SHA512(salt | SHA512(username | ":" | password))`.
    ///
    /// For HAP, `username` is `"Pair-Setup"` and `password` is the setup code formatted
    /// `XXX-XX-XXX` (dashes included).
    public static func computeX(salt: Data, username: String = HAPSRP.username, password: String) -> Data {
        let inner = HAPCrypto.sha512(Data((username + ":" + password).utf8))
        return HAPCrypto.sha512(salt + inner)
    }

    /// Computes the 384-byte SRP verifier `v = g^x mod N`.
    public static func computeVerifier(salt: Data, username: String = HAPSRP.username, password: String) -> Data {
        let x = computeX(salt: salt, username: username, password: password)
        let verifier = montgomery.power(generator, HAPBigUInt(bigEndianBytes: x))
        return verifier.bigEndianBytes(paddedTo: groupByteCount)
    }

    // MARK: - Public keys and scrambling parameter

    /// Accessory public key `B = (k*v + g^b) mod N` as 384 bytes.
    ///
    /// The caller must retry with a fresh `b` if the result is all zeros (probability 2^-3072).
    public static func serverPublicKey(verifier: Data, privateKey: Data) -> Data {
        let v = HAPBigUInt(bigEndianBytes: verifier)
        let b = HAPBigUInt(bigEndianBytes: privateKey)
        let gb = montgomery.power(generator, b)
        let kv = montgomery.multiply(multiplierK, v)
        let publicKey = montgomery.add(gb, kv)
        return publicKey.bigEndianBytes(paddedTo: groupByteCount)
    }

    /// Controller public key `A = g^a mod N` as 384 bytes.
    public static func clientPublicKey(privateKey: Data) -> Data {
        let a = HAPBigUInt(bigEndianBytes: privateKey)
        let publicKey = montgomery.power(generator, a)
        return publicKey.bigEndianBytes(paddedTo: groupByteCount)
    }

    /// `u = SHA512(PAD(A) | PAD(B))` (64 bytes), where both public keys are left-padded to 384 bytes.
    public static func scramblingParameter(A: Data, B: Data) -> Data {
        HAPCrypto.sha512(fixedWidth(A) + fixedWidth(B))
    }

    // MARK: - Premaster secret

    /// Accessory-side premaster secret `S = (A * v^u mod N)^b mod N` as 384 bytes.
    ///
    /// Returns `nil` when `A mod N == 0`, which RFC 5054 requires the accessory to reject.
    public static func serverPremasterSecret(A: Data, B: Data, privateKey: Data, verifier: Data) -> Data? {
        guard isValidPublicKey(A) else { return nil }
        let aValue = HAPBigUInt(bigEndianBytes: A)
        guard !aValue.remainder(dividingBy: modulus).isZero else { return nil }
        let vValue = HAPBigUInt(bigEndianBytes: verifier)
        let bValue = HAPBigUInt(bigEndianBytes: privateKey)
        let uValue = HAPBigUInt(bigEndianBytes: scramblingParameter(A: A, B: B))
        let vToU = montgomery.power(vValue, uValue)
        let base = montgomery.multiply(aValue, vToU)
        let secret = montgomery.power(base, bValue)
        return secret.bigEndianBytes(paddedTo: groupByteCount)
    }

    /// Controller-side premaster secret `S = (B - k*g^x)^(a + u*x) mod N` as 384 bytes.
    ///
    /// Returns `nil` when `B mod N == 0`.
    public static func clientPremasterSecret(A: Data, B: Data, privateKey: Data, x: Data) -> Data? {
        guard isValidPublicKey(A), isValidPublicKey(B) else { return nil }
        let bValue = HAPBigUInt(bigEndianBytes: B)
        let bMod = bValue.remainder(dividingBy: modulus)
        guard !bMod.isZero else { return nil }
        let xValue = HAPBigUInt(bigEndianBytes: x)
        let aValue = HAPBigUInt(bigEndianBytes: privateKey)
        let gToX = montgomery.power(generator, xValue)
        let kTimesGToX = montgomery.multiply(multiplierK, gToX)
        let base = montgomery.subtract(bMod, kTimesGToX)
        let uValue = HAPBigUInt(bigEndianBytes: scramblingParameter(A: A, B: B))
        // The exponent is a + u*x as a full integer (not reduced modulo anything).
        let exponent = aValue.adding(uValue.multiplied(by: xValue))
        let secret = montgomery.power(base, exponent)
        return secret.bigEndianBytes(paddedTo: groupByteCount)
    }

    // MARK: - Session key and proofs

    /// `K = SHA512(S)` where leading zero bytes of the 384-byte premaster secret are stripped first.
    public static func sessionKey(premasterSecret: Data) -> Data {
        HAPCrypto.sha512(minimalBytes(premasterSecret))
    }

    /// `M1 = SHA512((H(N) xor H(g)) | H(username) | salt | A | B | K)`.
    ///
    /// A and B are hashed without leading zero bytes; A and B in `proofM2` are padded to 384 bytes.
    public static func serverProofM1(A: Data, B: Data, salt: Data, sessionKey: Data, username: String = HAPSRP.username) -> Data {
        var transcript = Data()
        transcript.append(hashedGroup)
        transcript.append(HAPCrypto.sha512(Data(username.utf8)))
        transcript.append(salt)
        transcript.append(minimalBytes(A))
        transcript.append(minimalBytes(B))
        transcript.append(sessionKey)
        return HAPCrypto.sha512(transcript)
    }

    /// `M2 = SHA512(PAD(A) | M1 | K)` (64 bytes).
    public static func proofM2(A: Data, M1: Data, sessionKey: Data) -> Data {
        HAPCrypto.sha512(fixedWidth(A) + M1 + sessionKey)
    }

    // MARK: - Helpers

    /// Left-pads a big-endian integer to the SRP group width. Inputs longer than 384 bytes are
    /// truncated to their low 384 bytes by ``isValidPublicKey`` checks in callers.
    private static func fixedWidth(_ data: Data) -> Data {
        let bytes = minimalBytes(data)
        if bytes.count >= groupByteCount {
            return Data(bytes.suffix(groupByteCount))
        }
        return Data(repeating: 0, count: groupByteCount - bytes.count) + bytes
    }

    /// Strips leading zero bytes from a big-endian integer.
    private static func minimalBytes(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var start = 0
        while start < bytes.count, bytes[start] == 0 {
            start += 1
        }
        if start == 0 { return data }
        if start == bytes.count { return Data() }
        return Data(bytes[start...])
    }
}
