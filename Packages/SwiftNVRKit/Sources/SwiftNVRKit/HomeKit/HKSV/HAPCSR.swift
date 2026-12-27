import Foundation
import Security

// MARK: - Errors

public enum HAPCSRError: Error, Equatable, Sendable {
    case keyGenerationFailed(String)
    case publicKeyUnavailable
    case signatureFailed(String)
    case invalidSignature
    case invalidNonceLength(Int)
    case invalidCertificate
    case keychainFailure(OSStatus)
    case identityUnavailable
}

// MARK: - Minimal DER encoder/decoder

/// Minimal ASN.1 DER encoder and helpers used for PKCS#10 certificate requests.
public enum HAPDER {
    public enum ParseError: Error, Equatable, Sendable {
        case truncated
        case invalidLength
        case unexpectedTag(expected: UInt8, actual: UInt8)
        case trailingBytes
    }

    // MARK: Encoding

    public static func encodeLength(_ count: Int) -> Data {
        precondition(count >= 0)
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    public static func tlv(tag: UInt8, content: Data) -> Data {
        Data([tag]) + encodeLength(content.count) + content
    }

    public static func sequence(_ elements: [Data]) -> Data {
        tlv(tag: 0x30, content: concatenate(elements))
    }

    public static func set(_ elements: [Data]) -> Data {
        tlv(tag: 0x31, content: concatenate(elements))
    }

    /// Minimal two's-complement DER INTEGER for a non-negative value.
    public static func integer(_ value: Int) -> Data {
        precondition(value >= 0, "HAPDER.integer supports non-negative values only")
        if value == 0 { return tlv(tag: 0x02, content: Data([0])) }
        var bytes: [UInt8] = []
        var remaining = value
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(tag: 0x02, content: Data(bytes))
    }

    public static func octetString(_ data: Data) -> Data {
        tlv(tag: 0x04, content: data)
    }

    public static func bitString(_ data: Data) -> Data {
        tlv(tag: 0x03, content: Data([0x00]) + data)
    }

    public static func utf8String(_ string: String) -> Data {
        tlv(tag: 0x0C, content: Data(string.utf8))
    }

    public static func oid(_ components: [UInt64]) -> Data {
        precondition(components.count >= 2, "an OID needs at least two components")
        var content: [UInt8] = []
        func appendBase128(_ value: UInt64) {
            var groups: [UInt8] = [UInt8(value & 0x7F)]
            var remaining = value >> 7
            while remaining > 0 {
                groups.insert(UInt8((remaining & 0x7F) | 0x80), at: 0)
                remaining >>= 7
            }
            content.append(contentsOf: groups)
        }
        appendBase128(components[0] &* 40 &+ components[1])
        for component in components.dropFirst(2) {
            appendBase128(component)
        }
        return tlv(tag: 0x06, content: Data(content))
    }

    public static func oid(_ dotted: String) -> Data {
        let components = dotted.split(separator: ".").compactMap { UInt64($0) }
        precondition(components.count >= 2, "invalid dotted OID")
        return oid(components)
    }

    public static func contextSpecificConstructed(_ number: UInt8, content: Data) -> Data {
        tlv(tag: 0xA0 | (number & 0x1F), content: content)
    }

    private static func concatenate(_ elements: [Data]) -> Data {
        var result = Data()
        for element in elements { result.append(element) }
        return result
    }

    // MARK: Parsing

    /// Parses one DER TLV starting at `index` in `bytes`.
    public static func parseTLV(
        _ bytes: [UInt8],
        at index: inout Int
    ) throws -> (tag: UInt8, content: ArraySlice<UInt8>, encoded: [UInt8]) {
        let start = index
        guard index < bytes.count else { throw ParseError.truncated }
        let tag = bytes[index]
        index += 1
        guard index < bytes.count else { throw ParseError.truncated }
        let firstLengthByte = bytes[index]
        index += 1
        var length = 0
        if firstLengthByte < 0x80 {
            length = Int(firstLengthByte)
        } else {
            let lengthByteCount = Int(firstLengthByte & 0x7F)
            guard lengthByteCount > 0, lengthByteCount <= 4, index + lengthByteCount <= bytes.count else {
                throw ParseError.invalidLength
            }
            for _ in 0..<lengthByteCount {
                length = (length << 8) | Int(bytes[index])
                index += 1
            }
            guard length >= 0x80 else { throw ParseError.invalidLength }
        }
        guard index + length <= bytes.count else { throw ParseError.truncated }
        let content = bytes[index..<(index + length)]
        index += length
        return (tag, content, Array(bytes[start..<index]))
    }

    /// Parses the children of a constructed TLV content slice.
    public static func parseChildren(_ content: ArraySlice<UInt8>) throws -> [(tag: UInt8, content: ArraySlice<UInt8>, encoded: [UInt8])] {
        let bytes = Array(content)
        var index = 0
        var children: [(tag: UInt8, content: ArraySlice<UInt8>, encoded: [UInt8])] = []
        while index < bytes.count {
            children.append(try parseTLV(bytes, at: &index))
        }
        return children
    }

    /// Converts a DER `Ecdsa-Sig-Value` (`SEQUENCE { r INTEGER, s INTEGER }`) into the raw
    /// fixed-width `r || s` form (32 bytes each for P-256) used by Camera Client CSR.
    public static func rawECDSASignature(fromDER der: Data) throws -> Data {
        let bytes = Array(der)
        var index = 0
        let sequence = try parseTLV(bytes, at: &index)
        guard sequence.tag == 0x30, index == bytes.count else { throw ParseError.trailingBytes }
        let children = try parseChildren(sequence.content)
        guard children.count == 2, children[0].tag == 0x02, children[1].tag == 0x02 else {
            throw ParseError.unexpectedTag(expected: 0x02, actual: children.first?.tag ?? 0)
        }
        let r = try fixedWidthInteger(Array(children[0].content))
        let s = try fixedWidthInteger(Array(children[1].content))
        return r + s
    }

    /// Converts raw fixed-width `r || s` (32 bytes each) into a DER `Ecdsa-Sig-Value`.
    public static func derECDSASignature(fromRaw raw: Data) throws -> Data {
        guard raw.count == 64 else { throw HAPCSRError.invalidSignature }
        let bytes = Array(raw)
        let r = try positiveInteger(Array(bytes[0..<32]))
        let s = try positiveInteger(Array(bytes[32..<64]))
        return sequence([r, s])
    }

    private static func fixedWidthInteger(_ content: [UInt8]) throws -> Data {
        // DER integers are signed; a negative value (high bit set without a leading zero byte)
        // is never a valid ECDSA r or s component.
        guard let first = content.first, first & 0x80 == 0 else {
            throw HAPCSRError.invalidSignature
        }
        var bytes = content
        while bytes.count > 1, bytes.first == 0x00 { bytes.removeFirst() }
        guard !bytes.isEmpty, bytes.count <= 32 else {
            throw HAPCSRError.invalidSignature
        }
        var padded = Data(repeating: 0, count: 32 - bytes.count)
        padded.append(contentsOf: bytes)
        return padded
    }

    private static func positiveInteger(_ raw: [UInt8]) throws -> Data {
        var bytes = raw
        while bytes.count > 1, bytes.first == 0x00 { bytes.removeFirst() }
        guard !bytes.isEmpty else { throw HAPCSRError.invalidSignature }
        if bytes[0] & 0x80 != 0 { bytes.insert(0x00, at: 0) }
        return tlv(tag: 0x02, content: Data(bytes))
    }
}

// MARK: - Client key pair, CSR and nonce signature

/// An EC P-256 key pair used for the HKSV v3/CMAF ingest provisioning exchange.
///
/// The camera answers `Camera Client CSR` with a PKCS#10 certificate request signed with
/// `ecdsa-with-SHA256` and a raw 64-byte `r || s` signature of the controller's 32-byte nonce, both
/// made with this key. The issued certificate (delivered through `Camera Client Certificate`) is
/// later used with the same key for mutual TLS when uploading clips.
///
/// `privateKey` is a `SecKey`; the wrapper is marked `@unchecked Sendable` because `SecKey` is a
/// thread-safe CoreFoundation object and all stored properties are immutable.
public final class HAPClientKeyPair: @unchecked Sendable {
    public let privateKey: SecKey
    /// X9.63 uncompressed public key point (65 bytes: `0x04 || X || Y`).
    public let publicKeyX963: Data
    public let commonName: String

