import CryptoKit
import Foundation
import Security

// MARK: - Errors and configuration

public enum HAPCMAFError: Error, Equatable, Sendable {
    case invalidConfiguration(String)
    case invalidUserAgent
    case invalidCameraKeyLength(Int)
    case invalidIVLength(Int)
    case encryptionFailed
    case decryptionFailed
    case invalidTrackName(String)
    case httpFailure(status: Int, path: String)
    case transportFailure(String)
}

/// Settings for clip uploads to the Camera Recording Publishing Point.
///
/// The HKSV v3 guide (2026) observed the service accepting clips only over HTTPS with HTTP/2,
/// mutual TLS, method `PUT` and a `User-Agent` of the form
/// `HKSV/3.0 <software> (<vendor>; <model>; <firmware>)`. `POST` is answered 404, an HTTP/1.1
/// request 426 and a plain User-Agent 400.
public struct HAPCMAFUploadConfiguration: Sendable, Equatable {
    /// Recording Publishing Point URL; should end in a trailing slash.
    public var publishingPoint: URL
    /// Must start with `HKSV/3.0 `; see ``HAPCMAFUserAgent``.
    public var userAgent: String
    /// Number of times a `503 Service Unavailable` response is retried per object.
    public var maximumRetries: Int
    /// Delay before a retry.
    public var retryDelay: Duration
    /// Allows a non-HTTPS publishing point (for local loopback tests only).
    public var allowsInsecureHTTP: Bool

    public init(
        publishingPoint: URL,
        userAgent: String,
        maximumRetries: Int = 1,
        retryDelay: Duration = .seconds(1),
        allowsInsecureHTTP: Bool = false
    ) {
        self.publishingPoint = publishingPoint
        self.userAgent = userAgent
        self.maximumRetries = maximumRetries
        self.retryDelay = retryDelay
        self.allowsInsecureHTTP = allowsInsecureHTTP
    }
}

// MARK: - User-Agent

/// Builds the `User-Agent` required by the CMAF ingest service.
public enum HAPCMAFUserAgent {
    /// `HKSV/3.0 <software> (<vendor>; <model>; <firmware>)`
    ///
    /// - `software` is reduced to letters, digits, `-`, `_` and `.` (the guide's allowed set for
    ///   non-ADK software identifiers); anything else becomes `-`. Empty becomes `Unknown`.
    /// - `vendor`, `model` and `firmware` have `:`, `;`, `(`, `)` and non-printable/non-ASCII
    ///   characters replaced with spaces, whitespace collapsed and trimmed. Empty becomes `Unknown`.
    public static func make(software: String, vendor: String, model: String, firmware: String) -> String {
        let allowedSoftware = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.".utf8)
        var softwareBytes: [UInt8] = []
        for byte in software.utf8 {
            softwareBytes.append(allowedSoftware.contains(byte) ? byte : UInt8(ascii: "-"))
        }
        let rawSoftware = String(decoding: softwareBytes, as: UTF8.self)
        let cleanSoftware = rawSoftware.isEmpty ? "Unknown" : rawSoftware
        let cleanVendor = sanitizeParenthesized(vendor)
        let cleanModel = sanitizeParenthesized(model)
        let cleanFirmware = sanitizeParenthesized(firmware)
        return "HKSV/3.0 \(cleanSoftware) (\(cleanVendor); \(cleanModel); \(cleanFirmware))"
    }

    private static func sanitizeParenthesized(_ value: String) -> String {
        var bytes: [UInt8] = []
        for byte in value.utf8 {
            let isPrintableASCII = byte >= 0x20 && byte <= 0x7E
            let isForbidden = byte == UInt8(ascii: ":") || byte == UInt8(ascii: ";")
                || byte == UInt8(ascii: "(") || byte == UInt8(ascii: ")")
            bytes.append(isPrintableASCII && !isForbidden ? byte : UInt8(ascii: " "))
        }
        let collapsed = String(decoding: bytes, as: UTF8.self)
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
        return collapsed.isEmpty ? "Unknown" : collapsed
    }
}

// MARK: - Content keys and sealing

