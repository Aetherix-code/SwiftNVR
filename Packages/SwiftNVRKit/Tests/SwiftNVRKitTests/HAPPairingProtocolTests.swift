import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP Pair Setup protocol")
struct HAPPairSetupTests {
    @Test("M1-M6 loopback adds the controller as an admin pairing")
    func fullPairSetup() async throws {
        let identity = makeTestIdentity(setupCode: "518-08-582")
        let store = HAPInMemoryPairingStore(identity: identity)
        let service = try HAPPairingService(identity: identity, store: store)
        let sessionID = UUID()

        // M1 -> M2
        var controller = TestControllerPairSetup(setupCode: "518-08-582", pairingIdentifier: "controller-iphone")
        let m2 = try await service.handlePairSetup(sessionID: sessionID, request: controller.makeM1())
        let m2TLV = try TLV8(data: m2)
        #expect(m2TLV.byte(ofType: HAPTLVType.state) == 2)
        #expect(m2TLV.value(ofType: HAPTLVType.publicKey)?.count == 384)
        #expect(m2TLV.value(ofType: HAPTLVType.salt)?.count == 16)
        #expect(m2TLV.byte(ofType: HAPTLVType.error) == nil)

        // M3 -> M4
        let m3 = try controller.handleM2(m2)
        let m4 = try await service.handlePairSetup(sessionID: sessionID, request: m3)
        let m4TLV = try TLV8(data: m4)
        #expect(m4TLV.byte(ofType: HAPTLVType.state) == 4)
        #expect(m4TLV.value(ofType: HAPTLVType.proof)?.count == 64)
        #expect(m4TLV.byte(ofType: HAPTLVType.error) == nil)

        // M5 -> M6 (encrypted with PS-Msg05 / PS-Msg06)
        let m5 = try controller.handleM4(m4)
        let m6 = try await service.handlePairSetup(sessionID: sessionID, request: m5)
        let m6TLV = try TLV8(data: m6)
        #expect(m6TLV.byte(ofType: HAPTLVType.state) == 6)
        #expect(m6TLV.byte(ofType: HAPTLVType.error) == nil)
        let credentials = try controller.handleM6(m6)
        #expect(credentials.identifier == identity.deviceID)
        #expect(credentials.ltpk == identity.longTermPublicKey)

        let pairings = try await store.listPairings()
        #expect(pairings.count == 1)
        #expect(pairings.first?.identifier == "controller-iphone")
        #expect(pairings.first?.publicKey == controller.ltpk)
        #expect(pairings.first?.permissions == .admin)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 0)
        #expect(await service.isPaired())

        // Once paired, Pair Setup is unavailable.
        let m2Again = try await service.handlePairSetup(sessionID: UUID(), request: controller.makeM1())
        let againTLV = try TLV8(data: m2Again)
        #expect(againTLV.byte(ofType: HAPTLVType.state) == 2)
        #expect(againTLV.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.unavailable.rawValue)
    }

    @Test("wrong setup code returns authentication error, counts the attempt, and resets on success")
    func wrongSetupCode() async throws {
        let identity = makeTestIdentity(setupCode: "518-08-582")
        let store = HAPInMemoryPairingStore(identity: identity)
        let service = try HAPPairingService(identity: identity, store: store)
        let sessionID = UUID()

        var wrong = TestControllerPairSetup(setupCode: "111-11-112", pairingIdentifier: "intruder")
        let m2 = try await service.handlePairSetup(sessionID: sessionID, request: wrong.makeM1())
        let m3 = try wrong.handleM2(m2)
        let m4 = try await service.handlePairSetup(sessionID: sessionID, request: m3)
        let m4TLV = try TLV8(data: m4)
        #expect(m4TLV.byte(ofType: HAPTLVType.state) == 4)
        #expect(m4TLV.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        #expect(try await store.listPairings().isEmpty)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 1)

        // The failed attempt resets the session; a correct attempt on a new session succeeds.
        let credentials = try await TestControllerPairSetup.pair(
            service: service,
            sessionID: UUID(),
            setupCode: "518-08-582",
            pairingIdentifier: "owner"
        )
        #expect(credentials.identifier == identity.deviceID)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 0)
        #expect(try await store.listPairings().map(\.identifier) == ["owner"])
    }