    public init(privateKey: SecKey, publicKeyX963: Data, commonName: String) {
        self.privateKey = privateKey
        self.publicKeyX963 = publicKeyX963
        self.commonName = commonName
    }

    /// Generates an EC P-256 key pair with the Security framework.
    ///
    /// - Parameters:
    ///   - commonName: Subject common name for generated CSRs.
    ///   - permanent: When true the private key is stored in the default keychain
    ///     (`kSecAttrIsPermanent`), which is required before ``installClientCertificate(_:caDER:)``
    ///     can build a `SecIdentity` for URLSession client-authentication challenges. When false the
    ///     key lives only in memory.
    ///   - label: Optional keychain label used when `permanent` is true.
    public static func generateP256(
        commonName: String = "SwiftNVR Camera",
        permanent: Bool = false,
        label: String? = nil
    ) throws -> HAPClientKeyPair {
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        if permanent {
            attributes[kSecAttrIsPermanent as String] = true
            if let label {
                attributes[kSecAttrLabel as String] = label
                attributes[kSecAttrApplicationTag as String] = Data(label.utf8)
            }
        }
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw HAPCSRError.keyGenerationFailed(Self.describe(error))
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let representation = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw HAPCSRError.publicKeyUnavailable
        }
        return HAPClientKeyPair(privateKey: privateKey, publicKeyX963: representation, commonName: commonName)
    }

    public var publicKey: SecKey? {
        SecKeyCopyPublicKey(privateKey)
    }

