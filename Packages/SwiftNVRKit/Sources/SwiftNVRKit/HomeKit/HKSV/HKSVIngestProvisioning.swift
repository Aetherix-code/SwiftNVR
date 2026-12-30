import CommonCrypto
import CryptoKit
import Foundation
import Security

// CMAF ingest certificate provisioning for the HKSV 17.99 model: an EC P-256
// key pair, a PKCS#10 CSR, a nonce proof, `SecIdentity` assembly for mTLS
// ingest, and the credentials-store seam. Apple frameworks only: no OpenSSL
// subprocess, no third-party crypto, and no keychain items. The private key
// never leaves the process as raw bytes: the live handle is a `SecKey`, and
// the persisted form is SEC1 DER (see `HKSVIngestKeyMaterial`).
//
// Deviations from the first draft of the plan, found against the macOS 27 SDK:
// - `SecKeyGeneratePair` is deprecated and always writes to the keychain on
//   macOS. Generation uses `SecKeyCreateRandomKey` with
//   `kSecAttrIsPermanent == false` plus `SecKeyCopyPublicKey` instead.
// - `SecKeyCopyExternalRepresentation` for an EC key returns the ANSI X9.63
//   form (`04 || X || Y`, and `04 || X || Y || K` for the private key), not
//   SEC1/SPKI DER. The persisted blobs are converted to SEC1 / SPKI DER here,
//   and parsed back to X9.63 on import because `SecKeyCreateWithData` only
//   accepts X9.63 for EC keys. There is no `kSecAttrKeyTypeECSECPrime256v1`;
//   the curve is selected with `kSecAttrKeyTypeECSECPrimeRandom` + 256 bits.
// - `SecIdentityCreateWithCertificate` looks the private key up in a keychain.
//   With an in-memory key, `SecIdentityCreate` is used instead.

public enum HKSVIngestError: Error, Equatable, Sendable {
    case keyGenerationFailed
    case keyExportFailed
    case invalidKeyData
    case keyMismatch
    case invalidDER(String)
    case invalidCertificate
    case identityCreationFailed
    case signingFailed
    case emptyCommonName
    case emptyNonce
    case noStoredCredentials
}

// MARK: - Minimal DER writer

