import Foundation

public enum HAPPairingServiceError: Error, Equatable, Sendable {
    /// The request TLV structure is invalid or arrived out of sequence (HTTP 400).
    case malformedRequest
    /// The bridge identity passed to the service is not usable (bad key, setup code or setup ID).
    case invalidIdentity
    /// The Ed25519 long-term key could not sign (invalid seed).
    case signingFailed
}

/// Result of a single Pair Verify request.
public struct HAPPairVerifyOutcome: Sendable {
    /// Response TLV to send as `application/pairing+tlv8`.
    public let response: Data
    /// Session keys when Pair Verify completed (attached to the M4 response); the connection
    /// switches to encrypted framing after sending M4.
    public let sessionKeys: HAPSessionKeys?
}

/// Result of a `/pairings` request.
public struct HAPPairingsOutcome: Sendable {
    public let response: Data
    /// True when pairings were added, removed, or changed (connections may need to be closed).
    public let pairingsChanged: Bool
}

/// Transport-independent implementation of HAP Pair Setup, Pair Verify, and `/pairings`.
///
/// The HTTP server calls these methods with the TLV body of each request and the identifier of
/// the connection it arrived on. Session-scoped state (SRP secrets, ephemeral X25519 keys) lives
/// in this actor, so the same code is exercised by the loopback server tests and can be unit
/// tested directly with a simulated controller.
public actor HAPPairingService {
    public let identity: HAPBridgeIdentity
    public let store: any HAPPairingStore
    /// Maximum number of paired controllers (HAP requires at least 16).
    public let maxPairings: Int

    private struct PairSetupProgress {
        enum Phase {
            case awaitingM3(salt: Data, verifier: Data, privateKey: Data, publicKey: Data)
            case awaitingM5(srpSharedSecret: Data, sessionKey: Data)
        }

        var phase: Phase
    }

    private struct PairVerifyProgress {
        let controllerPublicKey: Data
        let accessoryPublicKey: Data
        let sharedSecret: Data
        let sessionKey: Data
    }

    private var pairSetupProgress: [UUID: PairSetupProgress] = [:]
    /// Connection currently running Pair Setup (M1 accepted, M5 not finished).
    private var pairSetupOwner: UUID?
    private var pairVerifyProgress: [UUID: PairVerifyProgress] = [:]

    public init(identity: HAPBridgeIdentity, store: any HAPPairingStore, maxPairings: Int = 16) throws {
        guard identity.isValid else { throw HAPPairingServiceError.invalidIdentity }
        self.identity = identity
        self.store = store
        self.maxPairings = max(1, maxPairings)
    }

    // MARK: - Shared helpers

    /// True when at least one controller is paired.
    public func isPaired() async -> Bool {
        guard let pairings = try? await store.listPairings() else { return false }
        return !pairings.isEmpty
    }

    /// All current pairings.
    public func listPairings() async throws -> [HAPPairing] {
        try await store.listPairings()
    }

    /// Forgets all per-connection state when a connection closes.
    public func removeSession(_ sessionID: UUID) {
        if pairSetupOwner == sessionID {
            pairSetupOwner = nil
        }
        pairSetupProgress.removeValue(forKey: sessionID)
        pairVerifyProgress.removeValue(forKey: sessionID)
    }

    /// Removes a pairing on behalf of the app (for example a "forget controller" button).
    /// Also removes every pairing when the last admin pairing disappears.
    @discardableResult
    public func removePairing(identifier: String) async throws -> Bool {
        try await performRemove(identifier: identifier)
    }

    /// Removes all pairings (factory reset from HomeKit's point of view; the identity is kept).
    public func removeAllPairings() async throws {
        try await store.removeAllPairings()
    }

    // MARK: - Pair Setup

    /// Handles one Pair Setup request (M1, M3, or M5) and returns the response TLV (M2, M4, M6).
    ///
    /// Protocol-level errors are returned as `State + Error` TLVs; structurally invalid requests
    /// throw ``HAPPairingServiceError/malformedRequest``.
    public func handlePairSetup(sessionID: UUID, request: Data) async throws -> Data {
        let tlv: TLV8
        do {
            tlv = try TLV8(data: request)
        } catch {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        guard let state = tlv.byte(ofType: HAPTLVType.state) else {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        switch state {
        case 1:
            return try await pairSetupM1(sessionID: sessionID, tlv: tlv)
        case 3:
            return try await pairSetupM3(sessionID: sessionID, tlv: tlv)
        case 5:
            return try await pairSetupM5(sessionID: sessionID, tlv: tlv)
        default:
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
    }

    private func pairSetupM1(sessionID: UUID, tlv: TLV8) async throws -> Data {
        guard let methodByte = tlv.byte(ofType: HAPTLVType.method),
              let method = HAPPairingMethod(rawValue: methodByte),
              method == .pairSetup || method == .pairSetupWithAuth else {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        if let flags = tlv.value(ofType: HAPTLVType.flags), flags.count > 4 {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }

        // A new M1 from the same connection restarts its own Pair Setup attempt.
        if pairSetupOwner == sessionID {
            pairSetupProgress.removeValue(forKey: sessionID)
        }

        let existing = try await store.listPairings()
        if !existing.isEmpty {
            return TLV8.pairingError(state: 2, .unavailable)
        }
        if try await store.loadUnsuccessfulAuthenticationAttempts() >= 100 {
            return TLV8.pairingError(state: 2, .maxTries)
        }
        if let owner = pairSetupOwner, owner != sessionID, pairSetupProgress[owner] != nil {
            return TLV8.pairingError(state: 2, .busy)
        }

        let salt = HAPCrypto.randomBytes(HAPSRP.saltByteCount)
        let verifier = HAPSRP.computeVerifier(salt: salt, password: identity.setupCode)
        var privateKey = Data()
        var publicKey = Data()
        repeat {
            privateKey = HAPCrypto.randomBytes(HAPSRP.privateKeyByteCount)
            publicKey = HAPSRP.serverPublicKey(verifier: verifier, privateKey: privateKey)
        } while publicKey.allSatisfy({ $0 == 0 })

        pairSetupProgress[sessionID] = PairSetupProgress(
            phase: .awaitingM3(salt: salt, verifier: verifier, privateKey: privateKey, publicKey: publicKey)
        )
        pairSetupOwner = sessionID

        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([2])),
            TLV8.Item(type: HAPTLVType.publicKey, value: publicKey),
            TLV8.Item(type: HAPTLVType.salt, value: salt),
        ]).encoded
    }

    private func pairSetupM3(sessionID: UUID, tlv: TLV8) async throws -> Data {
        guard let progress = pairSetupProgress[sessionID],
              case .awaitingM3(let salt, let verifier, let privateKey, let publicKey) = progress.phase else {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        guard let clientPublicKey = tlv.value(ofType: HAPTLVType.publicKey),
              HAPSRP.isValidPublicKey(clientPublicKey),
              let clientProof = tlv.value(ofType: HAPTLVType.proof),
              clientProof.count == HAPSRP.proofByteCount else {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }

        guard let premasterSecret = HAPSRP.serverPremasterSecret(
            A: clientPublicKey,
            B: publicKey,
            privateKey: privateKey,
            verifier: verifier
        ) else {
            // A mod N == 0: illegal client public key.
            try await registerFailedAuthenticationAttempt()
            resetPairSetup(sessionID)
            return TLV8.pairingError(state: 4, .authentication)
        }

        let srpSessionKey = HAPSRP.sessionKey(premasterSecret: premasterSecret)
        let expectedProof = HAPSRP.serverProofM1(A: clientPublicKey, B: publicKey, salt: salt, sessionKey: srpSessionKey)
        guard HAPCrypto.constantTimeEquals(expectedProof, clientProof) else {
            try await registerFailedAuthenticationAttempt()
            resetPairSetup(sessionID)
            return TLV8.pairingError(state: 4, .authentication)
        }

        try await store.saveUnsuccessfulAuthenticationAttempts(0)
        let serverProof = HAPSRP.proofM2(A: clientPublicKey, M1: clientProof, sessionKey: srpSessionKey)
        let encryptSessionKey = HAPCrypto.hkdfSHA512(
            inputKey: srpSessionKey,
            salt: Data("Pair-Setup-Encrypt-Salt".utf8),
            info: Data("Pair-Setup-Encrypt-Info".utf8),
            outputByteCount: 32
        )
        // Pair-Setup M5/M6 keys are derived from the SRP session key K = H(S), not the raw
        // premaster secret S (HAP spec, Pair Setup steps M5/M6).
        pairSetupProgress[sessionID] = PairSetupProgress(
            phase: .awaitingM5(srpSharedSecret: srpSessionKey, sessionKey: encryptSessionKey)
        )
        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([4])),
            TLV8.Item(type: HAPTLVType.proof, value: serverProof),
        ]).encoded
    }

    private func pairSetupM5(sessionID: UUID, tlv: TLV8) async throws -> Data {
        guard let progress = pairSetupProgress[sessionID],
              case .awaitingM5(let srpSharedSecret, let sessionKey) = progress.phase else {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        guard let encryptedData = tlv.value(ofType: HAPTLVType.encryptedData),
              encryptedData.count >= HAPSessionCipher.tagLength else {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.malformedRequest
        }

        let authenticationFailure = TLV8.pairingError(state: 6, .authentication)
        let plaintext: Data
        do {
            plaintext = try HAPCrypto.chacha20Poly1305Open(
                key: sessionKey,
                nonce: HAPCrypto.pairingNonce("PS-Msg05"),
                ciphertextAndTag: encryptedData
            )
        } catch {
            resetPairSetup(sessionID)
            return authenticationFailure
        }
        guard let subTLV = try? TLV8(data: plaintext),
              let identifierData = subTLV.value(ofType: HAPTLVType.identifier),
              !identifierData.isEmpty,
              identifierData.count <= 36,
              let identifier = String(data: identifierData, encoding: .utf8),
              let controllerLTPK = subTLV.value(ofType: HAPTLVType.publicKey),
              controllerLTPK.count == 32,
              let signature = subTLV.value(ofType: HAPTLVType.signature),
              signature.count == 64 else {
            resetPairSetup(sessionID)
            return authenticationFailure
        }

        let existing = try await store.listPairings()
        if !existing.isEmpty {
            resetPairSetup(sessionID)
            return TLV8.pairingError(state: 6, .unavailable)
        }
        if existing.count >= maxPairings {
            resetPairSetup(sessionID)
            return TLV8.pairingError(state: 6, .maxPeers)
        }

        // Verify the controller's signature over iOSDeviceX | iOSDevicePairingID | iOSDeviceLTPK.
        let controllerX = HAPCrypto.hkdfSHA512(
            inputKey: srpSharedSecret,
            salt: Data("Pair-Setup-Controller-Sign-Salt".utf8),
            info: Data("Pair-Setup-Controller-Sign-Info".utf8),
            outputByteCount: 32
        )
        let controllerInfo = controllerX + identifierData + controllerLTPK
        guard HAPCrypto.ed25519Verify(signature: signature, message: controllerInfo, publicKey: controllerLTPK) else {
            resetPairSetup(sessionID)
            return authenticationFailure
        }
        // Pair Setup always creates an admin pairing.
        do {
            try await store.addOrUpdatePairing(
                HAPPairing(identifier: identifier, publicKey: controllerLTPK, permissions: .admin)
            )
        } catch {
            resetPairSetup(sessionID)
            throw error
        }

        // M6: accessory identifier, accessory LTPK, signature over AccessoryX | AccessoryPairingID | AccessoryLTPK.
        let deviceIDData = Data(identity.deviceID.utf8)
        let accessoryLTPK = identity.longTermPublicKey
        let accessoryX = HAPCrypto.hkdfSHA512(
            inputKey: srpSharedSecret,
            salt: Data("Pair-Setup-Accessory-Sign-Salt".utf8),
            info: Data("Pair-Setup-Accessory-Sign-Info".utf8),
            outputByteCount: 32
        )
        let accessoryInfo = accessoryX + deviceIDData + accessoryLTPK
        let accessorySignature: Data
        do {
            accessorySignature = try HAPCrypto.ed25519Sign(message: accessoryInfo, seed: identity.ed25519Seed)
        } catch {
            resetPairSetup(sessionID)
            throw HAPPairingServiceError.signingFailed
        }
        let responseTLV = TLV8([
            TLV8.Item(type: HAPTLVType.identifier, value: deviceIDData),
            TLV8.Item(type: HAPTLVType.publicKey, value: accessoryLTPK),
            TLV8.Item(type: HAPTLVType.signature, value: accessorySignature),
        ]).encoded
        let sealed = try HAPCrypto.chacha20Poly1305Seal(
            key: sessionKey,
            nonce: HAPCrypto.pairingNonce("PS-Msg06"),
            plaintext: responseTLV
        )
        resetPairSetup(sessionID)
        return TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([6])),
            TLV8.Item(type: HAPTLVType.encryptedData, value: sealed),
        ]).encoded
    }

    private func registerFailedAuthenticationAttempt() async throws {
        let attempts = try await store.loadUnsuccessfulAuthenticationAttempts()
        try await store.saveUnsuccessfulAuthenticationAttempts(min(attempts + 1, 101))
    }

    private func resetPairSetup(_ sessionID: UUID) {
        pairSetupProgress.removeValue(forKey: sessionID)
        if pairSetupOwner == sessionID {
            pairSetupOwner = nil
        }
    }

    // MARK: - Pair Verify

    /// Handles one Pair Verify request (M1 or M3).
    ///
    /// The M4 response carries ``HAPPairVerifyOutcome/sessionKeys``; the connection must send M4
    /// in plaintext and then switch to the encrypted session framing.
    public func handlePairVerify(sessionID: UUID, request: Data) async throws -> HAPPairVerifyOutcome {
        let tlv: TLV8
        do {
            tlv = try TLV8(data: request)
        } catch {
            pairVerifyProgress.removeValue(forKey: sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        guard let state = tlv.byte(ofType: HAPTLVType.state) else {
            pairVerifyProgress.removeValue(forKey: sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
        switch state {
        case 1:
            return try pairVerifyM1(sessionID: sessionID, tlv: tlv)
        case 3:
            return try await pairVerifyM3(sessionID: sessionID, tlv: tlv)
        default:
            pairVerifyProgress.removeValue(forKey: sessionID)
            throw HAPPairingServiceError.malformedRequest
        }
    }

    private func pairVerifyM1(sessionID: UUID, tlv: TLV8) throws -> HAPPairVerifyOutcome {
        if let methodData = tlv.value(ofType: HAPTLVType.method) {
            guard methodData.count == 1, methodData.first == HAPPairingMethod.pairVerify.rawValue else {
                pairVerifyProgress.removeValue(forKey: sessionID)
                throw HAPPairingServiceError.malformedRequest
            }
        }
        guard let controllerPublicKey = tlv.value(ofType: HAPTLVType.publicKey), controllerPublicKey.count == 32 else {
            pairVerifyProgress.removeValue(forKey: sessionID)
            throw HAPPairingServiceError.malformedRequest
        }

        // A new M1 replaces any in-progress verification on this connection.
        let ephemeral = HAPCrypto.x25519GenerateKeyPair()
        let sharedSecret: Data
        do {
            sharedSecret = try HAPCrypto.x25519SharedSecret(privateKey: ephemeral.privateKey, publicKey: controllerPublicKey)
        } catch {
            pairVerifyProgress.removeValue(forKey: sessionID)
            return HAPPairVerifyOutcome(response: TLV8.pairingError(state: 2, .authentication), sessionKeys: nil)
        }

        let encryptKey = HAPCrypto.hkdfSHA512(
            inputKey: sharedSecret,
            salt: Data("Pair-Verify-Encrypt-Salt".utf8),
            info: Data("Pair-Verify-Encrypt-Info".utf8),
            outputByteCount: 32
        )
        let deviceIDData = Data(identity.deviceID.utf8)
        let accessoryInfo = ephemeral.publicKey + deviceIDData + controllerPublicKey
        let signature: Data
        do {
            signature = try HAPCrypto.ed25519Sign(message: accessoryInfo, seed: identity.ed25519Seed)
        } catch {
            pairVerifyProgress.removeValue(forKey: sessionID)
            throw HAPPairingServiceError.signingFailed
        }
        let subTLV = TLV8([
            TLV8.Item(type: HAPTLVType.identifier, value: deviceIDData),
            TLV8.Item(type: HAPTLVType.signature, value: signature),
        ]).encoded
        let sealed = try HAPCrypto.chacha20Poly1305Seal(
            key: encryptKey,
            nonce: HAPCrypto.pairingNonce("PV-Msg02"),
            plaintext: subTLV
        )
        pairVerifyProgress[sessionID] = PairVerifyProgress(
            controllerPublicKey: controllerPublicKey,
            accessoryPublicKey: ephemeral.publicKey,
            sharedSecret: sharedSecret,
            sessionKey: encryptKey
        )
        let response = TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([2])),
            TLV8.Item(type: HAPTLVType.publicKey, value: ephemeral.publicKey),
            TLV8.Item(type: HAPTLVType.encryptedData, value: sealed),
        ]).encoded
        return HAPPairVerifyOutcome(response: response, sessionKeys: nil)
    }

    private func pairVerifyM3(sessionID: UUID, tlv: TLV8) async throws -> HAPPairVerifyOutcome {
        guard let progress = pairVerifyProgress[sessionID] else {
            throw HAPPairingServiceError.malformedRequest
        }
        guard let encryptedData = tlv.value(ofType: HAPTLVType.encryptedData),
              encryptedData.count >= HAPSessionCipher.tagLength else {
            pairVerifyProgress.removeValue(forKey: sessionID)
            throw HAPPairingServiceError.malformedRequest
        }

        func authenticationFailure() -> HAPPairVerifyOutcome {
            pairVerifyProgress.removeValue(forKey: sessionID)
            return HAPPairVerifyOutcome(response: TLV8.pairingError(state: 4, .authentication), sessionKeys: nil)
        }

        let plaintext: Data
        do {
            plaintext = try HAPCrypto.chacha20Poly1305Open(
                key: progress.sessionKey,
                nonce: HAPCrypto.pairingNonce("PV-Msg03"),
                ciphertextAndTag: encryptedData
            )
        } catch {
            return authenticationFailure()
        }
        guard let subTLV = try? TLV8(data: plaintext),
              let identifierData = subTLV.value(ofType: HAPTLVType.identifier),
              !identifierData.isEmpty,
              identifierData.count <= 36,
              let identifier = String(data: identifierData, encoding: .utf8),
              let signature = subTLV.value(ofType: HAPTLVType.signature),
              signature.count == 64 else {
            return authenticationFailure()
        }
        guard let pairing = try await store.pairing(withIdentifier: identifier) else {
            return authenticationFailure()
        }
        let controllerInfo = progress.controllerPublicKey + identifierData + progress.accessoryPublicKey
        guard HAPCrypto.ed25519Verify(signature: signature, message: controllerInfo, publicKey: pairing.publicKey) else {
            return authenticationFailure()
        }

        // Session keys: accessory->controller uses "Control-Read-Encryption-Key",
        // controller->accessory uses "Control-Write-Encryption-Key".
        let controlSalt = Data("Control-Salt".utf8)
        let accessoryToController = HAPCrypto.hkdfSHA512(
            inputKey: progress.sharedSecret,
            salt: controlSalt,
            info: Data("Control-Read-Encryption-Key".utf8),
            outputByteCount: 32
        )
        let controllerToAccessory = HAPCrypto.hkdfSHA512(
            inputKey: progress.sharedSecret,
            salt: controlSalt,
            info: Data("Control-Write-Encryption-Key".utf8),
            outputByteCount: 32
        )
        let keys = HAPSessionKeys(
            controllerToAccessoryKey: controllerToAccessory,
            accessoryToControllerKey: accessoryToController,
            pairingIdentifier: pairing.identifier,
            isAdmin: pairing.isAdmin,
            pairVerifySharedSecret: progress.sharedSecret
        )
        pairVerifyProgress.removeValue(forKey: sessionID)
        return HAPPairVerifyOutcome(response: TLV8.pairingState(4), sessionKeys: keys)
    }

    // MARK: - /pairings

    /// Handles a `/pairings` request (add, remove, or list) from an already verified connection.
    ///
    /// Non-admin controllers receive `State=2, Error=Authentication`; the connection layer is
    /// responsible for requiring an encrypted session before calling this method.
    public func handlePairings(sessionID: UUID, pairingIdentifier: String?, request: Data) async throws -> HAPPairingsOutcome {
        let tlv: TLV8
        do {
            tlv = try TLV8(data: request)
        } catch {
            throw HAPPairingServiceError.malformedRequest
        }
        guard tlv.byte(ofType: HAPTLVType.state) == 1,
              let methodByte = tlv.byte(ofType: HAPTLVType.method),
              let method = HAPPairingMethod(rawValue: methodByte),
              method == .addPairing || method == .removePairing || method == .listPairings else {
            throw HAPPairingServiceError.malformedRequest
        }

        // Admin access only.
        guard let pairingIdentifier,
              let current = try await store.pairing(withIdentifier: pairingIdentifier),
              current.isAdmin else {
            return HAPPairingsOutcome(response: TLV8.pairingError(state: 2, .authentication), pairingsChanged: false)
        }

        switch method {
        case .addPairing:
            return try await addPairing(tlv)
        case .removePairing:
            guard let identifierData = tlv.value(ofType: HAPTLVType.identifier),
                  !identifierData.isEmpty,
                  identifierData.count <= 36,
                  let identifier = String(data: identifierData, encoding: .utf8) else {
                throw HAPPairingServiceError.malformedRequest
            }
            let changed = try await performRemove(identifier: identifier)
            return HAPPairingsOutcome(response: TLV8.pairingState(2), pairingsChanged: changed)
        case .listPairings:
            return HAPPairingsOutcome(response: try await listPairingsResponse(), pairingsChanged: false)
        default:
            throw HAPPairingServiceError.malformedRequest
        }
    }

    private func addPairing(_ tlv: TLV8) async throws -> HAPPairingsOutcome {
        guard let identifierData = tlv.value(ofType: HAPTLVType.identifier),
              !identifierData.isEmpty,
              identifierData.count <= 36,
              let identifier = String(data: identifierData, encoding: .utf8),
              let publicKey = tlv.value(ofType: HAPTLVType.publicKey),
              publicKey.count == 32,
              let permissionsByte = tlv.byte(ofType: HAPTLVType.permissions),
              permissionsByte & ~0x01 == 0 else {
            throw HAPPairingServiceError.malformedRequest
        }
        let permissions = HAPPairingPermissions(rawValue: permissionsByte)

        if let existing = try await store.pairing(withIdentifier: identifier) {
            guard existing.publicKey == publicKey else {
                // A different long-term public key for the same identifier is rejected.
                return HAPPairingsOutcome(response: TLV8.pairingError(state: 2, .unknown), pairingsChanged: false)
            }
            var updated = existing
            updated.permissions = permissions
            try await store.addOrUpdatePairing(updated)
            // If the admin pairing was downgraded and no admin remains, all pairings are removed.
            try await removeAllIfNoAdminRemains()
            return HAPPairingsOutcome(response: TLV8.pairingState(2), pairingsChanged: existing.permissions != permissions)
        }

        let existingCount = try await store.listPairings().count
        if existingCount >= maxPairings {
            return HAPPairingsOutcome(response: TLV8.pairingError(state: 2, .maxPeers), pairingsChanged: false)
        }
        try await store.addOrUpdatePairing(HAPPairing(identifier: identifier, publicKey: publicKey, permissions: permissions))
        return HAPPairingsOutcome(response: TLV8.pairingState(2), pairingsChanged: true)
    }

    private func listPairingsResponse() async throws -> Data {
        let pairings = try await store.listPairings().sorted { $0.identifier < $1.identifier }
        var tlv = TLV8([TLV8.Item(type: HAPTLVType.state, value: Data([2]))])
        for (index, pairing) in pairings.enumerated() {
            if index > 0 {
                tlv.append(HAPTLVType.separator, Data())
            }
            tlv.append(HAPTLVType.identifier, Data(pairing.identifier.utf8))
            tlv.append(HAPTLVType.publicKey, pairing.publicKey)
            tlv.append(HAPTLVType.permissions, Data([pairing.permissions.rawValue]))
        }
        return tlv.encoded
    }

    private func performRemove(identifier: String) async throws -> Bool {
        guard let existing = try await store.pairing(withIdentifier: identifier) else {
            return false
        }
        try await store.removePairing(withIdentifier: identifier)
        if existing.isAdmin {
            // Removing an admin pairing removes all pairings if it was the last admin.
            try await removeAllIfNoAdminRemains()
        }
        return true
    }

    private func removeAllIfNoAdminRemains() async throws {
        let remaining = try await store.listPairings()
        if !remaining.contains(where: { $0.isAdmin }) {
            try await store.removeAllPairings()
        }
    }
}
