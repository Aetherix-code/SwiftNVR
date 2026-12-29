import Darwin
import Foundation
import Network
import os

// MARK: - Delegate interface

/// A read of one characteristic requested by a paired controller.
public struct HAPCharacteristicReadRequest: Sendable, Equatable {
    public let aid: Int
    public let iid: Int
    /// Snapshot of the characteristic definition from the accessory database.
    public let characteristic: HAPCharacteristic

    public init(aid: Int, iid: Int, characteristic: HAPCharacteristic) {
        self.aid = aid
        self.iid = iid
        self.characteristic = characteristic
    }
}

/// Result returned by ``HAPAccessoryDelegate/readCharacteristic(_:)``.
public enum HAPCharacteristicReadResult: Sendable, Equatable {
    case success(HAPCharacteristicValue)
    /// A successful read whose JSON value is `null` (event-only characteristics such as
    /// ProgrammableSwitchEvent on IP accessories).
    case successNull
    case failure(HAPStatus)
}

/// A validated write of one characteristic requested by a paired controller.
public struct HAPCharacteristicWriteRequest: Sendable, Equatable {
    public let aid: Int
    public let iid: Int
    public let characteristic: HAPCharacteristic
    /// Typed, format-validated value. Absent when the request only changed `ev`.
    public let value: HAPCharacteristicValue?
    /// True when the write was authorized through a `PUT /prepare` timed-write transaction.
    public let isTimedWrite: Bool
    /// Value of the optional `remote` flag sent by the controller (remote access).
    public let remote: Bool
    /// True when the controller asked for a value back (`"r": true`) on a write-response
    /// characteristic. Return the response value in ``HAPCharacteristicWriteResult/success(_:)``.
    public let responseRequested: Bool
    /// Pair Verify shared secret of the connection carrying this write, when encrypted.
    public let pairVerifySharedSecret: Data?

    public init(
        aid: Int,
        iid: Int,
        characteristic: HAPCharacteristic,
        value: HAPCharacteristicValue?,
        isTimedWrite: Bool,
        remote: Bool,
        responseRequested: Bool = false,
        pairVerifySharedSecret: Data? = nil
    ) {
        self.aid = aid
        self.iid = iid
        self.characteristic = characteristic
        self.value = value
        self.isTimedWrite = isTimedWrite
        self.remote = remote
        self.responseRequested = responseRequested
        self.pairVerifySharedSecret = pairVerifySharedSecret
    }
}

/// Result returned by ``HAPAccessoryDelegate/writeCharacteristic(_:)``.
public struct HAPCharacteristicWriteResult: Sendable, Equatable {
    public let status: HAPStatus
    /// Optional value returned to the controller for `write-response` (`wr`) characteristics when
    /// the request set `"r": true`; sent in a `207 Multi-Status` response.
    public let value: HAPCharacteristicValue?

    public init(status: HAPStatus, value: HAPCharacteristicValue? = nil) {
        self.status = status
        self.value = value
    }

    public static func success(_ value: HAPCharacteristicValue? = nil) -> HAPCharacteristicWriteResult {
        HAPCharacteristicWriteResult(status: .success, value: value)
    }

    public static func failure(_ status: HAPStatus) -> HAPCharacteristicWriteResult {
        HAPCharacteristicWriteResult(status: status == .success ? .unableToCommunicate : status, value: nil)
    }
}

/// Security context of a request, passed to custom request handlers.
public struct HAPRequestContext: Sendable, Equatable {
    public let connectionID: UUID
    /// Pairing identifier of the verified controller (nil on an unencrypted connection).
    public let pairingIdentifier: String?
    /// Whether the verified controller had admin permissions when it completed Pair Verify.
    public let isAdmin: Bool
    /// True once the connection has completed Pair Verify and switched to encrypted framing.
    public let isEncrypted: Bool
    /// Pair Verify X25519 shared secret for this connection (for HomeKit Data Stream keying).
    public let pairVerifySharedSecret: Data?

    public init(
        connectionID: UUID,
        pairingIdentifier: String?,
        isAdmin: Bool,
        isEncrypted: Bool,
        pairVerifySharedSecret: Data? = nil
    ) {
        self.connectionID = connectionID
        self.pairingIdentifier = pairingIdentifier
        self.isAdmin = isAdmin
        self.isEncrypted = isEncrypted
        self.pairVerifySharedSecret = pairVerifySharedSecret
    }
}

/// Callbacks the app implements to supply accessories and handle characteristic traffic.
///
/// All methods are `async` and `Sendable`, so a `@MainActor` class (for example the app's bridge
/// model) can conform directly; the server awaits it from its own actor.
///
/// The built-in server handles Pair Setup, Pair Verify, `/pairings`, `/accessories`,
/// `/characteristics`, `/identify`, `/prepare` and `/configured`. Everything else on an encrypted
/// connection (for example `/resource`) is forwarded to ``handleCustomRequest(_:context:)``.
/// Camera streaming and HKSV recording themselves are *not* implemented here: the delegate
/// answers the camera TLV characteristics (`SetupEndpoints`, `SelectedRTPStreamConfiguration`,
/// `SetupDataStreamTransport`, `SelectedCameraRecordingConfiguration`, ...) and the app layer owns
/// the RTP/SRTP, HDS and fMP4 pipelines.
public protocol HAPAccessoryDelegate: Sendable {
    /// Returns the current accessory database. Called for `GET /accessories` and to resolve
    /// characteristics for reads/writes, so it should be cheap (return a cached value).
    func accessoryDatabase() async -> HAPAccessoryDatabase
    /// Reads a characteristic value. Return `.failure(.resourceDoesNotExist)` or another
    /// ``HAPStatus`` when the value cannot be read.
    func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult
    /// Applies a characteristic write. Return `.success()` (optionally with a response value for
    /// write-response characteristics) or `.failure(status)` describing the error.
    func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult
    /// Called for `POST /identify` while the bridge is unpaired (for example blink a LED).
    func identifyPrimaryAccessory() async
    /// Hook for additional HTTP paths and queries on encrypted connections. Return nil to produce
    /// `404 Not Found`.
    func handleCustomRequest(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> HAPHTTPResponse?
}

public extension HAPAccessoryDelegate {
    func identifyPrimaryAccessory() async {}
    func handleCustomRequest(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> HAPHTTPResponse? { nil }
}

// MARK: - Server configuration and status

public struct HAPServerConfiguration: Sendable, Equatable {
    /// Bonjour service name. When nil the identity's persisted name is used.
    public var name: String?
    /// TCP port. `0` lets the system choose an available port (exposed through ``HAPServerStatus``).
    public var port: UInt16
    /// Maximum number of paired controllers.
    public var maxPairings: Int