/// DER (X.690) writer covering the tags needed for SEC1, SPKI and PKCS#10:
/// SEQUENCE, SET, INTEGER, OCTET STRING, BIT STRING, OID, UTF8String,
/// PrintableString, BOOLEAN, NULL, and primitive/constructed context tags
/// [0] and [1].
internal enum HKSVDer {
    static func length(_ count: Int) -> Data {
        precondition(count >= 0, "DER length must be non-negative")
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xff), at: 0)
            value >>= 8
        }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    static func tlv(tag: UInt8, content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    static func sequence(_ children: [Data]) -> Data {
        tlv(tag: 0x30, content: children.reduce(into: Data()) { $0 += $1 })
    }

    static func set(_ children: [Data]) -> Data {
        tlv(tag: 0x31, content: children.reduce(into: Data()) { $0 += $1 })
    }

    /// INTEGER from minimal big-endian magnitude bytes (unsigned); a leading
    /// 0x00 is added when the high bit would otherwise read as negative.
    static func integer(_ magnitude: [UInt8]) -> Data {
        var bytes = magnitude
        while bytes.count > 1, bytes[0] == 0, bytes[1] & 0x80 == 0 {
            bytes.removeFirst()
        }
        if bytes.first.map({ $0 & 0x80 }) == 0x80 {
            bytes.insert(0, at: 0)
        }
        return tlv(tag: 0x02, content: Data(bytes))
    }

    static func integer(_ value: Int) -> Data {
        precondition(value >= 0, "DER integer helper only supports non-negative values")
        guard value > 0 else { return integer([0]) }
        var bytes: [UInt8] = []
        var remaining = value
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xff), at: 0)
            remaining >>= 8
        }
        return integer(bytes)
    }

    static func octetString(_ data: Data) -> Data {
        tlv(tag: 0x04, content: data)
    }

    static func bitString(_ data: Data, unusedBits: UInt8 = 0) -> Data {
        precondition((0...7).contains(unusedBits), "BIT STRING unusedBits must be 0...7")
        return tlv(tag: 0x03, content: Data([unusedBits]) + data)
    }

    /// Content bytes of an OID (without the tag and length), shared by the
    /// OID encoding and the SEC1 [0] implicit parameters encoding.
    static func oidContentBytes(_ arcs: [Int]) throws -> Data {
        guard arcs.count >= 2, (0...2).contains(arcs[0]) else {
            throw HKSVIngestError.invalidDER("OID must have at least two arcs, first arc 0...2")
        }
        guard arcs[1] >= 0, arcs[0] >= 2 || arcs[1] <= 39 else {
            throw HKSVIngestError.invalidDER("OID second arc out of range for first arc \(arcs[0])")
        }
        guard arcs.allSatisfy({ $0 >= 0 }) else {
            throw HKSVIngestError.invalidDER("OID arcs must be non-negative")
        }
        var bytes: [UInt8] = []
        appendBase128(arcs[0] * 40 + arcs[1], to: &bytes)
        for arc in arcs.dropFirst(2) {
            appendBase128(arc, to: &bytes)
        }
        return Data(bytes)
    }

    static func oid(_ arcs: [Int]) throws -> Data {
        tlv(tag: 0x06, content: try oidContentBytes(arcs))
    }

    static func utf8String(_ string: String) -> Data {
        tlv(tag: 0x0c, content: Data(string.utf8))
    }

    static func printableString(_ string: String) throws -> Data {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'()+, -./:=?")
        guard string.allSatisfy({ allowed.contains($0) }) else {
            throw HKSVIngestError.invalidDER("string is not representable as PrintableString")
        }
        return tlv(tag: 0x13, content: Data(string.utf8))
    }

    static func boolean(_ value: Bool) -> Data {
        tlv(tag: 0x01, content: Data([value ? 0xff : 0x00]))
    }

    static func null() -> Data {
        tlv(tag: 0x05, content: Data())
    }

    /// Primitive context-specific tag [n] (0x80 | n); the tag is replaced by
    /// the context tag, i.e. implicit tagging.
    static func contextPrimitive(tagNumber: Int, content: Data) -> Data {
        precondition((0...30).contains(tagNumber), "context tag must be 0...30 for single-byte tags")
        return tlv(tag: UInt8(0x80 | tagNumber), content: content)
    }

    /// Constructed context-specific tag [n] (0xa0 | n); implicit tagging of a
    /// constructed type such as the PKCS#10 attributes [0].
    static func contextConstructed(tagNumber: Int, content: Data) -> Data {
        precondition((0...30).contains(tagNumber), "context tag must be 0...30 for single-byte tags")
        return tlv(tag: UInt8(0xa0 | tagNumber), content: content)
    }

    /// AlgorithmIdentifier with NULL parameters, as required for
    /// ecdsa-with-SHA256 (RFC 5480) and the EC public key algorithm.
    static func algorithmIdentifier(oid arcs: [Int], parameters: Data? = nil) throws -> Data {
        sequence([try oid(arcs), parameters ?? null()])
    }

    private static func appendBase128(_ value: Int, to bytes: inout [UInt8]) {
        var stack: [UInt8] = []
        var remaining = value
        if remaining == 0 {
            stack = [0]
        } else {
            while remaining > 0 {
                stack.insert(UInt8(remaining & 0x7f), at: 0)
                remaining >>= 7
            }
            for index in 0..<(stack.count - 1) {
                stack[index] |= 0x80
            }
        }
        bytes += stack
    }
}

// MARK: - Minimal DER reader

internal enum HKSVDerParseError: Error, CustomStringConvertible {
    case truncated
    case indefiniteLength
    case invalidLength
    case invalidTag
    case trailingBytes
    case invalidOID
    case invalidValue(String)

    var description: String {
        switch self {
        case .truncated: return "DER data truncated"
        case .indefiniteLength: return "DER indefinite length is not allowed"
        case .invalidLength: return "DER length is invalid"
        case .invalidTag: return "DER tag is invalid"
        case .trailingBytes: return "trailing bytes after DER value"
        case .invalidOID: return "OID content is invalid"
        case .invalidValue(let message): return message
        }
    }
}

/// One parsed DER TLV. Constructed values have their children parsed
/// eagerly; `raw` holds the complete TLV (header plus content) so a subtree
/// such as a TBSCertificateRequest can be re-signed byte-for-byte.
internal struct HKSVDerNode: Sendable {
    /// 0 universal, 1 application, 2 context-specific, 3 private.
    var tagClass: Int
    var isConstructed: Bool
    var tagNumber: Int
    /// Raw content bytes (for constructed values: the concatenated children).
    var content: Data
    var children: [HKSVDerNode]
    var raw: Data

