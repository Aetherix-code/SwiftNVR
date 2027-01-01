import CryptoKit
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

// MARK: - Sealing and playlists

/// The clip formats the upload service takes. Every initialization and media segment is
/// sealed whole with AES-256-GCM under a content key derived from the Camera Key.
enum HKSVClipFormat {
    static func contentKey(cameraKey: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: cameraKey),
            info: Data("HomeKit 1.0 CMAF Content".utf8),
            outputByteCount: 32
        )
    }

    /// `(key number << 16) | 0x4000` in lowercase hexadecimal.
    static func keyIdentifier(keyNumber: UInt64) -> String {
        String(keyNumber, radix: 16) + "4000"
    }

    /// 16-byte IV, ciphertext, 16-byte tag.
    static func seal(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        let iv = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        let box = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(data: iv))
        return iv + box.ciphertext + box.tag
    }

    private static func keyAttributes(_ identifier: String) -> String {
        "METHOD=AES-256-GCM,URI=\"hksv3:\(identifier).key\""
    }

    static func multivariantPlaylist(
        identifier: String, key: SymmetricKey, start: Date,
        bandwidth: Int, width: Int, height: Int, codecs: String
    ) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let sealed = try seal(Data(formatter.string(from: start).utf8), key: key)
        let iv = sealed.prefix(16).base64EncodedString()
        let ciphertext = sealed.dropFirst(16).dropLast(16).base64EncodedString()
        let tag = sealed.suffix(16).base64EncodedString()
        let date = "{\"method\":\"AES-256-GCM\",\"iv\":\"\(iv)\",\"ciphertext\":\"\(ciphertext)\",\"tag\":\"\(tag)\",\"kid\":\"\(identifier)\"}"
        return Data("""
        #EXTM3U
        #EXT-X-VERSION:11
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-SESSION-KEY:\(keyAttributes(identifier))
        #EXT-X-SESSION-DATA:DATA-ID="com.apple.encrypted-datetime.timestamp",VALUE="\(Data(date.utf8).base64EncodedString())"
        #EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),AVERAGE-BANDWIDTH=\(bandwidth),RESOLUTION=\(width)x\(height),CODECS="\(codecs)"
        high/index.m3u8

        """.utf8)
    }

    /// The track playlist: without segments when the clip opens, then complete.
    static func mediaPlaylist(identifier: String, segments: [(name: String, duration: Double)], closed: Bool) -> Data {
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:11",
            "#EXT-X-TARGETDURATION:15",
            "#EXT-X-MEDIA-SEQUENCE:1001",
            "#EXT-X-PLAYLIST-TYPE:EVENT",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-KEY:\(keyAttributes(identifier))",
            "#EXT-X-MAP:URI=\"high.init\"",
        ]
        for segment in segments {
            lines.append(String(format: "#EXTINF:%.6f,", segment.duration))
            lines.append(segment.name)
        }
        if closed { lines.append("#EXT-X-ENDLIST") }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    static func codecs(video: MP4TrackConfiguration, audio: MP4TrackConfiguration?) -> String {
        var codecs: [String] = []
        if case .video(let codec, _, _, _) = video {
            switch codec {
            case .h264(let sets, _):
                let sps = [UInt8](sets.sps.first ?? Data())
                if sps.count >= 4 { codecs.append(String(format: "avc1.%02x%02x%02x", sps[1], sps[2], sps[3])) }
            case .hevc(let sets, _):
                // Undo emulation prevention to reach general_level_idc.
                var sps: [UInt8] = []
                var zeros = 0
                for byte in sets.sps {
                    if zeros >= 2, byte == 3 { zeros = 0; continue }
                    zeros = byte == 0 ? zeros + 1 : 0
                    sps.append(byte)
                }
                if sps.count > 14 { codecs.append("hvc1.\(sps[3] & 0x1F).6.L\(sps[14]).b0") }
            }
        }
        if case .audio(let codec, _)? = audio {
            switch codec {
            case .opus: codecs.append("opus")
            case .aac: codecs.append("mp4a.40.2")
            }
        }
        return codecs.joined(separator: ",")
    }
}

// MARK: - Publisher

/// Uploads objects to a publishing point: `PUT` over HTTP/2 with the hub-issued client
/// certificate and an `HKSV/3.0` user agent.
public final class HKSVPublisher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let baseURL: URL
    private let tlsMaterial: HKSVIngestTLSMaterial?
    private let clientCertificateChain: [SecCertificate]
    private let userAgent: String
    private var session: URLSession!

    public init(
        baseURL: URL,
        tlsMaterial: HKSVIngestTLSMaterial?,
        clientCADER: Data? = nil,
        userAgent: String,
        configuration: URLSessionConfiguration = .ephemeral
    ) {
        var string = baseURL.absoluteString
        if !string.hasSuffix("/") { string += "/" }
        self.baseURL = URL(string: string) ?? baseURL
        self.tlsMaterial = tlsMaterial
        self.clientCertificateChain = [clientCADER].compactMap { $0 }.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        self.userAgent = userAgent
        super.init()
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    public func invalidate() {
        session.finishTasksAndInvalidate()
    }

    /// Any 2xx is success (201 taken, 208 already there). A 503 or a dropped
    /// connection is tried twice more.
    public func put(_ path: String, body: Data, contentType: String) async throws {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw CMAFIngestError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        var attempt = 0
        while true {
            attempt += 1
            var failure = CMAFIngestError.connectionFailed
            do {
                let (_, response) = try await session.upload(for: request, from: body)
                guard let status = (response as? HTTPURLResponse)?.statusCode else { throw CMAFIngestError.connectionFailed }
                if (200..<300).contains(status) { return }
                failure = CMAFIngestError.fromHTTPStatus(status)
                if status != 503 { throw failure }
            } catch let error as CMAFIngestError {
                throw error
            } catch {
                failure = CMAFIngestError.from(error)
            }
            if attempt >= 3 { throw failure }
            try await Task.sleep(for: .seconds(1))
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            guard let tlsMaterial else { break }
            completionHandler(.useCredential, URLCredential(
                identity: tlsMaterial.identity,
                certificates: clientCertificateChain,
                persistence: .forSession
            ))
            return
        case NSURLAuthenticationMethodServerTrust:
            // The public roots, plus the authorities the hub listed.
            guard let trust = challenge.protectionSpace.serverTrust, let tlsMaterial else { break }
            let anchors = tlsMaterial.serverCACertificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard !anchors.isEmpty else { break }
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, false)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        default:
            break
        }
        completionHandler(.performDefaultHandling, nil)
    }
}
