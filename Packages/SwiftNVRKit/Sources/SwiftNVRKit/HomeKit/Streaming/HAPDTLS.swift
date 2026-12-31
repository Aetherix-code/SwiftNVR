import CommonCrypto
import CryptoKit
import Foundation
import os
import Security

// DTLS 1.2 server for DTLS-SRTP (WebRTC), standalone: no sockets. The caller
// feeds inbound datagrams to `handleDatagram` and sends back the datagrams it
// returns; `sendApplicationData` encrypts one outgoing application record.
// Only `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256` (0xC02B) is accepted, with
// secp256r1 and `ecdsa_secp256r1_sha256`. The long-term key is a fresh
// in-memory P-256 `SecKey` (never keychain-persisted); the ephemeral ECDH
// key is a CryptoKit `P256.KeyAgreement` key. Handshake fragmentation is
// rejected (flights are expected unfragmented, as with WebRTC clients).
//
// Two RFC ambiguities in the original brief were resolved deliberately:
// - GCM nonce: RFC 5288's `salt[4] || nonce_explicit[8]` construction, where
//   in DTLS `nonce_explicit` is the 64-bit `epoch || sequence48`. The brief's
//   "salt XOR (8 zero bytes || seq48)" is 14 bytes and cannot be a 12-byte
//   GCM nonce, and RFC 5077 is about session resumption; the construction
//   below is the one browsers/OpenSSL use.
// - SRTP keys: derived through the RFC 5764 TLS exporter
//   ("EXTRACTOR-dtls_srtp", context = SRTP protocol ID 0x0001 + cipher
//   suite 0xC02B), returning client/server write key (16) + salt (14).

public enum HAPDTLSError: Error, Equatable, Sendable {
    case keyGenerationFailed
    case certificateGenerationFailed
    case signingFailed
    case randomGenerationFailed
    case truncatedRecord
    case truncatedHandshake
    case unsupportedVersion(UInt16)
    case unsupportedCipherSuite
    case missingExtension(UInt16)
    case missingSRTPProfile
    case missingSupportedGroup
    case missingSignatureAlgorithm
    case malformedHandshake(String)
    case fragmentedHandshake
    case unexpectedRecordType(UInt8)
    case unexpectedHandshakeType(UInt8)
    case handshakeNotComplete
    case decryptionFailed
    case finishedVerificationFailed
    case invalidChangeCipherSpec
    case keyAgreementFailed
    case invalidKeyMaterialLength(Int)
    case cryptoFailure
}

/// SRTP master keys for both directions of one DTLS-SRTP association.
/// `client` is the key material for packets *written by the client* (used to
/// unprotect inbound SRTP) and `server` for packets written by this server.
public struct HAPSRTPPair: Sendable, Equatable {
    public let client: HAPSRTPKeys
    public let server: HAPSRTPKeys

    public init(client: HAPSRTPKeys, server: HAPSRTPKeys) {
        self.client = client
        self.server = server
    }
}

// MARK: - DER (minimal, mirrored from HKSVIngestProvisioning's HKSVDer)

private enum HAPDTLSDer {
    static func length(_ count: Int) -> Data {
        precondition(count >= 0)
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

    static func integer(magnitude: [UInt8]) -> Data {
        var bytes = magnitude
        while bytes.count > 1, bytes.first == 0, bytes[1] & 0x80 == 0 {
            bytes.removeFirst()
        }
        if bytes.isEmpty { bytes = [0] }
        if bytes.first! & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(tag: 0x02, content: Data(bytes))
    }

    static func integer(_ value: Int) -> Data {
        guard value > 0 else { return integer(magnitude: [0]) }
        var bytes: [UInt8] = []
        var remaining = value
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xff), at: 0)
            remaining >>= 8
        }
        return integer(magnitude: bytes)
    }

    static func octetString(_ data: Data) -> Data { tlv(tag: 0x04, content: data) }

    static func bitString(_ data: Data) -> Data {
        tlv(tag: 0x03, content: Data([0]) + data)
    }

    static func oid(_ arcs: [Int]) throws -> Data {
        guard arcs.count >= 2, (0...2).contains(arcs[0]) else {
            throw HAPDTLSError.certificateGenerationFailed
        }
        var bytes: [UInt8] = []
        appendBase128(arcs[0] * 40 + arcs[1], to: &bytes)
        for arc in arcs.dropFirst(2) { appendBase128(arc, to: &bytes) }
        return tlv(tag: 0x06, content: Data(bytes))
    }

    static func utf8String(_ string: String) -> Data {
        tlv(tag: 0x0c, content: Data(string.utf8))
    }

    static func boolean(_ value: Bool) -> Data {
        tlv(tag: 0x01, content: Data([value ? 0xff : 0x00]))
    }

    static func null() -> Data { tlv(tag: 0x05, content: Data()) }

    static func contextConstructed(tagNumber: Int, content: Data) -> Data {
        precondition((0...30).contains(tagNumber))
        return tlv(tag: UInt8(0xa0 | tagNumber), content: content)
    }

    static func algorithmIdentifier(oid arcs: [Int]) throws -> Data {
        // ECDSA algorithm identifiers carry no parameters (RFC 5480);
        // a NULL parameter is rejected by strict parsers.
        sequence([try oid(arcs)])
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
            for index in 0..<(stack.count - 1) { stack[index] |= 0x80 }
        }
        bytes += stack
    }
}

