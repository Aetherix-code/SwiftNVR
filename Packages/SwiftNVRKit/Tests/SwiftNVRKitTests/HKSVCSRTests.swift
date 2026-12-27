import Foundation
import Security
import Testing
@testable import SwiftNVRKit

// MARK: - Independent DER reader for test assertions

private struct TestDERReader {
    let bytes: [UInt8]
    var index = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    var isAtEnd: Bool { index == bytes.count }

    mutating func next() throws -> (tag: UInt8, content: Data, encoded: Data) {
        let start = index
        guard index < bytes.count else { throw TestDERError.truncated }
        let tag = bytes[index]
        index += 1
        guard index < bytes.count else { throw TestDERError.truncated }
        let first = bytes[index]
        index += 1
        var length = 0
        if first < 0x80 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7F)
            guard count > 0, count <= 4, index + count <= bytes.count else { throw TestDERError.malformed }
            for _ in 0..<count {
                length = (length << 8) | Int(bytes[index])
                index += 1
            }
        }
        guard index + length <= bytes.count else { throw TestDERError.truncated }
        let content = Data(bytes[index..<(index + length)])
        index += length
        return (tag, content, Data(bytes[start..<index]))
    }

    static func children(of content: Data) throws -> [(tag: UInt8, content: Data, encoded: Data)] {
        var reader = TestDERReader(content)
        var result: [(tag: UInt8, content: Data, encoded: Data)] = []
        while !reader.isAtEnd {
            result.append(try reader.next())
        }
        return result
    }
}

private enum TestDERError: Error {
    case truncated
    case malformed
}

private func verifyRawSignature(_ raw: Data, message: Data, publicKey: SecKey) throws -> Bool {
    let der = try HAPDER.derECDSASignature(fromRaw: raw)
    var error: Unmanaged<CFError>?
    return SecKeyVerifySignature(
        publicKey,
        .ecdsaSignatureMessageX962SHA256,
        message as CFData,
        der as CFData,
        &error
    )
}

@Suite("HKSV client CSR and DER")
struct HKSVCSRTests {
    @Test("DER primitives match known encodings")
    func derPrimitives() {
        #expect(HAPDER.encodeLength(0) == Data([0x00]))
        #expect(HAPDER.encodeLength(127) == Data([0x7F]))
        #expect(HAPDER.encodeLength(128) == Data([0x81, 0x80]))
        #expect(HAPDER.encodeLength(255) == Data([0x81, 0xFF]))
        #expect(HAPDER.encodeLength(256) == Data([0x82, 0x01, 0x00]))
        #expect(HAPDER.encodeLength(65_535) == Data([0x82, 0xFF, 0xFF]))
        #expect(HAPDER.encodeLength(65_536) == Data([0x83, 0x01, 0x00, 0x00]))

        #expect(hexString(HAPDER.integer(0)) == "020100")
        #expect(hexString(HAPDER.integer(1)) == "020101")
        #expect(hexString(HAPDER.integer(127)) == "02017F")
        #expect(hexString(HAPDER.integer(128)) == "02020080")
        #expect(hexString(HAPDER.integer(256)) == "02020100")
        #expect(hexString(HAPDER.integer(65_535)) == "020300FFFF")

        #expect(hexString(HAPDER.oid("1.2.840.10045.4.3.2")) == "06082A8648CE3D040302")
        #expect(hexString(HAPDER.oid("1.2.840.10045.2.1")) == "06072A8648CE3D0201")
        #expect(hexString(HAPDER.oid("1.2.840.10045.3.1.7")) == "06082A8648CE3D030107")
        #expect(hexString(HAPDER.oid("2.5.4.3")) == "0603550403")
        #expect(hexString(HAPDER.oid("1.3.6.1.4.1.311.20.2")) == "06092B0601040182371402")

        #expect(hexString(HAPDER.utf8String("A")) == "0C0141")
        #expect(hexString(HAPDER.octetString(Data([1, 2]))) == "04020102")
        #expect(hexString(HAPDER.bitString(Data([0xAB]))) == "030200AB")
        #expect(hexString(HAPDER.sequence([HAPDER.integer(1), HAPDER.integer(2)])) == "3006020101020102")
        #expect(hexString(HAPDER.set([HAPDER.integer(1)])) == "3103020101")
        #expect(hexString(HAPDER.contextSpecificConstructed(0, content: Data())) == "A000")
    }

