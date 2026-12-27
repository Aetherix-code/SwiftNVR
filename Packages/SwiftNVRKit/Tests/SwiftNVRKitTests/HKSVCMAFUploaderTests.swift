import Foundation
import Network
import Testing
@testable import SwiftNVRKit

// MARK: - Loopback HTTP server and helpers

private final class LoopbackHTTPOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<UInt16, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let pending { pending.resume(with: result) }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Tiny HTTP/1.1 listener for uploader tests. Reads one request per connection, records it and
/// answers with a configurable status and `Connection: close`.
private final class LoopbackHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.swiftnvr.loopback-http")
    private var recorded: [Request] = []
    private var responder: (@Sendable (Request) -> Int)?
    private var boundPort: UInt16 = 0

    func start(responder: @escaping @Sendable (Request) -> Int) async throws -> UInt16 {
        lock.withLock { self.responder = responder }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: parameters)
        listener = newListener
        let queue = self.queue
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = LoopbackHTTPOnce(continuation)
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let rawPort = newListener.port?.rawValue {
                        once.resume(.success(rawPort))
                    } else {
                        once.resume(.failure(HAPCMAFError.transportFailure("listener has no port")))
                    }
                case .failed(let error):
                    once.resume(.failure(error))
                case .cancelled:
                    once.resume(.failure(HAPCMAFError.transportFailure("listener cancelled")))
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                connection.start(queue: queue)
                self.receive(on: connection, buffer: Data())
            }
            newListener.start(queue: queue)
        }
        lock.withLock { boundPort = port }
        return port
    }

    func stop() {
        lock.lock()
        let current = listener
        listener = nil
        lock.unlock()
        current?.cancel()
    }

    func requests() -> [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let request = Self.parseRequest(from: accumulated) {
                let status = self.record(request)
                let responseText = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(responseText.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: accumulated)
            }
        }
    }

    private func record(_ request: Request) -> Int {
        lock.lock()
        recorded.append(request)
        let handler = responder
        lock.unlock()
        return handler?(request) ?? 201
    }

    private static func parseRequest(from data: Data) -> Request? {
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = data.range(of: terminator) else { return nil }
        let head = String(decoding: data[data.startIndex..<headerRange.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerRange.upperBound
        guard data.distance(from: data.startIndex, to: data.endIndex) - data.distance(from: data.startIndex, to: bodyStart) >= contentLength else {
            return nil
        }
        let bodyEnd = data.index(bodyStart, offsetBy: contentLength)
        return Request(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headers: headers,
            body: Data(data[bodyStart..<bodyEnd])
        )
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 201: return "Created"
        case 208: return "Already Reported"
        case 400: return "Bad Request"
        case 426: return "Upgrade Required"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

private func requireBase64(_ value: Any?) throws -> Data {
    let string = try #require(value as? String)
    return try #require(Data(base64Encoded: string))
}

private func requireJSONObject(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private let guideCameraKey = Data(repeating: 0xAA, count: 32)
private let guideKeyNumber: UInt64 = 0x3a94_c1f0_7be2
private let guideUserAgent = "HKSV/3.0 ExampleCam-1.2.0 (Example; Model One; 4.5.6)"

private func makeLoopbackUploader(
    port: UInt16,
    publishingPointSuffix: String = "/publish/point/",
    maximumRetries: Int = 1
) -> HAPCMAFUploader {
    let configuration = HAPCMAFUploadConfiguration(
        publishingPoint: URL(string: "http://127.0.0.1:\(port)\(publishingPointSuffix)")!,
        userAgent: guideUserAgent,
        maximumRetries: maximumRetries,
        retryDelay: .zero,
        allowsInsecureHTTP: true
    )
    return HAPCMAFUploader(configuration: configuration, session: URLSession(configuration: .ephemeral))
}

// MARK: - Tests

@Suite("HKSV CMAF ingest and uploader")
struct HKSVCMAFUploaderTests {
    // MARK: Content key

    @Test("content key derivation matches an independent HKDF-SHA256 vector")
    func contentKeyDerivation() throws {
        let key = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber)
        #expect(key.keyIdentifier == 0x3a94_c1f0_7be2_4000)
        #expect(key.keyIdentifierHex == "3a94c1f07be24000")
        #expect(key.keyURI == "hksv3:3a94c1f07be24000.key")
        #expect(HAPCMAFContentKey.derivationInfo == Data("HomeKit 1.0 CMAF Content".utf8))
        #expect(try key.deriveContentKey() == hexData("5f7040800063677dd5d75eaaa2293c1786bfde9395be296c593a400bb870bae9"))

        let fromCharacteristic = HAPCMAFContentKey(characteristic: HKSVCameraKey(key: guideCameraKey, keyNumber: guideKeyNumber))
        #expect(fromCharacteristic == key)

        // Key number zero still sets 0x4000 in the low 16 bits.
        let zeroKey = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: 0)
        #expect(zeroKey.keyIdentifier == 0x4000)
        #expect(zeroKey.keyURI == "hksv3:4000.key")

        // Full 48-bit key numbers occupy the upper bits.
        let large = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: 0x0000_FFFF_FFFF_FFFF)
        #expect(large.keyIdentifier == 0xFFFF_FFFF_FFFF_4000)

        #expect(throws: HAPCMAFError.invalidCameraKeyLength(16)) {
            _ = try HAPCMAFContentKey(cameraKey: Data(repeating: 0, count: 16), keyNumber: 1).deriveContentKey()
        }
    }

    // MARK: Sealing

    @Test("AES-256-GCM segment sealing matches an independent vector")
    func segmentSealing() throws {
        let contentKey = try HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber).deriveContentKey()
        let iv = Data((0..<16).map { UInt8($0) })
        let plaintext = Data("fragment-bytes".utf8)
        let sealed = try HAPCMAFSealer.seal(plaintext, contentKey: contentKey, iv: iv)
        #expect(hexString(sealed).lowercased()
            == "000102030405060708090a0b0c0d0e0f1ee4fb78dd6694249a80a1025d7725980ac2ea5aad2ec38471467ded8b05")
        // 16-byte IV prefix, ciphertext of equal length, 16-byte tag suffix.
        #expect(sealed.count == 16 + plaintext.count + 16)
        #expect(Data(sealed.prefix(16)) == iv)
        #expect(try HAPCMAFSealer.open(sealed, contentKey: contentKey) == plaintext)

        // Random IVs make each sealing unique and each opens.
        let first = try HAPCMAFSealer.seal(plaintext, contentKey: contentKey)
        let second = try HAPCMAFSealer.seal(plaintext, contentKey: contentKey)
        #expect(first != second)
        #expect(Data(first.prefix(16)) != Data(second.prefix(16)))
        #expect(try HAPCMAFSealer.open(first, contentKey: contentKey) == plaintext)
        #expect(try HAPCMAFSealer.open(second, contentKey: contentKey) == plaintext)

        // Wrong key, tampered ciphertext/tag, and truncated data fail.
        let wrongKey = try HAPCMAFContentKey(cameraKey: Data(repeating: 0xAB, count: 32), keyNumber: guideKeyNumber).deriveContentKey()
        #expect(throws: HAPCMAFError.decryptionFailed) { _ = try HAPCMAFSealer.open(sealed, contentKey: wrongKey) }
        var tampered = sealed
        tampered[20] ^= 0x01
        #expect(throws: HAPCMAFError.decryptionFailed) { _ = try HAPCMAFSealer.open(tampered, contentKey: contentKey) }
        var badTag = sealed
        badTag[badTag.count - 1] ^= 0x01
        #expect(throws: HAPCMAFError.decryptionFailed) { _ = try HAPCMAFSealer.open(badTag, contentKey: contentKey) }
        #expect(throws: HAPCMAFError.decryptionFailed) { _ = try HAPCMAFSealer.open(Data(repeating: 0, count: 31), contentKey: contentKey) }

        #expect(throws: HAPCMAFError.invalidIVLength(15)) {
            _ = try HAPCMAFSealer.seal(plaintext, contentKey: contentKey, iv: Data(repeating: 0, count: 15))
        }
        #expect(throws: HAPCMAFError.invalidCameraKeyLength(31)) {
            _ = try HAPCMAFSealer.seal(plaintext, contentKey: Data(repeating: 0, count: 31))
        }
    }

    @Test("sealed date line carries the ISO 8601 clip start encrypted under the content key")
    func sealedDateLine() throws {
        let start = Date(timeIntervalSince1970: 1_768_501_805.321)
        #expect(HAPCMAFTimestamp.iso8601Milliseconds(start) == "2026-01-15T18:30:05.321Z")
        #expect(HAPCMAFTimestamp.iso8601Milliseconds(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        #expect(HAPCMAFTimestamp.iso8601Milliseconds(Date(timeIntervalSince1970: 1_768_501_805.0)) == "2026-01-15T18:30:05.000Z")

        let cameraKey = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber)
        let contentKey = try cameraKey.deriveContentKey()
        let iv = Data((0..<16).map { UInt8($0) })
        let lineValue = try HAPCMAFSealer.sealedDateLine(start: start, contentKey: cameraKey, iv: iv)

        let jsonData = try #require(Data(base64Encoded: lineValue))
        let jsonString = String(decoding: jsonData, as: UTF8.self)
        // Field order per guide: method, iv, ciphertext, tag, kid.
        #expect(jsonString.hasPrefix("{\"method\":\"AES-256-GCM\",\"iv\":\""))
        #expect(jsonString.hasSuffix("\"kid\":\"3a94c1f07be24000\"}"))
        let object = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        #expect(object["method"] as? String == "AES-256-GCM")
        #expect(object["kid"] as? String == "3a94c1f07be24000")
        let ivString = try #require(object["iv"] as? String)
        #expect(ivString == iv.base64EncodedString())

        let ivData = try requireBase64(object["iv"])
        let ciphertext = try requireBase64(object["ciphertext"])
        let tag = try requireBase64(object["tag"])
        #expect(ivData == iv)
        #expect(tag.count == 16)
        let plaintext = try HAPCMAFSealer.open(ivData + ciphertext + tag, contentKey: contentKey)
        #expect(plaintext == Data("2026-01-15T18:30:05.321Z".utf8))

        // Without a fixed IV the sealed date still decrypts to the same timestamp.
        let randomLine = try HAPCMAFSealer.sealedDateLine(start: start, contentKey: contentKey, keyIdentifier: cameraKey.keyIdentifier)
        let randomLineData = try #require(Data(base64Encoded: randomLine))
        let randomObject = try requireJSONObject(randomLineData)
        let randomIV = try requireBase64(randomObject["iv"])
        let randomCiphertext = try requireBase64(randomObject["ciphertext"])
        let randomTag = try requireBase64(randomObject["tag"])
        let randomPlaintext = try HAPCMAFSealer.open(randomIV + randomCiphertext + randomTag, contentKey: contentKey)
        #expect(randomPlaintext == Data("2026-01-15T18:30:05.321Z".utf8))
    }

    // MARK: User-Agent

    @Test("User-Agent follows the HKSV/3.0 format with sanitized fields")
    func userAgent() {
        #expect(
            HAPCMAFUserAgent.make(software: "ExampleCam-1.2.0", vendor: "Example", model: "Model One", firmware: "4.5.6")
                == "HKSV/3.0 ExampleCam-1.2.0 (Example; Model One; 4.5.6)"
        )
        // Forbidden characters in the parenthesized fields become spaces; whitespace collapses.
        #expect(
            HAPCMAFUserAgent.make(software: "SwiftNVR", vendor: "Bad: Vendor; (x)", model: "Model;One", firmware: "1.0 (beta)")
                == "HKSV/3.0 SwiftNVR (Bad Vendor x; Model One; 1.0 beta)"
        )
        // Empty or whitespace-only fields become Unknown.
        #expect(HAPCMAFUserAgent.make(software: "", vendor: "", model: "  ", firmware: "\t") == "HKSV/3.0 Unknown (Unknown; Unknown; Unknown)")
        // Software keeps letters, digits, dashes, underscores and dots; other characters become dashes.
        #expect(
            HAPCMAFUserAgent.make(software: "My App/1.0_beta.2", vendor: "V", model: "M", firmware: "F")
                == "HKSV/3.0 My-App-1.0_beta.2 (V; M; F)"
        )
        // Non-ASCII characters are replaced and the result trimmed.
        #expect(
            HAPCMAFUserAgent.make(software: "Cam", vendor: "Café", model: "M", firmware: "F")
                == "HKSV/3.0 Cam (Caf; M; F)"
        )
    }

    // MARK: Playlists

    @Test("multivariant playlist lists session key, sealed date, sensor ID and levels")
    func multivariantPlaylist() throws {
        let start = Date(timeIntervalSince1970: 1_768_501_805.321)
        let sensorUUID = UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283")!
        let key = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber)

        // Cleartext playlist (no key, no date line, no sensor) has a fully deterministic shape.
        let clear = HAPCMAFMultivariantPlaylist(
            startDate: start,
            contentKey: nil,
            includeDateLine: false,
            levels: [
                HAPCMAFVideoLevel(trackName: "high", bandwidth: 1_800_000, averageBandwidth: 1_700_000, width: 1920, height: 1080, codecs: "hvc1.1.6.L120.b0"),
                HAPCMAFVideoLevel(trackName: "low", bandwidth: 190_000, averageBandwidth: 180_000, width: 640, height: 360, codecs: "hvc1.1.6.L63.b0"),
            ]
        )
        let expectedClear = """
        #EXTM3U
        #EXT-X-VERSION:11
        #EXT-X-INDEPENDENT-SEGMENTS

        #EXT-X-STREAM-INF:BANDWIDTH=1800000,AVERAGE-BANDWIDTH=1700000,RESOLUTION=1920x1080,CODECS="hvc1.1.6.L120.b0"
        high/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=190000,AVERAGE-BANDWIDTH=180000,RESOLUTION=640x360,CODECS="hvc1.1.6.L63.b0"
        low/index.m3u8

        """
        #expect(try HAPCMAFPlaylistBuilder.multivariantPlaylist(clear) == expectedClear)

        // Encrypted playlist with audio group and sensor ID, mirroring the guide's example.
        let encrypted = HAPCMAFMultivariantPlaylist(
            startDate: start,
            contentKey: key,
            sensorUUID: sensorUUID,
            levels: [
                HAPCMAFVideoLevel(trackName: "high", bandwidth: 1_824_000, averageBandwidth: 1_724_000, width: 1920, height: 1080, codecs: "hvc1.1.6.L120.b0", audioGroup: "aud"),
                HAPCMAFVideoLevel(trackName: "mid", bandwidth: 824_000, averageBandwidth: 792_000, width: 1280, height: 720, codecs: "hvc1.1.6.L93.b0", audioGroup: "aud"),
                HAPCMAFVideoLevel(trackName: "low", bandwidth: 214_000, averageBandwidth: 204_000, width: 640, height: 360, codecs: "hvc1.1.6.L63.b0", audioGroup: "aud"),
            ]
        )
        let text = try HAPCMAFPlaylistBuilder.multivariantPlaylist(encrypted)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines[0] == "#EXTM3U")
        #expect(lines[1] == "#EXT-X-VERSION:11")
        #expect(lines[2] == "#EXT-X-INDEPENDENT-SEGMENTS")
        #expect(lines[3] == "#EXT-X-SESSION-KEY:METHOD=AES-256-GCM,URI=\"hksv3:3a94c1f07be24000.key\"")
        #expect(lines[4].hasPrefix("#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.encrypted-datetime.timestamp\",VALUE=\""))
        #expect(lines[4].hasSuffix("\""))
        let sealedValue = String(lines[4].dropFirst("#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.encrypted-datetime.timestamp\",VALUE=\"".count).dropLast())
        let sealedJSON = try #require(Data(base64Encoded: sealedValue))
        let sealedObject = try #require(try JSONSerialization.jsonObject(with: sealedJSON) as? [String: Any])
        let sealedIVString = try #require(sealedObject["iv"] as? String)
        let sealedCiphertextString = try #require(sealedObject["ciphertext"] as? String)
        let sealedTagString = try #require(sealedObject["tag"] as? String)
        let sealedIV = try #require(Data(base64Encoded: sealedIVString))
        let sealedCiphertext = try #require(Data(base64Encoded: sealedCiphertextString))
        let sealedTag = try #require(Data(base64Encoded: sealedTagString))
        let sealedPlaintext = try HAPCMAFSealer.open(sealedIV + sealedCiphertext + sealedTag, contentKey: try key.deriveContentKey())
        #expect(sealedPlaintext == Data("2026-01-15T18:30:05.321Z".utf8))
        #expect(lines[5] == "#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.homekit.sensor-id\",VALUE=\"A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283\"")
        #expect(lines[6].isEmpty)
        #expect(lines[7] == "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"Camera Audio\",DEFAULT=YES,CHANNELS=\"1\",URI=\"audio1/index.m3u8\"")
        #expect(lines[8] == "#EXT-X-STREAM-INF:BANDWIDTH=1824000,AVERAGE-BANDWIDTH=1724000,RESOLUTION=1920x1080,CODECS=\"hvc1.1.6.L120.b0,Opus\",AUDIO=\"aud\"")
        #expect(lines[9] == "high/index.m3u8")
        #expect(lines[10] == "#EXT-X-STREAM-INF:BANDWIDTH=824000,AVERAGE-BANDWIDTH=792000,RESOLUTION=1280x720,CODECS=\"hvc1.1.6.L93.b0\",AUDIO=\"aud\"")
        #expect(lines[11] == "mid/index.m3u8")
        #expect(lines[12] == "#EXT-X-STREAM-INF:BANDWIDTH=214000,AVERAGE-BANDWIDTH=204000,RESOLUTION=640x360,CODECS=\"hvc1.1.6.L63.b0\",AUDIO=\"aud\"")
        #expect(lines[13] == "low/index.m3u8")
        // Only the first stream line names Opus; all lines name the audio group.
        #expect(!lines[10].contains("Opus"))
        #expect(!lines[12].contains("Opus"))
    }

    @Test("media playlists match the guide for opening, closing, sealed and clear init segments")
    func mediaPlaylists() {
        let key = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber)
        let openingSealed = HAPCMAFMediaPlaylist(
            trackName: "high", targetDuration: 15, mediaSequence: 1001,
            contentKey: key, initializationSegmentIsSealed: true, segments: [], closing: false
        )
        #expect(HAPCMAFPlaylistBuilder.mediaPlaylist(openingSealed) == """
        #EXTM3U
        #EXT-X-VERSION:11
        #EXT-X-TARGETDURATION:15
        #EXT-X-MEDIA-SEQUENCE:1001
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-KEY:METHOD=AES-256-GCM,URI="hksv3:3a94c1f07be24000.key"
        #EXT-X-MAP:URI="high.init"

        """)

        let closing = HAPCMAFMediaPlaylist(
            trackName: "high", targetDuration: 15, mediaSequence: 1001,
            contentKey: key, initializationSegmentIsSealed: true,
            segments: [
                HAPCMAFMediaSegment(sequence: 1001, duration: 4.0, data: Data([1])),
                HAPCMAFMediaSegment(sequence: 1002, duration: 2.5, data: nil),
                HAPCMAFMediaSegment(sequence: 1003, duration: 4.0, data: Data([2])),
            ],
            closing: true
        )
        #expect(HAPCMAFPlaylistBuilder.mediaPlaylist(closing) == """
        #EXTM3U
        #EXT-X-VERSION:11
        #EXT-X-TARGETDURATION:15
        #EXT-X-MEDIA-SEQUENCE:1001
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-KEY:METHOD=AES-256-GCM,URI="hksv3:3a94c1f07be24000.key"
        #EXT-X-MAP:URI="high.init"
        #EXTINF:4.000000,
        segment_1001.m4s
        #EXTINF:2.500000,
        #EXT-X-GAP
        segment_1002.m4s
        #EXTINF:4.000000,
        segment_1003.m4s
        #EXT-X-ENDLIST

        """)

        // Clear initialization segment: the key line follows the map line.
        let clearInit = HAPCMAFMediaPlaylist(
            trackName: "audio1", targetDuration: 15, mediaSequence: 1001,
            contentKey: key, initializationSegmentIsSealed: false, segments: [], closing: false
        )
        #expect(HAPCMAFPlaylistBuilder.mediaPlaylist(clearInit) == """
        #EXTM3U
        #EXT-X-VERSION:11
        #EXT-X-TARGETDURATION:15
        #EXT-X-MEDIA-SEQUENCE:1001
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MAP:URI="audio1.init"
        #EXT-X-KEY:METHOD=AES-256-GCM,URI="hksv3:3a94c1f07be24000.key"

        """)

        // Unencrypted playlist omits the key line entirely.
        let clear = HAPCMAFMediaPlaylist(
            trackName: "low", targetDuration: 5, mediaSequence: 7, contentKey: nil,
            initializationSegmentIsSealed: false, segments: [], closing: false
        )
        #expect(HAPCMAFPlaylistBuilder.mediaPlaylist(clear) == """
        #EXTM3U
        #EXT-X-VERSION:11
        #EXT-X-TARGETDURATION:5
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MAP:URI="low.init"

        """)
    }

    // MARK: Object paths and session counter

    @Test("object paths and content types follow the session_<N> layout")
    func objectLayout() {
        #expect(HAPCMAFObjectKind.multivariantPlaylist.relativePath(sessionFolder: 1) == "session_1/index.m3u8")
        #expect(HAPCMAFObjectKind.mediaPlaylist(track: "high").relativePath(sessionFolder: 12) == "session_12/high/index.m3u8")
        #expect(HAPCMAFObjectKind.initializationSegment(track: "audio1").relativePath(sessionFolder: 12) == "session_12/audio1/audio1.init")
        #expect(HAPCMAFObjectKind.mediaSegment(track: "mid", sequence: 1003).relativePath(sessionFolder: 12) == "session_12/mid/segment_1003.m4s")

        #expect(HAPCMAFObjectKind.multivariantPlaylist.contentType == "application/vnd.apple.mpegurl")
        #expect(HAPCMAFObjectKind.mediaPlaylist(track: "high").contentType == "application/vnd.apple.mpegurl")
        #expect(HAPCMAFObjectKind.initializationSegment(track: "high").contentType == "video/mp4")
        #expect(HAPCMAFObjectKind.mediaSegment(track: "high", sequence: 1).contentType == "video/iso.segment")
    }

    @Test("session counter climbs and persists through UserDefaults")
    func sessionCounter() async throws {
        let memory = HAPCMAFSessionCounter(startingAt: 0)
        let first = memory.next()
        let second = memory.next()
        let third = memory.next()
        #expect([first, second, third] == [1, 2, 3])
        #expect(memory.current() == 3)

        let resumed = HAPCMAFSessionCounter(startingAt: 41)
        #expect(resumed.next() == 42)

        let suiteName = "HKSVCMAFUploaderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let persistent1 = HAPCMAFSessionCounter(defaults: defaults, key: "session")
        #expect(persistent1.next() == 1)
        #expect(persistent1.next() == 2)
        // A new instance (for example after a credential renewal or relaunch) continues climbing.
        let persistent2 = HAPCMAFSessionCounter(defaults: defaults, key: "session")
        #expect(persistent2.current() == 2)
        #expect(persistent2.next() == 3)
        #expect(defaults.object(forKey: "session") as? NSNumber == NSNumber(value: 3))
    }

    // MARK: Loopback uploads

    @Test("uploader PUTs every object kind with required headers to the publishing point")
    func loopbackObjectUploads() async throws {
        let server = LoopbackHTTPServer()
        let port = try await server.start { _ in 201 }
        defer { server.stop() }
        let uploader = makeLoopbackUploader(port: port)

        #expect(try await uploader.upload(kind: .multivariantPlaylist, sessionFolder: 7, data: Data("mv".utf8)) == 201)
        #expect(try await uploader.upload(kind: .mediaPlaylist(track: "high"), sessionFolder: 7, data: Data("mp".utf8)) == 201)
        #expect(try await uploader.upload(kind: .initializationSegment(track: "high"), sessionFolder: 7, data: Data("init".utf8)) == 201)
        #expect(try await uploader.upload(kind: .mediaSegment(track: "audio1", sequence: 1005), sessionFolder: 7, data: Data("seg".utf8)) == 201)

        let requests = server.requests()
        #expect(requests.count == 4)
        let expectations: [(path: String, contentType: String, body: Data)] = [
            ("/publish/point/session_7/index.m3u8", "application/vnd.apple.mpegurl", Data("mv".utf8)),
            ("/publish/point/session_7/high/index.m3u8", "application/vnd.apple.mpegurl", Data("mp".utf8)),
            ("/publish/point/session_7/high/high.init", "video/mp4", Data("init".utf8)),
            ("/publish/point/session_7/audio1/segment_1005.m4s", "video/iso.segment", Data("seg".utf8)),
        ]
        for (index, expected) in expectations.enumerated() {
            let request = requests[index]
            #expect(request.method == "PUT")
            #expect(request.path == expected.path)
            #expect(request.headers["user-agent"] == guideUserAgent)
            #expect(request.headers["content-type"] == expected.contentType)
            #expect(request.body == expected.body)
            #expect(Int(request.headers["content-length"] ?? "") == expected.body.count)
        }

        // A publishing point without a trailing slash still resolves under the same prefix.
        let trimmedUploader = makeLoopbackUploader(port: port, publishingPointSuffix: "/publish/point")
        let trimmedURL = try trimmedUploader.resolveURL(relativePath: "session_1/index.m3u8")
        #expect(trimmedURL.absoluteString == "http://127.0.0.1:\(port)/publish/point/session_1/index.m3u8")
        #expect(try await trimmedUploader.upload(kind: .multivariantPlaylist, sessionFolder: 1, data: Data("x".utf8)) == 201)
        #expect(server.requests().last?.path == "/publish/point/session_1/index.m3u8")
    }

    @Test("uploader retries 503, accepts 208, and reports HTTP failures")
    func loopbackRetriesAndFailures() async throws {
        let server = LoopbackHTTPServer()
        let segmentAttempts = LockedCounter()
        let port = try await server.start { request in
            if request.path.hasSuffix("segment_1001.m4s") {
                return segmentAttempts.increment() == 1 ? 503 : 201
            }
            if request.path.hasSuffix("segment_1002.m4s") {
                return 208
            }
            if request.path.hasSuffix("segment_1003.m4s") {
                return 401
            }
            if request.path.hasSuffix("segment_1004.m4s") {
                return 413
            }
            if request.path.hasSuffix("segment_1005.m4s") {
                return 426
            }
            return 400
        }
        defer { server.stop() }
        let uploader = makeLoopbackUploader(port: port, maximumRetries: 1)

        let retriedStatus = try await uploader.upload(kind: .mediaSegment(track: "high", sequence: 1001), sessionFolder: 1, data: Data([1]))
        #expect(retriedStatus == 201)
        #expect(segmentAttempts.value == 2)

        let duplicateStatus = try await uploader.upload(kind: .mediaSegment(track: "high", sequence: 1002), sessionFolder: 1, data: Data([2]))
        #expect(duplicateStatus == 208)

        for (sequence, expectedStatus) in [(UInt64(1003), 401), (1004, 413), (1005, 426)] {
            do {
                _ = try await uploader.upload(
                    kind: .mediaSegment(track: "high", sequence: sequence),
                    sessionFolder: 1,
                    data: Data([UInt8(sequence % 256)])
                )
                Issue.record("expected httpFailure for status \(expectedStatus)")
            } catch let error as HAPCMAFError {
                #expect(error == .httpFailure(status: expectedStatus, path: "session_1/high/segment_\(sequence).m4s"))
            }
            // Non-503 failures are not retried.
            let attemptsForPath = server.requests().filter { $0.path.hasSuffix("segment_\(sequence).m4s") }.count
            #expect(attemptsForPath == 1)
        }

        // A persistent 503 surfaces after exhausting retries.
        let alwaysBusy = LoopbackHTTPServer()
        let busyPort = try await alwaysBusy.start { _ in 503 }
        defer { alwaysBusy.stop() }
        let busyUploader = makeLoopbackUploader(port: busyPort, maximumRetries: 1)
        do {
            _ = try await busyUploader.upload(kind: .multivariantPlaylist, sessionFolder: 1, data: Data("x".utf8))
            Issue.record("expected httpFailure(503)")
        } catch let error as HAPCMAFError {
            #expect(error == .httpFailure(status: 503, path: "session_1/index.m3u8"))
        }
        #expect(alwaysBusy.requests().count == 2)
    }

    @Test("uploader validates configuration and track names before any network request")
    func uploaderValidation() async throws {
        let session = URLSession(configuration: .ephemeral)
        let httpsPoint = URL(string: "https://publishing.example.com/v1/camera/abc/")!

        // User-Agent must carry the HKSV/3.0 prefix.
        let badAgent = HAPCMAFUploader(
            configuration: HAPCMAFUploadConfiguration(publishingPoint: httpsPoint, userAgent: "SwiftNVR/1.0"),
            session: session
        )
        await #expect(throws: HAPCMAFError.invalidUserAgent) {
            _ = try await badAgent.upload(kind: .multivariantPlaylist, sessionFolder: 1, data: Data())
        }

        // HTTPS is required unless explicitly relaxed for loopback tests.
        let insecure = HAPCMAFUploader(
            configuration: HAPCMAFUploadConfiguration(
                publishingPoint: URL(string: "http://127.0.0.1:9/publish/")!, userAgent: guideUserAgent
            ),
            session: session
        )
        await #expect(throws: HAPCMAFError.invalidConfiguration("publishing point must use HTTPS")) {
            _ = try await insecure.upload(kind: .multivariantPlaylist, sessionFolder: 1, data: Data())
        }

        // Track directories cannot escape the session folder.
        let valid = HAPCMAFUploader(
            configuration: HAPCMAFUploadConfiguration(
                publishingPoint: URL(string: "http://127.0.0.1:9/publish/")!,
                userAgent: guideUserAgent,
                allowsInsecureHTTP: true
            ),
            session: session
        )
        for badTrack in ["../evil", "a/b", "", ".", "..", "track name"] {
            await #expect(throws: HAPCMAFError.invalidTrackName(badTrack)) {
                _ = try await valid.upload(kind: .mediaSegment(track: badTrack, sequence: 1), sessionFolder: 1, data: Data())
            }
        }

        // URL resolution with and without trailing slash.
        let noSlash = HAPCMAFUploader(
            configuration: HAPCMAFUploadConfiguration(
                publishingPoint: URL(string: "https://example.com/publish")!, userAgent: guideUserAgent
            ),
            session: session
        )
        #expect(try noSlash.resolveURL(relativePath: "session_2/index.m3u8").absoluteString == "https://example.com/publish/session_2/index.m3u8")
    }

    @Test("clip upload sends playlists, sealed initialization and segments in order per track")
    func loopbackClipUpload() async throws {
        let server = LoopbackHTTPServer()
        let port = try await server.start { _ in 201 }
        defer { server.stop() }

        let configuration = HAPCMAFUploadConfiguration(
            publishingPoint: URL(string: "http://127.0.0.1:\(port)/publish/")!,
            userAgent: guideUserAgent,
            retryDelay: .zero,
            allowsInsecureHTTP: true
        )
        let uploader = HAPCMAFUploader(configuration: configuration, session: URLSession(configuration: .ephemeral))

        let cameraKey = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber)
        let contentKey = try cameraKey.deriveContentKey()
        let start = Date(timeIntervalSince1970: 1_768_501_805.321)
        let sensorUUID = UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283")!
        let multivariant = try HAPCMAFPlaylistBuilder.multivariantPlaylist(HAPCMAFMultivariantPlaylist(
            startDate: start,
            contentKey: cameraKey,
            sensorUUID: sensorUUID,
            levels: [
                HAPCMAFVideoLevel(trackName: "high", bandwidth: 1_824_000, averageBandwidth: 1_724_000, width: 1920, height: 1080, codecs: "hvc1.1.6.L120.b0", audioGroup: "aud"),
                HAPCMAFVideoLevel(trackName: "mid", bandwidth: 824_000, averageBandwidth: 792_000, width: 1280, height: 720, codecs: "hvc1.1.6.L93.b0", audioGroup: "aud"),
            ]
        ))

        let initSegments: [String: Data] = [
            "high": Data("ftyp+moov-high".utf8),
            "mid": Data("ftyp+moov-mid".utf8),
            "audio1": Data("ftyp+moov-audio1".utf8),
        ]
        let plaintextSegments: [String: [UInt64: Data]] = [
            "high": [1001: Data("high-1001".utf8), 1003: Data("high-1003".utf8)],
            "mid": [1001: Data("mid-1001".utf8), 1003: Data("mid-1003".utf8)],
            "audio1": [1001: Data("audio-1001".utf8), 1003: Data("audio-1003".utf8)],
        ]
        let tracks: [HAPCMAFTrack] = ["high", "mid", "audio1"].map { name in
            HAPCMAFTrack(
                name: name,
                kind: name == "audio1" ? .audio : .video,
                initializationSegment: initSegments[name]!,
                segments: [
                    HAPCMAFMediaSegment(sequence: 1001, duration: 4.0, data: plaintextSegments[name]![1001]!),
                    HAPCMAFMediaSegment(sequence: 1002, duration: 4.0, data: nil), // gap
                    HAPCMAFMediaSegment(sequence: 1003, duration: 4.0, data: plaintextSegments[name]![1003]!),
                ]
            )
        }
        let counter = HAPCMAFSessionCounter(startingAt: 0)
        let folder = counter.next()
        #expect(folder == 1)

        let clip = HAPCMAFClip(
            sessionFolder: folder,
            targetDuration: 15,
            mediaSequence: 1001,
            multivariantPlaylist: multivariant,
            sealInitializationSegments: true,
            tracks: tracks,
            contentKey: cameraKey
        )
        try await uploader.uploadClip(clip)

        let requests = server.requests()
        // 1 multivariant + 3 tracks * (opening playlist + init + 2 segments + closing playlist).
        #expect(requests.count == 1 + 3 * 5)
        #expect(requests[0].path == "/publish/session_1/index.m3u8")
        #expect(requests[0].method == "PUT")
        #expect(requests[0].headers["content-type"] == "application/vnd.apple.mpegurl")
        #expect(requests[0].body == Data(multivariant.utf8))

        for track in tracks {
            let prefix = "/publish/session_1/\(track.name)/"
            let trackRequests = requests.filter { $0.path.hasPrefix(prefix) }
            #expect(trackRequests.count == 5, "unexpected object count for track \(track.name)")

            // Opening media playlist.
            let opening = trackRequests[0]
            #expect(opening.path == "\(prefix)index.m3u8")
            #expect(opening.headers["content-type"] == "application/vnd.apple.mpegurl")
            #expect(opening.body == Data(HAPCMAFPlaylistBuilder.mediaPlaylist(HAPCMAFMediaPlaylist(
                trackName: track.name, targetDuration: 15, mediaSequence: 1001, contentKey: cameraKey,
                initializationSegmentIsSealed: true, segments: [], closing: false
            )).utf8))
            #expect(!String(decoding: opening.body, as: UTF8.self).contains("#EXTINF"))

            // Initialization segment: sealed, 16-byte IV prefix + tag suffix, opens to the original.
            let initRequest = trackRequests[1]
            #expect(initRequest.path == "\(prefix)\(track.name).init")
            #expect(initRequest.headers["content-type"] == "video/mp4")
            #expect(initRequest.body.count == 16 + initSegments[track.name]!.count + 16)
            #expect(try HAPCMAFSealer.open(initRequest.body, contentKey: contentKey) == initSegments[track.name]!)

            // Media segments: only non-gap entries (1001 and 1003) are uploaded.
            let segmentRequests = Array(trackRequests[2...3])
            #expect(segmentRequests.map(\.path) == ["\(prefix)segment_1001.m4s", "\(prefix)segment_1003.m4s"])
            for (offset, sequence) in [UInt64(1001), 1003].enumerated() {
                let request = segmentRequests[offset]
                #expect(request.headers["content-type"] == "video/iso.segment")
                let plaintext = plaintextSegments[track.name]![sequence]!
                #expect(request.body.count == 16 + plaintext.count + 16)
                #expect(try HAPCMAFSealer.open(request.body, contentKey: contentKey) == plaintext)
            }
            // Fresh IV for every sealed object.
            let ivs = Set([initRequest.body.prefix(16), segmentRequests[0].body.prefix(16), segmentRequests[1].body.prefix(16)].map { Data($0) })
            #expect(ivs.count == 3)

            // Closing media playlist lists every segment including the gap and ends with ENDLIST.
            let closing = trackRequests[4]
            #expect(closing.path == "\(prefix)index.m3u8")
            let closingText = String(decoding: closing.body, as: UTF8.self)
            #expect(closingText == HAPCMAFPlaylistBuilder.mediaPlaylist(HAPCMAFMediaPlaylist(
                trackName: track.name, targetDuration: 15, mediaSequence: 1001, contentKey: cameraKey,
                initializationSegmentIsSealed: true, segments: track.segments, closing: true
            )))
            #expect(closingText.contains("#EXT-X-GAP\nsegment_1002.m4s"))
            #expect(closingText.hasSuffix("#EXT-X-ENDLIST\n"))
        }

        // Every upload carries the required headers.
        for request in requests {
            #expect(request.method == "PUT")
            #expect(request.headers["user-agent"] == guideUserAgent)
        }
    }

    @Test("clip upload with clear initialization segments orders the map before the key line")
    func loopbackClearInitializationClip() async throws {
        let server = LoopbackHTTPServer()
        let port = try await server.start { _ in 201 }
        defer { server.stop() }
        let configuration = HAPCMAFUploadConfiguration(
            publishingPoint: URL(string: "http://127.0.0.1:\(port)/publish/")!,
            userAgent: guideUserAgent,
            retryDelay: .zero,
            allowsInsecureHTTP: true
        )
        let uploader = HAPCMAFUploader(configuration: configuration, session: URLSession(configuration: .ephemeral))
        let cameraKey = HAPCMAFContentKey(cameraKey: guideCameraKey, keyNumber: guideKeyNumber)
        let initSegment = Data("clear-init".utf8)
        let clip = HAPCMAFClip(
            sessionFolder: 3,
            multivariantPlaylist: "#EXTM3U\n",
            sealInitializationSegments: false,
            tracks: [
                HAPCMAFTrack(name: "high", kind: .video, initializationSegment: initSegment, segments: []),
            ],
            contentKey: cameraKey
        )
        try await uploader.uploadClip(clip)
        let requests = server.requests()
        #expect(requests.count == 4) // multivariant, opening playlist, init, closing playlist
        #expect(requests[2].path == "/publish/session_3/high/high.init")
        #expect(requests[2].body == initSegment) // sent in the clear
        let closingText = String(decoding: requests[3].body, as: UTF8.self)
        let mapRange = try #require(closingText.range(of: "#EXT-X-MAP:URI=\"high.init\""))
        let keyRange = try #require(closingText.range(of: "#EXT-X-KEY:METHOD=AES-256-GCM,URI=\"hksv3:3a94c1f07be24000.key\""))
        #expect(mapRange.lowerBound < keyRange.lowerBound)
        #expect(closingText.hasSuffix("#EXT-X-ENDLIST\n"))
    }
}