    static func parse(_ data: Data) throws -> HKSVDerNode {
        // Work on a plain byte array: `content` slices of a parent node have
        // a non-zero `startIndex`, so 0-based `Int` subscripts into them
        // would trap. The array is always indexed from 0.
        let bytes = [UInt8](data)
        var offset = 0
        let node = try parseOne(bytes, &offset)
        guard offset == bytes.count else { throw HKSVDerParseError.trailingBytes }
        return node
    }

    private static func parseOne(_ data: [UInt8], _ offset: inout Int) throws -> HKSVDerNode {
        let start = offset
        guard offset < data.count else { throw HKSVDerParseError.truncated }
        let firstByte = data[offset]
        offset += 1
        let tagClass = Int(firstByte >> 6)
        let isConstructed = firstByte & 0x20 != 0
        var tagNumber = Int(firstByte & 0x1f)
        if tagNumber == 31 {
            tagNumber = 0
            var more = true
            while more {
                guard offset < data.count else { throw HKSVDerParseError.truncated }
                let byte = data[offset]
                offset += 1
                more = byte & 0x80 != 0
                guard tagNumber <= (Int.max >> 7) else { throw HKSVDerParseError.invalidTag }
                tagNumber = (tagNumber << 7) | Int(byte & 0x7f)
            }
        }
        guard offset < data.count else { throw HKSVDerParseError.truncated }
        let lengthByte = data[offset]
        offset += 1
        let contentLength: Int
        if lengthByte & 0x80 == 0 {
            contentLength = Int(lengthByte)
        } else {
            let lengthBytes = Int(lengthByte & 0x7f)
            guard lengthBytes != 0 else { throw HKSVDerParseError.indefiniteLength }
            guard lengthBytes <= 4, offset + lengthBytes <= data.count else {
                throw HKSVDerParseError.invalidLength
            }
            var value = 0
            for _ in 0..<lengthBytes {
                value = (value << 8) | Int(data[offset])
                offset += 1
            }
            contentLength = value
        }
        guard contentLength >= 0, offset + contentLength <= data.count else {
            throw HKSVDerParseError.truncated
        }
        let contentStart = offset
        let contentEnd = offset + contentLength
        var children: [HKSVDerNode] = []
        if isConstructed {
            var childOffset = contentStart
            while childOffset < contentEnd {
                children.append(try parseOne(data, &childOffset))
            }
            guard childOffset == contentEnd else { throw HKSVDerParseError.truncated }
        }
        offset = contentEnd
        return HKSVDerNode(
            tagClass: tagClass,
            isConstructed: isConstructed,
            tagNumber: tagNumber,
            content: Data(data[contentStart..<contentEnd]),
            children: children,
            raw: Data(data[start..<offset])
        )
    }

    var isUniversal: Bool { tagClass == 0 }
    var isContextSpecific: Bool { tagClass == 2 }
    var isSequence: Bool { isUniversal && isConstructed && tagNumber == 16 }
    var isSet: Bool { isUniversal && isConstructed && tagNumber == 17 }
    var isInteger: Bool { isUniversal && !isConstructed && tagNumber == 2 }
    var isOctetString: Bool { isUniversal && !isConstructed && tagNumber == 4 }
    var isOID: Bool { isUniversal && !isConstructed && tagNumber == 6 }
    var isBITString: Bool { isUniversal && !isConstructed && tagNumber == 3 }
    var isNull: Bool { isUniversal && !isConstructed && tagNumber == 5 }
    var isUTF8String: Bool { isUniversal && !isConstructed && tagNumber == 12 }
    var isPrintableString: Bool { isUniversal && !isConstructed && tagNumber == 19 }

    func oidArcs() throws -> [Int] {
        guard isOID, !content.isEmpty else { throw HKSVDerParseError.invalidOID }
        let bytes = [UInt8](content)
        let first = Int(bytes[0])
        var arcs: [Int]
        switch first {
        case 0..<40: arcs = [0, first]
        case 40..<80: arcs = [1, first - 40]
        default: arcs = [2, first - 80]
        }
        var index = 1
        while index < bytes.count {
            guard bytes[index] & 0x80 == 0 || index + 1 < bytes.count else {
                throw HKSVDerParseError.invalidOID
            }
            if bytes[index] & 0x80 == 0x80, bytes[index] == 0x80 {
                throw HKSVDerParseError.invalidOID
            }
            var value = 0
            while true {
                guard index < bytes.count else { throw HKSVDerParseError.invalidOID }
                let byte = bytes[index]
                index += 1
                guard value <= (Int.max >> 7) else { throw HKSVDerParseError.invalidOID }
                value = (value << 7) | Int(byte & 0x7f)
                if byte & 0x80 == 0 { break }
            }
            arcs.append(value)
        }
        return arcs
    }

