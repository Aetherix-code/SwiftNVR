import Foundation

// MARK: - Pairings

/// Permissions byte of a paired controller (`kTLVType_Permissions`).
///
/// HAP defines bit 0 as the admin permission (value `1`). A value of `0` is a regular controller
/// that may use the accessory but may not manage pairings.
public struct HAPPairingPermissions: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// May add, remove, and list pairings. Without any admin pairing the accessory removes all pairings.
    public static let admin = HAPPairingPermissions(rawValue: 0x01)
    /// Regular controller (no permissions bits set).
    public static let regular = HAPPairingPermissions([])

    public var isAdmin: Bool { contains(.admin) }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(UInt8.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A controller paired with the accessory.
public struct HAPPairing: Codable, Sendable, Equatable, Hashable {
    /// Controller pairing identifier (UTF-8 string, case-sensitive, up to 36 bytes).
    public var identifier: String
    /// Controller Ed25519 long-term public key (32 bytes).
    public var publicKey: Data
    public var permissions: HAPPairingPermissions

    public init(identifier: String, publicKey: Data, permissions: HAPPairingPermissions) {
        self.identifier = identifier
        self.publicKey = publicKey
        self.permissions = permissions
    }

    public var isAdmin: Bool { permissions.isAdmin }
    public var identifierBytes: Data { Data(identifier.utf8) }

    public var isValid: Bool {
        !identifier.isEmpty && identifierBytes.count <= 36 && publicKey.count == 32
    }
}

// MARK: - Bridge identity

/// Persistent identity of the HAP bridge.
///
/// The app stores this record (for example as a JSON blob in SQLite) through ``HAPPairingStore``.
/// It contains the accessory's device ID, the Ed25519 long-term key seed (from which the Pair
/// Setup / Pair Verify long-term key pair is derived), the setup code and setup ID shown to the
/// user, and the Bonjour metadata. Rotating the seed, setup code or device ID is a factory reset
/// from HomeKit's point of view.
public struct HAPBridgeIdentity: Codable, Sendable, Equatable {
    /// Device ID advertised in Bonjour (`id`) and used as the accessory pairing identifier,
    /// formatted `AA:BB:CC:DD:EE:FF`.
    public var deviceID: String
    /// 32-byte Ed25519 seed (long-term secret key, `AccessoryLTSK`).
    public var ed25519Seed: Data
    /// Setup code formatted `XXX-XX-XXX`.
    public var setupCode: String
    /// Four-character setup ID (`0-9`, `A-Z`) used in the setup payload and setup hash.
    public var setupID: String
    /// Bonjour `c#` value; increment whenever the accessory database changes structurally.
    public var configurationNumber: UInt16
    /// Bonjour `s#` value (always 1 for IP accessories).
    public var stateNumber: UInt8
    /// Bonjour `ff` feature flags (0 for software-only HAP accessories without MFi auth).
    public var featureFlags: UInt8
    /// Bonjour `ci` accessory category (``HAPAccessoryCategory/bridge`` for a bridge).
    public var category: UInt16
    /// Bonjour service name and default accessory display name.
    public var name: String
    /// Bonjour `md` model name.
    public var model: String

    public init(
        deviceID: String,
        ed25519Seed: Data,
        setupCode: String,
        setupID: String,
        configurationNumber: UInt16 = 1,
        stateNumber: UInt8 = 1,
        featureFlags: UInt8 = 0,
        category: UInt16 = HAPAccessoryCategory.bridge,
        name: String = "SwiftNVR",
        model: String = "SwiftNVR"
    ) {
        self.deviceID = deviceID
        self.ed25519Seed = ed25519Seed
        self.setupCode = setupCode
        self.setupID = setupID
        self.configurationNumber = configurationNumber
        self.stateNumber = stateNumber
        self.featureFlags = featureFlags
        self.category = category
        self.name = name
        self.model = model
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, ed25519Seed, setupCode, setupID, configurationNumber, stateNumber, featureFlags, category, name, model
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try container.decode(String.self, forKey: .deviceID)
        ed25519Seed = try container.decode(Data.self, forKey: .ed25519Seed)
        setupCode = try container.decode(String.self, forKey: .setupCode)
        setupID = try container.decode(String.self, forKey: .setupID)
        configurationNumber = try container.decodeIfPresent(UInt16.self, forKey: .configurationNumber) ?? 1
        stateNumber = try container.decodeIfPresent(UInt8.self, forKey: .stateNumber) ?? 1
        featureFlags = try container.decodeIfPresent(UInt8.self, forKey: .featureFlags) ?? 0
        category = try container.decodeIfPresent(UInt16.self, forKey: .category) ?? HAPAccessoryCategory.bridge
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "SwiftNVR"
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? "SwiftNVR"
    }

    /// Generates a brand-new identity with random device ID, Ed25519 seed, setup code and setup ID.
    public static func generate(
        name: String = "SwiftNVR",
        model: String = "SwiftNVR",
        category: UInt16 = HAPAccessoryCategory.bridge
    ) -> HAPBridgeIdentity {
        HAPBridgeIdentity(
            deviceID: HAPDeviceID.generate(),
            ed25519Seed: HAPCrypto.randomBytes(32),
            setupCode: HAPSetupCode.generate(),
            setupID: HAPSetupID.generate(),
            configurationNumber: 1,
            stateNumber: 1,
            featureFlags: 0,
            category: category,
            name: name,
            model: model
        )
    }

    /// The bridge's Ed25519 long-term public key (32 bytes), derived from ``ed25519Seed``.
    public var longTermPublicKey: Data {
        HAPCrypto.ed25519PublicKey(forSeed: ed25519Seed) ?? Data()
    }

    /// Base64 setup hash advertised as Bonjour `sh` (SHA-512 of setup ID + device ID, first 4 bytes).
    public var setupHash: String {
        HAPSetupPayload.setupHash(setupID: setupID, deviceID: deviceID)
    }

    /// `X-HM://...` setup payload (the string encoded in the HomeKit QR code).
    public var setupPayload: String {
        HAPSetupPayload.string(
            setupCode: setupCode,
            setupID: setupID,
            category: category,
            isPaired: false,
            supportsIP: true,
            supportsBLE: false
        )
    }

    /// True when the seed, setup code and setup ID are structurally valid.
    public var isValid: Bool {
        ed25519Seed.count == 32
            && HAPSetupCode.isValid(setupCode)
            && HAPSetupID.isValid(setupID)
            && HAPDeviceID.isValid(deviceID)
    }
}

/// Helpers for accessory device IDs formatted `AA:BB:CC:DD:EE:FF`.
public enum HAPDeviceID {
    private static let hexDigits = Array("0123456789ABCDEF")

    public static func isValid(_ deviceID: String) -> Bool {
        let parts = deviceID.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return false }
        return parts.allSatisfy { part in
            part.count == 2 && part.allSatisfy { character in
                character.isNumber || (character >= "A" && character <= "F")
            }
        }
    }

    /// Generates a random device ID from six random bytes.
    public static func generate() -> String {
        var bytes = [UInt8](HAPCrypto.randomBytes(6))
        // Locally administered, unicast MAC-style first byte, like HAP accessories commonly use.
        bytes[0] = (bytes[0] & 0xFE) | 0x02
        return bytes.map { byte in
            String([hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0F)]])
        }.joined(separator: ":")
    }
}

