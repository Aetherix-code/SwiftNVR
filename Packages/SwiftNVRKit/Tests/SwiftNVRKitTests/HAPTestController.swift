import Foundation
@testable import SwiftNVRKit

enum TestControllerError: Error, Equatable {
    case unexpectedTLV(String)
    case pairingError(UInt8)
    case serverProofMismatch
    case accessorySignatureInvalid
    case invalidState(UInt8?)
}

struct TestAccessoryCredentials: Equatable {
    let identifier: String
    let ltpk: Data
}

/// Controller side of HAP Pair Setup, used by tests as a simulated iOS device.
struct TestControllerPairSetup {
    let setupCode: String
    let pairingIdentifier: String
    let ltskSeed: Data
    let ltpk: Data

    private(set) var salt = Data()
    private(set) var accessoryPublicKey = Data()
    private(set) var clientPrivateKey = Data()
    private(set) var clientPublicKey = Data()
    private(set) var clientProof = Data()
    private(set) var premasterSecret = Data()
    private(set) var srpSessionKey = Data()
    private(set) var encryptSessionKey = Data()

    init(setupCode: String, pairingIdentifier: String, seed: Data? = nil) {
        self.setupCode = setupCode
        self.pairingIdentifier = pairingIdentifier
        let seed = seed ?? HAPCrypto.randomBytes(32)
        self.ltskSeed = seed
        self.ltpk = HAPCrypto.ed25519PublicKey(forSeed: seed)!
    }