    public init(name: String? = nil, port: UInt16 = 0, maxPairings: Int = 16) {
        self.name = name
        self.port = port
        self.maxPairings = maxPairings
    }
}

public struct HAPServerStatus: Sendable, Equatable {
    public var isRunning: Bool
    /// Bound TCP port (nil when stopped).
    public var port: UInt16?
    /// Non-loopback IPv4 addresses of active network interfaces, for display in the UI.
    public var addresses: [String]
    public var name: String?
    public var isPaired: Bool
    public var pairingCount: Int
    public var deviceID: String?
    /// Setup code (`XXX-XX-XXX`). Only show it (and the QR code) in the UI while `isPaired` is false.
    public var setupCode: String?
    public var setupID: String?
    /// `X-HM://...` payload for the HomeKit QR code. Only show the QR code while `isPaired` is false.
    public var setupURI: String?
    /// Bonjour `sh` setup hash (Base64).
    public var setupHash: String?
    public var lastError: String?

    public static let stopped = HAPServerStatus(
        isRunning: false, port: nil, addresses: [], name: nil, isPaired: false, pairingCount: 0
    )

    /// Ready-to-display `ip:port` strings for the UI (empty when no network address is known).
    public var connectionAddresses: [String] {
        guard let port else { return [] }
        return addresses.map { "\($0):\(port)" }
    }
}

public enum HAPServerError: Error, Equatable, Sendable {
    case alreadyRunning
    case notRunning
    case listenerFailed(String)
    case cancelled
    case invalidIdentity
}

// MARK: - Bonjour helpers

/// `_hap._tcp` Bonjour TXT record construction and parsing.
public enum HAPBonjour {
    public static let serviceType = "_hap._tcp"
    public static let protocolVersion = "1.1"

    /// TXT record fields advertised for the bridge (HAP specification Table 6-7):
    /// `c#` configuration number, `ff` feature flags, `id` device ID, `md` model, `pv` protocol
    /// version, `s#` state number, `sf` status flags, `ci` category, `sh` setup hash.
    public static func txtDictionary(identity: HAPBridgeIdentity, isPaired: Bool) -> [String: String] {
        [
            "c#": String(identity.configurationNumber),
            "ff": String(identity.featureFlags),
            "id": identity.deviceID,
            "md": identity.model,
            "pv": protocolVersion,
            // HAP spec Table 6-7: current state number, MUST be 1 for HAP over IP.
            "s#": "1",
            "sf": isPaired ? "0" : "1",
            "ci": String(identity.category),
            "sh": identity.setupHash,
        ]
    }

    /// Encodes a TXT record as a sequence of length-prefixed `key=value` UTF-8 strings.
    public static func txtRecordData(from dictionary: [String: String]) -> Data {
        var data = Data()
        for key in dictionary.keys.sorted() {
            let entry = Data("\(key)=\(dictionary[key] ?? "")".utf8)
            guard entry.count <= 255 else { continue }
            data.append(UInt8(entry.count))
            data.append(entry)
        }
        return data
    }

    public static func txtRecordData(identity: HAPBridgeIdentity, isPaired: Bool) -> Data {
        txtRecordData(from: txtDictionary(identity: identity, isPaired: isPaired))
    }