    func integerValue() throws -> Int {
        guard isInteger, !content.isEmpty else {
            throw HKSVDerParseError.invalidValue("not an INTEGER")
        }
        var value = 0
        for byte in content {
            guard value <= (Int.max >> 8) else {
                throw HKSVDerParseError.invalidValue("INTEGER too large")
            }
            value = (value << 8) | Int(byte)
        }
        return value
    }

    func stringValue() throws -> String {
        guard isUTF8String || isPrintableString else {
            throw HKSVDerParseError.invalidValue("not a string type")
        }
        guard let string = String(data: content, encoding: .utf8) else {
            throw HKSVDerParseError.invalidValue("string is not valid UTF-8")
        }
        return string
    }

    /// BIT STRING contents after the unused-bits byte. Only zero-unused-bit
    /// strings occur in the structures handled here.
    func bitStringBytes() throws -> Data {
        guard isBITString, content.count >= 1, content.first == 0 else {
            throw HKSVDerParseError.invalidValue("BIT STRING must have zero unused bits")
        }
        return Data(content.dropFirst())
    }
}

// MARK: - Key material

/// An EC P-256 key pair for HKSV ingest provisioning. The live private key
/// is a `SecKey` only; `privateKeyDER` / `publicKeySPKIDER` are the
/// persistable forms (SEC1 ECPrivateKey and SubjectPublicKeyInfo) written by
/// the credentials store. The private scalar never appears outside those DER
/// blobs and the transient X9.63 conversion during generation/restore.
public final class HKSVIngestKeyMaterial: @unchecked Sendable {
    // `SecKey` references are immutable and Security operations on them are
    // thread-safe, so sharing this handle matches the codebase's other
    // `@unchecked Sendable` wrappers around Core Foundation handles.
    private let privateKey: SecKey
    public let publicKey: SecKey
    public let privateKeyDER: Data
    public let publicKeySPKIDER: Data

    private init(privateKey: SecKey, publicKey: SecKey, privateKeyDER: Data, publicKeySPKIDER: Data) {
        self.privateKey = privateKey
        self.publicKey = publicKey
        self.privateKeyDER = privateKeyDER
        self.publicKeySPKIDER = publicKeySPKIDER
    }

