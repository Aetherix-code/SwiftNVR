import CommonCrypto
import CryptoKit
import Foundation
import Security
import Testing
@testable import SwiftNVRKit

@Suite("HAP DTLS 1.2 server")
struct HAPDTLSTests {
    // MARK: - Byte helpers (test-side, independent of HAPDTLS.swift)

    private func u16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private func u24(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
    }

    private func u48(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<6 { value = (value << 8) | UInt64(bytes[offset + index]) }
        return value
    }

    private func appendU16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    private func appendU24(_ value: Int, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 16) & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    private func record(type: UInt8, epoch: UInt16, sequence: UInt64, payload: Data) -> Data {
        var header: [UInt8] = [type]
        appendU16(0xFEFD, to: &header)
        appendU16(epoch, to: &header)
        for shift in stride(from: 40, through: 0, by: -8) {
            header.append(UInt8((sequence >> shift) & 0xff))
        }
        appendU16(UInt16(payload.count), to: &header)
        return Data(header) + payload
    }

    private func handshake(type: UInt8, sequence: UInt16, body: Data) -> Data {
        var header: [UInt8] = [type]
        appendU24(body.count, to: &header)
        appendU16(sequence, to: &header)
        appendU24(0, to: &header)
        appendU24(body.count, to: &header)
        return Data(header) + body
    }

    private struct ParsedRecord {
        var type: UInt8
        var epoch: UInt16
        var sequence: UInt64
        var payload: Data
    }

    private func parseRecords(_ datagram: Data) -> [ParsedRecord] {
        let bytes = [UInt8](datagram)
        var result: [ParsedRecord] = []
        var offset = 0
        while offset < bytes.count {
            #expect(bytes.count - offset >= 13)
            let length = Int(u16(bytes, at: offset + 11))
            result.append(ParsedRecord(
                type: bytes[offset],
                epoch: u16(bytes, at: offset + 3),
                sequence: u48(bytes, at: offset + 5),
                payload: Data(bytes[(offset + 13)..<(offset + 13 + length)])
            ))
            offset += 13 + length
        }
        return result
    }

    private func parseHandshake(_ payload: Data) -> (type: UInt8, sequence: UInt16, body: Data) {
        let bytes = [UInt8](payload)
        return (bytes[0], u16(bytes, at: 4), Data(bytes[12...]))
    }

