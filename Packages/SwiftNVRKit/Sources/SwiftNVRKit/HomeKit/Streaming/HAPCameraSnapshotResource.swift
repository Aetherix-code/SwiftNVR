import Foundation

/// A controller's `POST /resource` snapshot request (HAP spec section 11.5, "Image Snapshot").
///
/// HAP controllers (iOS/home hubs) send an encrypted HTTP request on the HAP connection:
///
///     POST /resource HTTP/1.1
///     Content-Type: application/hap+json
///
///     {"aid": 2, "image-width": 1280, "image-height": 720, "resource-type": "image"}
///
/// `aid` (the camera accessory ID, optional) and `reason` (newer controllers) are optional;
/// `image-width` and `image-height` are the requested snapshot dimensions and `resource-type`
/// is `"image"`. HAP-NodeJS parses the body as JSON in exactly this shape
/// (`ResourceRequest` in `HAP-NodeJS/src/types.ts`). The HAP specification's example prints the
/// four fields in a pseudo-header style; as a convenience this parser falls back to query
/// parameters and then HTTP headers of the same names when the request body is empty.
///
/// The accessory answers with `200 OK`, `Content-Type: image/jpeg` and the JPEG bytes (see
/// ``HAPCameraSnapshotResource/response(jpeg:)``), or with a HAP JSON status error.
public struct HAPCameraSnapshotRequest: Sendable, Equatable {
    /// The only resource type defined by HAP.
    public static let imageResourceType = "image"

    /// Target camera accessory ID, when the controller included one.
    public var aid: Int?
    /// Requested image width in pixels.
    public var imageWidth: Int
    /// Requested image height in pixels.
    public var imageHeight: Int
    /// Always `"image"` for a parsed snapshot request.
    public var resourceType: String
    /// Optional reason supplied by newer controllers (opaque string).
    public var reason: String?

    public init(
        aid: Int? = nil,
        imageWidth: Int,
        imageHeight: Int,
        resourceType: String = HAPCameraSnapshotRequest.imageResourceType,
        reason: String? = nil
    ) {
        self.aid = aid
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.resourceType = resourceType
        self.reason = reason
    }