/// The Camera Key and its key number, from which clip encryption keys are derived.
public struct HAPCMAFContentKey: Sendable, Equatable {
    /// HKDF info string for deriving the AES-256-GCM content key from the Camera Key.
    public static let derivationInfo = Data("HomeKit 1.0 CMAF Content".utf8)
    /// Low 16 bits of a clip content key identifier (`hksv3:` key address).
    public static let contentKeyIdentifierMarker: UInt64 = 0x4000

    /// The 32-byte Camera Key.
    public let cameraKey: Data
    public let keyNumber: UInt64

    public init(cameraKey: Data, keyNumber: UInt64) {
        self.cameraKey = cameraKey
        self.keyNumber = keyNumber
    }

    /// Builds from a `Camera Key` characteristic write value.
    public init(characteristic: HKSVCameraKey) {
        self.cameraKey = characteristic.key
        self.keyNumber = characteristic.keyNumber
    }

    /// `(key number << 16) | 0x4000`, the identifier used in `hksv3:<id>.key` and the sealed date.
    public var keyIdentifier: UInt64 {
        (keyNumber << 16) | Self.contentKeyIdentifierMarker
    }

    /// Key identifier as lower-case hexadecimal without prefix.
    public var keyIdentifierHex: String {
        String(keyIdentifier, radix: 16)
    }

    /// Playlist key URI, for example `hksv3:3a94c1f07be24000.key`.
    public var keyURI: String {
        "hksv3:\(keyIdentifierHex).key"
    }

    /// Derives the 32-byte content key: HKDF-SHA256(key: Camera Key, salt: empty,
    /// info: "HomeKit 1.0 CMAF Content").
    ///
    /// Note: Apple has indicated that the Camera Key may be ratcheted on a timer; that ratchet is
    /// not yet published and is not implemented here.
    public func deriveContentKey() throws -> Data {
        guard cameraKey.count == 32 else { throw HAPCMAFError.invalidCameraKeyLength(cameraKey.count) }
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: cameraKey),
            salt: Data(),
            info: Self.derivationInfo,
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }
}

/// ISO 8601 UTC formatting used for the sealed clip start timestamp.
public enum HAPCMAFTimestamp {
    /// Formats a date as `yyyy-MM-dd'T'HH:mm:ss.SSS'Z'` in UTC.
    public static func iso8601Milliseconds(_ date: Date) -> String {
        let totalMilliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        let millisecond = ((totalMilliseconds % 1000) + 1000) % 1000
        let seconds = (totalMilliseconds - millisecond) / 1000
        let wholeDate = Date(timeIntervalSince1970: Double(seconds))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wholeDate)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            components.year ?? 0, components.month ?? 0, components.day ?? 0,
            components.hour ?? 0, components.minute ?? 0, components.second ?? 0,
            Int(millisecond)
        )
    }
}

/// AES-256-GCM sealing for HLS/CMAF media segments and the sealed clip timestamp.
///
/// A sealed object is `16-byte IV || ciphertext || 16-byte GCM tag` with no additional
/// authenticated data (the `METHOD=AES-256-GCM` scheme of the HLS specification).
public enum HAPCMAFSealer {
    public static let ivLength = 16
    public static let tagLength = 16