    // Independent TLS 1.2 PRF (RFC 5246 §2.11, SHA-256), written for
    // the tests: a single P_hash over the whole secret. The split-half
    // XOR form is TLS 1.1 only.
    private func prf(secret: Data, label: String, seed: Data, length: Int) -> Data {
        var output = Data()
        let input = Data(label.utf8) + seed
        var a = Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: secret)))
        while output.count < length {
            output += Data(HMAC<SHA256>.authenticationCode(for: a + input, using: SymmetricKey(data: secret)))
            a = Data(HMAC<SHA256>.authenticationCode(for: a, using: SymmetricKey(data: secret)))
        }
        return Data(output.prefix(length))
    }

    private func transcriptHash(_ wires: [Data]) -> Data {
        var hasher = SHA256()
        for wire in wires { hasher.update(data: wire) }
        return Data(hasher.finalize())
    }

    private func gcmNonce(salt: Data, epoch: UInt16, sequence: UInt64) -> Data {
        var nonce: [UInt8] = [UInt8](salt)
        appendU16(epoch, to: &nonce)
        for shift in stride(from: 40, through: 0, by: -8) {
            nonce.append(UInt8((sequence >> shift) & 0xff))
        }
        return Data(nonce)
    }

    private func explicitNonce(epoch: UInt16, sequence: UInt64) -> Data {
        var nonce: [UInt8] = []
        appendU16(epoch, to: &nonce)
        for shift in stride(from: 40, through: 0, by: -8) {
            nonce.append(UInt8((sequence >> shift) & 0xff))
        }
        return Data(nonce)
    }

    // RFC 5246 §6.2.3.3 additional data: seq_num + type + version +
    // plaintext length (not the wire record header layout).
    private func aeadAdditionalData(type: UInt8, epoch: UInt16, sequence: UInt64, plaintextLength: Int) -> Data {
        var aad: [UInt8] = []
        appendU16(epoch, to: &aad)
        for shift in stride(from: 40, through: 0, by: -8) {
            aad.append(UInt8((sequence >> shift) & 0xff))
        }
        aad.append(type)
        appendU16(0xFEFD, to: &aad)
        appendU16(UInt16(plaintextLength), to: &aad)
        return Data(aad)
    }

    private func encryptGCM(type: UInt8, key: Data, salt: Data, epoch: UInt16, sequence: UInt64, plaintext: Data) throws -> Data {
        let explicit = explicitNonce(epoch: epoch, sequence: sequence)
        let sealed = try AES.GCM.seal(
            plaintext,
            using: SymmetricKey(data: key),
            nonce: try AES.GCM.Nonce(data: gcmNonce(salt: salt, epoch: epoch, sequence: sequence)),
            authenticating: aeadAdditionalData(type: type, epoch: epoch, sequence: sequence, plaintextLength: plaintext.count)
        )
        return explicit + Data(sealed.ciphertext + sealed.tag)
    }

    private func decryptGCM(type: UInt8, key: Data, salt: Data, epoch: UInt16, sequence: UInt64, payload: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(
            nonce: try AES.GCM.Nonce(data: gcmNonce(salt: salt, epoch: epoch, sequence: sequence)),
            ciphertext: payload.dropFirst(8).prefix(payload.count - 8 - 16),
            tag: payload.suffix(16)
        )
        let aad = aeadAdditionalData(type: type, epoch: epoch, sequence: sequence, plaintextLength: payload.count - 8 - 16)
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    // MARK: - ClientHello builder

    private func makeClientHello(
        random: Data = Data((0..<32).map { UInt8($0) }),
        sessionID: Data = Data(repeating: 0x11, count: 32),
        suites: [UInt16] = [0xC02B],
        profiles: [UInt16] = [0x0007, 0x0001],
        groups: [UInt16] = [0x0017],
        algorithms: [UInt16] = [0x0403]
    ) -> Data {
        var body: [UInt8] = []
        appendU16(0xFEFD, to: &body)
        body += [UInt8](random)
        body.append(UInt8(sessionID.count))
        body += [UInt8](sessionID)
        body.append(0) // cookie
        appendU16(UInt16(suites.count * 2), to: &body)
        for suite in suites { appendU16(suite, to: &body) }
        body.append(1)
        body.append(0) // compression: null
        var extensions: [UInt8] = []
        var useSRTP: [UInt8] = []
        appendU16(UInt16(profiles.count * 2), to: &useSRTP)
        for profile in profiles { appendU16(profile, to: &useSRTP) }
        useSRTP.append(0) // empty use_mki
        appendU16(14, to: &extensions); appendU16(UInt16(useSRTP.count), to: &extensions); extensions += useSRTP
        var groupData: [UInt8] = []
        appendU16(UInt16(groups.count * 2), to: &groupData)
        for group in groups { appendU16(group, to: &groupData) }
        appendU16(10, to: &extensions); appendU16(UInt16(groupData.count), to: &extensions); extensions += groupData
        var algorithmData: [UInt8] = []
        appendU16(UInt16(algorithms.count * 2), to: &algorithmData)
        for algorithm in algorithms { appendU16(algorithm, to: &algorithmData) }
        appendU16(13, to: &extensions); appendU16(UInt16(algorithmData.count), to: &extensions); extensions += algorithmData
        appendU16(UInt16(extensions.count), to: &body)
        body += extensions
        return record(type: 22, epoch: 0, sequence: 0, payload: handshake(type: 1, sequence: 0, body: Data(body)))
    }

    private func parseServerHello(_ body: Data) -> (random: Data, sessionID: Data, suite: UInt16, extensions: [UInt16: Data]) {
        let bytes = [UInt8](body)
        var offset = 2
        let random = Data(bytes[offset..<(offset + 32)]); offset += 32
        let sessionLength = Int(bytes[offset]); offset += 1
        let sessionID = Data(bytes[offset..<(offset + sessionLength)]); offset += sessionLength
        let suite = u16(bytes, at: offset); offset += 3 // suite + compression
        var extensions: [UInt16: Data] = [:]
        if offset < bytes.count {
            let length = Int(u16(bytes, at: offset)); offset += 2
            _ = length
            while offset < bytes.count {
                let type = u16(bytes, at: offset)
                let valueLength = Int(u16(bytes, at: offset + 2))
                extensions[type] = Data(bytes[(offset + 4)..<(offset + 4 + valueLength)])
                offset += 4 + valueLength
            }
        }
        return (random, sessionID, suite, extensions)
    }

    // MARK: - Handshake driver

    private struct FirstFlight {
        var clientHelloWire: Data
        var clientRandom: Data
        var serverRandom: Data
        var serverEphemeralPoint: Data
        var transcriptWires: [Data] // ClientHello, ServerHello, Certificate, ServerKeyExchange, ServerHelloDone
    }

    private func firstFlight(server: HAPDTLSServer) async throws -> FirstFlight {
        let clientRandom = Data((0..<32).map { UInt8($0) })
        let clientHello = makeClientHello(random: clientRandom)
        let clientHelloWire = parseRecords(clientHello)[0].payload
        let responses = try await server.handleDatagram(clientHello)
        #expect(responses.count == 1)
        let records = parseRecords(responses[0])
        #expect(records.map { $0.type } == [22, 22, 22, 22])
        #expect(records.map { parseHandshake($0.payload).type } == [2, 11, 12, 14])
        #expect(records.allSatisfy { $0.epoch == 0 })
        let serverHello = parseServerHello(parseHandshake(records[0].payload).body)
        #expect(serverHello.suite == 0xC02B)
        #expect(serverHello.sessionID.count == 32)
        #expect(serverHello.sessionID != Data(repeating: 0x11, count: 32))
        #expect(serverHello.extensions[14].map { u16([UInt8]($0), at: 2) } == 0x0007)
        #expect(serverHello.extensions[10] == nil)
        #expect(serverHello.extensions[13] == nil)

        let certificateBody = parseHandshake(records[1].payload).body
        let certificateBytes = [UInt8](certificateBody)
        #expect(Int(u24(certificateBytes, at: 0)) == certificateBody.count - 3)
        #expect(Data(certificateBytes[6...]) == server.certificateDER)

        let keyExchangeBody = parseHandshake(records[2].payload).body
        let keyExchangeBytes = [UInt8](keyExchangeBody)
        #expect(keyExchangeBytes[0] == 0x03)
        #expect(u16(keyExchangeBytes, at: 1) == 0x0017)
        #expect(keyExchangeBytes[3] == 65)
        let serverPoint = Data(keyExchangeBytes[4..<69])
        #expect(serverPoint.first == 0x04)
        #expect(u16(keyExchangeBytes, at: 69) == 0x0403)
        let signatureLength = Int(u16(keyExchangeBytes, at: 71))
        #expect(signatureLength >= 70)
        #expect(keyExchangeBytes.count == 73 + signatureLength)

        return FirstFlight(
            clientHelloWire: clientHelloWire,
            clientRandom: clientRandom,
            serverRandom: serverHello.random,
            serverEphemeralPoint: serverPoint,
            transcriptWires: records.map(\.payload).prepended(clientHelloWire)
        )
    }

    private struct DerivedKeys {
        var masterSecret: Data
        var clientWriteKey: Data
        var serverWriteKey: Data
        var clientWriteIV: Data
        var serverWriteIV: Data
    }

    private struct CompletedHandshake {
        var server: HAPDTLSServer
        var masterSecret: Data
        var clientRandom: Data
        var serverRandom: Data
        var clientWriteKey: Data
        var serverWriteKey: Data
        var clientWriteIV: Data
        var serverWriteIV: Data
    }

    private func clientDerivedKeys(
        flight: FirstFlight,
        clientEphemeral: P256.KeyAgreement.PrivateKey
    ) throws -> DerivedKeys {
        // DTLS points carry a 0x04 prefix; CryptoKit wants bare X||Y.
        let peer = try P256.KeyAgreement.PublicKey(rawRepresentation: Data(flight.serverEphemeralPoint.dropFirst()))
        let premaster = try clientEphemeral.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        let master = prf(secret: premaster, label: "master secret", seed: flight.clientRandom + flight.serverRandom, length: 48)
        let keyBlock = prf(secret: master, label: "key expansion", seed: flight.serverRandom + flight.clientRandom, length: 40)
        let keyBytes = [UInt8](keyBlock)
        return DerivedKeys(
            masterSecret: master,
            clientWriteKey: Data(keyBytes[0..<16]),
            serverWriteKey: Data(keyBytes[16..<32]),
            clientWriteIV: Data(keyBytes[32..<36]),
            serverWriteIV: Data(keyBytes[36..<40])
        )
    }

    private func completeHandshake(server: HAPDTLSServer, tamperFinished: Bool = false) async throws -> CompletedHandshake {
        let flight = try await firstFlight(server: server)
        let clientEphemeral = P256.KeyAgreement.PrivateKey()
        let derived = try clientDerivedKeys(flight: flight, clientEphemeral: clientEphemeral)
        let point = [UInt8](Data([0x04]) + clientEphemeral.publicKey.rawRepresentation)
        var keyExchangeBody = [UInt8(point.count)]
        keyExchangeBody += point
        let keyExchangeWire = handshake(type: 16, sequence: 1, body: Data(keyExchangeBody))
        var wires = flight.transcriptWires + [keyExchangeWire]
        var verifyData = prf(secret: derived.masterSecret, label: "client finished", seed: transcriptHash(wires), length: 12)
        if tamperFinished { verifyData[0] ^= 0xff }
        let finishedWire = handshake(type: 20, sequence: 2, body: verifyData)
        let encryptedFinished = try encryptGCM(
            type: 22,
            key: derived.clientWriteKey, salt: derived.clientWriteIV,
            epoch: 1, sequence: 0, plaintext: finishedWire
        )
        let datagram = record(type: 22, epoch: 0, sequence: 1, payload: keyExchangeWire)
            + record(type: 20, epoch: 0, sequence: 2, payload: Data([0x01]))
            + record(type: 22, epoch: 1, sequence: 0, payload: encryptedFinished)
        let responses = try await server.handleDatagram(datagram)
        #expect(responses.count == 1)
        let records = parseRecords(responses[0])
        #expect(records.map(\.type) == [20, 22])
        #expect(records[0].epoch == 0 && records[1].epoch == 1)
        let serverFinishedWire = try decryptGCM(
            type: 22,
            key: derived.serverWriteKey, salt: derived.serverWriteIV,
            epoch: 1, sequence: records[1].sequence, payload: records[1].payload
        )
        let serverFinished = parseHandshake(serverFinishedWire)
        #expect(serverFinished.type == 20)
        wires.append(finishedWire)
        let expected = prf(secret: derived.masterSecret, label: "server finished", seed: transcriptHash(wires), length: 12)
        #expect(serverFinished.body == expected)
        #expect(await server.isHandshakeComplete)
        return CompletedHandshake(
            server: server,
            masterSecret: derived.masterSecret,
            clientRandom: flight.clientRandom,
            serverRandom: flight.serverRandom,
            clientWriteKey: derived.clientWriteKey,
            serverWriteKey: derived.serverWriteKey,
            clientWriteIV: derived.clientWriteIV,
            serverWriteIV: derived.serverWriteIV
        )
    }

    // MARK: - PRF

    @Test("TLS 1.2 PRF matches the GnuTLS sha256_test2 vector (single P_hash, no split)")
    func prfVector() {
        let key = hexData("34204a9df0be6eb4e925a8027cf6c602")
        let seed = hexData("98b2c40bcd664c83bb920c18201a6395")
        let expected = hexData("afa9312453c22fa83d2b511b372d73a402a2a62873239a51fade45082faf3fd2bb7ffb3e9bf36e28b3141aaba484005332a9f9e388a4d329f1587a4b317da07708ea1ba95a53f8786724bd83ce4b03af")
        #expect(prf(secret: key, label: "test label", seed: seed, length: expected.count) == expected)
    }

    // MARK: - Certificate

    @Test("self-signed certificate structure, fingerprint and signature verify")
    func certificateStructure() throws {
        let server = try HAPDTLSServer()
        #expect(!server.certificateDER.isEmpty)
        let parts = server.fingerprintSHA256.split(separator: ":")
        #expect(parts.count == 32)
        #expect(parts.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.isHexDigit && !$0.isLowercase } })
        let recomputed = Data(SHA256.hash(data: server.certificateDER))
            .map { String(format: "%02X", $0) }.joined(separator: ":")
        #expect(server.fingerprintSHA256 == recomputed)

        let root = try HKSVDerNode.parse(server.certificateDER)
        #expect(root.isSequence && root.children.count == 3)
        let tbs = root.children[0]
        #expect(tbs.isSequence)
        #expect(tbs.children.count == 8)
        #expect(tbs.children[0].isContextSpecific && tbs.children[0].tagNumber == 0)
        #expect(try tbs.children[0].children[0].integerValue() == 2) // v3
        #expect((16...21).contains(tbs.children[1].content.count)) // leading zeros are dropped
        #expect(try tbs.children[2].children[0].oidArcs() == [1, 2, 840, 10045, 4, 3, 2])
        #expect(tbs.children[2].children.count == 1) // no parameters for ECDSA (RFC 5480)

        for nameNode in [tbs.children[3], tbs.children[5]] {
            let attribute = nameNode.children[0].children[0]
            #expect(try attribute.children[0].oidArcs() == [2, 5, 4, 3])
            #expect(try attribute.children[1].stringValue() == "SwiftNVR")
        }
        let validity = tbs.children[4]
        #expect(validity.children.count == 2)
        #expect(validity.children[0].content.count == 13 && validity.children[0].content.last == UInt8(ascii: "Z"))
        #expect(validity.children[1].content.count == 13 && validity.children[1].content.last == UInt8(ascii: "Z"))
        #expect(String(data: validity.children[1].content, encoding: .ascii) ?? "" > String(data: validity.children[0].content, encoding: .ascii) ?? "")

        let spki = tbs.children[6]
        #expect(try spki.children[0].children[0].oidArcs() == [1, 2, 840, 10045, 2, 1])
        #expect(try spki.children[0].children[1].oidArcs() == [1, 2, 840, 10045, 3, 1, 7])
        let publicPoint = try spki.children[1].bitStringBytes()
        #expect(publicPoint.count == 65 && publicPoint.first == 0x04)

        let extensionsNode = tbs.children[7]
        #expect(extensionsNode.isContextSpecific && extensionsNode.isConstructed && extensionsNode.tagNumber == 3)
        let extensions = extensionsNode.children[0].children
        #expect(extensions.count == 2)
        #expect(try extensions[0].children[0].oidArcs() == [2, 5, 29, 19])
        let basicConstraintsValue = try HKSVDerNode.parse(extensions[0].children[2].content)
        #expect(basicConstraintsValue.isSequence)
        #expect(basicConstraintsValue.children[0].content == Data([0x00])) // CA: FALSE
        #expect(try extensions[1].children[0].oidArcs() == [2, 5, 29, 14])
        let subjectKeyIdentifier = try HKSVDerNode.parse(extensions[1].children[1].content)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        _ = publicPoint.withUnsafeBytes { CC_SHA1($0.baseAddress, CC_LONG(publicPoint.count), &digest) }
        #expect(subjectKeyIdentifier.content == Data(digest))

        // Signature verifies over the exact TBS bytes with the cert's key.
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: NSNumber(value: 256),
        ]
        guard let publicKey = SecKeyCreateWithData(publicPoint as CFData, attributes as CFDictionary, &error) else {
            Issue.record("public key import failed")
            return
        }
        #expect(SecKeyVerifySignature(
            publicKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs.raw as CFData,
            try root.children[2].bitStringBytes() as CFData,
            nil
        ))
    }

    // MARK: - Handshake

    @Test("ClientHello yields ServerHello, Certificate, ServerKeyExchange, ServerHelloDone")
    func serverFlight() async throws {
        let server = try HAPDTLSServer()
        let flight = try await firstFlight(server: server)
        #expect(flight.serverRandom.count == 32)
        #expect(flight.serverEphemeralPoint.count == 65)
        #expect(!(await server.isHandshakeComplete))
        #expect(await server.srtpKeys == nil)
    }

    @Test("full handshake completes, Finished verifies and SRTP keys match independent derivation")
    func fullHandshake() async throws {
        let server = try HAPDTLSServer()
        let completed = try await completeHandshake(server: server)
        guard let pair = await server.srtpKeys else {
            Issue.record("srtpKeys must be non-nil after handshake")
            return
        }
        #expect(pair.client != pair.server)
        #expect(pair.client.masterKey.count == 16)
        #expect(pair.client.masterSalt.count == 12)
        #expect(pair.server.masterKey.count == 16)
        #expect(pair.server.masterSalt.count == 12)
        // RFC 5764 §4.2 TLS exporter: the per-association context value is
        // empty, so the seed is just client_random + server_random. The 56
        // bytes are ordered client key, server key, client salt, server salt.
        let exported = prf(secret: completed.masterSecret, label: "EXTRACTOR-dtls_srtp", seed: completed.clientRandom + completed.serverRandom, length: 56)
        let exportedBytes = [UInt8](exported)
        #expect(pair.client.masterKey == Data(exportedBytes[0..<16]))
        #expect(pair.server.masterKey == Data(exportedBytes[16..<32]))
        #expect(pair.client.masterSalt == Data(exportedBytes[32..<44]))
        #expect(pair.server.masterSalt == Data(exportedBytes[44..<56]))
    }

    @Test("tampered Finished is rejected")
    func tamperedFinished() async throws {
        let server = try HAPDTLSServer()
        await #expect(throws: HAPDTLSError.finishedVerificationFailed) {
            _ = try await completeHandshake(server: server, tamperFinished: true)
        }
    }

    @Test("unsupported cipher suite and missing extensions are rejected")
    func rejections() async throws {
        let badSuite = try HAPDTLSServer()
        await #expect(throws: HAPDTLSError.unsupportedCipherSuite) {
            _ = try await badSuite.handleDatagram(makeClientHello(suites: [0x002F]))
        }
        let badProfile = try HAPDTLSServer()
        await #expect(throws: HAPDTLSError.missingSRTPProfile) {
            _ = try await badProfile.handleDatagram(makeClientHello(profiles: [0x0001]))
        }
        let badGroup = try HAPDTLSServer()
        await #expect(throws: HAPDTLSError.missingSupportedGroup) {
            _ = try await badGroup.handleDatagram(makeClientHello(groups: [0x0018]))
        }
        let badAlgorithm = try HAPDTLSServer()
        await #expect(throws: HAPDTLSError.missingSignatureAlgorithm) {
            _ = try await badAlgorithm.handleDatagram(makeClientHello(algorithms: [0x0401]))
        }
        let missingExtension = try HAPDTLSServer()
        // Build a ClientHello with no extensions by hand.
        var body: [UInt8] = []
        appendU16(0xFEFD, to: &body)
        body += [UInt8](repeating: 1, count: 32)
        body.append(0)
        body.append(0)
        appendU16(2, to: &body)
        appendU16(0xC02B, to: &body)
        body.append(1)
        body.append(0)
        let noExtensions = record(type: 22, epoch: 0, sequence: 0, payload: handshake(type: 1, sequence: 0, body: Data(body)))
        await #expect(throws: HAPDTLSError.missingExtension(14)) {
            _ = try await missingExtension.handleDatagram(noExtensions)
        }
    }

    @Test("fragmented handshake messages are rejected")
    func fragmentedHandshake() async throws {
        let server = try HAPDTLSServer()
        let clientHello = makeClientHello()
        let payload = parseRecords(clientHello)[0].payload
        var bytes = [UInt8](payload)
        // Set fragment length one short of the declared length.
        bytes[10] &-= 1
        let fragmented = record(type: 22, epoch: 0, sequence: 0, payload: Data(bytes))
        await #expect(throws: HAPDTLSError.fragmentedHandshake) {
            _ = try await server.handleDatagram(fragmented)
        }
    }

    // MARK: - Application data

    @Test("application data round-trips in both directions")
    func applicationDataRoundTrip() async throws {
        let fresh = try HAPDTLSServer()
        await #expect(throws: HAPDTLSError.handshakeNotComplete) {
            _ = try await fresh.sendApplicationData(Data("too early".utf8))
        }

        let server = try HAPDTLSServer()
        let completed = try await completeHandshake(server: server)

        // Outbound: server encrypts, test decrypts manually with the
        // independently derived server write key / IV and nonce.
        for (sequence, plaintext) in [(0, Data("hello dtls".utf8)), (1, Data("second".utf8))] as [(UInt64, Data)] {
            let datagram = try await server.sendApplicationData(plaintext)
            let records = parseRecords(datagram)
            #expect(records.count == 1)
            #expect(records[0].type == 23)
            #expect(records[0].epoch == 1)
            // The server Finished already consumed epoch-1 sequence 0.
            #expect(records[0].sequence == UInt64(sequence) + 1)
            let opened = try decryptGCM(
                type: 23,
                key: completed.serverWriteKey, salt: completed.serverWriteIV,
                epoch: 1, sequence: records[0].sequence, payload: records[0].payload
            )
            #expect(opened == plaintext)
        }

        // Inbound: client encrypts with the client write key, server returns plaintext.
        for sequence in [UInt64(0), 1] {
            let plaintext = Data("client-\(sequence)".utf8)
            let encrypted = try encryptGCM(
                type: 23,
                key: completed.clientWriteKey, salt: completed.clientWriteIV,
                epoch: 1, sequence: sequence, plaintext: plaintext
            )
            let responses = try await server.handleDatagram(
                record(type: 23, epoch: 1, sequence: sequence, payload: encrypted)
            )
            #expect(responses == [plaintext])
        }
    }
}

private extension Array {
    func prepended(_ element: Element) -> [Element] { [element] + self }
}