    @Test("ECDSA DER and raw r||s signature conversions are lossless")
    func signatureConversions() throws {
        let pair = try HAPClientKeyPair.generateP256(commonName: "Signature Test")
        let message = Data("sign me".utf8)
        let der = try pair.sign(message)
        let raw = try HAPDER.rawECDSASignature(fromDER: der)
        #expect(raw.count == 64)
        #expect(try HAPDER.derECDSASignature(fromRaw: raw) == der)
        let publicKey = try #require(pair.publicKey)
        #expect(try verifyRawSignature(raw, message: message, publicKey: publicKey))
        #expect(try verifyRawSignature(raw, message: Data("sign me!".utf8), publicKey: publicKey) == false)

        // Raw signature with high bits set exercises the leading-zero DER padding.
        let highBits = Data(repeating: 0xFF, count: 64)
        let highDER = try HAPDER.derECDSASignature(fromRaw: highBits)
        #expect(try HAPDER.rawECDSASignature(fromDER: highDER) == highBits)
        let highDERChildren = try TestDERReader.children(of: try {
            var reader = TestDERReader(highDER)
            return try reader.next().content
        }())
        #expect(highDERChildren.count == 2)
        #expect(highDERChildren[0].content.first == 0x00)
        #expect(highDERChildren[0].content.count == 33)
        #expect(highDERChildren[1].content.first == 0x00)
        #expect(highDERChildren[1].content.count == 33)

        // Leading zeros in raw form are stripped to minimal integers.
        let small = Data([0, 0, 0, 1]) + Data(repeating: 0, count: 28) + Data(repeating: 0, count: 31) + Data([7])
        let smallDER = try HAPDER.derECDSASignature(fromRaw: small)
        let smallRaw = try HAPDER.rawECDSASignature(fromDER: smallDER)
        #expect(smallRaw == small)

        // Malformed DER is rejected.
        #expect(throws: HAPDER.ParseError.self) { _ = try HAPDER.rawECDSASignature(fromDER: Data([0x30, 0x00])) }
        #expect(throws: HAPDER.ParseError.self) { _ = try HAPDER.rawECDSASignature(fromDER: Data([0x30, 0x03, 0x02, 0x01, 0x01])) }
        #expect(throws: HAPDER.ParseError.self) { _ = try HAPDER.rawECDSASignature(fromDER: Data([0x31, 0x03, 0x02, 0x01, 0x01])) }
        #expect(throws: HAPCSRError.invalidSignature) { _ = try HAPDER.derECDSASignature(fromRaw: Data(repeating: 0, count: 32)) }
        // A negative DER integer (no leading zero, high bit set) is not a valid ECDSA component.
        let negativeDER = Data([0x30, 0x08, 0x02, 0x02, 0x80, 0x01, 0x02, 0x02, 0x00, 0x01])
        #expect(throws: HAPCSRError.invalidSignature) { _ = try HAPDER.rawECDSASignature(fromDER: negativeDER) }
    }

    @Test("generated P-256 keys expose a 65-byte uncompressed public point")
    func keyGeneration() throws {
        let pair = try HAPClientKeyPair.generateP256(commonName: "Key Test")
        #expect(pair.publicKeyX963.count == 65)
        #expect(pair.publicKeyX963.first == 0x04)
        #expect(pair.commonName == "Key Test")
        let publicKey = try #require(pair.publicKey)
        var error: Unmanaged<CFError>?
        let external = try #require(SecKeyCopyExternalRepresentation(publicKey, &error) as Data?)
        #expect(external == pair.publicKeyX963)
        // Two generated keys are distinct.
        let other = try HAPClientKeyPair.generateP256(commonName: "Key Test")
        #expect(other.publicKeyX963 != pair.publicKeyX963)
    }