    public static func seal(_ plaintext: Data, contentKey: Data, iv: Data? = nil) throws -> Data {
        guard contentKey.count == 32 else { throw HAPCMAFError.invalidCameraKeyLength(contentKey.count) }
        let ivData = iv ?? HAPCrypto.randomBytes(ivLength)
        guard ivData.count == ivLength else { throw HAPCMAFError.invalidIVLength(ivData.count) }
        do {
            let nonce = try AES.GCM.Nonce(data: ivData)
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: contentKey), nonce: nonce)
            return ivData + Data(box.ciphertext) + Data(box.tag)
        } catch {
            throw HAPCMAFError.encryptionFailed
        }
    }

    public static func open(_ sealed: Data, contentKey: Data) throws -> Data {
        guard contentKey.count == 32 else { throw HAPCMAFError.invalidCameraKeyLength(contentKey.count) }
        guard sealed.count >= ivLength + tagLength else { throw HAPCMAFError.decryptionFailed }
        let bytes = Data(sealed)
        let ivData = bytes.prefix(ivLength)
        let tag = bytes.suffix(tagLength)
        let ciphertext = bytes.dropFirst(ivLength).dropLast(tagLength)
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: Data(ivData)),
                ciphertext: Data(ciphertext),
                tag: Data(tag)
            )
            return try AES.GCM.open(box, using: SymmetricKey(data: contentKey))
        } catch {
            throw HAPCMAFError.decryptionFailed
        }
    }

    /// Builds the base64 value for the `com.apple.encrypted-datetime.timestamp` session data line:
    /// the base64 encoding of the JSON object
    /// `{"method":"AES-256-GCM","iv":...,"ciphertext":...,"tag":...,"kid":"<hex>"}`, whose
    /// ciphertext is the clip start (ISO 8601 UTC with milliseconds) sealed under the content key.
    public static func sealedDateLine(
        start: Date,
        contentKey: Data,
        keyIdentifier: UInt64,
        iv: Data? = nil
    ) throws -> String {
        let timestamp = HAPCMAFTimestamp.iso8601Milliseconds(start)
        let sealed = try seal(Data(timestamp.utf8), contentKey: contentKey, iv: iv)
        let ivData = sealed.prefix(ivLength)
        let tag = sealed.suffix(tagLength)
        let ciphertext = sealed.dropFirst(ivLength).dropLast(tagLength)
        let json = "{\"method\":\"AES-256-GCM\","
            + "\"iv\":\"\(Data(ivData).base64EncodedString())\","
            + "\"ciphertext\":\"\(Data(ciphertext).base64EncodedString())\","
            + "\"tag\":\"\(Data(tag).base64EncodedString())\","
            + "\"kid\":\"\(String(keyIdentifier, radix: 16))\"}"
        return Data(json.utf8).base64EncodedString()
    }

    /// Convenience wrapper around ``sealedDateLine(start:contentKey:keyIdentifier:iv:)`` using a
    /// ``HAPCMAFContentKey``.
    public static func sealedDateLine(start: Date, contentKey: HAPCMAFContentKey, iv: Data? = nil) throws -> String {
        try sealedDateLine(
            start: start,
            contentKey: contentKey.deriveContentKey(),
            keyIdentifier: contentKey.keyIdentifier,
            iv: iv
        )
    }
}

// MARK: - Playlists

/// One video level listed in a multivariant playlist.
public struct HAPCMAFVideoLevel: Sendable, Equatable {
    /// Track directory name: Apple's names are `highest`, `high`, `mid`, `low`.
    public var trackName: String
    /// Peak bitrate (`BANDWIDTH`). When an audio group is declared this should include the audio
    /// tier's stated bitrate (RFC 8216 sums variant and audio-group bitrates).
    public var bandwidth: Int
    /// Average bitrate (`AVERAGE-BANDWIDTH`), likewise including audio.
    public var averageBandwidth: Int
    public var width: Int
    public var height: Int
    /// Video codec string, for example `hvc1.1.6.L120.b0`.
    public var codecs: String
    /// Audio group ID (e.g. `aud`) when the clip carries sound; the first level also lists `Opus`.
    public var audioGroup: String?

    public init(
        trackName: String,
        bandwidth: Int,
        averageBandwidth: Int,
        width: Int,
        height: Int,
        codecs: String,
        audioGroup: String? = nil
    ) {
        self.trackName = trackName
        self.bandwidth = bandwidth
        self.averageBandwidth = averageBandwidth
        self.width = width
        self.height = height
        self.codecs = codecs
        self.audioGroup = audioGroup
    }
}

/// Inputs for the clip's multivariant (`index.m3u8`) playlist.
public struct HAPCMAFMultivariantPlaylist: Sendable, Equatable {
    public var startDate: Date
    public var contentKey: HAPCMAFContentKey?
    /// When true and a content key is present, emits the sealed
    /// `com.apple.encrypted-datetime.timestamp` session data line.
    public var includeDateLine: Bool
    /// Required for multi-sensor cameras; harmless on single-sensor cameras.
    public var sensorUUID: UUID?
    public var audioName: String
    public var audioGroupID: String
    public var audioTrackName: String
    public var audioChannels: Int
    public var levels: [HAPCMAFVideoLevel]