    func makeM1(method: UInt8 = 0) -> Data {
        TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([1])),
            TLV8.Item(type: HAPTLVType.method, value: Data([method])),
        ]).encoded
    }

    mutating func handleM2(_ data: Data) throws -> Data {
        let tlv = try TLV8(data: data)
        guard tlv.byte(ofType: HAPTLVType.state) == 2 else { throw TestControllerError.invalidState(tlv.byte(ofType: HAPTLVType.state)) }
        if let error = tlv.byte(ofType: HAPTLVType.error) { throw TestControllerError.pairingError(error) }
        guard let salt = tlv.value(ofType: HAPTLVType.salt), let accessoryPublicKey = tlv.value(ofType: HAPTLVType.publicKey) else {
            throw TestControllerError.unexpectedTLV("M2")
        }
        self.salt = salt
        self.accessoryPublicKey = accessoryPublicKey
        clientPrivateKey = HAPCrypto.randomBytes(32)
        clientPublicKey = HAPSRP.clientPublicKey(privateKey: clientPrivateKey)
        let x = HAPSRP.computeX(salt: salt, password: setupCode)
        guard let secret = HAPSRP.clientPremasterSecret(A: clientPublicKey, B: accessoryPublicKey, privateKey: clientPrivateKey, x: x) else {
            throw TestControllerError.unexpectedTLV("SRP premaster secret")
        }
        premasterSecret = secret
        srpSessionKey = HAPSRP.sessionKey(premasterSecret: secret)
        clientProof = HAPSRP.serverProofM1(A: clientPublicKey, B: accessoryPublicKey, salt: salt, sessionKey: srpSessionKey)
        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([3])),
            TLV8.Item(type: HAPTLVType.publicKey, value: clientPublicKey),
            TLV8.Item(type: HAPTLVType.proof, value: clientProof),
        ]).encoded
    }

    mutating func handleM4(_ data: Data) throws -> Data {
        let tlv = try TLV8(data: data)
        guard tlv.byte(ofType: HAPTLVType.state) == 4 else { throw TestControllerError.invalidState(tlv.byte(ofType: HAPTLVType.state)) }
        if let error = tlv.byte(ofType: HAPTLVType.error) { throw TestControllerError.pairingError(error) }
        guard let accessoryProof = tlv.value(ofType: HAPTLVType.proof) else { throw TestControllerError.unexpectedTLV("M4") }
        let expected = HAPSRP.proofM2(A: clientPublicKey, M1: clientProof, sessionKey: srpSessionKey)
        guard HAPCrypto.constantTimeEquals(expected, accessoryProof) else { throw TestControllerError.serverProofMismatch }
        encryptSessionKey = HAPCrypto.hkdfSHA512(
            inputKey: srpSessionKey,
            salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8),
            outputByteCount: 32
        )

        let controllerX = HAPCrypto.hkdfSHA512(
            inputKey: premasterSecret,
            salt: Data("Pair-Setup-Controller-Sign-Salt".utf8),
            info: Data("Pair-Setup-Controller-Sign-Info".utf8),
            outputByteCount: 32
        )
        let identifierData = Data(pairingIdentifier.utf8)
        let signature = try HAPCrypto.ed25519Sign(message: controllerX + identifierData + ltpk, seed: ltskSeed)
        let subTLV = TLV8([
            TLV8.Item(type: HAPTLVType.identifier, value: identifierData),
            TLV8.Item(type: HAPTLVType.publicKey, value: ltpk),
            TLV8.Item(type: HAPTLVType.signature, value: signature),
        ]).encoded
        let sealed = try HAPCrypto.chacha20Poly1305Seal(
            key: encryptSessionKey,
            nonce: HAPCrypto.pairingNonce("PS-Msg05"),
            plaintext: subTLV
        )
        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([5])),
            TLV8.Item(type: HAPTLVType.encryptedData, value: sealed),
        ]).encoded
    }

    mutating func handleM6(_ data: Data) throws -> TestAccessoryCredentials {
        let tlv = try TLV8(data: data)
        guard tlv.byte(ofType: HAPTLVType.state) == 6 else { throw TestControllerError.invalidState(tlv.byte(ofType: HAPTLVType.state)) }
        if let error = tlv.byte(ofType: HAPTLVType.error) { throw TestControllerError.pairingError(error) }
        guard let encrypted = tlv.value(ofType: HAPTLVType.encryptedData) else { throw TestControllerError.unexpectedTLV("M6") }
        let plaintext = try HAPCrypto.chacha20Poly1305Open(
            key: encryptSessionKey,
            nonce: HAPCrypto.pairingNonce("PS-Msg06"),
            ciphertextAndTag: encrypted
        )
        let subTLV = try TLV8(data: plaintext)
        guard let identifier = subTLV.value(ofType: HAPTLVType.identifier),
              let ltpk = subTLV.value(ofType: HAPTLVType.publicKey),
              let signature = subTLV.value(ofType: HAPTLVType.signature) else {
            throw TestControllerError.unexpectedTLV("M6 sub-TLV")
        }
        let accessoryX = HAPCrypto.hkdfSHA512(
            inputKey: premasterSecret,
            salt: Data("Pair-Setup-Accessory-Sign-Salt".utf8),
            info: Data("Pair-Setup-Accessory-Sign-Info".utf8),
            outputByteCount: 32
        )
        guard HAPCrypto.ed25519Verify(signature: signature, message: accessoryX + identifier + ltpk, publicKey: ltpk) else {
            throw TestControllerError.accessorySignatureInvalid
        }
        return TestAccessoryCredentials(identifier: String(decoding: identifier, as: UTF8.self), ltpk: ltpk)
    }

    /// Runs M1-M6 against a pairing service on the given connection/session.
    static func pair(
        service: HAPPairingService,
        sessionID: UUID,
        setupCode: String,
        pairingIdentifier: String,
        seed: Data? = nil
    ) async throws -> TestAccessoryCredentials {
        var controller = TestControllerPairSetup(setupCode: setupCode, pairingIdentifier: pairingIdentifier, seed: seed)
        let m2 = try await service.handlePairSetup(sessionID: sessionID, request: controller.makeM1())
        let m3 = try controller.handleM2(m2)
        let m4 = try await service.handlePairSetup(sessionID: sessionID, request: m3)
        let m5 = try controller.handleM4(m4)
        let m6 = try await service.handlePairSetup(sessionID: sessionID, request: m5)
        return try controller.handleM6(m6)
    }
}

/// Controller side of HAP Pair Verify.
struct TestControllerPairVerify {
    let pairingIdentifier: String
    let ltskSeed: Data
    let ltpk: Data
    let expectedAccessoryIdentifier: String
    let expectedAccessoryLTPK: Data

    private(set) var ephemeralPrivateKey = Data()
    private(set) var ephemeralPublicKey = Data()
    private(set) var accessoryPublicKey = Data()
    private(set) var sharedSecret = Data()
    private(set) var encryptKey = Data()

    init(
        pairingIdentifier: String,
        seed: Data,
        expectedAccessoryIdentifier: String,
        expectedAccessoryLTPK: Data
    ) {
        self.pairingIdentifier = pairingIdentifier
        self.ltskSeed = seed
        self.ltpk = HAPCrypto.ed25519PublicKey(forSeed: seed)!
        self.expectedAccessoryIdentifier = expectedAccessoryIdentifier
        self.expectedAccessoryLTPK = expectedAccessoryLTPK
    }

