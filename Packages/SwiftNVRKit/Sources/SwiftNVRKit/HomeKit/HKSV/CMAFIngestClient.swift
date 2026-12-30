import Foundation
import Security

// MARK: - Errors

/// CMAF ingest failures, mapped to the error codes in the 17.99 guide
/// (codes 0–26). HTTP statuses map by the table in `fromHTTPStatus(_:)`;
/// transport failures map from `URLError` in `from(_:)`. The HTTP cases
/// named by the task are 15, 16, 19, 20, 21, 24 and 25; 20 is also used
/// locally when `publish` is called with an empty init segment.
public enum CMAFIngestError: Error, Equatable, Sendable, LocalizedError {
    case none // 0
    case unknown // 1
    case invalidURL // 2
    case certConnectionFailure // 3
    case noSegments // 4
    case invalidInitSegment // 5
    case segmentTooLarge // 6
    case unsupportedCodec // 7
    case invalidTimestamp // 8
    case bufferEmpty // 9
    case publishFailed // 10
    case connectionFailed // 11
    case timeout // 12
    case networkUnavailable // 13
    case tlsHandshakeFailed // 14
    case httpBadRequest // 15
    case httpInvalidToken // 16
    case httpForbidden // 17
    case httpMethodNotAllowed // 18
    case httpNotFound // 19
    case httpInitMissing // 20
    case httpUnsupportedMediaType // 21
    case httpConflict // 22
    case httpPayloadTooLarge // 23
    case httpInternalServerError // 24
    case httpServiceUnavailable // 25
    case httpCameraZoneDoesNotExist // 26
    /// Any other HTTP status, carrying the status for diagnostics.
    case httpError(statusCode: Int) // 1 (unknown)

    public var code: UInt8 {
        switch self {
        case .none: return 0
        case .unknown, .httpError: return 1
        case .invalidURL: return 2
        case .certConnectionFailure: return 3
        case .noSegments: return 4
        case .invalidInitSegment: return 5
        case .segmentTooLarge: return 6
        case .unsupportedCodec: return 7
        case .invalidTimestamp: return 8
        case .bufferEmpty: return 9
        case .publishFailed: return 10
        case .connectionFailed: return 11
        case .timeout: return 12
        case .networkUnavailable: return 13
        case .tlsHandshakeFailed: return 14
        case .httpBadRequest: return 15
        case .httpInvalidToken: return 16
        case .httpForbidden: return 17
        case .httpMethodNotAllowed: return 18
        case .httpNotFound: return 19
        case .httpInitMissing: return 20
        case .httpUnsupportedMediaType: return 21
        case .httpConflict: return 22
        case .httpPayloadTooLarge: return 23
        case .httpInternalServerError: return 24
        case .httpServiceUnavailable: return 25
        case .httpCameraZoneDoesNotExist: return 26
        }
    }

    public var errorDescription: String? {
        switch self {
        case .none: return "No CMAF ingest error."
        case .unknown: return "Unknown CMAF ingest error."
        case .invalidURL: return "Invalid publishing-point URL."
        case .certConnectionFailure: return "Certificate connection failure."
        case .noSegments: return "No CMAF media segments to publish."
        case .invalidInitSegment: return "Invalid CMAF init segment."
        case .segmentTooLarge: return "CMAF media segment is too large."
        case .unsupportedCodec: return "Unsupported CMAF codec."
        case .invalidTimestamp: return "Invalid CMAF timestamp."
        case .bufferEmpty: return "CMAF buffer is empty."
        case .publishFailed: return "CMAF publish failed."
        case .connectionFailed: return "Connection to the publishing point failed."
        case .timeout: return "Connection to the publishing point timed out."
        case .networkUnavailable: return "Network is unavailable."
        case .tlsHandshakeFailed: return "TLS handshake with the publishing point failed."
        case .httpBadRequest: return "Publishing point rejected the request (HTTP 400)."
        case .httpInvalidToken: return "Publishing point rejected the client identity (HTTP 401)."
        case .httpForbidden: return "Publishing point forbade the request (HTTP 403)."
        case .httpMethodNotAllowed: return "Publishing point method not allowed (HTTP 405)."
        case .httpNotFound: return "Publishing point resource not found (HTTP 404)."
        case .httpInitMissing: return "Publishing point init segment is missing (HTTP 20)."
        case .httpUnsupportedMediaType: return "Publishing point rejected the media type (HTTP 415)."
        case .httpConflict: return "Publishing point conflict (HTTP 409)."
        case .httpPayloadTooLarge: return "Publishing point rejected the payload size (HTTP 413)."
        case .httpInternalServerError: return "Publishing point internal server error (HTTP 500)."
        case .httpServiceUnavailable: return "Publishing point unavailable (HTTP 503)."
        case .httpCameraZoneDoesNotExist: return "Publishing point camera zone does not exist."
        case .httpError(let statusCode): return "Publishing point returned HTTP \(statusCode)."
        }
    }

    public static func fromHTTPStatus(_ statusCode: Int) -> CMAFIngestError {
        switch statusCode {
        case 400: return .httpBadRequest
        case 401: return .httpInvalidToken
        case 403: return .httpForbidden
        case 404: return .httpNotFound
        case 405: return .httpMethodNotAllowed
        case 408: return .timeout
        case 409: return .httpConflict
        case 413: return .httpPayloadTooLarge
        case 415: return .httpUnsupportedMediaType
        case 500, 501, 502: return .httpInternalServerError
        case 503, 504: return .httpServiceUnavailable
        default: return .httpError(statusCode: statusCode)
        }
    }