    public init(
        startDate: Date,
        contentKey: HAPCMAFContentKey?,
        includeDateLine: Bool = true,
        sensorUUID: UUID? = nil,
        audioName: String = "Camera Audio",
        audioGroupID: String = "aud",
        audioTrackName: String = "audio1",
        audioChannels: Int = 1,
        levels: [HAPCMAFVideoLevel]
    ) {
        self.startDate = startDate
        self.contentKey = contentKey
        self.includeDateLine = includeDateLine
        self.sensorUUID = sensorUUID
        self.audioName = audioName
        self.audioGroupID = audioGroupID
        self.audioTrackName = audioTrackName
        self.audioChannels = audioChannels
        self.levels = levels
    }
}

/// One entry of a media playlist.
public struct HAPCMAFMediaSegment: Sendable, Equatable {
    public var sequence: UInt64
    /// Segment duration in seconds (`#EXTINF`).
    public var duration: Double
    /// Sealed or clear segment bytes. `nil` marks an `#EXT-X-GAP` entry that is listed in the
    /// playlist but not uploaded.
    public var data: Data?

    public init(sequence: UInt64, duration: Double, data: Data?) {
        self.sequence = sequence
        self.duration = duration
        self.data = data
    }
}

/// Inputs for a track's media (`index.m3u8`) playlist.
public struct HAPCMAFMediaPlaylist: Sendable, Equatable {
    public var trackName: String
    public var targetDuration: Int
    /// First segment number (`#EXT-X-MEDIA-SEQUENCE`), 1001 by convention.
    public var mediaSequence: UInt64
    public var contentKey: HAPCMAFContentKey?
    /// When true the `#EXT-X-KEY` line precedes `#EXT-X-MAP` (initialization segment sealed);
    /// when false it follows the map (initialization segment in the clear).
    public var initializationSegmentIsSealed: Bool
    public var segments: [HAPCMAFMediaSegment]
    /// Closing playlists append `#EXT-X-ENDLIST` and list every segment.
    public var closing: Bool

    public init(
        trackName: String,
        targetDuration: Int,
        mediaSequence: UInt64 = 1001,
        contentKey: HAPCMAFContentKey?,
        initializationSegmentIsSealed: Bool = true,
        segments: [HAPCMAFMediaSegment] = [],
        closing: Bool
    ) {
        self.trackName = trackName
        self.targetDuration = targetDuration
        self.mediaSequence = mediaSequence
        self.contentKey = contentKey
        self.initializationSegmentIsSealed = initializationSegmentIsSealed
        self.segments = segments
        self.closing = closing
    }
}

/// Builds HLS multivariant and media playlists in the shape described by the HKSV v3 guide.
public enum HAPCMAFPlaylistBuilder {
    public static func multivariantPlaylist(_ configuration: HAPCMAFMultivariantPlaylist) throws -> String {
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:11",
            "#EXT-X-INDEPENDENT-SEGMENTS",
        ]
        if let contentKey = configuration.contentKey {
            lines.append("#EXT-X-SESSION-KEY:METHOD=AES-256-GCM,URI=\"\(contentKey.keyURI)\"")
            if configuration.includeDateLine {
                let sealedValue = try HAPCMAFSealer.sealedDateLine(start: configuration.startDate, contentKey: contentKey)
                lines.append("#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.encrypted-datetime.timestamp\",VALUE=\"\(sealedValue)\"")
            }
        }
        if let sensorUUID = configuration.sensorUUID {
            let value = HKSVUUID.uppercaseString(sensorUUID)
            lines.append("#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.homekit.sensor-id\",VALUE=\"\(value)\"")
        }