    /// Generates a fresh P-256 key pair with `SecKeyCreateRandomKey`
    /// (non-permanent: nothing is added to the keychain) and converts the
    /// X9.63 external representations to SEC1 / SPKI DER.
    public static func generate() throws -> HKSVIngestKeyMaterial {
        var error: Unmanaged<CFError>?
        let parameters: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: NSNumber(value: 256),
            kSecAttrIsPermanent: NSNumber(value: false),
        ]
        guard let privateKey = SecKeyCreateRandomKey(parameters as CFDictionary, &error) else {
            throw HKSVIngestError.keyGenerationFailed
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw HKSVIngestError.keyGenerationFailed
        }
        guard let privateExternal = Self.data(from: SecKeyCopyExternalRepresentation(privateKey, &error)),
              privateExternal.count == 97, privateExternal.first == 0x04,
              let publicExternal = Self.data(from: SecKeyCopyExternalRepresentation(publicKey, &error)),
              publicExternal.count == 65, publicExternal.first == 0x04
        else {
            throw HKSVIngestError.keyExportFailed
        }
        // Private external representation is X9.63 point (65 bytes) || scalar.
        let publicPoint = Data(privateExternal.prefix(65))
        guard publicPoint == publicExternal else {
            throw HKSVIngestError.invalidKeyData
        }
        let scalar = Data(privateExternal.suffix(32))
        return HKSVIngestKeyMaterial(
            privateKey: privateKey,
            publicKey: publicKey,
            privateKeyDER: try sec1DER(scalar: scalar, publicPoint: publicPoint),
            publicKeySPKIDER: try subjectPublicKeyInfoDER(publicPoint: publicExternal)
        )
    }

    /// Rebuilds key material from the persisted DER blobs. The SEC1 and SPKI
    /// blobs are parsed back to X9.63 (the only EC form
    /// `SecKeyCreateWithData` accepts) and cross-checked against each other.
    public static func restore(privateKeyDER: Data, publicKeySPKIDER: Data) throws -> HKSVIngestKeyMaterial {
        let (scalar, point) = try parseSEC1(privateKeyDER)
        guard try parseSPKI(publicKeySPKIDER) == point else {
            throw HKSVIngestError.keyMismatch
        }
        guard let privateKey = importKey(data: point + scalar, keyClass: kSecAttrKeyClassPrivate) else {
            throw HKSVIngestError.invalidKeyData
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              Self.data(from: SecKeyCopyExternalRepresentation(publicKey, nil)) == point
        else {
            throw HKSVIngestError.keyMismatch
        }
        return HKSVIngestKeyMaterial(
            privateKey: privateKey,
            publicKey: publicKey,
            privateKeyDER: privateKeyDER,
            publicKeySPKIDER: publicKeySPKIDER
        )
    }

    // MARK: PKCS#10 CSR

    /// Builds a PKCS#10 CertificationRequest (version v1) for this key.
    /// The subject is `CN=<commonName>`, the subjectPublicKeyInfo is this
    /// key's SPKI verbatim, and the only attribute is an extensionRequest
    /// carrying a subjectKeyIdentifier. No SAN is fabricated (no address is
    /// known at provisioning time) and no basicConstraints is included: the
    /// hub decides leaf/CA properties when it issues the client certificate.
    /// Signed with ECDSA-SHA256 over the TBSCertificationRequest.
    public func makeCSR(commonName: String = "SwiftNVR") throws -> Data {
        guard !commonName.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw HKSVIngestError.emptyCommonName
        }
        let subject = HKSVDer.sequence([
            HKSVDer.set([
                HKSVDer.sequence([
                    try HKSVDer.oid([2, 5, 4, 3]),
                    HKSVDer.utf8String(commonName),
                ]),
            ]),
        ])
        let publicPoint = try Self.parseSPKI(publicKeySPKIDER)
        // SubjectKeyIdentifier: SHA-1 of the public key BIT STRING contents
        // (CryptoKit has no SHA-1; CommonCrypto is the Apple-framework home).
        var digestBytes = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        _ = publicPoint.withUnsafeBytes { buffer in
            CC_SHA1(buffer.baseAddress, CC_LONG(publicPoint.count), &digestBytes)
        }
        let subjectKeyIdentifier = Data(digestBytes)
        let extensionRequestValue = HKSVDer.sequence([
            HKSVDer.sequence([
                try HKSVDer.oid([2, 5, 29, 14]),
                HKSVDer.octetString(HKSVDer.octetString(subjectKeyIdentifier)),
            ]),
        ])
        // Attributes [0] is IMPLICIT SET OF Attribute: the [0] tag replaces
        // the SET tag, so the content is the Attribute sequences directly.
        let attributes = HKSVDer.contextConstructed(tagNumber: 0, content: HKSVDer.sequence([
            try HKSVDer.oid([1, 2, 840, 113549, 1, 9, 14]),
            HKSVDer.set([extensionRequestValue]),
        ]))
        let tbs = HKSVDer.sequence([
            HKSVDer.integer(0),
            subject,
            publicKeySPKIDER,
            attributes,
        ])
        let signature = try signMessage(tbs)
        return HKSVDer.sequence([
            tbs,
            try HKSVDer.algorithmIdentifier(oid: [1, 2, 840, 10045, 4, 3, 2]),
            HKSVDer.bitString(signature),
        ])
    }

    // MARK: Nonce proof

    /// ECDSA-SHA256 signature over `SHA-256(nonce)`, as the guide requires
    /// ("elliptic curve signature of the Nonce signed by the same private
    /// key") and as go2rtc signs it. The digest is hashed once here and
    /// signed with the digest variant of the algorithm, which takes the
    /// precomputed digest and does not hash again; verifying uses the same
    /// digest-variant algorithm over `SHA-256(nonce)`.
    public func signNonce(_ nonce: Data) throws -> Data {
        guard !nonce.isEmpty else { throw HKSVIngestError.emptyNonce }
        let digest = Data(SHA256.hash(data: nonce))
        var error: Unmanaged<CFError>?
        guard let signature = Self.data(from: SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureDigestX962SHA256,
            digest as CFData,
            &error
        )) else {
            throw HKSVIngestError.signingFailed
        }
        return signature
    }

    // MARK: Identity assembly

    /// Assembles a `SecIdentity` from a hub-issued client certificate and
    /// this key. The CA certificate is parsed to reject malformed DER; chain
    /// trust is the TLS client's concern, not the identity's. Uses
    /// `SecIdentityCreate` (not `SecIdentityCreateWithCertificate`, which
    /// searches keychains for the key).
    public func assembleIdentity(clientCertificateDER: Data, caDER: Data) throws -> SecIdentity {
        guard !clientCertificateDER.isEmpty, !caDER.isEmpty,
              let clientCertificate = SecCertificateCreateWithData(nil, clientCertificateDER as CFData),
              SecCertificateCreateWithData(nil, caDER as CFData) != nil
        else {
            throw HKSVIngestError.invalidCertificate
        }
        guard let identity = SecIdentityCreate(nil, clientCertificate, privateKey) else {
            throw HKSVIngestError.identityCreationFailed
        }
        return identity
    }

    /// `assembleIdentity` plus the publishing point's server CA certificates,
    /// validated as certificates, packaged for the CMAF ingest client.
    public func makeTLSMaterial(
        clientCertificateDER: Data,
        caDER: Data,
        serverCACertificates: [Data] = []
    ) throws -> HKSVIngestTLSMaterial {
        for certificate in serverCACertificates {
            guard SecCertificateCreateWithData(nil, certificate as CFData) != nil else {
                throw HKSVIngestError.invalidCertificate
            }
        }
        return HKSVIngestTLSMaterial(
            identity: try assembleIdentity(clientCertificateDER: clientCertificateDER, caDER: caDER),
            serverCACertificates: serverCACertificates
        )
    }

    // MARK: Signing helpers

    /// Signs a message; `SecKey` hashes it with SHA-256 internally and
    /// returns a DER ECDSA-Sig-Value.
    private func signMessage(_ message: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = Self.data(from: SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            message as CFData,
            &error
        )) else {
            throw HKSVIngestError.signingFailed
        }
        return signature
    }

    private static func data(from cfData: CFData?) -> Data? {
        cfData.map { Data($0 as NSData) }
    }

    private static func importKey(data: Data, keyClass: CFString) -> SecKey? {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: keyClass,
            kSecAttrKeySizeInBits: NSNumber(value: 256),
        ]
        return SecKeyCreateWithData(data as CFData, attributes as CFDictionary, &error)
    }

    private static func parseDER(_ data: Data) throws -> HKSVDerNode {
        do {
            return try HKSVDerNode.parse(data)
        } catch let error as HKSVDerParseError {
            throw HKSVIngestError.invalidDER(error.description)
        }
    }

    // MARK: SEC1 / SPKI conversion

    /// ECPrivateKey ::= SEQUENCE { version INTEGER 1,
    ///   privateKey OCTET STRING, parameters [0] EXPLICIT ECParameters,
    ///   publicKey [1] EXPLICIT BIT STRING OPTIONAL } (RFC 5915)
    private static func sec1DER(scalar: Data, publicPoint: Data) throws -> Data {
        guard scalar.count == 32, publicPoint.count == 65, publicPoint.first == 0x04 else {
            throw HKSVIngestError.invalidKeyData
        }
        return HKSVDer.sequence([
            HKSVDer.integer(1),
            HKSVDer.octetString(scalar),
            HKSVDer.contextConstructed(tagNumber: 0, content: try HKSVDer.oid([1, 2, 840, 10045, 3, 1, 7])),
            HKSVDer.contextConstructed(tagNumber: 1, content: HKSVDer.bitString(publicPoint)),
        ])
    }

    private static func subjectPublicKeyInfoDER(publicPoint: Data) throws -> Data {
        guard publicPoint.count == 65, publicPoint.first == 0x04 else {
            throw HKSVIngestError.invalidKeyData
        }
        return HKSVDer.sequence([
            HKSVDer.sequence([
                try HKSVDer.oid([1, 2, 840, 10045, 2, 1]),
                try HKSVDer.oid([1, 2, 840, 10045, 3, 1, 7]),
            ]),
            HKSVDer.bitString(publicPoint),
        ])
    }

    private static func parseSEC1(_ der: Data) throws -> (scalar: Data, publicPoint: Data) {
        let root = try parseDER(der)
        guard root.isSequence, (2...4).contains(root.children.count) else {
            throw HKSVIngestError.invalidDER("SEC1 ECPrivateKey must be a SEQUENCE of 2...4 elements")
        }
        guard root.children[0].isInteger, try root.children[0].integerValue() == 1 else {
            throw HKSVIngestError.invalidDER("SEC1 ECPrivateKey version must be INTEGER 1")
        }
        guard root.children[1].isOctetString, root.children[1].content.count == 32 else {
            throw HKSVIngestError.invalidDER("SEC1 privateKey must be a 32-byte OCTET STRING")
        }
        var publicPoint: Data?
        for child in root.children.dropFirst(2) {
            if child.isContextSpecific, child.tagNumber == 0 {
                // Parameters: [0] EXPLICIT OID (prime256v1) as emitted by
                // RFC 5915 producers; also tolerate the IMPLICIT form whose
                // content is the OID content bytes. The point/scalar decide
                // importability, so the curve is not re-validated here.
                continue
            } else if child.isContextSpecific, child.tagNumber == 1 {
                if child.isConstructed {
                    guard child.children.count == 1, child.children[0].isBITString else {
                        throw HKSVIngestError.invalidDER("SEC1 publicKey [1] must contain one BIT STRING")
                    }
                    do {
                        publicPoint = try child.children[0].bitStringBytes()
                    } catch let error as HKSVDerParseError {
                        throw HKSVIngestError.invalidDER(error.description)
                    }
                } else {
                    guard child.content.count >= 1, child.content.first == 0 else {
                        throw HKSVIngestError.invalidDER("SEC1 publicKey must be a BIT STRING with zero unused bits")
                    }
                    publicPoint = Data(child.content.dropFirst())
                }
            } else {
                throw HKSVIngestError.invalidDER("SEC1 ECPrivateKey has an unexpected element")
            }
        }
        guard let publicPoint, publicPoint.count == 65, publicPoint.first == 0x04 else {
            throw HKSVIngestError.invalidDER("SEC1 ECPrivateKey must carry a 65-byte uncompressed public point")
        }
        return (Data(root.children[1].content), publicPoint)
    }

    private static func parseSPKI(_ der: Data) throws -> Data {
        let root = try parseDER(der)
        guard root.isSequence, root.children.count == 2, root.children[0].isSequence,
              root.children[0].children.count == 2, root.children[1].isBITString
        else {
            throw HKSVIngestError.invalidDER("SubjectPublicKeyInfo must be a SEQUENCE of algorithm and BIT STRING")
        }
        guard try root.children[0].children[0].oidArcs() == [1, 2, 840, 10045, 2, 1],
              try root.children[0].children[1].oidArcs() == [1, 2, 840, 10045, 3, 1, 7]
        else {
            throw HKSVIngestError.invalidDER("SubjectPublicKeyInfo must be id-ecPublicKey / prime256v1")
        }
        let point: Data
        do {
            point = try root.children[1].bitStringBytes()
        } catch let error as HKSVDerParseError {
            throw HKSVIngestError.invalidDER(error.description)
        }
        guard point.count == 65, point.first == 0x04 else {
            throw HKSVIngestError.invalidDER("SubjectPublicKeyInfo must hold a 65-byte uncompressed point")
        }
        return point
    }
}