// MARK: - Setup code, setup ID, payload and hash

/// HAP setup code rules (`XXX-XX-XXX`).
public enum HAPSetupCode {
    private static let invalidDigitStrings: Set<String> = {
        var invalid = Set<String>()
        for digit in 0...9 {
            invalid.insert(String(repeating: String(digit), count: 8))
        }
        invalid.insert("12345678")
        invalid.insert("87654321")
        return invalid
    }()

    /// Validates the dashed format `XXX-XX-XXX` and rejects trivial codes.
    public static func isValid(_ code: String) -> Bool {
        let characters = Array(code)
        guard characters.count == 10 else { return false }
        var digits = ""
        for (index, character) in characters.enumerated() {
            if index == 3 || index == 6 {
                guard character == "-" else { return false }
            } else {
                guard character.isASCII, character.isNumber else { return false }
                digits.append(character)
            }
        }
        return !invalidDigitStrings.contains(digits)
    }

    /// Converts eight digits (with or without dashes) into `XXX-XX-XXX`, or returns nil when the
    /// result would not be a valid HAP setup code.
    public static func normalize(_ raw: String) -> String? {
        let digits = raw.filter { $0.isNumber }
        guard digits.count == 8, digits.allSatisfy({ $0.isASCII }) else { return nil }
        let characters = Array(digits)
        let formatted = "\(String(characters[0...2]))-\(String(characters[3...4]))-\(String(characters[5...7]))"
        return isValid(formatted) ? formatted : nil
    }

    /// Generates a random valid setup code (`XXX-XX-XXX`).
    public static func generate() -> String {
        for _ in 0..<100 {
            let digits = HAPCrypto.randomDecimalDigits(8)
            if let code = normalize(digits) {
                return code
            }
        }
        // Probability of reaching this branch is below 10^-20; it only satisfies the compiler.
        return "518-08-582"
    }
}

/// HAP setup ID rules (four characters from `0-9` and `A-Z`).
public enum HAPSetupID {
    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")

    public static func isValid(_ setupID: String) -> Bool {
        let characters = Array(setupID)
        guard characters.count == 4 else { return false }
        return characters.allSatisfy { character in
            (character >= "0" && character <= "9") || (character >= "A" && character <= "Z")
        }
    }

    public static func generate() -> String {
        String((0..<4).map { _ in alphabet[HAPCrypto.randomIndex(upperBound: alphabet.count)] })
    }
}

/// Builds the `X-HM://` setup payload (QR code string) and the Bonjour setup hash.
///
/// Payload layout (46 bits, big-endian, encoded as nine base-36 characters followed by the
/// four-character setup ID):
/// - bits 45...43: version (0)
/// - bits 42...39: reserved (0)
/// - bits 38...31: accessory category
/// - bit 30: reserved (0)
/// - bit 29: supports BLE
/// - bit 28: supports HAP over IP
/// - bit 27: accessory is already paired
/// - bits 26...0: setup code as an 8-digit decimal number (0 when no code is present)
///
/// The layout is verified against the HomeKit ADK's published test vectors, for example
/// `518-08-582` / `7OSX` / category 7 / IP only -> `X-HM://0071WK4SM7OSX`.
public enum HAPSetupPayload {
    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")