        let hasAudio = configuration.levels.contains(where: { $0.audioGroup != nil })
        lines.append("")
        if hasAudio {
            let groupID = configuration.audioGroupID
            lines.append(
                "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"\(groupID)\",NAME=\"\(configuration.audioName)\","
                    + "DEFAULT=YES,CHANNELS=\"\(configuration.audioChannels)\",URI=\"\(configuration.audioTrackName)/index.m3u8\""
            )
        }
        for (index, level) in configuration.levels.enumerated() {
            var attributes = [
                "BANDWIDTH=\(level.bandwidth)",
                "AVERAGE-BANDWIDTH=\(level.averageBandwidth)",
                "RESOLUTION=\(level.width)x\(level.height)",
            ]
            var codecs = level.codecs
            if level.audioGroup != nil, index == 0 {
                codecs += ",Opus"
            }
            attributes.append("CODECS=\"\(codecs)\"")
            if let audioGroup = level.audioGroup {
                attributes.append("AUDIO=\"\(audioGroup)\"")
            }
            lines.append("#EXT-X-STREAM-INF:" + attributes.joined(separator: ","))
            lines.append("\(level.trackName)/index.m3u8")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func mediaPlaylist(_ configuration: HAPCMAFMediaPlaylist) -> String {
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:11",
            "#EXT-X-TARGETDURATION:\(max(1, configuration.targetDuration))",
            "#EXT-X-MEDIA-SEQUENCE:\(configuration.mediaSequence)",
            "#EXT-X-PLAYLIST-TYPE:EVENT",
            "#EXT-X-INDEPENDENT-SEGMENTS",
        ]
        let keyLine: String? = configuration.contentKey.map {
            "#EXT-X-KEY:METHOD=AES-256-GCM,URI=\"\($0.keyURI)\""
        }
        let mapLine = "#EXT-X-MAP:URI=\"\(configuration.trackName).init\""
        if configuration.initializationSegmentIsSealed {
            if let keyLine { lines.append(keyLine) }
            lines.append(mapLine)
        } else {
            lines.append(mapLine)
            if let keyLine { lines.append(keyLine) }
        }
        if configuration.closing {
            for segment in configuration.segments {
                lines.append("#EXTINF:\(String(format: "%.6f", segment.duration)),")
                if segment.data == nil {
                    lines.append("#EXT-X-GAP")
                }
                lines.append("segment_\(segment.sequence).m4s")
            }
            lines.append("#EXT-X-ENDLIST")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - Upload objects and session numbering

/// One object uploaded beneath `session_<N>/`.
public enum HAPCMAFObjectKind: Sendable, Equatable {
    case multivariantPlaylist
    case mediaPlaylist(track: String)
    case initializationSegment(track: String)
    case mediaSegment(track: String, sequence: UInt64)

    /// Path relative to the publishing point, e.g. `session_1/high/segment_1001.m4s`.
    public func relativePath(sessionFolder: UInt64) -> String {
        switch self {
        case .multivariantPlaylist:
            return "session_\(sessionFolder)/index.m3u8"
        case .mediaPlaylist(let track):
            return "session_\(sessionFolder)/\(track)/index.m3u8"
        case .initializationSegment(let track):
            return "session_\(sessionFolder)/\(track)/\(track).init"
        case .mediaSegment(let track, let sequence):
            return "session_\(sessionFolder)/\(track)/segment_\(sequence).m4s"
        }
    }

    public var contentType: String {
        switch self {
        case .multivariantPlaylist, .mediaPlaylist:
            return "application/vnd.apple.mpegurl"
        case .initializationSegment:
            return "video/mp4"
        case .mediaSegment:
            return "video/iso.segment"
        }
    }
}

/// Persistent, strictly increasing clip session folder number (`session_<N>/`).
///
/// The guide requires the number to keep climbing for the life of the camera, across credential
/// renewals, publishing-point changes and even unpairing/re-pairing.
public final class HAPCMAFSessionCounter: @unchecked Sendable {
    public static let defaultDefaultsKey = "SwiftNVR.hksv.cmafSessionNumber"

    private let lock = NSLock()
    private let defaults: UserDefaults?
    private let key: String
    private var lastNumber: UInt64

    public init(defaults: UserDefaults? = .standard, key: String = HAPCMAFSessionCounter.defaultDefaultsKey) {
        self.defaults = defaults
        self.key = key
        if let stored = defaults?.object(forKey: key) as? NSNumber {
            self.lastNumber = stored.uint64Value
        } else {
            self.lastNumber = 0
        }
    }

    /// In-memory counter starting after `lastNumber` (for tests or custom persistence).
    public init(startingAt lastNumber: UInt64) {
        self.defaults = nil
        self.key = ""
        self.lastNumber = lastNumber
    }

    /// Returns the next unused folder number (the first call returns 1).
    public func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        lastNumber += 1
        defaults?.set(NSNumber(value: lastNumber), forKey: key)
        return lastNumber
    }

    public func current() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return lastNumber
    }
}

// MARK: - URLSession delegate (mutual TLS)

/// Answers client-certificate challenges with the provisioned client identity and leaves server
/// trust to the system's default evaluation (public roots).
final class HAPCMAFSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let clientIdentity: HAPCMAFClientIdentity