/// mTLS material for CMAF ingest: the client identity plus the publishing
/// point's server CA certificates (DER). `@unchecked Sendable` because
/// `SecIdentity` is an immutable Core Foundation reference whose Security
/// operations are thread-safe, matching other handle wrappers in the codebase.
public struct HKSVIngestTLSMaterial: @unchecked Sendable {
    public let identity: SecIdentity
    public let serverCACertificates: [Data]

    public init(identity: SecIdentity, serverCACertificates: [Data]) {
        self.identity = identity
        self.serverCACertificates = serverCACertificates
    }
}

// MARK: - Credentials store

/// Persisted per-camera ingest credentials. DER blobs are stored as `Data`
/// so the record stays `Codable`-friendly; the wave-2 SQLite backend maps
/// these fields to the `hksv_ingest` table.
public struct HKSVIngestCredentialRecord: Codable, Sendable, Equatable {
    /// SEC1 DER ECPrivateKey.
    public var privateKeyDER: Data
    /// SubjectPublicKeyInfo DER for the matching public key.
    public var publicKeySPKIDER: Data
    /// Hub-issued client certificate (DER); nil until provisioning completes.
    public var clientCertificateDER: Data?
    /// CA certificate for the client certificate (DER).
    public var caDER: Data?
    /// Publishing point URL from the hub (trailing slash).
    public var publishingPointURL: String?
    /// Publishing point server CA certificates (DER).
    public var publishingPointServerCACertificates: [Data]
    /// Key-management keys by key number (storage only; no CENC in v1).
    public var keys: [UInt64: Data]
    /// Key number selected for use, if any.
    public var currentKeyID: UInt64?

