import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP camera snapshot /resource helper")
struct HAPStreamingSnapshotTests {
    private func resourceRequest(body: Data, method: String = "POST", target: String = "/resource", headers: [String: String] = [:]) -> HAPHTTPRequest {
        var allHeaders = headers
        if !body.isEmpty, allHeaders["Content-Type"] == nil {
            allHeaders["Content-Type"] = HAPHTTPResponse.hapJSONContentType
        }
        return HAPHTTPRequest(method: method, target: target, headers: allHeaders, body: body)
    }

    @Test("parses the JSON snapshot request controllers send")
    func parseJSONRequest() throws {
        let body = Data(#"{"aid":2,"image-height":720,"image-width":1280,"resource-type":"image"}"#.utf8)
        let http = resourceRequest(body: body)
        let snapshot = try #require(HAPCameraSnapshotRequest(httpRequest: http))
        #expect(snapshot.aid == 2)
        #expect(snapshot.imageWidth == 1280)
        #expect(snapshot.imageHeight == 720)
        #expect(snapshot.resourceType == "image")
        #expect(snapshot.reason == nil)
        #expect(HAPCameraSnapshotResource.isSnapshotRequest(http))
        #expect(HAPCameraSnapshotRequest.imageResourceType == "image")
        #expect(HAPCameraSnapshotResource.path == "/resource")
    }

    @Test("aid and reason are optional; resource-type defaults to image")
    func optionalFields() throws {
        let withReason = Data(#"{"image-width":640,"image-height":480,"resource-type":"image","reason":"periodic"}"#.utf8)
        let parsed = try #require(HAPCameraSnapshotRequest(httpRequest: resourceRequest(body: withReason)))
        #expect(parsed.aid == nil)
        #expect(parsed.imageWidth == 640)
        #expect(parsed.imageHeight == 480)
        #expect(parsed.reason == "periodic")

        let minimal = Data(#"{"image-width":320,"image-height":240}"#.utf8)
        let defaulted = try #require(HAPCameraSnapshotRequest(httpRequest: resourceRequest(body: minimal)))
        #expect(defaulted.aid == nil)
        #expect(defaulted.resourceType == "image")
        #expect(defaulted.imageWidth == 320)
        #expect(defaulted.imageHeight == 240)
    }

    @Test("malformed or non-image requests are rejected")
    func invalidRequests() {
        let cases: [String] = [
            "", // empty body without query/header fields
            "not json",
            "[1,2,3]",
            #"{"image-width":1280,"image-height":720,"resource-type":"video"}"#,
            #"{"image-height":720,"resource-type":"image"}"#, // missing width
            #"{"image-width":1280,"resource-type":"image"}"#, // missing height
            #"{"image-width":0,"image-height":720,"resource-type":"image"}"#,
            #"{"image-width":1280,"image-height":-1,"resource-type":"image"}"#,
            #"{"image-width":"wide","image-height":720,"resource-type":"image"}"#,
        ]
        for body in cases {
            let http = resourceRequest(body: Data(body.utf8))
            #expect(HAPCameraSnapshotRequest(httpRequest: http) == nil, "body should be rejected: \(body)")
            #expect(!HAPCameraSnapshotResource.isSnapshotRequest(http))
        }
        // Numeric strings are tolerated (some JSON encoders emit them).
        let numericStrings = Data(#"{"image-width":"640","image-height":"360","resource-type":"image"}"#.utf8)
        let parsed = HAPCameraSnapshotRequest(httpRequest: resourceRequest(body: numericStrings))
        #expect(parsed?.imageWidth == 640)
        #expect(parsed?.imageHeight == 360)
    }

    @Test("empty body falls back to query parameters and then headers")
    func queryAndHeaderFallback() throws {
        let queryRequest = resourceRequest(
            body: Data(),
            target: "/resource?aid=3&image-width=1024&image-height=768&resource-type=image&reason=event"
        )
        let fromQuery = try #require(HAPCameraSnapshotRequest(httpRequest: queryRequest))
        #expect(fromQuery.aid == 3)
        #expect(fromQuery.imageWidth == 1024)
        #expect(fromQuery.imageHeight == 768)
        #expect(fromQuery.resourceType == "image")
        #expect(fromQuery.reason == "event")

        let headerRequest = resourceRequest(
            body: Data(),
            headers: ["image-width": "800", "image-height": "600", "resource-type": "image", "aid": "4"]
        )
        let fromHeaders = try #require(HAPCameraSnapshotRequest(httpRequest: headerRequest))
        #expect(fromHeaders.aid == 4)
        #expect(fromHeaders.imageWidth == 800)
        #expect(fromHeaders.imageHeight == 600)

        // Query parameters without dimensions are not a snapshot request.
        let missing = resourceRequest(body: Data(), target: "/resource?resource-type=image")
        #expect(HAPCameraSnapshotRequest(httpRequest: missing) == nil)
    }

    @Test("only POST /resource with a valid snapshot body is a snapshot request")
    func requestPredicate() {
        let body = Data(#"{"aid":2,"image-width":1280,"image-height":720,"resource-type":"image"}"#.utf8)
        #expect(HAPCameraSnapshotResource.isSnapshotRequest(resourceRequest(body: body)))
        #expect(HAPCameraSnapshotResource.isSnapshotRequest(resourceRequest(body: body, method: "post")))
        #expect(!HAPCameraSnapshotResource.isSnapshotRequest(resourceRequest(body: body, method: "GET")))
        #expect(!HAPCameraSnapshotResource.isSnapshotRequest(resourceRequest(body: body, target: "/other")))
        #expect(!HAPCameraSnapshotResource.isSnapshotRequest(resourceRequest(body: Data("{}".utf8))))
    }

    @Test("encoded JSON round trips through the request parser")
    func jsonRoundTrip() throws {
        let original = HAPCameraSnapshotRequest(aid: 7, imageWidth: 1920, imageHeight: 1080, reason: "notification")
        let json = original.encodedJSON
        let object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object["aid"] as? Int == 7)
        #expect(object["image-width"] as? Int == 1920)
        #expect(object["image-height"] as? Int == 1080)
        #expect(object["resource-type"] as? String == "image")
        #expect(object["reason"] as? String == "notification")

        let http = HAPHTTPRequest(method: "POST", target: "/resource", body: json)
        #expect(HAPCameraSnapshotRequest(httpRequest: http) == original)

        // Without aid/reason the encoded object only carries the three required keys.
        let plain = HAPCameraSnapshotRequest(imageWidth: 640, imageHeight: 480)
        let plainObject = try #require(try JSONSerialization.jsonObject(with: plain.encodedJSON) as? [String: Any])
        #expect(Set(plainObject.keys) == ["image-width", "image-height", "resource-type"])
    }

    @Test("JPEG response and error responses carry the expected HTTP status, headers and bodies")
    func responses() throws {
        let jpeg = hexData("FFD8FFE000104A46494600FFD9")
        let response = HAPCameraSnapshotResource.response(jpeg: jpeg)
        #expect(response.status == 200)
        #expect(response.headers["Content-Type"] == "image/jpeg")
        #expect(HAPCameraSnapshotResource.jpegContentType == "image/jpeg")
        #expect(response.body == jpeg)

        let serialized = String(decoding: response.serialized, as: UTF8.self)
        #expect(serialized.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(serialized.contains("Content-Type: image/jpeg\r\n"))
        #expect(serialized.contains("Content-Length: \(jpeg.count)\r\n"))
        // Body bytes follow the blank line that terminates the headers.
        #expect(response.serialized.suffix(jpeg.count) == jpeg)

        // Unknown camera.
        let notFound = HAPCameraSnapshotResource.notFoundResponse
        #expect(notFound.status == 404)
        #expect(notFound.headers["Content-Type"] == HAPHTTPResponse.hapJSONContentType)
        #expect(String(decoding: notFound.body, as: UTF8.self) == #"{"status":-70409}"#)

        // Malformed request.
        let invalid = HAPCameraSnapshotResource.invalidRequestResponse
        #expect(invalid.status == 400)
        #expect(String(decoding: invalid.body, as: UTF8.self) == #"{"status":-70410}"#)

        // Snapshot capture failed.
        let failed = HAPCameraSnapshotResource.captureFailedResponse
        #expect(failed.status == 503)
        #expect(failed.headers["Content-Type"] == HAPHTTPResponse.hapJSONContentType)
        #expect(String(decoding: failed.body, as: UTF8.self) == #"{"status":-70403}"#)
        #expect(String(decoding: failed.serialized, as: UTF8.self).hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"))

        // Custom status mapping.
        let custom = HAPCameraSnapshotResource.errorResponse(.operationTimedOut, httpStatus: 504)
        #expect(custom.status == 504)
        #expect(String(decoding: custom.body, as: UTF8.self) == #"{"status":-70408}"#)
        #expect(HAPCameraSnapshotResource.errorResponse() == HAPCameraSnapshotResource.notFoundResponse)
    }
}
