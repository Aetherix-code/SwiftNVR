import CommonCrypto
import CryptoKit
import Foundation
import Security
import Testing
@testable import SwiftNVRKit

@Suite("HKSV ingest provisioning")
struct HKSVIngestProvisioningTests {
    // MARK: - Fixture

    // Test asset generated at development time with the `openssl` CLI only
    // (never used by app code): a P-256 self-signed certificate
    // (CN=SwiftNVR-Ingest-Test, clientAuth), its SEC1 DER private key and
    // its SPKI DER public key. The cert is also used as its own CA because
    // `assembleIdentity` only validates that the CA DER parses.
    private static let fixturePrivateKeyDER = Data(base64Encoded: """
        MHcCAQEEIIm/k6rWTTqa0KAZozXU9KNTa1YlFAX+4+iAT0DVjXm5oAoGCCqGSM49AwEHoUQDQgAEtw+YE9DTl1exXAJ48YZA3/jLXe7Ed+Zfjr6LhGU+zQsD2xPWMDQrS6XOidwz0C9o3UQn1RgTtZPzR5x31JgAbA==
        """)!
    private static let fixturePublicKeySPKIDER = Data(base64Encoded: """
        MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEtw+YE9DTl1exXAJ48YZA3/jLXe7Ed+Zfjr6LhGU+zQsD2xPWMDQrS6XOidwz0C9o3UQn1RgTtZPzR5x31JgAbA==
        """)!
    private static let fixtureCertificateDER = Data(base64Encoded: """
        MIIBkzCCATqgAwIBAgIUN6P5Q1fEuCcLmmbf130urkNbj8MwCgYIKoZIzj0EAwIwHzEdMBsGA1UEAwwUU3dpZnROVlItSW5nZXN0LVRlc3QwHhcNMjYxMjMwMjExMzExWhcNMzYxMjI3MjExMzExWjAfMR0wGwYDVQQDDBRTd2lmdE5WUi1Jbmdlc3QtVGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABLcPmBPQ05dXsVwCePGGQN/4y13uxHfmX46+i4RlPs0LA9sT1jA0K0ulzoncM9AvaN1EJ9UYE7WT80ecd9SYAGyjVDBSMB0GA1UdDgQWBBRIgQVn9ixL/QCRML4hlUsYyu0jpjAPBgNVHRMBAf8EBTADAQH/MAsGA1UdDwQEAwIFoDATBgNVHSUEDDAKBggrBgEFBQcDAjAKBggqhkjOPQQDAgNHADBEAiA5cOj/xKpUGwmyyBBP0bC8rbRZ67WFh4SZpZfpN1hBNQIgKqOdmF1g9r7TQROuuL1Wi5E/LFIPpbkV84FqAdU8F1Q=
        """)!