    public static func string(
        setupCode: String?,
        setupID: String?,
        category: UInt16,
        isPaired: Bool = false,
        supportsIP: Bool = true,
        supportsBLE: Bool = false
    ) -> String {
        var value: UInt64 = 0
        value |= UInt64(category & 0xFF) << 31
        if supportsBLE { value |= 1 << 29 }
        if supportsIP { value |= 1 << 28 }
        if isPaired { value |= 1 << 27 }
        if let setupCode {
            let digits = setupCode.filter { $0.isNumber }
            if let number = UInt64(digits), digits.count == 8 {
                value |= number & 0x07FF_FFFF
            }
        }
        var encoded = ""
        encoded.reserveCapacity(16)
        for _ in 0..<9 {
            let remainder = Int(value % 36)
            value /= 36
            encoded.append(alphabet[remainder])
        }
        let payloadCharacters = String(encoded.reversed())
        let suffix = setupID.flatMap { HAPSetupID.isValid($0) ? $0 : nil } ?? "0000"
        return "X-HM://" + payloadCharacters + suffix
    }

    /// Bonjour `sh` value: Base64 of the first four bytes of `SHA512(setupID + deviceID)`.
    public static func setupHash(setupID: String, deviceID: String) -> String {
        let digest = HAPCrypto.sha512(Data((setupID + deviceID).utf8))
        return Data(digest.prefix(4)).base64EncodedString()
    }
}

/// HAP accessory category identifiers advertised in Bonjour (`ci`) and in the setup payload.
public enum HAPAccessoryCategory {
    public static let other: UInt16 = 1
    public static let bridge: UInt16 = 2
    public static let ipCamera: UInt16 = 17
    public static let videoDoorbell: UInt16 = 18
}

// MARK: - Pairing store

/// Persistence interface for the bridge identity and paired controllers.
///
/// SwiftNVRKit deliberately does not write files: the app implements this protocol on top of its
/// SQLite database (or uses ``HAPInMemoryPairingStore`` for tests and previews). Methods are
/// `async` and may throw so implementations can be actors backed by SQLite.
public protocol HAPPairingStore: Sendable {
    /// Loads the persisted bridge identity, or nil when the bridge has never been initialized.
    func loadIdentity() async throws -> HAPBridgeIdentity?
    /// Persists the bridge identity.
    func saveIdentity(_ identity: HAPBridgeIdentity) async throws

    /// All paired controllers.
    func listPairings() async throws -> [HAPPairing]
    /// One paired controller by pairing identifier.
    func pairing(withIdentifier identifier: String) async throws -> HAPPairing?
    /// Adds a pairing or replaces the stored record with the same identifier.
    func addOrUpdatePairing(_ pairing: HAPPairing) async throws
    /// Removes a pairing if it exists.
    func removePairing(withIdentifier identifier: String) async throws
    /// Removes every pairing (used when the last admin pairing is removed).
    func removeAllPairings() async throws

    /// Number of consecutive failed Pair Setup proof attempts (for the 100-try lockout).
    func loadUnsuccessfulAuthenticationAttempts() async throws -> Int
    func saveUnsuccessfulAuthenticationAttempts(_ count: Int) async throws
}

/// In-memory ``HAPPairingStore`` for tests, previews and ephemeral bridges.
public actor HAPInMemoryPairingStore: HAPPairingStore {
    private var identity: HAPBridgeIdentity?
    private var pairingsByIdentifier: [String: HAPPairing] = [:]
    private var attempts = 0

    public init(identity: HAPBridgeIdentity? = nil, pairings: [HAPPairing] = [], attempts: Int = 0) {
        self.identity = identity
        for pairing in pairings {
            pairingsByIdentifier[pairing.identifier] = pairing
        }
        self.attempts = attempts
    }

    public func loadIdentity() async throws -> HAPBridgeIdentity? {
        identity
    }

    public func saveIdentity(_ identity: HAPBridgeIdentity) async throws {
        self.identity = identity
    }

    public func listPairings() async throws -> [HAPPairing] {
        Array(pairingsByIdentifier.values)
    }

    public func pairing(withIdentifier identifier: String) async throws -> HAPPairing? {
        pairingsByIdentifier[identifier]
    }

    public func addOrUpdatePairing(_ pairing: HAPPairing) async throws {
        pairingsByIdentifier[pairing.identifier] = pairing
    }

    public func removePairing(withIdentifier identifier: String) async throws {
        pairingsByIdentifier.removeValue(forKey: identifier)
    }

    public func removeAllPairings() async throws {
        pairingsByIdentifier.removeAll()
    }

    public func loadUnsuccessfulAuthenticationAttempts() async throws -> Int {
        attempts
    }

    public func saveUnsuccessfulAuthenticationAttempts(_ count: Int) async throws {
        attempts = count
    }
}