    /// Builds a PKCS#10 certificate request (DER) for this key.
    ///
    /// Structure:
    /// ```
    /// CertificationRequest ::= SEQUENCE {
    ///   certificationRequestInfo SEQUENCE {
    ///     version INTEGER 0,
    ///     subject Name (CN = commonName),
    ///     subjectPublicKeyInfo (id-ecPublicKey / prime256v1, uncompressed point),
    ///     attributes [0] IMPLICIT SET OF Attribute (empty)
    ///   },
    ///   signatureAlgorithm ecdsa-with-SHA256,
    ///   signature BIT STRING (DER Ecdsa-Sig-Value)
    /// }
    /// ```
    public func makeCSR(commonName: String? = nil) throws -> Data {
        let subjectName = commonName ?? self.commonName
        let algorithmIdentifier = HAPDER.sequence([HAPDER.oid([1, 2, 840, 10045, 4, 3, 2])])
        let subjectPublicKeyInfo = HAPDER.sequence([
            HAPDER.sequence([
                HAPDER.oid([1, 2, 840, 10045, 2, 1]),
                HAPDER.oid([1, 2, 840, 10045, 3, 1, 7]),
            ]),
            HAPDER.bitString(publicKeyX963),
        ])
        let subject = HAPDER.sequence([
            HAPDER.set([
                HAPDER.sequence([
                    HAPDER.oid([2, 5, 4, 3]),
                    HAPDER.utf8String(subjectName),
                ]),
            ]),
        ])
        let attributes = HAPDER.contextSpecificConstructed(0, content: Data())
        let requestInfo = HAPDER.sequence([
            HAPDER.integer(0),
            subject,
            subjectPublicKeyInfo,
            attributes,
        ])
        let signature = try sign(requestInfo)
        return HAPDER.sequence([
            requestInfo,
            algorithmIdentifier,
            HAPDER.bitString(signature),
        ])
    }

    /// Signs `message` with ECDSA P-256 / SHA-256 and returns the DER `Ecdsa-Sig-Value`.
    public func sign(_ message: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            message as CFData,
            &error
        ) as Data? else {
            throw HAPCSRError.signatureFailed(Self.describe(error))
        }
        return signature
    }

    /// Signs the controller's nonce with the same key as the CSR and returns the raw `r || s`
    /// form (64 bytes for P-256), as required by the `Camera Client CSR` response.
    public func signRawNonce(_ nonce: Data) throws -> Data {
        let derSignature = try sign(nonce)
        return try HAPDER.rawECDSASignature(fromDER: derSignature)
    }

    /// Produces the `Camera Client CSR` response: the DER certificate request and the raw 64-byte
    /// ECDSA signature of the controller's nonce.
    public func csrResponse(for request: HKSVCameraClientCSRRequest) throws -> HKSVCameraClientCSRResponse {
        guard request.nonce.count == 32 else { throw HAPCSRError.invalidNonceLength(request.nonce.count) }
        return HKSVCameraClientCSRResponse(
            csr: try makeCSR(),
            nonceSignature: try signRawNonce(request.nonce)
        )
    }

    /// Stores the issued certificate in the default keychain and builds a client identity for
    /// mutual TLS. Requires a key pair generated with `permanent: true` in the same keychain.
    ///
    /// This path touches the user's keychain and therefore needs validation on a real hub-issued
    /// certificate.
    public func installClientCertificate(_ certificateDER: Data, caDER: Data? = nil) throws -> HAPCMAFClientIdentity {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw HAPCSRError.invalidCertificate
        }
        let addStatus = SecCertificateAddToKeychain(certificate, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw HAPCSRError.keychainFailure(addStatus)
        }
        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate(nil, certificate, &identity)
        guard status == errSecSuccess, let identity else {
            throw HAPCSRError.keychainFailure(status)
        }
        var chain = [certificate]
        if let caDER {
            guard let caCertificate = SecCertificateCreateWithData(nil, caDER as CFData) else {
                throw HAPCSRError.invalidCertificate
            }
            chain.append(caCertificate)
        }
        return HAPCMAFClientIdentity(identity: identity, certificateChain: chain)
    }

    private static func describe(_ error: Unmanaged<CFError>?) -> String {
        guard let error else { return "unknown Security framework error" }
        return (error.takeRetainedValue() as Error).localizedDescription
    }
}

// MARK: - Client identity

/// Client certificate identity used to answer mutual-TLS authentication challenges when uploading
/// clips to the Camera Recording Publishing Point.
public final class HAPCMAFClientIdentity: @unchecked Sendable {
    public let identity: SecIdentity
    /// Leaf certificate first, optionally followed by the issuing CA certificate.
    public let certificateChain: [SecCertificate]

    public init(identity: SecIdentity, certificateChain: [SecCertificate] = []) {
        self.identity = identity
        self.certificateChain = certificateChain
    }

    /// Builds a `URLCredential` for a client-certificate authentication challenge.
    public func credential(persistence: URLCredential.Persistence = .forSession) -> URLCredential {
        URLCredential(
            identity: identity,
            certificates: certificateChain.isEmpty ? nil : certificateChain,
            persistence: persistence
        )
    }
}