    /// Decodes a DNS-SD TXT record into a dictionary (inverse of ``txtRecordData(from:)``).
    public static func parseTXTRecordData(_ data: Data) -> [String: String] {
        let bytes = [UInt8](data)
        var result: [String: String] = [:]
        var index = 0
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            guard index + length <= bytes.count else { break }
            let entry = String(decoding: bytes[index..<(index + length)], as: UTF8.self)
            index += length
            if let equals = entry.firstIndex(of: "=") {
                result[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
            } else if !entry.isEmpty {
                result[entry] = ""
            }
        }
        return result
    }
}

/// Network interface helpers.
public enum HAPNetwork {
    /// Non-loopback IPv4 addresses of interfaces that are up, ordered with `en*` interfaces first.
    public static func localIPv4Addresses() -> [String] {
        var addresses: [(name: String, address: String)] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            defer { cursor = pointer.pointee.ifa_next }
            let flags = Int32(pointer.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: pointer.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("bridge") {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            if result == 0 {
                let length = host.firstIndex(of: 0) ?? host.count
                addresses.append((name, String(decoding: host[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)))
            }
        }
        addresses.sort { lhs, rhs in
            let lhsEn = lhs.name.hasPrefix("en")
            let rhsEn = rhs.name.hasPrefix("en")
            if lhsEn != rhsEn { return lhsEn }
            return lhs.name < rhs.name
        }
        var seen = Set<String>()
        return addresses.compactMap { seen.insert($0.address).inserted ? $0.address : nil }
    }

    /// The local address the system routes to `host` on `ipVersion`, determined by connecting an
    /// unbound UDP socket and reading `getsockname`.
    ///
    /// This is the address that must be bound (and advertised to the controller) for a media
    /// socket to reach the controller. In particular, when the controller is a local HomeKit
    /// daemon on another local interface (for example a bridge/virtual interface or an interface
    /// `localIPv4Addresses()` excludes), binding a LAN address silently drops UDP packets.
    public static func routedLocalAddress(
        to host: String,
        port: UInt16,
        ipVersion: HAPLegacyIPVersion = .ipv4
    ) -> String? {
        let family = ipVersion == .ipv6 ? AF_INET6 : AF_INET
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &results) == 0, let info = results else {
            return nil
        }
        defer { freeaddrinfo(results) }
        guard connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else { return nil }
        var local = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let status = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard status == 0 else { return nil }
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let nameStatus = withUnsafePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                getnameinfo(address, length, &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard nameStatus == 0 else { return nil }
        let end = hostBuffer.firstIndex(of: 0) ?? hostBuffer.count
        var address = String(decoding: hostBuffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if ipVersion == .ipv6, !address.isEmpty, !address.contains("%") {
            let scopeID = withUnsafeBytes(of: local) { raw -> UInt32 in
                guard let base = raw.baseAddress else { return 0 }
                return base.assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_scope_id
            }
            if scopeID != 0 {
                var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                if if_indextoname(scopeID, &nameBuffer) != nil {
                    let nameEnd = nameBuffer.firstIndex(of: 0) ?? nameBuffer.count
                    let name = String(decoding: nameBuffer[..<nameEnd].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !name.isEmpty {
                        address += "%" + name
                    }
                }
            }
        }
        return address.isEmpty ? nil : address
    }

    /// Non-loopback, non-link-local IPv6 addresses of interfaces that are up, ordered with `en*`
    /// interfaces first.
    public static func localIPv6Addresses() -> [String] {
        var addresses: [(name: String, address: String)] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            defer { cursor = pointer.pointee.ifa_next }
            let flags = Int32(pointer.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6) else { continue }
            let name = String(cString: pointer.pointee.ifa_name)
            if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("bridge") {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let length = host.firstIndex(of: 0) ?? host.count
            let text = String(decoding: host[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // Skip link-local (fe80::) and unique-local is allowed; link-local needs a scope id.
            if text.lowercased().hasPrefix("fe80") { continue }
            addresses.append((name, text))
        }
        addresses.sort { lhs, rhs in
            let lhsEn = lhs.name.hasPrefix("en")
            let rhsEn = rhs.name.hasPrefix("en")
            if lhsEn != rhsEn { return lhsEn }
            return lhs.name < rhs.name
        }
        var seen = Set<String>()
        return addresses.compactMap { seen.insert($0.address).inserted ? $0.address : nil }
    }
}

// MARK: - Server

/// HAP-over-IP accessory server (bridge) built on Network.framework.
///
/// The server owns the TCP listener, Bonjour advertisement (`_hap._tcp`), per-connection HTTP/1.1
/// and encrypted session framing, and the pairing state machines. Accessories and characteristic
/// behavior come from the ``HAPAccessoryDelegate``; identity and pairings come from the
/// ``HAPPairingStore``. No files are written by SwiftNVRKit.
///
/// Built-in routes:
/// - `POST /pair-setup`, `POST /pair-verify` (plaintext HTTP only)
/// - `POST /pairings` (encrypted, admin only): add / remove / list
/// - `GET /accessories`, `GET /characteristics`, `PUT /characteristics` (encrypted)
/// - `PUT /prepare` (timed writes), `POST /identify` (unpaired only), `POST /configured`
/// - anything else on an encrypted connection goes to
///   ``HAPAccessoryDelegate/handleCustomRequest(_:context:)`` (for example `/resource`)
///
/// ```swift
/// // The delegate can live on the main actor; protocol methods are async and Sendable.
/// @MainActor final class HomeKitBridge: HAPAccessoryDelegate { /* ... */ }
///
/// let server = HAPServer(store: sqliteStore, configuration: .init(port: 51826), delegate: bridgeModel)
/// try await server.start()
/// let status = await server.currentStatus()   // port, IP addresses, setup URI, pairing state
/// ```
///
/// Not implemented in this core (left to the app layer, see ``HAPCameraAccessoryBuilder``): RTP/SRTP
/// media streaming, HDS (HomeKit Data Stream) TCP connections for HKSV recordings, fMP4/HEVC
/// encoding, and snapshot/camera event `/resource` handlers.
public actor HAPServer {
    public static let maxConnections = 32

    public nonisolated let store: any HAPPairingStore
    public nonisolated let configuration: HAPServerConfiguration
    private let delegate: any HAPAccessoryDelegate
    private let networkQueue = DispatchQueue(label: "app.swiftnvr.homekit.server")

    private var listener: NWListener?
    private var connections: [UUID: HAPConnection] = [:]
    private var pairingService: HAPPairingService?
    private var identity: HAPBridgeIdentity?
    private var subscriptions: [UUID: Set<CharacteristicReference>] = [:]
    private var timedWrites: [UUID: TimedWrite] = [:]
    private var status: HAPServerStatus = .stopped
    private var isTransitioning = false

    public init(store: any HAPPairingStore, configuration: HAPServerConfiguration = .init(), delegate: any HAPAccessoryDelegate) {
        self.store = store
        self.configuration = configuration
        self.delegate = delegate
    }

    // MARK: Lifecycle

    /// Loads or creates the bridge identity, starts the TCP listener, and advertises `_hap._tcp`.
    public func start() async throws {
        guard listener == nil, !isTransitioning else { throw HAPServerError.alreadyRunning }
        isTransitioning = true
        defer { isTransitioning = false }

        var loaded = try await store.loadIdentity()
        if loaded == nil {
            loaded = HAPBridgeIdentity.generate(name: configuration.name ?? "SwiftNVR")
            try await store.saveIdentity(loaded!)
        }
        guard var bridgeIdentity = loaded else { throw HAPServerError.invalidIdentity }
        if let name = configuration.name, !name.isEmpty, bridgeIdentity.name != name {
            bridgeIdentity.name = name
            try await store.saveIdentity(bridgeIdentity)
        }
        guard bridgeIdentity.isValid else {
            status.lastError = "Invalid bridge identity (setup code, setup ID, device ID or key seed)."
            throw HAPServerError.invalidIdentity
        }

        let service: HAPPairingService
        do {
            service = try HAPPairingService(identity: bridgeIdentity, store: store, maxPairings: configuration.maxPairings)
        } catch {
            throw HAPServerError.invalidIdentity
        }

        let pairings = try await store.listPairings()
        let isPaired = !pairings.isEmpty

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let endpointPort: NWEndpoint.Port
        if configuration.port == 0 {
            endpointPort = .any
        } else if let explicit = NWEndpoint.Port(rawValue: configuration.port) {
            endpointPort = explicit
        } else {
            endpointPort = .any
        }
        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters, on: endpointPort)
        } catch {
            status.lastError = "Unable to create listener: \(error.localizedDescription)"
            throw HAPServerError.listenerFailed(error.localizedDescription)
        }

        newListener.service = NWListener.Service(
            name: bridgeIdentity.name,
            type: HAPBonjour.serviceType,
            domain: nil,
            txtRecord: HAPBonjour.txtRecordData(identity: bridgeIdentity, isPaired: isPaired)
        )

        let boundPort: UInt16
        do {
            boundPort = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
                let box = ListenerContinuationBox(continuation)
                newListener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if let port = newListener.port?.rawValue {
                            box.resume(returning: port)
                        } else {
                            box.resume(throwing: HAPServerError.listenerFailed("Listener has no bound port"))
                        }
                    case .failed(let error):
                        box.resume(throwing: HAPServerError.listenerFailed(error.localizedDescription))
                    case .cancelled:
                        box.resume(throwing: HAPServerError.cancelled)
                    default:
                        break
                    }
                }
                newListener.newConnectionHandler = { [weak self] connection in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    Task { await self.accept(connection) }
                }
                newListener.start(queue: networkQueue)
            }
        } catch {
            newListener.stateUpdateHandler = nil
            newListener.newConnectionHandler = nil
            newListener.cancel()
            let message = (error as? HAPServerError).map { "\($0)" } ?? error.localizedDescription
            status.lastError = "HomeKit listener failed: \(message)"
            throw error
        }

        listener = newListener
        identity = bridgeIdentity
        pairingService = service
        status = HAPServerStatus(
            isRunning: true,
            port: boundPort,
            addresses: HAPNetwork.localIPv4Addresses(),
            name: bridgeIdentity.name,
            isPaired: isPaired,
            pairingCount: pairings.count,
            deviceID: bridgeIdentity.deviceID,
            setupCode: bridgeIdentity.setupCode,
            setupID: bridgeIdentity.setupID,
            setupURI: bridgeIdentity.setupPayload,
            setupHash: bridgeIdentity.setupHash,
            lastError: nil
        )
    }

    /// Stops listening, cancels all connections, and clears session state. The identity and
    /// pairings remain in the store so a later ``start()`` resumes without re-pairing.
    public func stop() async {
        guard listener != nil || !connections.isEmpty else { return }
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        let activeConnections = connections
        let connectionIDs = Array(activeConnections.keys)
        connections.removeAll()
        subscriptions.removeAll()
        timedWrites.removeAll()
        for (_, connection) in activeConnections {
            await connection.cancel()
        }
        if let pairingService {
            for id in connectionIDs {
                await pairingService.removeSession(id)
            }
        }
        let pairings = (try? await store.listPairings()) ?? []
        status = HAPServerStatus(
            isRunning: false,
            port: nil,
            addresses: [],
            name: identity?.name,
            isPaired: !pairings.isEmpty,
            pairingCount: pairings.count,
            deviceID: identity?.deviceID,
            setupCode: identity?.setupCode,
            setupID: identity?.setupID,
            setupURI: identity?.setupPayload,
            setupHash: identity?.setupHash,
            lastError: status.lastError
        )
    }

    /// Current server state including bound port, addresses, setup payload and pairing state.
    ///
    /// While running, the address list is re-read from the active network interfaces so the UI
    /// sees address changes (Wi-Fi switches, DHCP renewals) on its next refresh.
    public func currentStatus() -> HAPServerStatus {
        var snapshot = status
        if snapshot.isRunning {
            snapshot.addresses = HAPNetwork.localIPv4Addresses()
        }
        return snapshot
    }

    /// Pairings stored on the accessory, sorted by identifier.
    public func listPairings() async -> [HAPPairing] {
        let pairings = (try? await store.listPairings()) ?? []
        return pairings.sorted { $0.identifier < $1.identifier }
    }

    /// Removes one pairing (UI "remove controller"). If it was the last admin pairing, all pairings
    /// are removed and every paired connection is closed.
    public func removePairing(identifier: String) async throws {
        let changed: Bool
        if let pairingService {
            changed = try await pairingService.removePairing(identifier: identifier)
        } else {
            changed = try await removePairingDirectly(identifier: identifier)
        }
        guard changed else { return }
        await closeConnectionsWithInvalidPairings(except: nil)
        await refreshAdvertisement()
    }

    /// Removes every pairing (UI "reset HomeKit"). The bridge identity and setup code are kept.
    public func removeAllPairings() async throws {
        try await store.removeAllPairings()
        await closeConnectionsWithInvalidPairings(except: nil)
        await refreshAdvertisement()
    }

    /// Full factory reset: forgets all pairings and generates a fresh identity (device ID, Ed25519
    /// seed, setup ID and, unless `keepSetupCode` is true, a new setup code). Restarts advertising
    /// with the new identity when running.
    public func factoryReset(keepSetupCode: Bool = false) async throws {
        let previous = identity
        var fresh = HAPBridgeIdentity.generate(
            name: configuration.name ?? previous?.name ?? "SwiftNVR",
            model: previous?.model ?? "SwiftNVR",
            category: previous?.category ?? HAPAccessoryCategory.bridge
        )
        if keepSetupCode, let previous {
            fresh.setupCode = previous.setupCode
        }
        try await store.removeAllPairings()
        try await store.saveUnsuccessfulAuthenticationAttempts(0)
        try await store.saveIdentity(fresh)

        await closeAllConnections()
        identity = fresh
        if listener != nil {
            pairingService = try HAPPairingService(identity: fresh, store: store, maxPairings: configuration.maxPairings)
            listener?.service = NWListener.Service(
                name: fresh.name,
                type: HAPBonjour.serviceType,
                domain: nil,
                txtRecord: HAPBonjour.txtRecordData(identity: fresh, isPaired: false)
            )
            status.name = fresh.name
            status.isPaired = false
            status.pairingCount = 0
            status.deviceID = fresh.deviceID
            status.setupCode = fresh.setupCode
            status.setupID = fresh.setupID
            status.setupURI = fresh.setupPayload
            status.setupHash = fresh.setupHash
        }
    }

    private func removePairingDirectly(identifier: String) async throws -> Bool {
        guard let existing = try await store.pairing(withIdentifier: identifier) else { return false }
        try await store.removePairing(withIdentifier: identifier)
        if existing.isAdmin {
            let remaining = try await store.listPairings()
            if !remaining.contains(where: { $0.isAdmin }) {
                try await store.removeAllPairings()
            }
        }
        return true
    }

    // MARK: Event notifications

    /// Sends an `EVENT/1.0` notification to every encrypted connection subscribed to the
    /// characteristic (`ev: true`). Values are JSON-encoded the same way as read responses.
    public func notify(aid: Int, iid: Int, value: HAPCharacteristicValue) async {
        await notifySubscribers(aid: aid, iid: iid, value: value, excluding: nil)
    }

    /// Sends an `EVENT/1.0` notification to every subscribed encrypted connection except
    /// `excludedConnectionID`. Write-triggered notifications exclude the connection that issued
    /// the write, as required by HAP (otherwise controllers can end up in a write/event loop).
    private func notifySubscribers(
        aid: Int,
        iid: Int,
        value: HAPCharacteristicValue,
        excluding excludedConnectionID: UUID?
    ) async {
        let reference = CharacteristicReference(aid: aid, iid: iid)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(EventPayload(characteristics: [EventCharacteristic(aid: aid, iid: iid, value: value.jsonValue)])) else {
            return
        }
        let header = "EVENT/1.0 200 OK\r\nContent-Type: application/hap+json\r\nContent-Length: \(body.count)\r\n\r\n"
        let payload = Data(header.utf8) + body
        var sent = 0
        for (connectionID, connection) in connections
        where connectionID != excludedConnectionID && subscriptions[connectionID]?.contains(reference) == true {
            await connection.sendEvent(payload)
            sent += 1
        }
        Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").notice("HAP notify aid=\(aid, privacy: .public) iid=\(iid, privacy: .public) sent=\(sent, privacy: .public) connections=\(self.connections.count, privacy: .public)")
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard listener != nil, connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let id = UUID()
        let handler = HAPConnection(id: id, connection: connection, server: self, networkQueue: networkQueue)
        connections[id] = handler
        Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").notice("HAP connection accepted active=\(self.connections.count, privacy: .public)")
        Task { await handler.run() }
    }

    fileprivate func connectionDidClose(_ id: UUID) async {
        connections.removeValue(forKey: id)
        subscriptions.removeValue(forKey: id)
        timedWrites.removeValue(forKey: id)
        if let pairingService {
            await pairingService.removeSession(id)
        }
        Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").notice("HAP connection closed active=\(self.connections.count, privacy: .public)")
    }

    private func closeAllConnections() async {
        let active = connections
        connections.removeAll()
        subscriptions.removeAll()
        timedWrites.removeAll()
        for (_, connection) in active {
            await connection.cancel()
        }
        if let pairingService {
            for id in active.keys {
                await pairingService.removeSession(id)
            }
        }
    }

    /// Closes every encrypted connection whose pairing identifier no longer exists in the store.
    /// The connection that issued the current `/pairings` request is skipped here because it
    /// closes itself after sending its response.
    private func closeConnectionsWithInvalidPairings(except currentConnectionID: UUID?) async {
        let validIdentifiers = Set(((try? await store.listPairings()) ?? []).map(\.identifier))
        for (connectionID, connection) in connections where connectionID != currentConnectionID {
            let context = await connection.contextSnapshot()
            guard context.isEncrypted else { continue }
            if let pairingIdentifier = context.pairingIdentifier, validIdentifiers.contains(pairingIdentifier) {
                continue
            }
            await connection.cancel()
        }
    }

    private func refreshAdvertisement() async {
        let pairings = (try? await store.listPairings()) ?? []
        let isPaired = !pairings.isEmpty
        if let listener, let identity {
            listener.service = NWListener.Service(
                name: identity.name,
                type: HAPBonjour.serviceType,
                domain: nil,
                txtRecord: HAPBonjour.txtRecordData(identity: identity, isPaired: isPaired)
            )
        }
        status.isPaired = isPaired
        status.pairingCount = pairings.count
    }

    // MARK: Routing

    fileprivate func handle(request: HAPHTTPRequest, context: HAPRequestContext) async -> RouteResult {
        let method = request.method
        let path = request.path

        switch (method, path) {
        case ("POST", "/identify"):
            if context.isEncrypted {
                return RouteResult(response: .hapStatus(.insufficientPrivileges, httpStatus: 400))
            }
            do {
                let pairings = try await store.listPairings()
                if !pairings.isEmpty {
                    return RouteResult(response: .hapStatus(.insufficientPrivileges, httpStatus: 400))
                }
            } catch {
                return RouteResult(response: .internalServerError())
            }
            await delegate.identifyPrimaryAccessory()
            return RouteResult(response: .noContent())

        case ("POST", "/pair-setup"):
            if context.isEncrypted {
                return RouteResult(response: .badRequest())
            }
            guard let pairingService else { return RouteResult(response: .internalServerError()) }
            do {
                let wasPaired = await pairingService.isPaired()
                let responseTLV = try await pairingService.handlePairSetup(sessionID: context.connectionID, request: request.body)
                let isPairedNow = await pairingService.isPaired()
                if wasPaired != isPairedNow {
                    await refreshAdvertisement()
                }
                return RouteResult(response: .tlv8(responseTLV))
            } catch HAPPairingServiceError.malformedRequest {
                return RouteResult(response: .badRequest())
            } catch {
                return RouteResult(response: .internalServerError())
            }

        case ("POST", "/pair-verify"):
            if context.isEncrypted {
                return RouteResult(response: .badRequest())
            }
            guard let pairingService else { return RouteResult(response: .internalServerError()) }
            do {
                let outcome = try await pairingService.handlePairVerify(sessionID: context.connectionID, request: request.body)
                return RouteResult(response: .tlv8(outcome.response), newSession: outcome.sessionKeys)
            } catch HAPPairingServiceError.malformedRequest {
                return RouteResult(response: .badRequest())
            } catch {
                return RouteResult(response: .internalServerError())
            }

        case ("POST", "/pairings"):
            guard context.isEncrypted, let pairingIdentifier = context.pairingIdentifier else {
                return RouteResult(response: .connectionAuthorizationRequired())
            }
            guard let pairingService else { return RouteResult(response: .internalServerError()) }
            do {
                let outcome = try await pairingService.handlePairings(
                    sessionID: context.connectionID,
                    pairingIdentifier: pairingIdentifier,
                    request: request.body
                )
                var closeAfter = false
                if outcome.pairingsChanged {
                    await closeConnectionsWithInvalidPairings(except: context.connectionID)
                    closeAfter = (try? await store.pairing(withIdentifier: pairingIdentifier)) == nil
                    await refreshAdvertisement()
                }
                return RouteResult(response: .tlv8(outcome.response), closeAfterResponse: closeAfter)
            } catch HAPPairingServiceError.malformedRequest {
                return RouteResult(response: .badRequest())
            } catch {
                return RouteResult(response: .internalServerError())
            }

        case ("GET", "/accessories"):
            guard context.isEncrypted else {
                return RouteResult(response: .hapStatus(.insufficientAuthorization, httpStatus: 470))
            }
            let database = await delegate.accessoryDatabase()
            do {
                let json = try database.accessoriesJSONData()
                let summary = database.accessories.map { accessory in
                    "\(accessory.aid):[\(accessory.services.map(\.type).joined(separator: ","))]"
                }.joined(separator: " ")
                Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").notice("HAP accessories read accessories=\(database.accessories.count, privacy: .public) bytes=\(json.count, privacy: .public) services=\(summary, privacy: .public)")
                return RouteResult(response: .hapJSON(json))
            } catch {
                return RouteResult(response: .internalServerError())
            }

        case ("GET", "/characteristics"):
            guard context.isEncrypted else {
                return RouteResult(response: .hapStatus(.insufficientAuthorization, httpStatus: 470))
            }
            return await handleReadCharacteristics(request, context: context)

        case ("PUT", "/characteristics"):
            guard context.isEncrypted else {
                return RouteResult(response: .hapStatus(.insufficientAuthorization, httpStatus: 470))
            }
            return await handleWriteCharacteristics(request, context: context)

        case ("PUT", "/prepare"):
            guard context.isEncrypted else {
                return RouteResult(response: .connectionAuthorizationRequired())
            }
            return handlePrepare(request: request, context: context)

        case ("POST", "/configured"):
            guard context.isEncrypted else {
                return RouteResult(response: .connectionAuthorizationRequired())
            }
            return RouteResult(response: .noContent())

        default:
            return await handleUnmatchedRoute(request, context: context)
        }
    }

    private func handleUnmatchedRoute(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> RouteResult {
        if Self.builtInPaths.contains(request.path) {
            switch request.path {
            case "/identify", "/pair-setup", "/pair-verify":
                return RouteResult(response: .methodNotAllowed())
            default:
                if !context.isEncrypted {
                    return RouteResult(response: .connectionAuthorizationRequired())
                }
                return RouteResult(response: .methodNotAllowed())
            }
        }
        guard context.isEncrypted else {
            return RouteResult(response: .connectionAuthorizationRequired())
        }
        if let custom = await delegate.handleCustomRequest(request, context: context) {
            return RouteResult(response: custom)
        }
        return RouteResult(response: .notFound())
    }

    /// Paths handled (or rejected by method) by the built-in router. `/resource` is intentionally
    /// absent: it is always forwarded to ``HAPAccessoryDelegate/handleCustomRequest(_:context:)``.
    private static let builtInPaths: Set<String> = [
        "/identify", "/pair-setup", "/pair-verify", "/pairings", "/accessories",
        "/characteristics", "/prepare", "/configured",
    ]

    // MARK: GET /characteristics

    private func handleReadCharacteristics(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> RouteResult {
        let parameters = request.queryParameters
        guard let idList = parameters["id"] else {
            return RouteResult(response: .badRequest())
        }
        guard let references = Self.parseCharacteristicReferences(idList) else {
            return RouteResult(response: .badRequest())
        }
        if references.isEmpty {
            return RouteResult(response: .noContent())
        }
        let includeMeta = parameters["meta"] == "1"
        let includePerms = parameters["perms"] == "1"
        let includeType = parameters["type"] == "1"
        let includeEventNotifications = parameters["ev"] == "1"
        Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").notice("HAP read ids=\(idList, privacy: .public)")

        let database = await delegate.accessoryDatabase()
        let subscribed = subscriptions[context.connectionID] ?? []

        struct Outcome {
            let reference: CharacteristicReference
            let characteristic: HAPCharacteristic?
            let status: HAPStatus
            let value: HAPCharacteristicValue?
            var isNull = false
        }

        var outcomes: [Outcome] = []
        outcomes.reserveCapacity(references.count)
        for reference in references {
            guard let characteristic = database.characteristic(aid: reference.aid, iid: reference.iid) else {
                outcomes.append(Outcome(reference: reference, characteristic: nil, status: .resourceDoesNotExist, value: nil))
                continue
            }
            guard characteristic.perms.contains(.pairedRead) else {
                outcomes.append(Outcome(reference: reference, characteristic: characteristic, status: .writeOnly, value: nil))
                continue
            }
            let result = await delegate.readCharacteristic(
                HAPCharacteristicReadRequest(aid: reference.aid, iid: reference.iid, characteristic: characteristic)
            )
            switch result {
            case .success(let value):
                outcomes.append(Outcome(reference: reference, characteristic: characteristic, status: .success, value: value))
            case .successNull:
                outcomes.append(Outcome(reference: reference, characteristic: characteristic, status: .success, value: nil, isNull: true))
            case .failure(let status):
                let reported = status == .success ? HAPStatus.unableToCommunicate : status
                outcomes.append(Outcome(reference: reference, characteristic: characteristic, status: reported, value: nil))
            }
        }

        let anyFailure = outcomes.contains { $0.status != .success }
        var objects: [HAPJSONValue] = []
        objects.reserveCapacity(outcomes.count)
        for outcome in outcomes {
            var object: [String: HAPJSONValue] = [
                "aid": .int(Int64(outcome.reference.aid)),
                "iid": .int(Int64(outcome.reference.iid)),
            ]
            if anyFailure {
                object["status"] = .int(Int64(outcome.status.rawValue))
            }
            if outcome.status == .success {
                if outcome.isNull {
                    object["value"] = .null
                } else if let value = outcome.value {
                    object["value"] = value.jsonValue
                }
            }
            if includeType, let characteristic = outcome.characteristic {
                object["type"] = .string(HAPUUID.canonical(characteristic.type))
            }
            if includePerms, let characteristic = outcome.characteristic {
                object["perms"] = .array(characteristic.perms.jsonValues.map { .string($0) })
            }
            if includeEventNotifications, let characteristic = outcome.characteristic {
                object["ev"] = .bool(characteristic.perms.contains(.notify) && subscribed.contains(outcome.reference))
            }
            if includeMeta, let characteristic = outcome.characteristic {
                object["format"] = .string(characteristic.format.rawValue)
                if let unit = characteristic.unit {
                    object["unit"] = .string(unit)
                }
                if let minValue = characteristic.minValue {
                    object["minValue"] = Self.numericJSON(minValue, format: characteristic.format)
                }
                if let maxValue = characteristic.maxValue {
                    object["maxValue"] = Self.numericJSON(maxValue, format: characteristic.format)
                }
                if let minStep = characteristic.minStep {
                    object["minStep"] = Self.numericJSON(minStep, format: characteristic.format)
                }
                if let maxLen = characteristic.maxLen {
                    object["maxLen"] = .int(Int64(maxLen))
                }
                if let maxDataLen = characteristic.maxDataLen {
                    object["maxDataLen"] = .int(Int64(maxDataLen))
                }
            }
            objects.append(.object(object))
        }

        do {
            let body = try JSONEncoder().encode(CharacteristicsPayload(characteristics: objects))
            return RouteResult(response: .hapJSON(body, status: anyFailure ? 207 : 200))
        } catch {
            return RouteResult(response: .internalServerError())
        }
    }

    static func parseCharacteristicReferences(_ idList: String) -> [CharacteristicReference]? {
        if idList.isEmpty { return [] }
        var references: [CharacteristicReference] = []
        for token in idList.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, let aid = Int(parts[0]), let iid = Int(parts[1]), aid > 0, iid > 0 else {
                return nil
            }
            references.append(CharacteristicReference(aid: aid, iid: iid))
        }
        return references
    }

    private static func numericJSON(_ value: Double, format: HAPCharacteristicFormat) -> HAPJSONValue {
        if format != .float, value.isFinite, value.rounded() == value, value >= Double(Int64.min), value <= Double(Int64.max) {
            return .int(Int64(value))
        }
        return .double(value)
    }

    // MARK: PUT /characteristics

    private struct WriteBody: Decodable {
        let characteristics: [WriteItem]
        /// Timed-write identifier prepared with `PUT /prepare`; HAP sends it at the top level of
        /// the write request (not inside each characteristic object).
        let pid: HAPJSONValue?
    }

    private struct WriteItem: Decodable {
        let aid: Int
        let iid: Int
        let value: HAPJSONValue?
        let ev: HAPJSONValue?
        let pid: HAPJSONValue?
        let remote: HAPJSONValue?
        let r: HAPJSONValue?
    }

    private struct WriteOutcome {
        let reference: CharacteristicReference
        let status: HAPStatus
        /// Value returned for a write-response (`wr`) characteristic when `r` was true.
        let responseValue: HAPCharacteristicValue?
    }

    private func handleWriteCharacteristics(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> RouteResult {
        guard let body = try? JSONDecoder().decode(WriteBody.self, from: request.body), !body.characteristics.isEmpty else {
            return RouteResult(response: .hapStatus(.invalidValueInRequest, httpStatus: 400))
        }
        for item in body.characteristics where item.value == nil && item.ev == nil {
            return RouteResult(response: .hapStatus(.invalidValueInRequest, httpStatus: 400))
        }
        let writeSummary = body.characteristics.map { item in
            "\(item.aid).\(item.iid)\(item.ev != nil ? ":ev" : ""):\(item.value.map { String(describing: $0) } ?? "-")"
        }.joined(separator: " ")
        Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").notice("HAP write \(writeSummary, privacy: .public)")

        let database = await delegate.accessoryDatabase()
        var outcomes: [WriteOutcome] = []
        outcomes.reserveCapacity(body.characteristics.count)
        var consumedTimedWrite = false
        var writeEvents: [(aid: Int, iid: Int, value: HAPCharacteristicValue)] = []

        for item in body.characteristics {
            let reference = CharacteristicReference(aid: item.aid, iid: item.iid)
            guard let characteristic = database.characteristic(aid: item.aid, iid: item.iid) else {
                outcomes.append(WriteOutcome(reference: reference, status: .resourceDoesNotExist, responseValue: nil))
                continue
            }

            // Event subscription changes ("ev": true/false).
            var eventStatus: HAPStatus = .success
            if let evJSON = item.ev {
                if !characteristic.perms.contains(.notify) {
                    eventStatus = .notificationNotSupported
                } else if let enable = evJSON.boolValue {
                    var subscribed = subscriptions[context.connectionID] ?? []
                    if enable {
                        subscribed.insert(reference)
                    } else {
                        subscribed.remove(reference)
                    }
                    subscriptions[context.connectionID] = subscribed
                } else {
                    eventStatus = .invalidValueInRequest
                }
            }

            // Value write, including timed-write authorization and write-response support.
            var valueStatus: HAPStatus = .success
            var responseValue: HAPCharacteristicValue?
            var writtenValue: HAPCharacteristicValue?
            if let valueJSON = item.value {
                if !characteristic.perms.contains(.pairedWrite) {
                    valueStatus = .readOnly
                } else if characteristic.perms.contains(.timedWrite),
                          !timedWriteMatches(connectionID: context.connectionID, pid: item.pid ?? body.pid) {
                    valueStatus = .invalidValueInRequest
                } else {
                    if characteristic.perms.contains(.timedWrite) {
                        consumedTimedWrite = true
                    }
                    switch characteristic.format.decode(valueJSON, for: characteristic) {
                    case .failure(let status):
                        valueStatus = status
                    case .success(let value):
                        let isTimedWrite = characteristic.perms.contains(.timedWrite)
                        let remote = item.remote?.boolValue ?? false
                        let responseRequested = (item.r?.boolValue ?? false) && characteristic.perms.contains(.writeResponse)
                        let result = await delegate.writeCharacteristic(
                            HAPCharacteristicWriteRequest(
                                aid: item.aid,
                                iid: item.iid,
                                characteristic: characteristic,
                                value: value,
                                isTimedWrite: isTimedWrite,
                                remote: remote,
                                responseRequested: responseRequested,
                                pairVerifySharedSecret: context.pairVerifySharedSecret
                            )
                        )
                        valueStatus = result.status
                        if result.status == .success {
                            writtenValue = value
                        }
                        if result.status == .success, responseRequested, let returned = result.value {
                            responseValue = returned
                        }
                    }
                }
            }

            // An event-subscription failure is reported even if a value write succeeded.
            let finalStatus = eventStatus != .success ? eventStatus : valueStatus
            outcomes.append(
                WriteOutcome(
                    reference: reference,
                    status: finalStatus,
                    responseValue: finalStatus == .success ? responseValue : nil
                )
            )
            if finalStatus == .success, characteristic.perms.contains(.notify), let writtenValue {
                writeEvents.append((item.aid, item.iid, writtenValue))
            }
        }

        if consumedTimedWrite {
            timedWrites.removeValue(forKey: context.connectionID)
        }
        // Notify other subscribed controllers about changed characteristic values. Exclude the
        // connection that issued the write, matching HAP-NodeJS and avoiding write/event loops.
        for event in writeEvents {
            await notifySubscribers(aid: event.aid, iid: event.iid, value: event.value, excluding: context.connectionID)
        }

        // All writes succeeded and none asked for a response value: 204 No Content.
        if outcomes.allSatisfy({ $0.status == .success && $0.responseValue == nil }) {
            return RouteResult(response: .noContent())
        }
        let objects: [HAPJSONValue] = outcomes.map { outcome in
            var object: [String: HAPJSONValue] = [
                "aid": .int(Int64(outcome.reference.aid)),
                "iid": .int(Int64(outcome.reference.iid)),
                "status": .int(Int64(outcome.status.rawValue)),
            ]
            if outcome.status == .success, let value = outcome.responseValue {
                object["value"] = value.jsonValue
            }
            return .object(object)
        }
        do {
            let responseBody = try JSONEncoder().encode(CharacteristicsPayload(characteristics: objects))
            return RouteResult(response: .hapJSON(responseBody, status: 207))
        } catch {
            return RouteResult(response: .internalServerError())
        }
    }

    // MARK: PUT /prepare (timed writes)

    private struct PrepareBody: Decodable {
        let ttl: HAPJSONValue?
        let pid: HAPJSONValue?
    }

    private func handlePrepare(request: HAPHTTPRequest, context: HAPRequestContext) -> RouteResult {
        guard let body = try? JSONDecoder().decode(PrepareBody.self, from: request.body),
              let ttl = Self.integralInt64(body.ttl),
              let pid = Self.integralUInt64(body.pid),
              ttl > 0, ttl <= 2_147_483_647 else {
            return RouteResult(response: .hapStatus(.invalidValueInRequest, httpStatus: 400))
        }
        let expiresAt = DispatchTime.now().uptimeNanoseconds &+ UInt64(ttl) &* 1_000_000
        timedWrites[context.connectionID] = TimedWrite(pid: pid, expiresAt: expiresAt)
        return RouteResult(response: .hapJSON(Data("{\"status\":0}".utf8), status: 200))
    }

    /// Checks the prepared timed-write token for a request without consuming it, so several
    /// timed-write characteristics in one request can share the same prepared pid.
    private func timedWriteMatches(connectionID: UUID, pid: HAPJSONValue?) -> Bool {
        guard let state = timedWrites[connectionID] else { return false }
        if state.expiresAt <= DispatchTime.now().uptimeNanoseconds {
            timedWrites.removeValue(forKey: connectionID)
            return false
        }
        guard let pidValue = Self.integralUInt64(pid), pidValue == state.pid else {
            return false
        }
        return true
    }

    private static func integralInt64(_ json: HAPJSONValue?) -> Int64? {
        guard let json else { return nil }
        if let value = json.intValue { return value }
        if case .double(let value) = json, value.isFinite, value.rounded() == value,
           value >= Double(Int64.min), value <= Double(Int64.max) {
            return Int64(value)
        }
        return nil
    }

    private static func integralUInt64(_ json: HAPJSONValue?) -> UInt64? {
        guard let json else { return nil }
        switch json {
        case .int(let value) where value >= 0:
            return UInt64(value)
        case .uint(let value):
            return value
        case .double(let value) where value.isFinite && value >= 0 && value.rounded() == value && value <= Double(UInt64.max):
            return UInt64(value)
        default:
            return nil
        }
    }
}

// MARK: - Internal routing types

struct CharacteristicReference: Hashable, Sendable {
    let aid: Int
    let iid: Int
}

private struct TimedWrite: Sendable {
    let pid: UInt64
    let expiresAt: UInt64
}

struct RouteResult: Sendable {
    var response: HAPHTTPResponse
    var newSession: HAPSessionKeys?
    var closeAfterResponse: Bool = false
}

private struct CharacteristicsPayload: Encodable {
    let characteristics: [HAPJSONValue]
}

private struct EventPayload: Encodable {
    let characteristics: [EventCharacteristic]
}

private struct EventCharacteristic: Encodable {
    let aid: Int
    let iid: Int
    let value: HAPJSONValue
}

/// Resumes a checked continuation exactly once from Network.framework callbacks.
private final class ListenerContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: UInt16) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: error)
    }
}

// MARK: - Per-connection handling

/// One accepted TCP connection: HTTP/1.1 parsing, optional encrypted framing after Pair Verify,
/// and dispatching of complete requests to the server actor.
actor HAPConnection {
    let id: UUID
    private let connection: NWConnection
    /// The owning server. Weak so a connection task that outlives a released server shuts down
    /// cleanly instead of touching freed memory.
    private weak var server: HAPServer?
    private let networkQueue: DispatchQueue
    private var parser = HAPHTTPRequestParser()
    private var security: SecurityState = .plaintext
    private var isClosed = false

    private enum SecurityState {
        case plaintext
        case secured(HAPSessionCipher, pairingIdentifier: String, isAdmin: Bool, sharedSecret: Data?)
    }

    init(id: UUID, connection: NWConnection, server: HAPServer, networkQueue: DispatchQueue) {
        self.id = id
        self.connection = connection
        self.server = server
        self.networkQueue = networkQueue
    }

    private var currentContext: HAPRequestContext {
        switch security {
        case .plaintext:
            return HAPRequestContext(connectionID: id, pairingIdentifier: nil, isAdmin: false, isEncrypted: false)
        case .secured(_, let pairingIdentifier, let isAdmin, let sharedSecret):
            return HAPRequestContext(
                connectionID: id,
                pairingIdentifier: pairingIdentifier,
                isAdmin: isAdmin,
                isEncrypted: true,
                pairVerifySharedSecret: sharedSecret
            )
        }
    }

    func contextSnapshot() -> HAPRequestContext {
        currentContext
    }

    func run() async {
        connection.start(queue: networkQueue)
        do {
            while !isClosed {
                let (data, isComplete) = try await receive()
                if let data, !data.isEmpty {
                    await handleIncoming(data)
                }
                if isComplete { break }
            }
        } catch {
            // Receive failed or the connection was cancelled.
        }
        await closeNow()
    }

    func cancel() async {
        await closeNow()
    }

    func sendEvent(_ payload: Data) async {
        guard !isClosed, case .secured = security else { return }
        do {
            try await sendRaw(payload)
        } catch {
            await closeNow()
        }
    }

    private func receive() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data?, Bool), Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }

    private func sendRaw(_ data: Data) async throws {
        let wire: Data
        switch security {
        case .plaintext:
            wire = data
        case .secured(var cipher, let pairingIdentifier, let isAdmin, let sharedSecret):
            wire = try cipher.encryptMessage(data)
            security = .secured(cipher, pairingIdentifier: pairingIdentifier, isAdmin: isAdmin, sharedSecret: sharedSecret)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: wire, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    private func handleIncoming(_ data: Data) async {
        guard !isClosed else { return }

        if case .secured(var cipher, let pairingIdentifier, let isAdmin, let sharedSecret) = security {
            cipher.appendInbound(data)
            let plaintext: Data
            do {
                plaintext = try cipher.decryptAvailableFrames()
            } catch {
                // The HAP specification requires the connection to be closed immediately when a
                // frame fails authentication.
                await closeNow()
                return
            }
            security = .secured(cipher, pairingIdentifier: pairingIdentifier, isAdmin: isAdmin, sharedSecret: sharedSecret)
            parser.append(plaintext)
        } else {
            parser.append(data)
        }

        while !isClosed {
            switch parser.next() {
            case .incomplete:
                return
            case .failure:
                try? await sendRaw(HAPHTTPResponse.badRequest().serialized)
                await closeNow()
                return
            case .request(let request):
                guard let server else {
                    await closeNow()
                    return
                }
                let result = await server.handle(request: request, context: currentContext)
                let shouldClose = result.closeAfterResponse || request.header("connection")?.lowercased() == "close"
                do {
                    try await sendRaw(result.response.serialized)
                } catch {
                    await closeNow()
                    return
                }
                if let keys = result.newSession {
                    // The M4 response has been sent in plaintext; from now on both directions use
                    // encrypted frames. Bytes pipelined after the M3 request are decrypted here.
                    do {
                        let leftover = parser.takeBufferedBytes()
                        var cipher = try HAPSessionCipher(keys: keys)
                        cipher.appendInbound(leftover)
                        let plaintext = try cipher.decryptAvailableFrames()
                        parser.append(plaintext)
                        security = .secured(
                            cipher,
                            pairingIdentifier: keys.pairingIdentifier,
                            isAdmin: keys.isAdmin,
                            sharedSecret: keys.pairVerifySharedSecret
                        )
                    } catch {
                        await closeNow()
                        return
                    }
                }
                if shouldClose {
                    await closeNow()
                    return
                }
            }
        }
    }

    private func closeNow() async {
        guard !isClosed else { return }
        isClosed = true
        connection.cancel()
        if let server {
            await server.connectionDidClose(id)
        }
    }
}