    @Test("locks out after 100 failed attempts")
    func maxTries() async throws {
        let identity = makeTestIdentity(setupCode: "518-08-582")
        let lockedStore = HAPInMemoryPairingStore(identity: identity, attempts: 100)
        let lockedService = try HAPPairingService(identity: identity, store: lockedStore)
        var controller = TestControllerPairSetup(setupCode: "518-08-582", pairingIdentifier: "owner")
        let locked = try TLV8(data: try await lockedService.handlePairSetup(sessionID: UUID(), request: controller.makeM1()))
        #expect(locked.byte(ofType: HAPTLVType.state) == 2)
        #expect(locked.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.maxTries.rawValue)

        // 99 failed attempts: an illegal A (multiple of N) counts as failure and reaches 100.
        let store = HAPInMemoryPairingStore(identity: identity, attempts: 99)
        let service = try HAPPairingService(identity: identity, store: store)
        let sessionID = UUID()
        let m2 = try TLV8(data: try await service.handlePairSetup(sessionID: sessionID, request: controller.makeM1()))
        let m3 = TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([3])),
            TLV8.Item(type: HAPTLVType.publicKey, value: HAPSRP.modulus.bigEndianBytes(paddedTo: 384)),
            TLV8.Item(type: HAPTLVType.proof, value: Data(repeating: 0, count: 64)),
        ]).encoded
        _ = m2
        let m4 = try TLV8(data: try await service.handlePairSetup(sessionID: sessionID, request: m3))
        #expect(m4.byte(ofType: HAPTLVType.state) == 4)
        #expect(m4.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        #expect(try await store.loadUnsuccessfulAuthenticationAttempts() == 100)

        let nowLocked = try TLV8(data: try await service.handlePairSetup(sessionID: UUID(), request: controller.makeM1()))
        #expect(nowLocked.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.maxTries.rawValue)
    }

    @Test("reports busy while another connection is pairing and frees the slot when it disconnects")
    func busyHandling() async throws {
        let identity = makeTestIdentity(setupCode: "518-08-582")
        let store = HAPInMemoryPairingStore(identity: identity)
        let service = try HAPPairingService(identity: identity, store: store)
        let firstSession = UUID()
        let secondSession = UUID()
        let controller = TestControllerPairSetup(setupCode: "518-08-582", pairingIdentifier: "owner")

        let firstM2 = try TLV8(data: try await service.handlePairSetup(sessionID: firstSession, request: controller.makeM1()))
        #expect(firstM2.byte(ofType: HAPTLVType.state) == 2)
        #expect(firstM2.byte(ofType: HAPTLVType.error) == nil)

        let busyM2 = try TLV8(data: try await service.handlePairSetup(sessionID: secondSession, request: controller.makeM1()))
        #expect(busyM2.byte(ofType: HAPTLVType.state) == 2)
        #expect(busyM2.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.busy.rawValue)

        // Closing the first connection releases the pair-setup slot.
        await service.removeSession(firstSession)
        let secondM2 = try TLV8(data: try await service.handlePairSetup(sessionID: secondSession, request: controller.makeM1()))
        #expect(secondM2.byte(ofType: HAPTLVType.error) == nil)
        #expect(secondM2.value(ofType: HAPTLVType.publicKey)?.count == 384)
    }

    @Test("rejects out-of-sequence and malformed requests")
    func malformedRequests() async throws {
        let identity = makeTestIdentity(setupCode: "518-08-582")
        let store = HAPInMemoryPairingStore(identity: identity)
        let service = try HAPPairingService(identity: identity, store: store)
        let sessionID = UUID()

        // Not valid TLV8.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairSetup(sessionID: sessionID, request: Data([0x06, 0x05, 0x01]))
        }
        // Unknown state value.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairSetup(sessionID: sessionID, request: TLV8.pairingState(4))
        }
        // M3 without a preceding M1.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairSetup(sessionID: sessionID, request: TLV8([
                TLV8.Item(type: HAPTLVType.state, value: Data([3])),
                TLV8.Item(type: HAPTLVType.publicKey, value: Data(repeating: 1, count: 384)),
                TLV8.Item(type: HAPTLVType.proof, value: Data(repeating: 0, count: 64)),
            ]).encoded)
        }
        // Unsupported method.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairSetup(sessionID: sessionID, request: TLV8([
                TLV8.Item(type: HAPTLVType.state, value: Data([1])),
                TLV8.Item(type: HAPTLVType.method, value: Data([9])),
            ]).encoded)
        }
    }

    @Test("invalid identity is rejected by the service initializer")
    func invalidIdentity() {
        let bad = makeTestIdentity(setupCode: "123-45-678")
        #expect(throws: HAPPairingServiceError.invalidIdentity) {
            _ = try HAPPairingService(identity: bad, store: HAPInMemoryPairingStore())
        }
    }
}