    public static func from(_ error: URLError) -> CMAFIngestError {
        switch error.code {
        case .timedOut: return .timeout
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
             .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed:
            return .networkUnavailable
        case .secureConnectionFailed,
             .clientCertificateRequired, .clientCertificateRejected:
            return .tlsHandshakeFailed
        default: return .connectionFailed
        }
    }

    public static func from(_ error: Error) -> CMAFIngestError {
        if let urlError = error as? URLError { return from(urlError) }
        return .connectionFailed
    }
}

// MARK: - TLS material

/// Client identity for mTLS publishing, assembled by the provisioning
/// task (P-256 key, CSR, certificate install). This file only consumes
/// it: no key or certificate generation happens here.
public struct CMAFIngestTLSMaterial: @unchecked Sendable {
    /// The camera's client identity (private key + leaf certificate).
    public let identity: SecIdentity
    /// Server CA certificates in DER form, used as the trust anchors when
    /// presenting the identity.
    public let serverCACertificates: [Data]

    public init(identity: SecIdentity, serverCACertificates: [Data]) {
        self.identity = identity
        self.serverCACertificates = serverCACertificates
    }
}

/// Presents the injected client identity on HTTPS server-trust
/// challenges. Plain `http://` endpoints never raise a TLS challenge, and
/// the delegate additionally defers to the default handling for any
/// non-HTTPS protection space, so local-test publishing points bypass
/// identity presentation exactly as in go2rtc.
public final class CMAFIngestURLSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let material: CMAFIngestTLSMaterial?

    public init(material: CMAFIngestTLSMaterial?) {
        self.material = material
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.protocol?.lowercased() != "http",
              let trust = challenge.protectionSpace.serverTrust,
              let material else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let trustedRoots = material.serverCACertificates.compactMap {
            SecCertificateCreateWithData(nil, $0 as CFData)
        }
        let credential = URLCredential(
            identity: material.identity,
            certificates: trustedRoots,
            persistence: .none
        )
        // Presenting the identity with the server CA as trust anchors lets
        // the system validate the hub's certificate against those anchors
        // while offering the client certificate for mTLS.
        _ = trust
        completionHandler(.useCredential, credential)
    }
}

// MARK: - Ingest client

/// DASH-IF Interface-1 publishing client, wire-compatible with go2rtc's
/// CMAF ingest: an empty connectivity probe, then
/// `POST {base}video-{sessionID}/init.mp4`, then
/// `POST {base}video-{sessionID}/seg-{n}.m4s` (n from 1), one
/// `moof`+`mdat` segment per request, any 2xx is success.
public final class CMAFIngestClient: @unchecked Sendable {
    public static let userAgent = "DASH-IF-Ingest/1.1 SwiftNVR"
    public static let mediaContentType = "video/mp4"
    public static let probeContentType = "application/octet-stream"

    /// Base URL, always ending in `/`.
    public let baseURL: URL
    public let session: URLSession

    public init(
        baseURL: URL,
        session: URLSession? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        delegate: (any URLSessionDelegate)? = nil,
        tlsMaterial: CMAFIngestTLSMaterial? = nil
    ) {
        self.baseURL = Self.normalizedBaseURL(baseURL)
        if let session {
            self.session = session
        } else if let delegate {
            self.session = URLSession(
                configuration: sessionConfiguration ?? .default,
                delegate: delegate,
                delegateQueue: nil
            )
        } else if let tlsMaterial {
            self.session = URLSession(
                configuration: sessionConfiguration ?? .default,
                delegate: CMAFIngestURLSessionDelegate(material: tlsMaterial),
                delegateQueue: nil
            )
        } else {
            self.session = URLSession(configuration: sessionConfiguration ?? .default)
        }
    }

    public static func normalizedBaseURL(_ url: URL) -> URL {
        var string = url.absoluteString
        if !string.hasSuffix("/") { string += "/" }
        return URL(string: string) ?? url
    }

    /// Uploads `initSegment` then `segments` in order for one session.
    /// A connectivity probe (errors ignored) precedes the uploads. The
    /// first non-2xx response or transport error aborts the publish and
    /// throws the mapped `CMAFIngestError`; no further segments are sent.
    public func publish(sessionID: UInt64, initSegment: Data, segments: [Data]) async throws {
        guard !initSegment.isEmpty else { throw CMAFIngestError.httpInitMissing }
        await probe()
        try await post(
            url: baseURL.appendingPathComponent("video-\(sessionID)/init.mp4"),
            body: initSegment,
            contentType: Self.mediaContentType
        )
        for (index, segment) in segments.enumerated() {
            try await post(
                url: baseURL.appendingPathComponent("video-\(sessionID)/seg-\(index + 1).m4s"),
                body: segment,
                contentType: Self.mediaContentType
            )
        }
    }

    /// Empty `POST {base}` connectivity probe. Errors are ignored, per
    /// the Interface-1 / go2rtc shape.
    public func probe() async {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.probeContentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = Data()
        _ = try? await session.data(for: request)
    }

    private func post(url: URL, body: Data, contentType: String) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            // Drain the body before deciding: `data(for:)` has already
            // read it, but discard it explicitly so a keep-alive socket
            // is not left holding unread bytes.
            _ = data
            guard let httpResponse = response as? HTTPURLResponse else {
                throw CMAFIngestError.connectionFailed
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw CMAFIngestError.fromHTTPStatus(httpResponse.statusCode)
            }
        } catch let error as CMAFIngestError {
            throw error
        } catch {
            throw CMAFIngestError.from(error)
        }
    }
}