    @Test("PKCS#10 CSR has the expected structure and a verifiable ECDSA signature")
    func csrStructure() throws {
        let commonName = "SwiftNVR Test Camera"
        let pair = try HAPClientKeyPair.generateP256(commonName: commonName)
        let csr = try pair.makeCSR()
        #expect(Int(csr[csr.startIndex]) == 0x30)

        var reader = TestDERReader(csr)
        let outer = try reader.next()
        #expect(outer.tag == 0x30)
        #expect(reader.isAtEnd)

        let elements = try TestDERReader.children(of: outer.content)
        #expect(elements.count == 3)

        // 1. CertificationRequestInfo.
        let requestInfo = elements[0]
        #expect(requestInfo.tag == 0x30)
        let infoChildren = try TestDERReader.children(of: requestInfo.content)
        #expect(infoChildren.count == 4)

        // version INTEGER 0
        #expect(infoChildren[0].tag == 0x02)
        #expect(infoChildren[0].content == Data([0x00]))

        // subject: Name -> SET -> SEQUENCE { OID commonName (2.5.4.3), UTF8String CN }
        #expect(infoChildren[1].tag == 0x30)
        let nameRDN = try TestDERReader.children(of: infoChildren[1].content)
        #expect(nameRDN.count == 1)
        #expect(nameRDN[0].tag == 0x31)
        let nameAttributes = try TestDERReader.children(of: nameRDN[0].content)
        #expect(nameAttributes.count == 1)
        #expect(nameAttributes[0].tag == 0x30)
        let nameParts = try TestDERReader.children(of: nameAttributes[0].content)
        #expect(nameParts.count == 2)
        #expect(nameParts[0].tag == 0x06)
        #expect(hexString(nameParts[0].content) == "550403")
        #expect(nameParts[1].tag == 0x0C)
        #expect(nameParts[1].content == Data(commonName.utf8))

        // subjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier, BIT STRING }
        let spki = infoChildren[2]
        #expect(spki.tag == 0x30)
        let spkiParts = try TestDERReader.children(of: spki.content)
        #expect(spkiParts.count == 2)
        #expect(spkiParts[0].tag == 0x30)
        let algorithmParts = try TestDERReader.children(of: spkiParts[0].content)
        #expect(algorithmParts.count == 2)
        #expect(hexString(algorithmParts[0].content) == "2A8648CE3D0201") // id-ecPublicKey
        #expect(hexString(algorithmParts[1].content) == "2A8648CE3D030107") // prime256v1
        #expect(spkiParts[1].tag == 0x03)
        #expect(spkiParts[1].content.first == 0x00) // unused bits
        #expect(Data(spkiParts[1].content.dropFirst()) == pair.publicKeyX963)

        // attributes [0] IMPLICIT SET OF Attribute, empty.
        #expect(infoChildren[3].tag == 0xA0)
        #expect(infoChildren[3].content.isEmpty)

        // 2. signatureAlgorithm: ecdsa-with-SHA256 (OID 1.2.840.10045.4.3.2), no parameters.
        let signatureAlgorithm = elements[1]
        #expect(signatureAlgorithm.tag == 0x30)
        let algorithmChildren = try TestDERReader.children(of: signatureAlgorithm.content)
        #expect(algorithmChildren.count == 1)
        #expect(algorithmChildren[0].tag == 0x06)
        #expect(hexString(algorithmChildren[0].content) == "2A8648CE3D040302")

        // 3. signature BIT STRING containing a DER ECDSA signature over the exact
        // CertificationRequestInfo DER bytes.
        let signatureBitString = elements[2]
        #expect(signatureBitString.tag == 0x03)
        #expect(signatureBitString.content.first == 0x00)
        let derSignature = Data(signatureBitString.content.dropFirst())
        let publicKey = try #require(pair.publicKey)
        var error: Unmanaged<CFError>?
        let valid = SecKeyVerifySignature(
            publicKey,
            .ecdsaSignatureMessageX962SHA256,
            requestInfo.encoded as CFData,
            derSignature as CFData,
            &error
        )
        #expect(valid)

        var tampered = requestInfo.encoded
        tampered[tampered.count - 1] ^= 0x01
        let tamperedValid = SecKeyVerifySignature(
            publicKey,
            .ecdsaSignatureMessageX962SHA256,
            tampered as CFData,
            derSignature as CFData,
            &error
        )
        #expect(!tamperedValid)

        // A second CSR uses a fresh ECDSA nonce but the same public key.
        let csr2 = try pair.makeCSR(commonName: "Other CN")
        #expect(csr2 != csr)
        var csr2Reader = TestDERReader(csr2)
        let csr2Outer = try csr2Reader.next()
        let csr2Info = try TestDERReader.children(of: csr2Outer.content)[0]
        let csr2SPKI = try TestDERReader.children(of: csr2Info.content)[2]
        let csr2KeyBits = try TestDERReader.children(of: csr2SPKI.content)[1]
        #expect(Data(csr2KeyBits.content.dropFirst()) == pair.publicKeyX963)
    }

    @Test("nonce signature is raw 64-byte r||s and verifies with the CSR key")
    func nonceSignature() throws {
        let pair = try HAPClientKeyPair.generateP256(commonName: "Nonce Test")
        let nonce = Data((0..<32).map { UInt8($0) })
        let raw = try pair.signRawNonce(nonce)
        #expect(raw.count == 64)
        let publicKey = try #require(pair.publicKey)
        #expect(try verifyRawSignature(raw, message: nonce, publicKey: publicKey))
        #expect(try verifyRawSignature(raw, message: Data(repeating: 0x01, count: 32), publicKey: publicKey) == false)
        // Raw signature is fixed width: leading bytes are kept.
        let der = try HAPDER.derECDSASignature(fromRaw: raw)
        #expect(try HAPDER.rawECDSASignature(fromDER: der) == raw)

        // Camera Client CSR response TLV carries the CSR and the 64-byte signature.
        let request = HKSVCameraClientCSRRequest(nonce: nonce)
        let response = try pair.csrResponse(for: request)
        #expect(response.nonceSignature.count == 64)
        #expect(try verifyRawSignature(response.nonceSignature, message: nonce, publicKey: publicKey))
        let decoded = try HKSVCameraClientCSRResponse.decode(response.encoded)
        #expect(decoded == response)
        var csrReader = TestDERReader(response.csr)
        #expect(try csrReader.next().tag == 0x30)
        #expect(csrReader.isAtEnd)

        // Guide: the nonce is 32 bytes.
        #expect(throws: HAPCSRError.invalidNonceLength(16)) {
            _ = try pair.csrResponse(for: HKSVCameraClientCSRRequest(nonce: Data(repeating: 0, count: 16)))
        }
        // An empty nonce works for the low-level helper but yields a valid raw signature.
        let emptySignature = try pair.signRawNonce(Data())
        #expect(emptySignature.count == 64)
        #expect(try verifyRawSignature(emptySignature, message: Data(), publicKey: publicKey))
    }
}