    init(clientIdentity: HAPCMAFClientIdentity) {
        self.clientIdentity = clientIdentity
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handle(challenge, completionHandler: completionHandler)
    }

    private func handle(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            completionHandler(.useCredential, clientIdentity.credential())
        case NSURLAuthenticationMethodServerTrust:
            completionHandler(.performDefaultHandling, nil)
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - Uploader

/// HTTP client for publishing recorded clips to the accessory's Camera Recording Publishing Point.
///
/// Implements the HKSV v3 CMAF/HLS object model: one `PUT` per object beneath `session_<N>/`, HTTP/2
/// over TLS with mutual authentication (when an identity is supplied), `Content-Type` per object
/// and the mandatory `HKSV/3.0` User-Agent. Statuses 201 and 208 are success; 503 is retried up
/// to `maximumRetries`; every other status is an error.
///
/// All network access goes through `URLSession`; tests inject a plain loopback session.
public final class HAPCMAFUploader: @unchecked Sendable {
    public let configuration: HAPCMAFUploadConfiguration
    private let session: URLSession
    private let sessionDelegate: HAPCMAFSessionDelegate?
    private let ownsSession: Bool

    /// - Parameters:
    ///   - configuration: Publishing point, User-Agent and retry settings.
    ///   - identity: Client identity from `HAPClientKeyPair.installClientCertificate`. Required for
    ///     real uploads; when nil the system default session is used without a client certificate.
    ///   - session: Optional preconfigured `URLSession` (tests / custom TLS policy). When given,
    ///     `identity` is ignored and the caller owns the session.
    public init(
        configuration: HAPCMAFUploadConfiguration,
        identity: HAPCMAFClientIdentity? = nil,
        session: URLSession? = nil
    ) {
        self.configuration = configuration
        if let session {
            self.session = session
            self.sessionDelegate = nil
            self.ownsSession = false
        } else {
            let urlConfiguration = URLSessionConfiguration.ephemeral
            urlConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
            urlConfiguration.httpCookieAcceptPolicy = .never
            urlConfiguration.httpShouldSetCookies = false
            urlConfiguration.timeoutIntervalForRequest = 30
            urlConfiguration.timeoutIntervalForResource = 120
            let delegate = identity.map(HAPCMAFSessionDelegate.init(clientIdentity:))
            self.sessionDelegate = delegate
            self.session = URLSession(configuration: urlConfiguration, delegate: delegate, delegateQueue: nil)
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    /// Resolves a relative object path against the publishing point (adding a trailing slash when
    /// the configured URL lacks one).
    public func resolveURL(relativePath: String) throws -> URL {
        let base = configuration.publishingPoint
        let baseString = base.absoluteString.hasSuffix("/") ? base.absoluteString : base.absoluteString + "/"
        guard let url = URL(string: baseString + relativePath) else {
            throw HAPCMAFError.invalidConfiguration("cannot resolve \(relativePath) against \(baseString)")
        }
        return url
    }

    /// Uploads one object with `PUT`. Returns the HTTP status (201 or 208).
    public func upload(kind: HAPCMAFObjectKind, sessionFolder: UInt64, data: Data) async throws -> Int {
        try validateBaseConfiguration()
        switch kind {
        case .mediaPlaylist(let track), .initializationSegment(let track), .mediaSegment(let track, _):
            try Self.validateTrackName(track)
        case .multivariantPlaylist:
            break
        }
        let path = kind.relativePath(sessionFolder: sessionFolder)
        return try await put(path: path, data: data, contentType: kind.contentType)
    }

    private func put(path: String, data: Data, contentType: String) async throws -> Int {
        let url = try resolveURL(relativePath: path)
        var attempt = 0
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.httpBody = data
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")

            let response: URLResponse
            do {
                (_, response) = try await session.data(for: request)
            } catch {
                throw HAPCMAFError.transportFailure(String(describing: error))
            }
            guard let http = response as? HTTPURLResponse else {
                throw HAPCMAFError.transportFailure("non-HTTP response for \(path)")
            }
            switch http.statusCode {
            case 201, 208:
                return http.statusCode
            case 503 where attempt < configuration.maximumRetries:
                attempt += 1
                if configuration.retryDelay > .zero {
                    try? await Task.sleep(for: configuration.retryDelay)
                }
            default:
                throw HAPCMAFError.httpFailure(status: http.statusCode, path: path)
            }
        }
    }

    private func validateBaseConfiguration() throws {
        guard configuration.userAgent.hasPrefix("HKSV/3.0 ") else {
            throw HAPCMAFError.invalidUserAgent
        }
        let scheme = configuration.publishingPoint.scheme?.lowercased()
        if scheme != "https" && !configuration.allowsInsecureHTTP {
            throw HAPCMAFError.invalidConfiguration("publishing point must use HTTPS")
        }
    }

    private static func validateTrackName(_ track: String) throws {
        guard !track.isEmpty, track != ".", track != ".." else {
            throw HAPCMAFError.invalidTrackName(track)
        }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.".utf8)
        guard track.utf8.allSatisfy({ allowed.contains($0) }) else {
            throw HAPCMAFError.invalidTrackName(track)
        }
    }
}

// MARK: - Clip upload

public enum HAPCMAFTrackKind: String, Sendable, Equatable {
    case video
    case audio
}

/// One track of a recorded clip: its initialization segment and media segments.
public struct HAPCMAFTrack: Sendable, Equatable {
    /// Track directory name (`highest`, `high`, `mid`, `low`, `audio1`).
    public var name: String
    public var kind: HAPCMAFTrackKind
    public var initializationSegment: Data
    public var segments: [HAPCMAFMediaSegment]

    public init(name: String, kind: HAPCMAFTrackKind, initializationSegment: Data, segments: [HAPCMAFMediaSegment]) {
        self.name = name
        self.kind = kind
        self.initializationSegment = initializationSegment
        self.segments = segments
    }
}

/// A complete clip ready to upload: one multivariant playlist and one or more tracks.
public struct HAPCMAFClip: Sendable, Equatable {
    /// Folder number from ``HAPCMAFSessionCounter`` (unique for every clip the camera uploads).
    public var sessionFolder: UInt64
    public var targetDuration: Int
    public var mediaSequence: UInt64
    /// Sealed `index.m3u8` contents.
    public var multivariantPlaylist: String
    /// When true initialization segments are sealed as well (key line before map).
    public var sealInitializationSegments: Bool
    /// Tracks uploaded side by side, each sending its objects in order.
    public var tracks: [HAPCMAFTrack]
    /// Content key used to seal initialization and media segments.
    public var contentKey: HAPCMAFContentKey

    public init(
        sessionFolder: UInt64,
        targetDuration: Int = 15,
        mediaSequence: UInt64 = 1001,
        multivariantPlaylist: String,
        sealInitializationSegments: Bool = true,
        tracks: [HAPCMAFTrack],
        contentKey: HAPCMAFContentKey
    ) {
        self.sessionFolder = sessionFolder
        self.targetDuration = targetDuration
        self.mediaSequence = mediaSequence
        self.multivariantPlaylist = multivariantPlaylist
        self.sealInitializationSegments = sealInitializationSegments
        self.tracks = tracks
        self.contentKey = contentKey
    }
}

public extension HAPCMAFUploader {
    /// Uploads one clip in the order the service expects:
    ///
    /// 1. `index.m3u8` (multivariant playlist) alone.
    /// 2. Each track concurrently (one object in flight per track): opening media playlist,
    ///    initialization segment, every non-gap media segment (each sealed with a fresh random
    ///    16-byte IV), then the closing media playlist with `#EXT-X-ENDLIST`.
    ///
    /// Segment entries with `data == nil` are listed under `#EXT-X-GAP` and not uploaded.
    func uploadClip(_ clip: HAPCMAFClip) async throws {
        try validateUploadPrerequisites()
        for track in clip.tracks {
            try Self.validateTrackNameForClip(track.name)
        }
        let contentKey = try clip.contentKey.deriveContentKey()
        _ = try await upload(
            kind: .multivariantPlaylist,
            sessionFolder: clip.sessionFolder,
            data: Data(clip.multivariantPlaylist.utf8)
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            for track in clip.tracks {
                group.addTask { [self] in
                    try await self.uploadTrack(track, clip: clip, contentKey: contentKey)
                }
            }
            try await group.waitForAll()
        }
    }

    private func uploadTrack(_ track: HAPCMAFTrack, clip: HAPCMAFClip, contentKey: Data) async throws {
        let sealedInitialization = clip.sealInitializationSegments

        let openingPlaylist = HAPCMAFPlaylistBuilder.mediaPlaylist(HAPCMAFMediaPlaylist(
            trackName: track.name,
            targetDuration: clip.targetDuration,
            mediaSequence: clip.mediaSequence,
            contentKey: clip.contentKey,
            initializationSegmentIsSealed: sealedInitialization,
            segments: [],
            closing: false
        ))
        _ = try await upload(
            kind: .mediaPlaylist(track: track.name),
            sessionFolder: clip.sessionFolder,
            data: Data(openingPlaylist.utf8)
        )

        let initializationData = sealedInitialization
            ? try HAPCMAFSealer.seal(track.initializationSegment, contentKey: contentKey)
            : track.initializationSegment
        _ = try await upload(
            kind: .initializationSegment(track: track.name),
            sessionFolder: clip.sessionFolder,
            data: initializationData
        )

        for segment in track.segments where segment.data != nil {
            guard let plaintext = segment.data else { continue }
            let sealed = try HAPCMAFSealer.seal(plaintext, contentKey: contentKey)
            _ = try await upload(
                kind: .mediaSegment(track: track.name, sequence: segment.sequence),
                sessionFolder: clip.sessionFolder,
                data: sealed
            )
        }

        let closingPlaylist = HAPCMAFPlaylistBuilder.mediaPlaylist(HAPCMAFMediaPlaylist(
            trackName: track.name,
            targetDuration: clip.targetDuration,
            mediaSequence: clip.mediaSequence,
            contentKey: clip.contentKey,
            initializationSegmentIsSealed: sealedInitialization,
            segments: track.segments,
            closing: true
        ))
        _ = try await upload(
            kind: .mediaPlaylist(track: track.name),
            sessionFolder: clip.sessionFolder,
            data: Data(closingPlaylist.utf8)
        )
    }

    private func validateUploadPrerequisites() throws {
        guard configuration.userAgent.hasPrefix("HKSV/3.0 ") else {
            throw HAPCMAFError.invalidUserAgent
        }
        let scheme = configuration.publishingPoint.scheme?.lowercased()
        if scheme != "https" && !configuration.allowsInsecureHTTP {
            throw HAPCMAFError.invalidConfiguration("publishing point must use HTTPS")
        }
    }

    private static func validateTrackNameForClip(_ track: String) throws {
        guard !track.isEmpty, track != ".", track != ".." else {
            throw HAPCMAFError.invalidTrackName(track)
        }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.".utf8)
        guard track.utf8.allSatisfy({ allowed.contains($0) }) else {
            throw HAPCMAFError.invalidTrackName(track)
        }
    }
}