@Suite("HAP Pair Verify protocol")
struct HAPPairVerifyTests {
    private func makePairedFixture(permissions: HAPPairingPermissions = .admin) async throws -> (identity: HAPBridgeIdentity, store: HAPInMemoryPairingStore, service: HAPPairingService, controller: TestControllerPairVerify) {
        let identity = makeTestIdentity()
        let controllerSeed = HAPCrypto.randomBytes(32)
        let ltpk = HAPCrypto.ed25519PublicKey(forSeed: controllerSeed)!
        let store = HAPInMemoryPairingStore(
            identity: identity,
            pairings: [HAPPairing(identifier: "controller-1", publicKey: ltpk, permissions: permissions)]
        )
        let service = try HAPPairingService(identity: identity, store: store)
        let controller = TestControllerPairVerify(
            pairingIdentifier: "controller-1",
            seed: controllerSeed,
            expectedAccessoryIdentifier: identity.deviceID,
            expectedAccessoryLTPK: identity.longTermPublicKey
        )
        return (identity, store, service, controller)
    }

    @Test("M1-M4 verifies both signatures and derives working session keys")
    func pairVerifyLoopback() async throws {
        var fixture = try await makePairedFixture()
        let sessionID = UUID()

        let m1 = fixture.controller.makeM1()
        let m2 = try await fixture.service.handlePairVerify(sessionID: sessionID, request: m1).response
        let m2TLV = try TLV8(data: m2)
        #expect(m2TLV.byte(ofType: HAPTLVType.state) == 2)
        #expect(m2TLV.value(ofType: HAPTLVType.publicKey)?.count == 32)

        let m3 = try fixture.controller.handleM2(m2)
        let outcome = try await fixture.service.handlePairVerify(sessionID: sessionID, request: m3)
        let m4TLV = try TLV8(data: outcome.response)
        #expect(m4TLV.byte(ofType: HAPTLVType.state) == 4)
        #expect(m4TLV.byte(ofType: HAPTLVType.error) == nil)
        #expect(m4TLV.items.count == 1)

        let keys = try #require(outcome.sessionKeys)
        #expect(keys.pairingIdentifier == "controller-1")
        #expect(keys.isAdmin)
        #expect(keys.controllerToAccessoryKey.count == 32)
        #expect(keys.accessoryToControllerKey.count == 32)
        #expect(keys.controllerToAccessoryKey != keys.accessoryToControllerKey)

        // The controller's independently derived cipher talks to an accessory-side cipher.
        var controllerCipher = try fixture.controller.sessionCipher(fromM4: outcome.response)
        var accessoryCipher = try HAPSessionCipher(keys: keys)
        let request = Data("GET /accessories HTTP/1.1\r\n\r\n".utf8)
        let wire = try controllerCipher.encryptMessage(request)
        accessoryCipher.appendInbound(wire)
        #expect(try accessoryCipher.decryptAvailableFrames() == request)
        let reply = try accessoryCipher.encryptMessage(Data("HTTP/1.1 204 No Content\r\n\r\n".utf8))
        controllerCipher.appendInbound(reply)
        #expect(try controllerCipher.decryptAvailableFrames() == Data("HTTP/1.1 204 No Content\r\n\r\n".utf8))
    }