    public init(
        privateKeyDER: Data,
        publicKeySPKIDER: Data,
        clientCertificateDER: Data? = nil,
        caDER: Data? = nil,
        publishingPointURL: String? = nil,
        publishingPointServerCACertificates: [Data] = [],
        keys: [UInt64: Data] = [:],
        currentKeyID: UInt64? = nil
    ) {
        self.privateKeyDER = privateKeyDER
        self.publicKeySPKIDER = publicKeySPKIDER
        self.clientCertificateDER = clientCertificateDER
        self.caDER = caDER
        self.publishingPointURL = publishingPointURL
        self.publishingPointServerCACertificates = publishingPointServerCACertificates
        self.keys = keys
        self.currentKeyID = currentKeyID
    }

    public init(keyMaterial: HKSVIngestKeyMaterial) {
        self.init(privateKeyDER: keyMaterial.privateKeyDER, publicKeySPKIDER: keyMaterial.publicKeySPKIDER)
    }

    /// No client certificate stored yet: provisioning is (re)needed.
    public var needsUpdate: Bool { clientCertificateDER == nil }

    /// Records a key-management key and selects it as current.
    public mutating func setKey(_ key: Data, keyNumber: UInt64) {
        keys[keyNumber] = key
        currentKeyID = keyNumber
    }