    mutating func makeM1() -> Data {
        let pair = HAPCrypto.x25519GenerateKeyPair()
        ephemeralPrivateKey = pair.privateKey
        ephemeralPublicKey = pair.publicKey
        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([1])),
            TLV8.Item(type: HAPTLVType.publicKey, value: ephemeralPublicKey),
        ]).encoded
    }

    mutating func handleM2(_ data: Data) throws -> Data {
        let tlv = try TLV8(data: data)
        guard tlv.byte(ofType: HAPTLVType.state) == 2 else { throw TestControllerError.invalidState(tlv.byte(ofType: HAPTLVType.state)) }
        if let error = tlv.byte(ofType: HAPTLVType.error) { throw TestControllerError.pairingError(error) }
        guard let accessoryPublicKey = tlv.value(ofType: HAPTLVType.publicKey),
              let encrypted = tlv.value(ofType: HAPTLVType.encryptedData) else {
            throw TestControllerError.unexpectedTLV("M2")
        }
        self.accessoryPublicKey = accessoryPublicKey
        sharedSecret = try HAPCrypto.x25519SharedSecret(privateKey: ephemeralPrivateKey, publicKey: accessoryPublicKey)
        encryptKey = HAPCrypto.hkdfSHA512(
            inputKey: sharedSecret,
            salt: Data("Pair-Verify-Encrypt-Salt".utf8),
            info: Data("Pair-Verify-Encrypt-Info".utf8),
            outputByteCount: 32
        )
        let plaintext = try HAPCrypto.chacha20Poly1305Open(
            key: encryptKey,
            nonce: HAPCrypto.pairingNonce("PV-Msg02"),
            ciphertextAndTag: encrypted
        )
        let subTLV = try TLV8(data: plaintext)
        guard let identifier = subTLV.value(ofType: HAPTLVType.identifier),
              let signature = subTLV.value(ofType: HAPTLVType.signature) else {
            throw TestControllerError.unexpectedTLV("M2 sub-TLV")
        }
        guard String(decoding: identifier, as: UTF8.self) == expectedAccessoryIdentifier else {
            throw TestControllerError.unexpectedTLV("accessory pairing identifier mismatch")
        }
        // AccessoryInfo = AccessoryCvPK | AccessoryPairingID | iOSDeviceCvPK
        guard HAPCrypto.ed25519Verify(signature: signature, message: accessoryPublicKey + identifier + ephemeralPublicKey, publicKey: expectedAccessoryLTPK) else {
            throw TestControllerError.accessorySignatureInvalid
        }

        let identifierData = Data(pairingIdentifier.utf8)
        let controllerInfo = ephemeralPublicKey + identifierData + accessoryPublicKey
        let controllerSignature = try HAPCrypto.ed25519Sign(message: controllerInfo, seed: ltskSeed)
        let subResponse = TLV8([
            TLV8.Item(type: HAPTLVType.identifier, value: identifierData),
            TLV8.Item(type: HAPTLVType.signature, value: controllerSignature),
        ]).encoded
        let sealed = try HAPCrypto.chacha20Poly1305Seal(
            key: encryptKey,
            nonce: HAPCrypto.pairingNonce("PV-Msg03"),
            plaintext: subResponse
        )
        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([3])),
            TLV8.Item(type: HAPTLVType.encryptedData, value: sealed),
        ]).encoded
    }

    /// Derives accessory-perspective session keys after a successful M4.
    func sessionKeys(fromM4 data: Data) throws -> HAPSessionKeys {
        let tlv = try TLV8(data: data)
        guard tlv.byte(ofType: HAPTLVType.state) == 4 else { throw TestControllerError.invalidState(tlv.byte(ofType: HAPTLVType.state)) }
        if let error = tlv.byte(ofType: HAPTLVType.error) { throw TestControllerError.pairingError(error) }
        let salt = Data("Control-Salt".utf8)
        let accessoryToController = HAPCrypto.hkdfSHA512(
            inputKey: sharedSecret, salt: salt, info: Data("Control-Read-Encryption-Key".utf8), outputByteCount: 32
        )
        let controllerToAccessory = HAPCrypto.hkdfSHA512(
            inputKey: sharedSecret, salt: salt, info: Data("Control-Write-Encryption-Key".utf8), outputByteCount: 32
        )
        return HAPSessionKeys(
            controllerToAccessoryKey: controllerToAccessory,
            accessoryToControllerKey: accessoryToController,
            pairingIdentifier: pairingIdentifier,
            isAdmin: false
        )
    }

    /// Returns the controller-side session cipher after a successful M4.
    func sessionCipher(fromM4 data: Data) throws -> HAPSessionCipher {
        let keys = try sessionKeys(fromM4: data)
        // The controller decrypts what the accessory sends and encrypts what it sends.
        return try HAPSessionCipher(readKey: keys.accessoryToControllerKey, writeKey: keys.controllerToAccessoryKey)
    }
}