    /// Parses a snapshot request. Returns nil unless the image dimensions are positive and the
    /// resource type is `image`.
    public init?(httpRequest: HAPHTTPRequest) {
        if !httpRequest.body.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: httpRequest.body) as? [String: Any] else { return nil }
            self.init(fields: object)
            return
        }
        // No body: tolerate the fields as query parameters, then as headers.
        let query = httpRequest.queryParameters
        if let request = Self.fromQueryOrHeaders(query, isQuery: true) {
            self = request
            return
        }
        if let request = Self.fromQueryOrHeaders(httpRequest.headers, isQuery: false) {
            self = request
            return
        }
        return nil
    }

    private init?(fields: [String: Any]) {
        guard let width = Self.integer(fields["image-width"]), let height = Self.integer(fields["image-height"]),
              width > 0, height > 0 else { return nil }
        let resourceType = (fields["resource-type"] as? String) ?? Self.imageResourceType
        guard resourceType.lowercased() == Self.imageResourceType else { return nil }
        self.init(
            aid: Self.integer(fields["aid"]),
            imageWidth: width,
            imageHeight: height,
            resourceType: resourceType,
            reason: fields["reason"] as? String
        )
    }

    private static func fromQueryOrHeaders(_ fields: [String: String], isQuery: Bool) -> HAPCameraSnapshotRequest? {
        var normalized: [String: String] = [:]
        for (key, value) in fields {
            normalized[isQuery ? key : key.lowercased()] = value
        }
        guard let width = normalized["image-width"].flatMap(Int.init), let height = normalized["image-height"].flatMap(Int.init),
              width > 0, height > 0 else { return nil }
        let resourceType = normalized["resource-type"] ?? imageResourceType
        guard resourceType.lowercased() == imageResourceType else { return nil }
        return HAPCameraSnapshotRequest(
            aid: normalized["aid"].flatMap(Int.init),
            imageWidth: width,
            imageHeight: height,
            resourceType: resourceType,
            reason: normalized["reason"]
        )
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    /// JSON body in the form controllers send, e.g.
    /// `{"aid":2,"image-height":720,"image-width":1280,"resource-type":"image"}`.
    public var encodedJSON: Data {
        var object: [String: Any] = [
            "image-width": imageWidth,
            "image-height": imageHeight,
            "resource-type": resourceType,
        ]
        if let aid { object["aid"] = aid }
        if let reason { object["reason"] = reason }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}

/// Pure helpers for answering the HAP `/resource` snapshot routine.
///
/// The HAP bridge (`HAPServer`) forwards every `/resource` request on an encrypted connection to
/// `HAPAccessoryDelegate.handleCustomRequest(_:context:)`. The app can answer it with:
///
///     guard request.method == "POST", request.path.lowercased() == "/resource" else { return nil }
///     guard let snapshot = HAPCameraSnapshotRequest(httpRequest: request) else {
///         return HAPCameraSnapshotResource.errorResponse(.invalidValueInRequest, httpStatus: 400)
///     }
///     let camera = camera(for: snapshot.aid)
///     guard let camera else { return HAPCameraSnapshotResource.notFoundResponse }
///     guard let jpeg = await camera.snapshot(width: snapshot.imageWidth, height: snapshot.imageHeight) else {
///         return HAPCameraSnapshotResource.captureFailedResponse
///     }
///     return HAPCameraSnapshotResource.response(jpeg: jpeg)
///
/// Unsupported HTTP methods on `/resource` are rejected by returning `nil` (404) or an explicit
/// error response. The HAP specification only defines the successful response (HTTP 200 with
/// `Content-Type: image/jpeg` and a JPEG body); the error status codes below are conventions
/// used by existing HomeKit camera implementations (HAP JSON `{"status": ...}` bodies).
public enum HAPCameraSnapshotResource {
    public static let path = "/resource"
    public static let jpegContentType = "image/jpeg"

    /// `200 OK` carrying the JPEG snapshot. `Content-Length` is added when the response is
    /// serialized by ``HAPHTTPResponse/serialized``.
    public static func response(jpeg: Data) -> HAPHTTPResponse {
        HAPHTTPResponse(status: 200, headers: ["Content-Type": jpegContentType], body: jpeg)
    }

    /// HAP JSON error response (`{"status": <status>}`) with an explicit HTTP status code.
    public static func errorResponse(
        _ status: HAPStatus = .resourceDoesNotExist,
        httpStatus: Int = 404
    ) -> HAPHTTPResponse {
        HAPHTTPResponse.hapStatus(status, httpStatus: httpStatus)
    }

    /// Unknown camera (`aid` not found): HTTP 404 with `resourceDoesNotExist`.
    public static var notFoundResponse: HAPHTTPResponse {
        errorResponse(.resourceDoesNotExist, httpStatus: 404)
    }

    /// Malformed request (bad dimensions/type): HTTP 400 with `invalidValueInRequest`.
    public static var invalidRequestResponse: HAPHTTPResponse {
        errorResponse(.invalidValueInRequest, httpStatus: 400)
    }

    /// The camera exists but could not produce a snapshot right now: HTTP 503 with `busy`.
    /// Callers may also return `unableToCommunicate` or `operationTimedOut` with 503/504.
    public static var captureFailedResponse: HAPHTTPResponse {
        errorResponse(.busy, httpStatus: 503)
    }

    /// Whether `request` is a `POST /resource` carrying a valid snapshot request.
    public static func isSnapshotRequest(_ request: HAPHTTPRequest) -> Bool {
        request.method.uppercased() == "POST"
            && request.path.lowercased() == path
            && HAPCameraSnapshotRequest(httpRequest: request) != nil
    }
}