    @Test("regular (non-admin) controllers verify with isAdmin false")
    func regularController() async throws {
        let fixture = try await makePairedFixture(permissions: .regular)
        var controller = fixture.controller
        let sessionID = UUID()
        let m2 = try await fixture.service.handlePairVerify(sessionID: sessionID, request: controller.makeM1()).response
        let m3 = try controller.handleM2(m2)
        let outcome = try await fixture.service.handlePairVerify(sessionID: sessionID, request: m3)
        let keys = try #require(outcome.sessionKeys)
        #expect(!keys.isAdmin)
        #expect(keys.pairingIdentifier == "controller-1")
    }

    @Test("unknown controller or wrong key fails with authentication error")
    func authenticationFailures() async throws {
        let fixture = try await makePairedFixture()

        // Unknown pairing identifier signed with an unknown key.
        let strangerSeed = HAPCrypto.randomBytes(32)
        let strangerLTPK = HAPCrypto.ed25519PublicKey(forSeed: strangerSeed)!
        var stranger = TestControllerPairVerify(
            pairingIdentifier: "unknown-controller",
            seed: strangerSeed,
            expectedAccessoryIdentifier: fixture.identity.deviceID,
            expectedAccessoryLTPK: strangerLTPK // accessory signature cannot verify with this key
        )
        let sessionA = UUID()
        let m2a = try await fixture.service.handlePairVerify(sessionID: sessionA, request: stranger.makeM1()).response
        // M2 signature is made with the real accessory key: M2 verification fails on the controller.
        #expect(throws: TestControllerError.accessorySignatureInvalid) {
            _ = try stranger.handleM2(m2a)
        }

        // A known identifier with the wrong long-term secret key fails in M3.
        var impostor = TestControllerPairVerify(
            pairingIdentifier: "controller-1",
            seed: strangerSeed,
            expectedAccessoryIdentifier: fixture.identity.deviceID,
            expectedAccessoryLTPK: fixture.identity.longTermPublicKey
        )
        let sessionB = UUID()
        let m2b = try await fixture.service.handlePairVerify(sessionID: sessionB, request: impostor.makeM1()).response
        let m3b = try impostor.handleM2(m2b)
        let outcomeB = try await fixture.service.handlePairVerify(sessionID: sessionB, request: m3b)
        let m4B = try TLV8(data: outcomeB.response)
        #expect(outcomeB.sessionKeys == nil)
        #expect(m4B.byte(ofType: HAPTLVType.state) == 4)
        #expect(m4B.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)