    private func sha1(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        _ = data.withUnsafeBytes { CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    private func publicPoint(of spki: Data) throws -> Data {
        let root = try HKSVDerNode.parse(spki)
        #expect(root.isSequence)
        return try root.children[1].bitStringBytes()
    }

    private func verifies(
        _ key: SecKey,
        algorithm: SecKeyAlgorithm,
        signedData: Data,
        signature: Data
    ) -> Bool {
        SecKeyVerifySignature(key, algorithm, signedData as CFData, signature as CFData, nil)
    }

    // MARK: - Key material

    @Test("key export/import round-trip preserves DER and verifies signatures")
    func keyExportImportRoundTrip() throws {
        let material = try HKSVIngestKeyMaterial.generate()

        // Persisted forms really are SEC1 / SPKI DER.
        let sec1 = try HKSVDerNode.parse(material.privateKeyDER)
        #expect(sec1.isSequence)
        #expect(try sec1.children[0].integerValue() == 1)
        #expect(sec1.children[1].isOctetString)
        #expect(sec1.children[1].content.count == 32)
        #expect(sec1.children[2].isContextSpecific && sec1.children[2].isConstructed && sec1.children[2].tagNumber == 0)
        #expect(try sec1.children[2].children[0].oidArcs() == [1, 2, 840, 10045, 3, 1, 7])
        #expect(sec1.children[3].isContextSpecific && sec1.children[3].isConstructed && sec1.children[3].tagNumber == 1)
        #expect(try sec1.children[3].children[0].bitStringBytes().count == 65)
        #expect(try sec1.children[3].children[0].bitStringBytes() == publicPoint(of: material.publicKeySPKIDER))

        let spki = try HKSVDerNode.parse(material.publicKeySPKIDER)
        #expect(spki.isSequence)
        #expect(try spki.children[0].children[0].oidArcs() == [1, 2, 840, 10045, 2, 1])
        #expect(try spki.children[0].children[1].oidArcs() == [1, 2, 840, 10045, 3, 1, 7])

        let restored = try HKSVIngestKeyMaterial.restore(
            privateKeyDER: material.privateKeyDER,
            publicKeySPKIDER: material.publicKeySPKIDER
        )
        #expect(restored.privateKeyDER == material.privateKeyDER)
        #expect(restored.publicKeySPKIDER == material.publicKeySPKIDER)

        // A signature from the restored key verifies with the original
        // public key, and vice versa (nonce proof = ECDSA-SHA256 over the digest).
        let nonce = Data((0..<32).map { UInt8($0) })
        let digest = Data(SHA256.hash(data: nonce))
        let signature = try restored.signNonce(nonce)
        #expect(verifies(
            material.publicKey,
            algorithm: .ecdsaSignatureDigestX962SHA256,
            signedData: digest,
            signature: signature
        ))
        let originalSignature = try material.signNonce(nonce)
        #expect(verifies(
            restored.publicKey,
            algorithm: .ecdsaSignatureDigestX962SHA256,
            signedData: digest,
            signature: originalSignature
        ))
        // The same signature must not verify over a different digest.
        let otherDigest = Data(SHA256.hash(data: Data([9, 9, 9])))
        #expect(!verifies(
            material.publicKey,
            algorithm: .ecdsaSignatureDigestX962SHA256,
            signedData: otherDigest,
            signature: signature
        ))

        // Mismatched SEC1/SPKI blobs are rejected.
        let other = try HKSVIngestKeyMaterial.generate()
        #expect(throws: HKSVIngestError.self) {
            try HKSVIngestKeyMaterial.restore(
                privateKeyDER: material.privateKeyDER,
                publicKeySPKIDER: other.publicKeySPKIDER
            )
        }
        #expect(throws: HKSVIngestError.self) {
            try HKSVIngestKeyMaterial.restore(privateKeyDER: Data([0x30, 0x00]), publicKeySPKIDER: material.publicKeySPKIDER)
        }
    }

    // MARK: - CSR

    @Test("CSR DER structure: version, CN subject, SPKI, extensionRequest, signature")
    func csrStructure() throws {
        let material = try HKSVIngestKeyMaterial.generate()
        let csr = try material.makeCSR()
        let root = try HKSVDerNode.parse(csr)
        #expect(root.isSequence)
        #expect(root.children.count == 3)
        let tbs = root.children[0]
        #expect(tbs.isSequence)
        #expect(tbs.children.count == 4)
        #expect(try tbs.children[0].integerValue() == 0) // version v1

        // Subject: one RDN, CN UTF8String.
        let subject = tbs.children[1]
        #expect(subject.isSequence)
        #expect(subject.children.count == 1)
        let rdn = subject.children[0]
        #expect(rdn.isSet)
        let attribute = rdn.children[0]
        #expect(attribute.isSequence)
        #expect(try attribute.children[0].oidArcs() == [2, 5, 4, 3])
        #expect(try attribute.children[1].stringValue() == "SwiftNVR")

        // subjectPublicKeyInfo is the key's SPKI verbatim.
        #expect(tbs.children[2].raw == material.publicKeySPKIDER)

        // Attributes [0]: SET of one extensionRequest attribute.
        let attributes = tbs.children[3]
        #expect(attributes.isContextSpecific && attributes.isConstructed && attributes.tagNumber == 0)
        #expect(attributes.children.count == 1)
        let extensionAttribute = attributes.children[0]
        #expect(extensionAttribute.isSequence)
        #expect(try extensionAttribute.children[0].oidArcs() == [1, 2, 840, 113549, 1, 9, 14])
        let extensions = extensionAttribute.children[1]
        #expect(extensions.isSet)
        let extensionList = extensions.children[0]
        #expect(extensionList.isSequence)
        #expect(extensionList.children.count == 1)
        let extensionNode = extensionList.children[0]
        #expect(extensionNode.isSequence)
        #expect(try extensionNode.children[0].oidArcs() == [2, 5, 29, 14]) // subjectKeyIdentifier
        // extnValue OCTET STRING wrapping an OCTET STRING of SHA-1(point).
        #expect(extensionNode.children[1].isOctetString)
        let inner = try HKSVDerNode.parse(extensionNode.children[1].content)
        #expect(inner.isOctetString)
        #expect(inner.content == sha1(try publicPoint(of: material.publicKeySPKIDER)))
        // No basicConstraints (OID 2.5.29.19) anywhere in the CSR.
        #expect(!csr.contains(Data([0x06, 0x03, 0x55, 0x1d, 0x13])))

        // signatureAlgorithm ecdsa-with-SHA256 with NULL parameters.
        let algorithm = root.children[1]
        #expect(algorithm.isSequence)
        #expect(try algorithm.children[0].oidArcs() == [1, 2, 840, 10045, 4, 3, 2])
        #expect(algorithm.children[1].isNull)

        // Signature verifies over the exact TBS bytes.
        let signature = try root.children[2].bitStringBytes()
        #expect(verifies(
            material.publicKey,
            algorithm: .ecdsaSignatureMessageX962SHA256,
            signedData: tbs.raw,
            signature: signature
        ))
        var tampered = Data(tbs.raw)
        tampered[tampered.count - 1] ^= 0x01
        #expect(!verifies(
            material.publicKey,
            algorithm: .ecdsaSignatureMessageX962SHA256,
            signedData: tampered,
            signature: signature
        ))
    }

    @Test("CSR uses the configured common name and rejects an empty one")
    func csrCommonName() throws {
        let material = try HKSVIngestKeyMaterial.generate()
        let csr = try material.makeCSR(commonName: "Front Door")
        let tbs = try HKSVDerNode.parse(csr).children[0]
        let attribute = tbs.children[1].children[0].children[0]
        #expect(try attribute.children[1].stringValue() == "Front Door")
        #expect(throws: HKSVIngestError.self) { try material.makeCSR(commonName: "   ") }
    }

    // MARK: - Nonce

    @Test("nonce signature verifies over SHA-256(nonce) with the digest algorithm")
    func nonceSignature() throws {
        let material = try HKSVIngestKeyMaterial.generate()
        let nonce = Data(repeating: 0x42, count: 32)
        let signature = try material.signNonce(nonce)
        #expect(verifies(
            material.publicKey,
            algorithm: .ecdsaSignatureDigestX962SHA256,
            signedData: Data(SHA256.hash(data: nonce)),
            signature: signature
        ))
        // The digest-variant algorithm takes its input as a precomputed
        // digest, so feeding it the raw nonce (not SHA-256(nonce)) fails.
        #expect(!verifies(
            material.publicKey,
            algorithm: .ecdsaSignatureDigestX962SHA256,
            signedData: nonce,
            signature: signature
        ))
        #expect(throws: HKSVIngestError.self) { try material.signNonce(Data()) }
    }

    // MARK: - Identity assembly

    @Test("identity assembly succeeds for the fixture certificate and its key")
    func identityAssemblyFixture() throws {
        let material = try HKSVIngestKeyMaterial.restore(
            privateKeyDER: Self.fixturePrivateKeyDER,
            publicKeySPKIDER: Self.fixturePublicKeySPKIDER
        )
        let identity = try material.assembleIdentity(
            clientCertificateDER: Self.fixtureCertificateDER,
            caDER: Self.fixtureCertificateDER
        )
        var certificate: SecCertificate?
        #expect(SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess)
        guard let certificate else {
            Issue.record("identity has no certificate")
            return
        }
        #expect(Data(SecCertificateCopyData(certificate) as NSData) == Self.fixtureCertificateDER)

        let tlsMaterial = try material.makeTLSMaterial(
            clientCertificateDER: Self.fixtureCertificateDER,
            caDER: Self.fixtureCertificateDER,
            serverCACertificates: [Self.fixtureCertificateDER]
        )
        #expect(tlsMaterial.serverCACertificates == [Self.fixtureCertificateDER])
    }

    @Test("identity assembly rejects bad DER and a mismatched key")
    func identityAssemblyFailures() throws {
        let material = try HKSVIngestKeyMaterial.restore(
            privateKeyDER: Self.fixturePrivateKeyDER,
            publicKeySPKIDER: Self.fixturePublicKeySPKIDER
        )
        #expect(throws: HKSVIngestError.self) {
            try material.assembleIdentity(clientCertificateDER: Data([1, 2, 3]), caDER: Self.fixtureCertificateDER)
        }
        #expect(throws: HKSVIngestError.self) {
            try material.assembleIdentity(clientCertificateDER: Self.fixtureCertificateDER, caDER: Data([1, 2, 3]))
        }
        #expect(throws: HKSVIngestError.identityCreationFailed) {
            try HKSVIngestKeyMaterial.generate()
                .assembleIdentity(clientCertificateDER: Self.fixtureCertificateDER, caDER: Self.fixtureCertificateDER)
        }
        #expect(throws: HKSVIngestError.self) {
            try material.makeTLSMaterial(
                clientCertificateDER: Self.fixtureCertificateDER,
                caDER: Self.fixtureCertificateDER,
                serverCACertificates: [Data([9, 9])]
            )
        }
    }

    // MARK: - DER writer

    @Test("DER writer encodes OIDs, integers and strings and round-trips through the reader")
    func derWriter() throws {
        for arcs in [[1, 2, 840, 10045, 2, 1], [1, 2, 840, 10045, 3, 1, 7], [2, 5, 4, 3], [1, 2, 840, 113549, 1, 9, 14]] {
            let node = try HKSVDerNode.parse(HKSVDer.oid(arcs))
            #expect(try node.oidArcs() == arcs)
        }
        #expect(try HKSVDerNode.parse(HKSVDer.integer(0)).integerValue() == 0)
        #expect(try HKSVDerNode.parse(HKSVDer.integer(256)).integerValue() == 256)
        // 128 needs the 0x00 sign guard.
        #expect(try HKSVDerNode.parse(HKSVDer.integer(128)).integerValue() == 128)
        #expect(try HKSVDerNode.parse(HKSVDer.utf8String("SwiftNVR")).stringValue() == "SwiftNVR")
        #expect(try HKSVDerNode.parse(try HKSVDer.printableString("Front Door")).stringValue() == "Front Door")
        #expect(throws: HKSVIngestError.self) { try HKSVDer.printableString("Front~Door") }
        #expect(throws: HKSVIngestError.self) { try HKSVDer.oid([3, 1]) }
        #expect(throws: HKSVIngestError.self) { try HKSVDer.oid([1, 40]) }
    }

    // MARK: - Credentials store

    @Test("in-memory store round-trips records and key management")
    func inMemoryStore() async throws {
        let store = InMemoryHKSVIngestCredentialsStore()
        let cameraID = "cam-1"
        #expect(try await store.load(cameraID: cameraID) == nil)
        #expect(try await store.currentKeyID(cameraID: cameraID) == nil)
        #expect(try await store.currentKey(cameraID: cameraID) == nil)

        let material = try HKSVIngestKeyMaterial.generate()
        var record = HKSVIngestCredentialRecord(keyMaterial: material)
        #expect(record.needsUpdate)
        #expect(record.currentKey() == nil)
        record.setKey(Data([1, 2, 3, 4]), keyNumber: 7)
        #expect(record.currentKeyID == 7)
        #expect(record.currentKey() == Data([1, 2, 3, 4]))
        #expect(record.key(forKeyNumber: 99) == nil)

        try await store.save(cameraID: cameraID, record: record)
        #expect(try await store.load(cameraID: cameraID) == record)
        #expect(try await store.currentKeyID(cameraID: cameraID) == 7)
        #expect(try await store.currentKey(cameraID: cameraID) == Data([1, 2, 3, 4]))

        // Key management through the store updates the stored record.
        try await store.setKey(cameraID: cameraID, key: Data([5, 6]), keyNumber: 8)
        #expect(try await store.currentKeyID(cameraID: cameraID) == 8)
        #expect(try await store.currentKey(cameraID: cameraID) == Data([5, 6]))
        let stored = try await store.load(cameraID: cameraID)
        #expect(stored?.keys[7] == Data([1, 2, 3, 4]))

        // Installing a client certificate clears needsUpdate.
        var installed = stored!
        installed.clientCertificateDER = Self.fixtureCertificateDER
        installed.caDER = Self.fixtureCertificateDER
        installed.publishingPointURL = "https://hub.example/ingest/"
        installed.publishingPointServerCACertificates = [Self.fixtureCertificateDER]
        try await store.save(cameraID: cameraID, record: installed)
        #expect(try await store.load(cameraID: cameraID)?.needsUpdate == false)

        // The record is Codable-friendly (JSON) for the SQLite wave.
        let encoded = try JSONEncoder().encode(installed)
        #expect(try JSONDecoder().decode(HKSVIngestCredentialRecord.self, from: encoded) == installed)

        try await store.delete(cameraID: cameraID)
        #expect(try await store.load(cameraID: cameraID) == nil)
        do {
            try await store.setKey(cameraID: cameraID, key: Data([1]), keyNumber: 1)
            Issue.record("setKey on a camera with no stored record should throw")
        } catch let error as HKSVIngestError {
            #expect(error == .noStoredCredentials)
        }
    }
}
