import CoreMedia
import CryptoKit
import Foundation
import Testing
@testable import SwiftNVRKit

private final class UploadStub: URLProtocol {
    struct Upload { let method: String; let path: String; let userAgent: String; let body: Data }
    nonisolated(unsafe) private static var stored: [Upload] = []
    private static let lock = NSLock()
    static var uploads: [Upload] { lock.withLock { stored } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "upload.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer[0..<count])
            }
            stream.close()
        }
        let upload = Upload(method: request.httpMethod ?? "", path: request.url?.path ?? "", userAgent: request.value(forHTTPHeaderField: "User-Agent") ?? "", body: body)
        Self.lock.withLock { Self.stored.append(upload) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func frame(_ second: Int) -> EncodedVideoFrame {
    let key = second % 4 == 0
    let sets = [Data([0x67, 0x42, 0xC0, 0x1E, 0xD9]), Data([0x68, 0xCE, 0x38, 0x80])]
    return EncodedVideoFrame(
        nalUnits: key ? sets + [Data([0x65, 0x88, UInt8(second)])] : [Data([0x41, 0x9A, UInt8(second)])],
        timestamp: CMTime(value: CMTimeValue(second), timescale: 1),
        isKeyframe: key
    )
}

private func characteristic(_ type: String) -> HAPCharacteristic {
    HAPCharacteristic(iid: 1, type: type, perms: [.pairedRead, .pairedWrite], format: .tlv8)
}

@Suite("HKSV 17.99 recording", .serialized)
struct HKSV1799RecordingTests {
    private let cameraKey = Data((0..<32).map { UInt8($0) })

    private func write(_ handler: HKSV1799RecordingHandler, _ service: String, _ type: String, _ value: HAPCharacteristicValue) async -> HKSV1799WriteOutcome {
        await handler.handleWrite(serviceType: service, characteristic: characteristic(type), value: value, responseRequested: true)
    }

    private func open(_ sealed: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: sealed.prefix(16)),
            ciphertext: sealed.dropFirst(16).dropLast(16),
            tag: sealed.suffix(16)
        )
        return try AES.GCM.open(box, using: HKSVClipFormat.contentKey(cameraKey: cameraKey))
    }

    @Test("nonce signature is raw r || s over the nonce")
    func nonceSignature() throws {
        let material = try HKSVIngestKeyMaterial.generate()
        let nonce = Data(repeating: 9, count: 32)
        let signature = try material.signNonce(nonce)
        #expect(signature.count == 64)
        let publicKey = try P256.Signing.PublicKey(derRepresentation: material.publicKeySPKIDER)
        #expect(publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: nonce))
    }

    @Test("a hub Start and Stop upload a sealed clip of whole fragments")
    func clipUpload() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UploadStub.self]
        let store = InMemoryHKSVIngestCredentialsStore()
        let handler = HKSV1799RecordingHandler(
            cameraID: "clip-cam", credentials: store, sensorUUID: UUID(),
            uploadConfiguration: configuration
        )
        let point = HKSV1799CameraRecordingPublishingPoint(url: "http://upload.test/point/")
        #expect(await write(handler, "8000", "8016", .tlv8(point.encoded)).result.status == .success)
        #expect(await write(handler, "8050", "8051", .tlv8(HKSV1799CameraKey(key: cameraKey, keyNumber: 0x3a94c1f07be2).encoded)).result.status == .success)
        #expect(await handler.recordingSource() == nil)
        #expect(await write(handler, "204", "B0", .uint(1)).result.status == .success)

        for second in 0...12 { await handler.feedVideo(frame(second)) }
        let buffer = try #require(await handler.recordingSource())
        let fragments = await buffer.bufferedFragments
        #expect(fragments.count == 3)
        // The hub names fragments by their prft stamps, one fragment's duration apart.
        let stamps = fragments.compactMap(\.wallClock).map(HKSVBufferManager.unixTime(ntp:))
        #expect(abs((stamps[1] - stamps[0]) - 4) < 0.001 && abs((stamps[2] - stamps[1]) - 4) < 0.001)

        let start = HKSV1799BufferUploadCommand(sessionID: 99, command: .start, start: fragments[1].wallClock)
        let started = await write(handler, "8000", "8013", .tlv8(start.encoded))
        guard case .tlv8(let response)? = started.result.value else { Issue.record("no Clip ID"); return }
        #expect(try HKSV1799BufferUploadResponse(tlv: response).clipID == 1)
        let stopNTP = try #require(fragments[2].wallClock) + (4 << 32)
        _ = await write(handler, "8000", "8013", .tlv8(HKSV1799BufferUploadCommand(sessionID: 99, command: .stop, stop: stopNTP).encoded))
        for second in 13...16 { await handler.feedVideo(frame(second)) }

        for _ in 0..<100 where UploadStub.uploads.count < 6 { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(500))
        let uploads = UploadStub.uploads
        #expect(uploads.map(\.path) == [
            "index.m3u8", "high/index.m3u8", "high/high.init",
            "high/segment_1001.m4s", "high/segment_1002.m4s", "high/index.m3u8",
        ].map { "/point/session_1/" + $0 })
        #expect(uploads.allSatisfy { $0.method == "PUT" && $0.userAgent.hasPrefix("HKSV/3.0 ") })
        let multivariant = String(decoding: uploads[0].body, as: UTF8.self)
        #expect(multivariant.contains("URI=\"hksv3:3a94c1f07be24000.key\""))
        #expect(multivariant.contains("com.apple.encrypted-datetime.timestamp"))
        #expect(multivariant.contains("CODECS=\"avc1.42c01e"))
        #expect(String(decoding: uploads[5].body, as: UTF8.self).hasSuffix("segment_1002.m4s\n#EXT-X-ENDLIST\n"))
        #expect(try open(uploads[2].body).dropFirst(4).prefix(4) == Data("ftyp".utf8))
        let segment = try open(uploads[3].body)
        #expect(segment.dropFirst(4).prefix(4) == Data("prft".utf8))
        #expect(segment.dropFirst(36).prefix(4) == Data("moof".utf8))
        #expect(try await store.load(cameraID: "clip-cam")?.sessionNumber == 1)
    }

    @Test("parameter sets that are slices of a packet configure the recorder")
    func slicedParameterSets() async throws {
        let handler = HKSV1799RecordingHandler(cameraID: "slice-cam", credentials: InMemoryHKSVIngestCredentialsStore(), sensorUUID: UUID())
        let source = frame(0)
        let sliced = source.nalUnits.map { (Data([0xFF, 0xFF, 0xFF]) + $0).dropFirst(3) }
        await handler.feedVideo(EncodedVideoFrame(nalUnits: sliced, timestamp: source.timestamp, isKeyframe: true))
        let buffer = try #require(await handler.bufferManager)
        #expect(HKSVClipFormat.codecs(video: buffer.videoTrack, audio: nil) == "avc1.42c01e")
    }

    @Test("an empty write clears a credential")
    func emptyWritesClear() async throws {
        let store = InMemoryHKSVIngestCredentialsStore()
        let handler = HKSV1799RecordingHandler(cameraID: "empty-cam", credentials: store, sensorUUID: UUID())
        let point = HKSV1799CameraRecordingPublishingPoint(url: "https://upload.test/point/")
        _ = await write(handler, "8000", "8016", .tlv8(point.encoded))
        for (service, type) in [("8000", "8016"), ("8080", "8082"), ("8050", "8051")] {
            #expect(await write(handler, service, type, .tlv8(Data())).result.status == .success)
        }
        #expect(try await store.load(cameraID: "empty-cam")?.publishingPointURL == nil)
    }

    @Test("a Reoffer without options parses")
    func reofferWithoutOptions() throws {
        let tlv = TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: UUID())),
            TLV8.Item(type: 0x02, string: "v=0"),
        ]).encoded
        #expect(try HKSV1799WebRTCReofferRequest(tlv: tlv).options.sframeEnabled)
    }
}