// MARK: - Server

public actor HAPDTLSServer {
    private static let dtlsLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")

    public static let cipherSuite: UInt16 = 0xC02B // TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256
    public static let dtlsVersion: UInt16 = 0xFEFD // DTLS 1.2

    /// DTLS 1.2 stacks commonly put 0xFEFF (the DTLS 1.0 marker) in
    /// record headers and ClientHello bodies; accept both.
    static func isSupportedVersion(_ version: UInt16) -> Bool {
        version == 0xFEFD || version == 0xFEFF
    }
    public static let curveID: UInt16 = 0x0017 // secp256r1
    public static let signatureAlgorithm: UInt16 = 0x0403 // ecdsa_secp256r1_sha256
    public static let srtpProfile: UInt16 = 0x0001 // SRTP_AES128_CM_HMAC_SHA1_80

    public nonisolated let certificateDER: Data
    public nonisolated let fingerprintSHA256: String

    private let signingKey: SecKey
    private let publicKeyPoint: Data

    private enum Phase: Sendable {
        case awaitingClientHello
        case awaitingClientKeyExchange
        case awaitingChangeCipherSpec
        case awaitingFinished
        case complete
        case failed
    }

    private var phase: Phase = .awaitingClientHello
    private var clientRandom: Data?
    private var serverRandom: Data?
    private var clientSessionID: Data?
    private var ephemeralPrivateKey: P256.KeyAgreement.PrivateKey?
    private var masterSecret: Data?
    private var clientWriteKey: Data?
    private var serverWriteKey: Data?
    private var clientWriteIV: Data?
    private var serverWriteIV: Data?
    private var pendingSRTPKeys: HAPSRTPPair?
    private var storedSRTPKeys: HAPSRTPPair?
    private var transcript: SHA256 = SHA256()
    private var writeSequenceEpoch0: UInt64 = 0
    private var writeSequenceEpoch1: UInt64 = 0
    private var nextHandshakeSequence: UInt16 = 0

    public var isHandshakeComplete: Bool { phase == .complete }
    public var srtpKeys: HAPSRTPPair? { storedSRTPKeys }

    public init() throws {
        let material = try Self.makeSelfSignedCertificate()
        self.certificateDER = material.certificateDER
        self.fingerprintSHA256 = material.fingerprint
        self.signingKey = material.privateKey
        self.publicKeyPoint = material.publicKeyPoint
    }

    // MARK: Application data

    public func sendApplicationData(_ plaintext: Data) throws -> Data {
        guard phase == .complete, let key = serverWriteKey, let salt = serverWriteIV else {
            throw HAPDTLSError.handshakeNotComplete
        }
        return try nextEpoch1Record(type: 23, payload: plaintext, key: key, salt: salt)
    }

    // MARK: Datagram handling

    public func handleDatagram(_ data: Data) async throws -> [Data] {
        let bytes = [UInt8](data)
        var outgoing: [Data] = []
        var offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 13 else { throw HAPDTLSError.truncatedRecord }
            let type = bytes[offset]
            let version = Self.u16(bytes, at: offset + 1)
            let epoch = Self.u16(bytes, at: offset + 3)
            let sequence = Self.u48(bytes, at: offset + 5)
            let length = Int(Self.u16(bytes, at: offset + 11))
            guard Self.isSupportedVersion(version) else { throw HAPDTLSError.unsupportedVersion(version) }
            guard bytes.count - offset - 13 >= length else { throw HAPDTLSError.truncatedRecord }
            let payload = Data(bytes[(offset + 13)..<(offset + 13 + length)])
            offset += 13 + length
            switch (type, epoch) {
            case (22, 0):
                // Every unencrypted handshake message travels in a
                // type-22 record; demultiplex by handshake message type.
                let handshake = try Self.parseHandshake(payload: payload)
                switch handshake.type {
                case 1:
                    outgoing.append(try handleClientHello(payload: payload))
                case 16:
                    try handleClientKeyExchange(payload: payload)
                default:
                    throw HAPDTLSError.unexpectedHandshakeType(handshake.type)
                }
            case (20, 0):
                try handleChangeCipherSpec(payload: payload)
            case (22, 1):
                outgoing.append(try handleClientFinished(payload: payload, sequence: sequence))
            case (23, 1):
                outgoing.append(try handleApplicationData(payload: payload, sequence: sequence))
            case (23, 0):
                throw HAPDTLSError.unexpectedRecordType(type)
            default:
                throw HAPDTLSError.unexpectedRecordType(type)
            }
        }
        return outgoing
    }

    // MARK: Handshake: ClientHello -> server flight

    private func handleClientHello(payload: Data) throws -> Data {
        guard phase == .awaitingClientHello else {
            throw HAPDTLSError.unexpectedHandshakeType(1)
        }
        let message = try Self.parseHandshake(payload: payload)
        guard message.type == 1 else { throw HAPDTLSError.unexpectedHandshakeType(message.type) }
        let hello = try Self.parseClientHello(body: message.body)
        guard hello.cipherSuites.contains(Self.cipherSuite) else {
            throw HAPDTLSError.unsupportedCipherSuite
        }
        guard let useSRTP = hello.extensions[14] else { throw HAPDTLSError.missingExtension(14) }
        let offeredProfiles = try Self.useSRTPProfiles(useSRTP)
        Self.dtlsLog.notice("HAPDTLS ClientHello cipherSuites=\(hello.cipherSuites.map { String(format: "%04x", $0) }.joined(separator: ","), privacy: .public) srtpProfiles=\(offeredProfiles.map { String(format: "%04x", $0) }.joined(separator: ","), privacy: .public) extTypes=\(Array(hello.extensions.keys).sorted().map(String.init).joined(separator: ","), privacy: .public)")
        guard offeredProfiles.contains(Self.srtpProfile) else {
            throw HAPDTLSError.missingSRTPProfile
        }
        guard let groups = hello.extensions[10] else { throw HAPDTLSError.missingExtension(10) }
        guard try Self.supportedGroups(groups).contains(Self.curveID) else {
            throw HAPDTLSError.missingSupportedGroup
        }
        guard let algorithms = hello.extensions[13] else { throw HAPDTLSError.missingExtension(13) }
        guard try Self.signatureAlgorithms(algorithms).contains(Self.signatureAlgorithm) else {
            throw HAPDTLSError.missingSignatureAlgorithm
        }

        // Transcript covers the ClientHello exactly as received.
        transcript.update(data: payload)
        clientRandom = hello.random
        clientSessionID = hello.sessionID
        serverRandom = try Self.makeServerRandom()

        // Always mint a fresh session ID: echoing the ClientHello's ID
        // signals resumption to BoringSSL, which aborts with
        // illegal_parameter when there is no cached session.
        let serverHello = try makeServerHello(
            sessionID: try Self.randomData(32),
            includeRenegotiationInfo: hello.extensions[65281] != nil
        )
        var flight = [serverHello]

        let certificateMessage = try makeCertificateMessage()
        flight.append(certificateMessage)

        let ephemeral = P256.KeyAgreement.PrivateKey()
        ephemeralPrivateKey = ephemeral
        // CryptoKit KeyAgreement raw representations are X||Y (64 bytes);
        // DTLS ECPoint is the uncompressed point with a 0x04 prefix.
        let keyExchange = try makeServerKeyExchange(
            ephemeralPublic: Data([0x04]) + ephemeral.publicKey.rawRepresentation
        )
        flight.append(keyExchange)

        flight.append(makeHandshakeMessage(type: 14, body: Data()))

        var datagram = Data()
        for handshake in flight {
            datagram += nextEpoch0Record(type: 22, payload: handshake)
        }
        phase = .awaitingClientKeyExchange
        return datagram
    }

    private func makeServerHello(sessionID: Data, includeRenegotiationInfo: Bool = false) throws -> Data {
        guard let random = serverRandom else { throw HAPDTLSError.cryptoFailure }
        var body: [UInt8] = []
        Self.appendU16(Self.dtlsVersion, to: &body)
        body += [UInt8](random)
        body.append(UInt8(sessionID.count))
        body += [UInt8](sessionID)
        Self.appendU16(Self.cipherSuite, to: &body)
        body.append(0) // compression: null
        // use_srtp: one profile (0x0001), length-prefixed profile IDs
        // plus an empty u8-length-prefixed use_mki field, as BoringSSL
        // emits it.
        var useSRTP: [UInt8] = []
        Self.appendU16(2, to: &useSRTP)
        Self.appendU16(Self.srtpProfile, to: &useSRTP)
        useSRTP.append(0) // empty use_mki
        // Only use_srtp is echoed unconditionally: signature_algorithms
        // and supported_groups must not appear in a ServerHello, and
        // ec_point_format is not required.
        var extensions: [UInt8] = []
        Self.appendU16(14, to: &extensions)
        Self.appendU16(UInt16(useSRTP.count), to: &extensions)
        extensions += useSRTP
        if includeRenegotiationInfo {
            // RFC 5746: echo an empty renegotiation_info extension when
            // the ClientHello carried one.
            Self.appendU16(65281, to: &extensions)
            Self.appendU16(1, to: &extensions)
            extensions.append(0)
        }
        // extended_master_secret (23) is deliberately not echoed: the
        // master secret then uses the standard clientRandom +
        // serverRandom derivation, which every client stack accepts.
        Self.appendU16(UInt16(extensions.count), to: &body)
        body += extensions
        return makeHandshakeMessage(type: 2, body: Data(body))
    }

    private func makeCertificateMessage() throws -> Data {
        var body: [UInt8] = []
        // The certificate_list length covers the per-certificate length
        // prefix as well as the certificate itself.
        Self.appendU24(certificateDER.count + 3, to: &body)
        Self.appendU24(certificateDER.count, to: &body)
        body += [UInt8](certificateDER)
        return makeHandshakeMessage(type: 11, body: Data(body))
    }

    private func makeServerKeyExchange(ephemeralPublic: Data) throws -> Data {
        guard let clientRandom, let serverRandom else { throw HAPDTLSError.cryptoFailure }
        guard ephemeralPublic.count == 65, ephemeralPublic.first == 0x04 else {
            throw HAPDTLSError.keyAgreementFailed
        }
        // RFC 4492 §5.4: signed_params = client_random || server_random ||
        // ServerKeyExchange.params, where params is the ECParameters
        // (curve_type 3 || named_curve) + ECPoint (1-byte length || point).
        var params: [UInt8] = [0x03]
        Self.appendU16(Self.curveID, to: &params)
        params.append(UInt8(ephemeralPublic.count))
        params += [UInt8](ephemeralPublic)
        let signedData = [UInt8](clientRandom) + [UInt8](serverRandom) + params
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            signingKey,
            .ecdsaSignatureMessageX962SHA256,
            Data(signedData) as CFData,
            &error
        ) else { throw HAPDTLSError.signingFailed }
        var body = Data(params)
        Self.appendU16(Self.signatureAlgorithm, to: &body)
        Self.appendU16(UInt16((signature as Data).count), to: &body)
        body += (signature as Data)
        return makeHandshakeMessage(type: 12, body: body)
    }

    // MARK: Handshake: ClientKeyExchange / CCS / Finished

    private func handleClientKeyExchange(payload: Data) throws {
        guard phase == .awaitingClientKeyExchange else {
            throw HAPDTLSError.unexpectedHandshakeType(16)
        }
        let message = try Self.parseHandshake(payload: payload)
        guard message.type == 16 else { throw HAPDTLSError.unexpectedHandshakeType(message.type) }
        let bytes = [UInt8](message.body)
        guard bytes.count >= 2, Int(bytes[0]) == bytes.count - 1, bytes.count - 1 == 65, bytes[1] == 0x04,
              let clientRandom, let serverRandom, let ephemeral = ephemeralPrivateKey else {
            throw HAPDTLSError.malformedHandshake("ClientKeyExchange must carry one 65-byte uncompressed point")
        }
        transcript.update(data: payload)

        let peerPublic: P256.KeyAgreement.PublicKey
        do {
            // CryptoKit wants bare X||Y; bytes[1] is the 0x04 prefix.
            peerPublic = try P256.KeyAgreement.PublicKey(rawRepresentation: Data(bytes[2...]))
        } catch {
            throw HAPDTLSError.keyAgreementFailed
        }
        let sharedSecret: Data
        do {
            let secret = try ephemeral.sharedSecretFromKeyAgreement(with: peerPublic)
            sharedSecret = secret.withUnsafeBytes { Data($0) }
        } catch {
            throw HAPDTLSError.keyAgreementFailed
        }
        guard sharedSecret.count == 32 else { throw HAPDTLSError.keyAgreementFailed }
        // The extended_master_secret extension is deliberately not
        // negotiated (see makeServerHello), so the standard
        // clientRandom + serverRandom derivation applies.
        let derivedMaster = try Self.prf(
            secret: sharedSecret, label: "master secret",
            seed: clientRandom + serverRandom, length: 48
        )
        masterSecret = derivedMaster
        let keyBlock = try Self.prf(
            secret: derivedMaster, label: "key expansion",
            seed: serverRandom + clientRandom, length: 40
        )
        guard keyBlock.count == 40 else { throw HAPDTLSError.invalidKeyMaterialLength(keyBlock.count) }
        let keyBytes = [UInt8](keyBlock)
        clientWriteKey = Data(keyBytes[0..<16])
        serverWriteKey = Data(keyBytes[16..<32])
        clientWriteIV = Data(keyBytes[32..<36])
        serverWriteIV = Data(keyBytes[36..<40])

        // SRTP keying material via the RFC 5764 TLS exporter ("EXTRACTOR-dtls_srtp"),
        // as real WebRTC clients use. Context: SRTP protocol ID (0x0001) followed
        // by the negotiated cipher suite (0xC02B). The exporter returns 60 bytes:
        // client write key (16), client write salt (14), server write key (16),
        // server write salt (14).
        var exporterContext = Data([0x00, 0x01, 0xC0, 0x2B])
        exporterContext += clientRandom + serverRandom
        let exported = try Self.prf(secret: derivedMaster, label: "EXTRACTOR-dtls_srtp", seed: exporterContext, length: 60)
        let exportedBytes = [UInt8](exported)
        pendingSRTPKeys = try HAPSRTPPair(
            client: HAPSRTPKeys(
                masterKey: Data(exportedBytes[0..<16]),
                masterSalt: Data(exportedBytes[16..<30])
            ),
            server: HAPSRTPKeys(
                masterKey: Data(exportedBytes[30..<46]),
                masterSalt: Data(exportedBytes[46..<60])
            )
        )
        phase = .awaitingChangeCipherSpec
    }

    private func handleChangeCipherSpec(payload: Data) throws {
        guard phase == .awaitingChangeCipherSpec else {
            throw HAPDTLSError.invalidChangeCipherSpec
        }
        guard payload == Data([0x01]) else { throw HAPDTLSError.invalidChangeCipherSpec }
        phase = .awaitingFinished
    }

    private func handleClientFinished(payload: Data, sequence: UInt64) throws -> Data {
        guard phase == .awaitingFinished, let master = masterSecret,
              let key = clientWriteKey, let salt = clientWriteIV else {
            throw HAPDTLSError.handshakeNotComplete
        }
        let plaintext: Data
        do {
            plaintext = try Self.decryptGCM(key: key, salt: salt, type: 22, epoch: 1, sequence: sequence, payload: payload)
        } catch let error as HAPDTLSError {
            phase = .failed
            throw error
        } catch {
            phase = .failed
            throw HAPDTLSError.decryptionFailed
        }
        let message = try Self.parseHandshake(payload: plaintext)
        guard message.type == 20, message.body.count == 12 else {
            phase = .failed
            throw HAPDTLSError.malformedHandshake("Finished must carry 12-byte verify_data")
        }
        let snapshot = transcript
        let expected = try Self.prf(
            secret: master, label: "client finished",
            seed: Data(snapshot.finalize()), length: 12
        )
        guard Self.constantTimeEquals([UInt8](expected), [UInt8](message.body)) else {
            phase = .failed
            throw HAPDTLSError.finishedVerificationFailed
        }
        // Only now does the client's Finished enter the transcript.
        transcript.update(data: plaintext)
        phase = .complete
        storedSRTPKeys = pendingSRTPKeys

        let changeCipher = nextEpoch0Record(type: 20, payload: Data([0x01]))
        let serverSnapshot = transcript
        let verifyData = try Self.prf(
            secret: master, label: "server finished",
            seed: Data(serverSnapshot.finalize()), length: 12
        )
        let finished = makeHandshakeMessage(type: 20, body: verifyData)
        guard let serverKey = serverWriteKey, let serverSalt = serverWriteIV else {
            throw HAPDTLSError.handshakeNotComplete
        }
        let finishedRecord = try nextEpoch1Record(type: 22, payload: finished, key: serverKey, salt: serverSalt)
        return changeCipher + finishedRecord
    }

    private func handleApplicationData(payload: Data, sequence: UInt64) throws -> Data {
        guard phase == .complete, let key = clientWriteKey, let salt = clientWriteIV else {
            throw HAPDTLSError.handshakeNotComplete
        }
        do {
            return try Self.decryptGCM(key: key, salt: salt, type: 23, epoch: 1, sequence: sequence, payload: payload)
        } catch let error as HAPDTLSError {
            throw error
        } catch {
            throw HAPDTLSError.decryptionFailed
        }
    }

    // MARK: Record / handshake construction

    private func makeHandshakeMessage(type: UInt8, body: Data) -> Data {
        let sequence = nextHandshakeSequence
        nextHandshakeSequence &+= 1
        var header: [UInt8] = [type]
        Self.appendU24(body.count, to: &header)
        Self.appendU16(sequence, to: &header)
        Self.appendU24(0, to: &header) // fragment offset
        Self.appendU24(body.count, to: &header) // fragment length
        let wire = Data(header) + body
        transcript.update(data: wire)
        return wire
    }

    private func nextEpoch0Record(type: UInt8, payload: Data) -> Data {
        let sequence = writeSequenceEpoch0
        writeSequenceEpoch0 &+= 1
        return Self.record(type: type, epoch: 0, sequence: sequence, payload: payload)
    }

    private func nextEpoch1Record(type: UInt8, payload: Data, key: Data, salt: Data) throws -> Data {
        let sequence = writeSequenceEpoch1
        // RFC 5246 §6.2.3.3: the AEAD additional data is
        // seq_num + type + version + plaintext length (not the wire
        // record header); the explicit nonce (epoch || sequence) is
        // prepended to the ciphertext.
        let explicitNonce = Self.explicitNonce(epoch: 1, sequence: sequence)
        let sealed = try AES.GCM.seal(
            payload,
            using: SymmetricKey(data: key),
            nonce: try Self.gcmNonce(salt: salt, epoch: 1, sequence: sequence),
            authenticating: Self.aeadAdditionalData(type: type, epoch: 1, sequence: sequence, plaintextLength: payload.count)
        )
        writeSequenceEpoch1 &+= 1
        let header = Self.recordHeader(type: type, epoch: 1, sequence: sequence, length: explicitNonce.count + payload.count + 16)
        return header + explicitNonce + Data(sealed.ciphertext + sealed.tag)
    }

    private static func explicitNonce(epoch: UInt16, sequence: UInt64) -> Data {
        var nonce: [UInt8] = []
        appendU16(epoch, to: &nonce)
        for shift in stride(from: 40, through: 0, by: -8) {
            nonce.append(UInt8((sequence >> shift) & 0xff))
        }
        return Data(nonce)
    }

    private static func recordHeader(type: UInt8, epoch: UInt16, sequence: UInt64, length: Int) -> Data {
        var header: [UInt8] = [type]
        appendU16(dtlsVersion, to: &header)
        appendU16(epoch, to: &header)
        for shift in stride(from: 40, through: 0, by: -8) {
            header.append(UInt8((sequence >> shift) & 0xff))
        }
        appendU16(UInt16(length), to: &header)
        return Data(header)
    }

    private static func record(type: UInt8, epoch: UInt16, sequence: UInt64, payload: Data) -> Data {
        recordHeader(type: type, epoch: epoch, sequence: sequence, length: payload.count) + payload
    }

    // RFC 5246 §6.2.3.3 additional data: the 64-bit sequence number
    // (epoch || sequence48), then type, version, and the plaintext
    // length — distinct from the wire record header layout.
    private static func aeadAdditionalData(type: UInt8, epoch: UInt16, sequence: UInt64, plaintextLength: Int) -> Data {
        var aad: [UInt8] = []
        appendU16(epoch, to: &aad)
        for shift in stride(from: 40, through: 0, by: -8) {
            aad.append(UInt8((sequence >> shift) & 0xff))
        }
        aad.append(type)
        appendU16(dtlsVersion, to: &aad)
        appendU16(UInt16(plaintextLength), to: &aad)
        return Data(aad)
    }

    // RFC 5288: 12-byte nonce = salt[4] || nonce_explicit[8]; in DTLS
    // nonce_explicit is the 64-bit epoch || sequence48.
    private static func gcmNonce(salt: Data, epoch: UInt16, sequence: UInt64) throws -> AES.GCM.Nonce {
        guard salt.count == 4 else { throw HAPDTLSError.invalidKeyMaterialLength(salt.count) }
        var nonce: [UInt8] = [UInt8](salt)
        appendU16(epoch, to: &nonce)
        for shift in stride(from: 40, through: 0, by: -8) {
            nonce.append(UInt8((sequence >> shift) & 0xff))
        }
        return try AES.GCM.Nonce(data: Data(nonce))
    }

    private static func decryptGCM(key: Data, salt: Data, type: UInt8, epoch: UInt16, sequence: UInt64, payload: Data) throws -> Data {
        // RFC 5288: payload = explicit nonce (8) || ciphertext || tag (16).
        guard payload.count >= 8 + 16 else { throw HAPDTLSError.decryptionFailed }
        let box: AES.GCM.SealedBox
        do {
            // RFC 5288: the first 8 bytes are the peer's nonce_explicit,
            // which need not equal epoch || sequence (it MAY be the
            // sequence number; some stacks send a random value). Use
            // the bytes as sent to build the nonce.
            var nonce: [UInt8] = [UInt8](salt)
            nonce += [UInt8](payload.prefix(8))
            box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: Data(nonce)),
                ciphertext: payload.dropFirst(8).prefix(payload.count - 8 - 16),
                tag: payload.suffix(16)
            )
            let aad = aeadAdditionalData(type: type, epoch: epoch, sequence: sequence, plaintextLength: payload.count - 8 - 16)
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch let error as HAPDTLSError {
            throw error
        } catch {
            throw HAPDTLSError.decryptionFailed
        }
    }

    // MARK: Parsing

    private struct HandshakeMessage {
        var type: UInt8
        var body: Data
    }

    private static func parseHandshake(payload: Data) throws -> HandshakeMessage {
        let bytes = [UInt8](payload)
        guard bytes.count >= 12 else { throw HAPDTLSError.truncatedHandshake }
        let type = bytes[0]
        let length = Int(u24(bytes, at: 1))
        let fragmentOffset = Int(u24(bytes, at: 6))
        let fragmentLength = Int(u24(bytes, at: 9))
        guard fragmentOffset == 0, fragmentLength == length else {
            throw HAPDTLSError.fragmentedHandshake
        }
        guard bytes.count == 12 + length else { throw HAPDTLSError.truncatedHandshake }
        return HandshakeMessage(type: type, body: Data(bytes[12...]))
    }

    private struct ClientHello {
        var random: Data
        var sessionID: Data
        var cipherSuites: [UInt16]
        var extensions: [UInt16: Data]
    }

    private static func parseClientHello(body: Data) throws -> ClientHello {
        let bytes = [UInt8](body)
        var offset = 0
        func take(_ count: Int) throws -> [UInt8] {
            guard bytes.count - offset >= count else { throw HAPDTLSError.truncatedHandshake }
            defer { offset += count }
            return Array(bytes[offset..<(offset + count)])
        }
        let version = bytes.count >= 2 ? u16(bytes, at: 0) : 0
        guard isSupportedVersion(version) else { throw HAPDTLSError.unsupportedVersion(version) }
        _ = try take(2)
        let random = Data(try take(32))
        let sessionID = Data(try take(Int(try take(1)[0])))
        let cookieLength = Int(try take(1)[0])
        _ = try take(cookieLength)
        let suiteLength = Int(u16(try take(2), at: 0))
        guard suiteLength % 2 == 0, bytes.count - offset >= suiteLength else {
            throw HAPDTLSError.truncatedHandshake
        }
        var suites: [UInt16] = []
        for index in stride(from: offset, to: offset + suiteLength, by: 2) {
            suites.append(u16(bytes, at: index))
        }
        offset += suiteLength
        let compressionLength = Int(try take(1)[0])
        _ = try take(compressionLength)
        var extensions: [UInt16: Data] = [:]
        if offset < bytes.count {
            let extensionsLength = Int(u16(try take(2), at: 0))
            guard bytes.count - offset == extensionsLength else {
                throw HAPDTLSError.truncatedHandshake
            }
            while offset < bytes.count {
                let type = u16(try take(2), at: 0)
                let length = Int(u16(try take(2), at: 0))
                extensions[type] = Data(try take(length))
            }
        }
        return ClientHello(random: random, sessionID: sessionID, cipherSuites: suites, extensions: extensions)
    }

    private static func useSRTPProfiles(_ data: Data) throws -> [UInt16] {
        // BoringSSL/libwebrtc form: a u16-length-prefixed profile-ID
        // vector followed by a u8-length-prefixed (empty) use_mki field.
        let bytes = [UInt8](data)
        guard bytes.count >= 3 else { throw HAPDTLSError.malformedHandshake("use_srtp too short") }
        let length = Int(u16(bytes, at: 0))
        guard length % 2 == 0, bytes.count >= 2 + length else { throw HAPDTLSError.malformedHandshake("use_srtp length mismatch") }
        let mkiLength = Int(bytes[2 + length])
        guard bytes.count == 2 + length + 1 + mkiLength else { throw HAPDTLSError.malformedHandshake("use_srtp mki length mismatch") }
        return (0..<(length / 2)).map { u16(bytes, at: 2 + $0 * 2) }
    }

    private static func supportedGroups(_ data: Data) throws -> [UInt16] {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, Int(u16(bytes, at: 0)) == bytes.count - 2 else {
            throw HAPDTLSError.malformedHandshake("supported_groups length mismatch")
        }
        return stride(from: 2, to: bytes.count, by: 2).map { u16(bytes, at: $0) }
    }

    private static func signatureAlgorithms(_ data: Data) throws -> [UInt16] {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, Int(u16(bytes, at: 0)) == bytes.count - 2 else {
            throw HAPDTLSError.malformedHandshake("signature_algorithms length mismatch")
        }
        return stride(from: 2, to: bytes.count, by: 2).map { u16(bytes, at: $0) }
    }

    // MARK: PRF (RFC 5246 §2.11, SHA-256)

    // RFC 5246 §2.11: the TLS 1.2 PRF is a single P_hash over the
    // whole secret (the split-half XOR form is TLS 1.1 only).
    private static func prf(secret: Data, label: String, seed: Data, length: Int) throws -> Data {
        guard length > 0, !secret.isEmpty else { throw HAPDTLSError.cryptoFailure }
        return pHash(key: secret, seed: Data(label.utf8) + seed, length: length)
    }

    private static func pHash(key: Data, seed: Data, length: Int) -> Data {
        var output = Data()
        var a = HMAC<SHA256>.authenticationCode(for: seed, using: SymmetricKey(data: key))
        while output.count < length {
            output += Data(HMAC<SHA256>.authenticationCode(for: Data(a) + seed, using: SymmetricKey(data: key)))
            a = HMAC<SHA256>.authenticationCode(for: Data(a), using: SymmetricKey(data: key))
        }
        return Data(output.prefix(length))
    }

    // MARK: Byte helpers

    static func u16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    static func u24(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2])
    }

    static func u48(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<6 { value = (value << 8) | UInt64(bytes[offset + index]) }
        return value
    }

    static func appendU16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    static func appendU16(_ value: UInt16, to bytes: inout Data) {
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    static func appendU24(_ value: Int, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 16) & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    static func constantTimeEquals(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }

    static func randomData(_ count: Int) throws -> Data {
        guard count > 0 else { throw HAPDTLSError.randomGenerationFailed }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(nil, count, baseAddress)
        }
        guard status == errSecSuccess else { throw HAPDTLSError.randomGenerationFailed }
        return Data(bytes)
    }

    static func makeServerRandom() throws -> Data {
        var random = [UInt8]()
        appendU32(UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)), to: &random)
        random += [UInt8](try randomData(28))
        return Data(random)
    }

    static func appendU32(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 24) & 0xff))
        bytes.append(UInt8((value >> 16) & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    // MARK: Self-signed certificate

    private struct CertificateMaterial {
        var certificateDER: Data
        var fingerprint: String
        var privateKey: SecKey
        var publicKeyPoint: Data
    }

    private static func makeSelfSignedCertificate() throws -> CertificateMaterial {
        var error: Unmanaged<CFError>?
        let parameters: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: NSNumber(value: 256),
            kSecAttrIsPermanent: NSNumber(value: false),
        ]
        guard let privateKey = SecKeyCreateRandomKey(parameters as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let external = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              external.count == 65, external.first == 0x04 else {
            throw HAPDTLSError.keyGenerationFailed
        }
        let spki = HAPDTLSDer.sequence([
            HAPDTLSDer.sequence([
                try HAPDTLSDer.oid([1, 2, 840, 10045, 2, 1]), // id-ecPublicKey
                try HAPDTLSDer.oid([1, 2, 840, 10045, 3, 1, 7]), // prime256v1
            ]),
            HAPDTLSDer.bitString(external),
        ])
        let name = HAPDTLSDer.sequence([
            HAPDTLSDer.set([
                HAPDTLSDer.sequence([
                    try HAPDTLSDer.oid([2, 5, 4, 3]), // commonName
                    HAPDTLSDer.utf8String("SwiftNVR"),
                ]),
            ]),
        ])
        let now = Date()
        let validity = HAPDTLSDer.sequence([
            utcTime(now.addingTimeInterval(-3600)),
            utcTime(now.addingTimeInterval(24 * 3600)),
        ])
        var subjectKeyIdentifier = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        _ = external.withUnsafeBytes { buffer in
            CC_SHA1(buffer.baseAddress, CC_LONG(external.count), &subjectKeyIdentifier)
        }
        let basicConstraints = try extensionEntry(
            oid: [2, 5, 29, 19], critical: true,
            value: HAPDTLSDer.sequence([HAPDTLSDer.boolean(false)])
        )
        let subjectKeyIdentifierExtension = try extensionEntry(
            oid: [2, 5, 29, 14], critical: false,
            value: HAPDTLSDer.octetString(Data(subjectKeyIdentifier))
        )
        let extensions = HAPDTLSDer.contextConstructed(
            tagNumber: 3,
            content: HAPDTLSDer.sequence([basicConstraints, subjectKeyIdentifierExtension])
        )
        let tbs = HAPDTLSDer.sequence([
            HAPDTLSDer.contextConstructed(tagNumber: 0, content: HAPDTLSDer.integer(2)), // v3
            HAPDTLSDer.integer(magnitude: [UInt8](try randomData(20))),
            try HAPDTLSDer.algorithmIdentifier(oid: [1, 2, 840, 10045, 4, 3, 2]), // ecdsa-with-SHA256
            name,
            validity,
            name,
            spki,
            extensions,
        ])
        var signError: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .ecdsaSignatureMessageX962SHA256,
            tbs as CFData,
            &signError
        ) as Data? else {
            throw HAPDTLSError.signingFailed
        }
        let certificate = HAPDTLSDer.sequence([
            tbs,
            try HAPDTLSDer.algorithmIdentifier(oid: [1, 2, 840, 10045, 4, 3, 2]),
            HAPDTLSDer.bitString(signature),
        ])
        let fingerprint = Data(SHA256.hash(data: certificate)).map { String(format: "%02X", $0) }.joined(separator: ":")
        return CertificateMaterial(
            certificateDER: certificate,
            fingerprint: fingerprint,
            privateKey: privateKey,
            publicKeyPoint: external
        )
    }

    private static func extensionEntry(oid: [Int], critical: Bool, value: Data) throws -> Data {
        var children: [Data] = [try HAPDTLSDer.oid(oid)]
        if critical { children.append(HAPDTLSDer.boolean(true)) }
        children.append(HAPDTLSDer.octetString(value))
        return HAPDTLSDer.sequence(children)
    }

    private static func utcTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return HAPDTLSDer.tlv(tag: 0x17, content: Data(formatter.string(from: date).utf8))
    }
}