        // Unknown identifier with a correctly signed M3 (signed with its own key) fails lookup.
        var unknown = TestControllerPairVerify(
            pairingIdentifier: "unknown-controller",
            seed: strangerSeed,
            expectedAccessoryIdentifier: fixture.identity.deviceID,
            expectedAccessoryLTPK: fixture.identity.longTermPublicKey
        )
        let sessionC = UUID()
        let m2c = try await fixture.service.handlePairVerify(sessionID: sessionC, request: unknown.makeM1()).response
        let m3c = try unknown.handleM2(m2c)
        let outcomeC = try await fixture.service.handlePairVerify(sessionID: sessionC, request: m3c)
        #expect(outcomeC.sessionKeys == nil)
        #expect(try TLV8(data: outcomeC.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
    }

    @Test("tampered M3 encrypted data is rejected and a new M1 restarts verification")
    func tamperedAndRestart() async throws {
        var fixture = try await makePairedFixture()
        let sessionID = UUID()
        let m2 = try await fixture.service.handlePairVerify(sessionID: sessionID, request: fixture.controller.makeM1()).response
        let m3 = try fixture.controller.handleM2(m2)
        var tampered = try TLV8(data: m3)
        var encrypted = tampered.value(ofType: HAPTLVType.encryptedData)!
        encrypted[encrypted.count - 1] ^= 0x01
        tampered.set(HAPTLVType.encryptedData, encrypted)
        let badOutcome = try await fixture.service.handlePairVerify(sessionID: sessionID, request: tampered.encoded)
        #expect(badOutcome.sessionKeys == nil)
        #expect(try TLV8(data: badOutcome.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)

        // A fresh M1 on the same session starts over, then M3 succeeds.
        let m2b = try await fixture.service.handlePairVerify(sessionID: sessionID, request: fixture.controller.makeM1()).response
        let m3b = try fixture.controller.handleM2(m2b)
        let good = try await fixture.service.handlePairVerify(sessionID: sessionID, request: m3b)
        #expect(good.sessionKeys != nil)
    }

    @Test("malformed Pair Verify requests throw")
    func malformed() async throws {
        let fixture = try await makePairedFixture()
        let service = fixture.service
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairVerify(sessionID: UUID(), request: Data([0x06, 0x01, 0x03]))
        }
        // M1 with a wrong-length public key.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairVerify(sessionID: UUID(), request: TLV8([
                TLV8.Item(type: HAPTLVType.state, value: Data([1])),
                TLV8.Item(type: HAPTLVType.publicKey, value: Data(repeating: 1, count: 31)),
            ]).encoded)
        }
        // M3 with a non-existent session.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await service.handlePairVerify(sessionID: UUID(), request: TLV8([
                TLV8.Item(type: HAPTLVType.state, value: Data([3])),
                TLV8.Item(type: HAPTLVType.encryptedData, value: Data(repeating: 0, count: 32)),
            ]).encoded)
        }
    }
}

@Suite("HAP /pairings")
struct HAPPairingsTests {
    private func makeFixture(maxPairings: Int = 16) async throws -> (service: HAPPairingService, store: HAPInMemoryPairingStore, adminKey: Data, userKey: Data, secondAdminKey: Data) {
        let identity = makeTestIdentity()
        let adminKey = Data(repeating: 0xA1, count: 32)
        let userKey = Data(repeating: 0xB2, count: 32)
        let secondAdminKey = Data(repeating: 0xC3, count: 32)
        let store = HAPInMemoryPairingStore(identity: identity, pairings: [
            HAPPairing(identifier: "admin-1", publicKey: adminKey, permissions: .admin),
            HAPPairing(identifier: "user-1", publicKey: userKey, permissions: .regular),
        ])
        let service = try HAPPairingService(identity: identity, store: store, maxPairings: maxPairings)
        return (service, store, adminKey, userKey, secondAdminKey)
    }

    private func request(state: UInt8 = 1, method: HAPPairingMethod, identifier: String? = nil, publicKey: Data? = nil, permissions: UInt8? = nil) -> Data {
        var tlv = TLV8([
            TLV8.Item(type: HAPTLVType.state, value: Data([state])),
            TLV8.Item(type: HAPTLVType.method, value: Data([method.rawValue])),
        ])
        if let identifier { tlv.append(HAPTLVType.identifier, Data(identifier.utf8)) }
        if let publicKey { tlv.append(HAPTLVType.publicKey, publicKey) }
        if let permissions { tlv.append(HAPTLVType.permissions, Data([permissions])) }
        return tlv.encoded
    }

