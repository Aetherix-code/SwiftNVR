import Foundation
import Security

// MARK: - Software identity and configuration

/// Software/vendor/model/firmware strings used to build the mandatory
/// `HKSV/3.0 <software> (<vendor>; <model>; <firmware>)` User-Agent for CMAF ingest.
public struct HKSVUploaderSoftwareIdentity: Sendable, Equatable {
    public var software: String
    public var vendor: String
    public var model: String
    public var firmware: String

    public init(
        software: String = "SwiftNVR",
        vendor: String = "SwiftNVR",
        model: String = "Mac",
        firmware: String = "1.0"
    ) {
        self.software = software
        self.vendor = vendor
        self.model = model
        self.firmware = firmware
    }

    /// `HKSV/3.0 <software> (<vendor>; <model>; <firmware>)` with the sanitization rules of
    /// `HAPCMAFUserAgent`.
    public var userAgent: String {
        HAPCMAFUserAgent.make(software: software, vendor: vendor, model: model, firmware: firmware)
    }
}

/// Everything needed to upload clips for one camera: publishing point, Camera Key, software
/// identity and retry/TLS policy (the pieces the app receives through the HKSV v2 provisioning
/// characteristics `Camera Recording Publishing Point` and `Camera Key`, plus the issued client
/// identity from `Camera Client Certificate`).
public struct HKSVClipUploaderConfiguration: Sendable, Equatable {
    /// `Camera Recording Publishing Point` (URL + server CA certificates).
    public var publishingPoint: HKSVCameraRecordingPublishingPoint
    /// Camera Key and key number used to derive the AES-256-GCM content key.
    public var cameraKey: HAPCMAFContentKey
    /// Strings for the `HKSV/3.0` User-Agent.
    public var softwareIdentity: HKSVUploaderSoftwareIdentity
    /// Optional explicit User-Agent (must start with `HKSV/3.0 `); overrides `softwareIdentity`.
    public var userAgentOverride: String?
    /// Number of retries per object on HTTP 503.
    public var maximumRetries: Int
    /// Delay before a retry.
    public var retryDelay: Duration
    /// Allows a non-HTTPS publishing point (loopback tests only).
    public var allowsInsecureHTTP: Bool
    /// Trust only the server CA certificates supplied with the publishing point (in addition to
    /// system roots) when evaluating the TLS server certificate. Ignored when a custom URLSession
    /// is injected. Default true.
    public var trustPublishingPointCertificates: Bool
    /// Optional sensor UUID written to the multivariant playlist (`com.apple.homekit.sensor-id`).
    public var sensorUUID: UUID?

    public init(
        publishingPoint: HKSVCameraRecordingPublishingPoint,
        cameraKey: HAPCMAFContentKey,
        softwareIdentity: HKSVUploaderSoftwareIdentity = HKSVUploaderSoftwareIdentity(),
        userAgentOverride: String? = nil,
        maximumRetries: Int = 1,
        retryDelay: Duration = .seconds(1),
        allowsInsecureHTTP: Bool = false,
        trustPublishingPointCertificates: Bool = true,
        sensorUUID: UUID? = nil
    ) {
        self.publishingPoint = publishingPoint
        self.cameraKey = cameraKey
        self.softwareIdentity = softwareIdentity
        self.userAgentOverride = userAgentOverride
        self.maximumRetries = maximumRetries
        self.retryDelay = retryDelay
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.trustPublishingPointCertificates = trustPublishingPointCertificates
        self.sensorUUID = sensorUUID
    }

    /// User-Agent sent with every request.
    public var userAgent: String {
        userAgentOverride ?? softwareIdentity.userAgent
    }
}

// MARK: - TLS session delegate