    public func key(forKeyNumber keyNumber: UInt64) -> Data? {
        keys[keyNumber]
    }

    public func currentKey() -> Data? {
        currentKeyID.flatMap { keys[$0] }
    }
}

/// Per-camera credentials persistence. Keyed by `Camera.id` (a `String` in
/// this codebase). The in-memory implementation below is the seam's
/// reference; the wave-2 SQLite backend implements this protocol.
public protocol HKSVIngestCredentialsStore: Sendable {
    func load(cameraID: String) async throws -> HKSVIngestCredentialRecord?
    func save(cameraID: String, record: HKSVIngestCredentialRecord) async throws
    func delete(cameraID: String) async throws
}

public extension HKSVIngestCredentialsStore {
    /// Stores a key-management key and selects it as current. Throws
    /// `HKSVIngestError.noStoredCredentials` when the camera has no key
    /// material yet.
    func setKey(cameraID: String, key: Data, keyNumber: UInt64) async throws {
        guard var record = try await load(cameraID: cameraID) else {
            throw HKSVIngestError.noStoredCredentials
        }
        record.setKey(key, keyNumber: keyNumber)
        try await save(cameraID: cameraID, record: record)
    }

    func currentKeyID(cameraID: String) async throws -> UInt64? {
        try await load(cameraID: cameraID)?.currentKeyID
    }

    func currentKey(cameraID: String) async throws -> Data? {
        try await load(cameraID: cameraID)?.currentKey()
    }
}

/// Volatile in-memory store for tests and pre-persistence use. Production
/// state goes through the SQLite backend (wave 2), never the keychain.
public actor InMemoryHKSVIngestCredentialsStore: HKSVIngestCredentialsStore {
    private var records: [String: HKSVIngestCredentialRecord] = [:]

    public init() {}

    public func load(cameraID: String) async throws -> HKSVIngestCredentialRecord? {
        records[cameraID]
    }

    public func save(cameraID: String, record: HKSVIngestCredentialRecord) async throws {
        records[cameraID] = record
    }

    public func delete(cameraID: String) async throws {
        records.removeValue(forKey: cameraID)
    }
}

/// SQLite-backed store over the `hksv_ingest` table (migration v28). All
/// persistence goes through `AppDatabase`, which serializes access with its
/// own lock; the actor only gives the store the async shape of the protocol.
public actor SQLiteHKSVIngestCredentialsStore: HKSVIngestCredentialsStore {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func load(cameraID: String) async throws -> HKSVIngestCredentialRecord? {
        try database.fetchHKSVIngestCredentials(cameraID: cameraID)
    }

    public func save(cameraID: String, record: HKSVIngestCredentialRecord) async throws {
        try database.saveHKSVIngestCredentials(cameraID: cameraID, record: record)
    }

    public func delete(cameraID: String) async throws {
        try database.deleteHKSVIngestCredentials(cameraID: cameraID)
    }
}