    @Test("non-admin and unverified callers receive an authentication error")
    func permissionChecks() async throws {
        let fixture = try await makeFixture()
        let listRequest = request(method: .listPairings)

        let asUser = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: "user-1", request: listRequest)
        let userTLV = try TLV8(data: asUser.response)
        #expect(userTLV.byte(ofType: HAPTLVType.state) == 2)
        #expect(userTLV.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        #expect(!asUser.pairingsChanged)

        let asNil = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: nil, request: listRequest)
        #expect(try TLV8(data: asNil.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)

        let asUnknown = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: "ghost", request: listRequest)
        #expect(try TLV8(data: asUnknown.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)

        // Non-admin cannot add or remove either.
        let add = request(method: .addPairing, identifier: "user-2", publicKey: fixture.secondAdminKey, permissions: 0)
        let addOutcome = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: "user-1", request: add)
        #expect(try TLV8(data: addOutcome.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        #expect(try await fixture.store.listPairings().count == 2)

        let remove = request(method: .removePairing, identifier: "admin-1")
        let removeOutcome = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: "user-1", request: remove)
        #expect(try TLV8(data: removeOutcome.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        #expect(try await fixture.store.listPairings().count == 2)
    }

    @Test("list returns every pairing with separator, public key and permissions")
    func listPairings() async throws {
        let fixture = try await makeFixture()
        let outcome = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .listPairings)
        )
        #expect(!outcome.pairingsChanged)
        let tlv = try TLV8(data: outcome.response)
        #expect(tlv.items.first?.type == HAPTLVType.state)
        #expect(tlv.byte(ofType: HAPTLVType.state) == 2)
        #expect(tlv.byte(ofType: HAPTLVType.error) == nil)

        // Entries are sorted by identifier and separated by 0xFF.
        let items = Array(tlv.items.dropFirst())
        #expect(items.count == 7) // id, key, perm, separator, id, key, perm
        #expect(items[0].type == HAPTLVType.identifier)
        #expect(String(decoding: items[0].value, as: UTF8.self) == "admin-1")
        #expect(items[1].type == HAPTLVType.publicKey)
        #expect(items[1].value == fixture.adminKey)
        #expect(items[2].type == HAPTLVType.permissions)
        #expect(items[2].value == Data([1]))
        #expect(items[3].type == HAPTLVType.separator)
        #expect(items[3].value.isEmpty)
        #expect(items[4].type == HAPTLVType.identifier)
        #expect(String(decoding: items[4].value, as: UTF8.self) == "user-1")
        #expect(items[5].value == fixture.userKey)
        #expect(items[6].value == Data([0]))
    }

    @Test("add pairing adds, updates permissions, rejects mismatched keys, and enforces max peers")
    func addPairing() async throws {
        let fixture = try await makeFixture(maxPairings: 3)

        // Add a new regular controller.
        let addNew = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .addPairing, identifier: "user-2", publicKey: fixture.secondAdminKey, permissions: 0)
        )
        let addTLV = try TLV8(data: addNew.response)
        #expect(addTLV.byte(ofType: HAPTLVType.state) == 2)
        #expect(addTLV.byte(ofType: HAPTLVType.error) == nil)
        #expect(addNew.pairingsChanged)
        #expect(try await fixture.store.pairing(withIdentifier: "user-2")?.permissions == .regular)
        #expect(try await fixture.store.pairing(withIdentifier: "user-2")?.publicKey == fixture.secondAdminKey)

        // A known identifier with a different public key is rejected without changing anything.
        let mismatch = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .addPairing, identifier: "user-2", publicKey: fixture.adminKey, permissions: 1)
        )
        #expect(try TLV8(data: mismatch.response).byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.unknown.rawValue)
        #expect(try await fixture.store.pairing(withIdentifier: "user-2")?.permissions == .regular)

        // Re-adding with the same key updates permissions (regular -> admin).
        let promote = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .addPairing, identifier: "user-2", publicKey: fixture.secondAdminKey, permissions: 1)
        )
        #expect(try TLV8(data: promote.response).byte(ofType: HAPTLVType.error) == nil)
        #expect(promote.pairingsChanged)
        #expect(try await fixture.store.pairing(withIdentifier: "user-2")?.permissions == .admin)

        // Store is full (3 of 3).
        let full = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .addPairing, identifier: "user-3", publicKey: Data(repeating: 0xD4, count: 32), permissions: 0)
        )
        let fullTLV = try TLV8(data: full.response)
        #expect(fullTLV.byte(ofType: HAPTLVType.state) == 2)
        #expect(fullTLV.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.maxPeers.rawValue)
        #expect(try await fixture.store.listPairings().count == 3)
    }

    @Test("removing pairings cascades when the last admin disappears")
    func removePairing() async throws {
        let fixture = try await makeFixture()

        // Removing an unknown identifier succeeds without changes.
        let missing = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .removePairing, identifier: "does-not-exist")
        )
        #expect(try TLV8(data: missing.response).byte(ofType: HAPTLVType.state) == 2)
        #expect(try TLV8(data: missing.response).byte(ofType: HAPTLVType.error) == nil)
        #expect(!missing.pairingsChanged)
        #expect(try await fixture.store.listPairings().count == 2)

        // Add a second admin, then remove the regular controller.
        _ = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .addPairing, identifier: "admin-2", publicKey: fixture.secondAdminKey, permissions: 1)
        )
        let removeUser = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .removePairing, identifier: "user-1")
        )
        #expect(removeUser.pairingsChanged)
        #expect(try await fixture.store.listPairings().map(\.identifier).sorted() == ["admin-1", "admin-2"])

        // Removing admin-1 leaves admin-2 as the remaining admin: other pairings stay.
        let removeAdmin1 = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .removePairing, identifier: "admin-1")
        )
        #expect(removeAdmin1.pairingsChanged)
        #expect(try await fixture.store.listPairings().map(\.identifier) == ["admin-2"])

        // Removing the last admin removes every pairing.
        let removeLastAdmin = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-2",
            request: request(method: .removePairing, identifier: "admin-2")
        )
        #expect(removeLastAdmin.pairingsChanged)
        #expect(try await fixture.store.listPairings().isEmpty)
    }

    @Test("downgrading the only admin via add removes all pairings")
    func downgradeLastAdmin() async throws {
        let fixture = try await makeFixture()
        let outcome = try await fixture.service.handlePairings(
            sessionID: UUID(),
            pairingIdentifier: "admin-1",
            request: request(method: .addPairing, identifier: "admin-1", publicKey: fixture.adminKey, permissions: 0)
        )
        #expect(try TLV8(data: outcome.response).byte(ofType: HAPTLVType.error) == nil)
        #expect(outcome.pairingsChanged)
        #expect(try await fixture.store.listPairings().isEmpty)
    }

    @Test("malformed /pairings requests throw")
    func malformed() async throws {
        let fixture = try await makeFixture()
        let admin = "admin-1"
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: admin, request: Data([0x00]))
        }
        // Wrong state.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: admin, request: self.request(state: 2, method: .listPairings))
        }
        // Invalid method.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: admin, request: TLV8([
                TLV8.Item(type: HAPTLVType.state, value: Data([1])),
                TLV8.Item(type: HAPTLVType.method, value: Data([HAPPairingMethod.pairSetup.rawValue])),
            ]).encoded)
        }
        // Add with invalid permissions bit and bad public key length.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: admin, request: self.request(method: .addPairing, identifier: "x", publicKey: Data(repeating: 1, count: 32), permissions: 0x02))
        }
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: admin, request: self.request(method: .addPairing, identifier: "x", publicKey: Data(repeating: 1, count: 31), permissions: 0))
        }
        // Remove without identifier.
        await #expect(throws: HAPPairingServiceError.malformedRequest) {
            _ = try await fixture.service.handlePairings(sessionID: UUID(), pairingIdentifier: admin, request: self.request(method: .removePairing))
        }
    }
}