/// URLSession delegate for the Camera Recording Publishing Point: answers client-certificate
/// challenges with the provisioned HKSV client identity and evaluates server trust, adding the
/// CA certificates delivered in the `Camera Recording Publishing Point` characteristic as
/// anchors. Existing `HAPCMAFUploader` uses system roots only; this type lives in the
/// HKSVRecording layer so the uploader core stays untouched.
final class HKSVCMAFSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let clientIdentity: HAPCMAFClientIdentity?
    private let serverCAAnchors: [SecCertificate]

    init(clientIdentity: HAPCMAFClientIdentity?, serverCADER: [Data]) {
        self.clientIdentity = clientIdentity
        self.serverCAAnchors = serverCADER.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        super.init()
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
            if let credential = clientIdentity?.credential() {
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        case NSURLAuthenticationMethodServerTrust:
            guard !serverCAAnchors.isEmpty, let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            // Add the publishing point's CA certificates as trust anchors (keeping the system
            // roots) and require full evaluation to succeed.
            SecTrustSetAnchorCertificates(trust, serverCAAnchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, false)
            SecTrustSetNetworkFetchAllowed(trust, false)
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - Uploader

/// Uploads `HAPCMAFClip`s for one camera to its Camera Recording Publishing Point.
///
/// Wraps `HAPCMAFUploader` with the HKSV v2 provisioning inputs: it builds the `HKSV/3.0`
/// User-Agent from the software identity, derives the content key from the Camera Key, allocates
/// strictly increasing `session_<N>/` folders from a `HAPCMAFSessionCounter`, and configures a
/// mutual-TLS `URLSession` that presents the provisioned client identity and trusts the server CA
/// certificates delivered with the publishing point.
///
/// Sealing happens inside `HAPCMAFUploader.uploadClip(_:)`: the multivariant playlist is written
/// first, then each track uploads its opening media playlist, sealed initialization segment,
/// sealed media segments (fresh IV per object) and closing media playlist.
public final class HKSVClipUploader: @unchecked Sendable {
    public let configuration: HKSVClipUploaderConfiguration
    /// Content key derived from the Camera Key, used for the sealed date line and every object.
    public let contentKey: HAPCMAFContentKey
    public let sessionCounter: HAPCMAFSessionCounter

    private let uploader: HAPCMAFUploader
    private let ownedSession: URLSession?

    /// - Parameters:
    ///   - configuration: Publishing point, camera key, identity strings and retry policy.
    ///   - sessionCounter: Persistent `session_<N>` counter (defaults to an in-memory counter
    ///     starting at 0; the app should pass a `HAPCMAFSessionCounter` backed by defaults).
    ///   - clientIdentity: Client identity installed from the hub-issued certificate.
    ///   - urlSession: Custom session (tests / custom TLS policy). When given, the publishing
    ///     point CA trust and client-certificate handling are the caller's responsibility.
    public init(
        configuration: HKSVClipUploaderConfiguration,
        sessionCounter: HAPCMAFSessionCounter = HAPCMAFSessionCounter(startingAt: 0),
        clientIdentity: HAPCMAFClientIdentity? = nil,
        urlSession: URLSession? = nil
    ) throws {
        guard let url = URL(string: configuration.publishingPoint.url),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty, url.host != nil else {
            throw HAPCMAFError.invalidConfiguration("invalid publishing point URL: \(configuration.publishingPoint.url)")
        }
        guard scheme == "https" || configuration.allowsInsecureHTTP else {
            throw HAPCMAFError.invalidConfiguration("publishing point must use HTTPS")
        }
        guard configuration.userAgent.hasPrefix("HKSV/3.0 ") else {
            throw HAPCMAFError.invalidUserAgent
        }
        // Validates the Camera Key length (32 bytes) up front.
        _ = try configuration.cameraKey.deriveContentKey()

        let uploadConfiguration = HAPCMAFUploadConfiguration(
            publishingPoint: url,
            userAgent: configuration.userAgent,
            maximumRetries: configuration.maximumRetries,
            retryDelay: configuration.retryDelay,
            allowsInsecureHTTP: configuration.allowsInsecureHTTP
        )
        self.configuration = configuration
        self.contentKey = configuration.cameraKey
        self.sessionCounter = sessionCounter

        if let urlSession {
            self.ownedSession = nil
            self.uploader = HAPCMAFUploader(configuration: uploadConfiguration, session: urlSession)
        } else if clientIdentity != nil
                    || (configuration.trustPublishingPointCertificates && !configuration.publishingPoint.serverCACertificates.isEmpty) {
            let sessionConfiguration = URLSessionConfiguration.ephemeral
            sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
            sessionConfiguration.httpCookieAcceptPolicy = .never
            sessionConfiguration.httpShouldSetCookies = false
            sessionConfiguration.timeoutIntervalForRequest = 30
            sessionConfiguration.timeoutIntervalForResource = 120
            let delegate = HKSVCMAFSessionDelegate(
                clientIdentity: clientIdentity,
                serverCADER: configuration.trustPublishingPointCertificates
                    ? configuration.publishingPoint.serverCACertificates
                    : []
            )
            let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
            self.ownedSession = session
            self.uploader = HAPCMAFUploader(configuration: uploadConfiguration, session: session)
        } else {
            self.ownedSession = nil
            self.uploader = HAPCMAFUploader(configuration: uploadConfiguration)
        }
    }

    deinit {
        ownedSession?.finishTasksAndInvalidate()
    }

    /// Allocates the next persistent `session_<N>` folder number.
    public func nextSessionFolder() -> UInt64 {
        sessionCounter.next()
    }

    /// The `HKSV/3.0` User-Agent sent with every request.
    public var userAgent: String { uploader.configuration.userAgent }

    /// Uploads a clip built by `HKSVRecordingPipeline` / `HKSVClipBuilder`.
    public func uploadClip(_ clip: HAPCMAFClip) async throws {
        try await uploader.uploadClip(clip)
    }

    /// Uploads a clip build result.
    public func uploadClip(_ build: HKSVClipBuildResult) async throws {
        try await uploader.uploadClip(build.clip)
    }

    /// Underlying object uploader, exposed for direct object tests (for example uploading a
    /// single sealed segment).
    public func upload(kind: HAPCMAFObjectKind, sessionFolder: UInt64, data: Data) async throws -> Int {
        try await uploader.upload(kind: kind, sessionFolder: sessionFolder, data: data)
    }
}
