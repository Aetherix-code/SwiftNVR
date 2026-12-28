import CoreMedia
import CoreText
import CoreVideo
import CryptoKit
import Foundation
import Network
import Testing
import VideoToolbox
@testable import SwiftNVRKit

// MARK: - H.264 test encoder (VideoToolbox)

/// Produces a real H.264 elementary stream with VideoToolbox so capture tests need no fixtures.
final class H264TestEncoder: @unchecked Sendable {
    struct Stream {
        let sps: Data
        let pps: Data
        /// NAL units per frame (video slices only).
        let accessUnits: [[Data]]
    }

    private let lock = NSLock()
    private var encoded: [CMSampleBuffer] = []

    static func makeStream(width: Int = 640, height: Int = 360, frameCount: Int = 4, drawText: Bool = false) throws -> Stream {
        try H264TestEncoder().encode(width: width, height: height, frameCount: frameCount, drawText: drawText)
    }

    private func encode(width: Int, height: Int, frameCount: Int, drawText: Bool) throws -> Stream {
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw NSError(domain: "H264TestEncoder", code: Int(createStatus), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed"])
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // Periodic IDR keyframes, like a real camera stream, so recordings can rotate cleanly.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 5))
        VTCompressionSessionPrepareToEncodeFrames(session)

        for frameIndex in 0..<frameCount {
            let pixelBuffer = try Self.makePixelBuffer(width: width, height: height, frameIndex: frameIndex, drawText: drawText)
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(frameIndex), timescale: 30),
                duration: CMTime(value: 1, timescale: 30),
                frameProperties: nil,
                infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer, let self else { return }
                self.lock.lock()
                self.encoded.append(sampleBuffer)
                self.lock.unlock()
            }
            guard status == noErr else {
                throw NSError(domain: "H264TestEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionEncodeFrame failed"])
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        var buffers: [CMSampleBuffer] = []
        for _ in 0..<100 {
            lock.lock()
            buffers = encoded
            lock.unlock()
            if buffers.count >= frameCount { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let first = buffers.first else {
            throw NSError(domain: "H264TestEncoder", code: -1, userInfo: [NSLocalizedDescriptionKey: "No frames were encoded"])
        }
        let (sps, pps, _) = Self.parse(first)
        guard let sps, let pps else {
            throw NSError(domain: "H264TestEncoder", code: -2, userInfo: [NSLocalizedDescriptionKey: "Encoded stream has no SPS/PPS"])
        }

        var accessUnits: [[Data]] = []
        for buffer in buffers {
            let (_, _, nals) = Self.parse(buffer)
            if !nals.isEmpty { accessUnits.append(nals) }
        }
        return Stream(sps: sps, pps: pps, accessUnits: accessUnits)
    }

    private static func makePixelBuffer(width: Int, height: Int, frameIndex: Int, drawText: Bool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw NSError(domain: "H264TestEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "CVPixelBufferCreate failed"])
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            throw NSError(domain: "H264TestEncoder", code: -3, userInfo: [NSLocalizedDescriptionKey: "CGContext failed"])
        }
        let shade = 0.12 + 0.18 * CGFloat(frameIndex % 4)
        context.setFillColor(CGColor(red: shade, green: 0.28, blue: 0.48, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.9, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 80 + 70 * (frameIndex % 4), y: 24, width: 170, height: 110))
        if drawText {
            context.setFillColor(CGColor(red: 0.93, green: 0.91, blue: 0.86, alpha: 1))
            context.fill(CGRect(x: 90, y: 200, width: 460, height: 130))
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 92, nil)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(red: 0.02, green: 0.02, blue: 0.02, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "EXIT 42", attributes: attributes))
            context.textPosition = CGPoint(x: 112, y: 228)
            CTLineDraw(line, context)
        }
        return buffer
    }

    /// Extracts parameter sets from the format description and AVCC NAL units from the data buffer.
    private static func parse(_ sampleBuffer: CMSampleBuffer) -> (sps: Data?, pps: Data?, nalUnits: [Data]) {
        var sps: Data?
        var pps: Data?
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard status == noErr, let pointer else { continue }
                let data = Data(bytes: pointer, count: size)
                if let first = data.first, first & 0x1F == 7 { sps = data }
                if let first = data.first, first & 0x1F == 8 { pps = data }
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return (sps, pps, []) }
        var lengthAtOffset = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard let dataPointer, totalLength > 0 else { return (sps, pps, []) }
        let bytes = UnsafeRawBufferPointer(start: dataPointer, count: totalLength)
        var nalUnits: [Data] = []
        var offset = 0
        while offset + 4 <= totalLength {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, offset + length <= totalLength else { break }
            nalUnits.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        return (sps, pps, nalUnits)
    }
}

// MARK: - RTP packetizer for tests

enum RTPTestPacketizer {
    static func packet(payload: Data, marker: Bool, timestamp: UInt32, sequence: UInt16, payloadType: UInt8 = 96, ssrc: UInt32 = 0x1234_5678) -> Data {
        var packet = Data()
        packet.append(0x80) // V=2, P=0, X=0, CC=0
        packet.append((marker ? 0x80 : 0x00) | (payloadType & 0x7F))
        packet.append(UInt8(sequence >> 8))
        packet.append(UInt8(sequence & 0xFF))
        packet.append(UInt8((timestamp >> 24) & 0xFF))
        packet.append(UInt8((timestamp >> 16) & 0xFF))
        packet.append(UInt8((timestamp >> 8) & 0xFF))
        packet.append(UInt8(timestamp & 0xFF))
        packet.append(UInt8((ssrc >> 24) & 0xFF))
        packet.append(UInt8((ssrc >> 16) & 0xFF))
        packet.append(UInt8((ssrc >> 8) & 0xFF))
        packet.append(UInt8(ssrc & 0xFF))
        packet.append(payload)
        return packet
    }

    /// Packetizes one access unit. The RTP marker is set on the last packet of the last NAL.
    static func packets(for nalUnits: [Data], timestamp: UInt32, sequenceStart: inout UInt16) -> [Data] {
        var packets: [Data] = []
        for (index, nal) in nalUnits.enumerated() {
            let isLastNAL = index == nalUnits.count - 1
            let bytes = [UInt8](nal)
            if bytes.count <= 1200 {
                packets.append(packet(payload: nal, marker: isLastNAL, timestamp: timestamp, sequence: sequenceStart))
                sequenceStart &+= 1
                continue
            }
            // Fragment with FU-A (1000-byte payloads).
            let header = bytes[0]
            let indicator = (header & 0xE0) | 28
            let type = header & 0x1F
            var offset = 1
            while offset < bytes.count {
                let end = min(offset + 1000, bytes.count)
                let isStart = offset == 1
                let isEnd = end == bytes.count
                var fuHeader = type
                if isStart { fuHeader |= 0x80 }
                if isEnd { fuHeader |= 0x40 }
                var payload = Data([indicator, fuHeader])
                payload.append(contentsOf: bytes[offset..<end])
                packets.append(packet(payload: payload, marker: isLastNAL && isEnd, timestamp: timestamp, sequence: sequenceStart))
                sequenceStart &+= 1
                offset = end
            }
        }
        return packets
    }
}

// MARK: - Mock RTSP camera (TCP interleaved RTP)

final class MockRTSPCamera: @unchecked Sendable {
    enum Auth: Sendable {
        case none
        case basic(username: String, password: String)
        case digest(username: String, password: String)
    }

    /// Optional audio track: SDP media lines, its control suffix (e.g. "trackID=1") and RTP
    /// packets sent on interleaved channel 2 after the video packets.
    struct Audio: Sendable {
        let sdpLines: [String]
        let control: String
        let rtpPackets: [Data]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.swiftnvr.tests.mockcamera")
    private let sps: Data
    private let pps: Data
    private let rtpPackets: [Data]
    private let auth: Auth
    private let audio: Audio?
    private let nonce = "3f8a1c2b9d4e5f60718293a4b5c6d7e8"
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    init(sps: Data, pps: Data, rtpPackets: [Data], auth: Auth = .none, audio: Audio? = nil) throws {
        self.sps = sps
        self.pps = pps
        self.rtpPackets = rtpPackets
        self.auth = auth
        self.audio = audio
        self.listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> Int {
        let once = PortContinuation()
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                once.resume(port: Int(self?.listener.port?.rawValue ?? 0))
            case .failed(let error):
                once.resume(throwing: error)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        return try await once.wait()
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = connections
        connections = []
        lock.unlock()
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete { return }
            var next = buffer
            if let data { next.append(data) }
            self.process(connection, buffer: next)
        }
    }

    private func process(_ connection: NWConnection, buffer: Data) {
        var rest = buffer
        while let range = rest.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: rest[rest.startIndex..<range.lowerBound], as: UTF8.self)
            rest = Data(rest[range.upperBound...])
            let lines = head.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { continue }
            let parts = requestLine.split(separator: " ")
            guard let method = parts.first.map(String.init) else { continue }
            let requestURL = parts.count > 1 ? String(parts[1]) : ""
            var cseq = "0"
            var authorization: String?
            for line in lines.dropFirst() {
                let lower = line.lowercased()
                if lower.hasPrefix("cseq:") {
                    cseq = line.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "0"
                } else if lower.hasPrefix("authorization:") {
                    authorization = line.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) }
                }
            }
            handle(method: method, url: requestURL, cseq: cseq, authorization: authorization, connection: connection)
        }
        receive(connection, buffer: rest)
    }

    private func respond(_ connection: NWConnection, status: String = "200 OK", cseq: String, headers: [String: String] = [:], body: Data = Data()) {
        var merged = headers
        if !body.isEmpty { merged["Content-Length"] = "\(body.count)" }
        var lines = ["RTSP/1.0 \(status)", "CSeq: \(cseq)"]
        for key in merged.keys.sorted() {
            lines.append("\(key): \(merged[key]!)")
        }
        lines.append("")
        lines.append("")
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    // MARK: Mock authentication

    private static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Parses `key=value, key="quoted value"` pairs from an Authorization header.
    private static func parseAuthParameters(_ text: String) -> [String: String] {
        var params: [String: String] = [:]
        for rawPart in text.split(separator: ",") {
            let part = rawPart.trimmingCharacters(in: .whitespaces)
            guard let equals = part.firstIndex(of: "=") else { continue }
            let key = part[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var value = part[part.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            params[key] = value
        }
        return params
    }

    private func isAuthorized(method: String, url: String, authorization: String?) -> Bool {
        switch auth {
        case .none:
            return true

        case .basic(let username, let password):
            let expected = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
            return authorization == expected

        case .digest(let username, let password):
            guard let authorization, authorization.lowercased().hasPrefix("digest ") else { return false }
            let params = Self.parseAuthParameters(String(authorization.dropFirst("digest ".count)))
            guard params["username"] == username,
                  params["uri"] == url,
                  params["nonce"] == nonce,
                  let response = params["response"] else { return false }
            let ha1 = Self.md5("\(username):MockCam:\(password)")
            let ha2 = Self.md5("\(method):\(url)")
            let expected: String
            if let qop = params["qop"] {
                expected = Self.md5("\(ha1):\(nonce):\(params["nc"] ?? ""):\(params["cnonce"] ?? ""):\(qop):\(ha2)")
            } else {
                expected = Self.md5("\(ha1):\(nonce):\(ha2)")
            }
            return response.lowercased() == expected
        }
    }

    private var challengeHeaders: [String: String] {
        switch auth {
        case .none:
            return [:]
        case .basic:
            return ["WWW-Authenticate": "Basic realm=\"MockCam\""]
        case .digest:
            return ["WWW-Authenticate": "Digest realm=\"MockCam\", nonce=\"\(nonce)\", qop=\"auth\", algorithm=MD5, opaque=\"mock\""]
        }
    }

    private func handle(method: String, url: String, cseq: String, authorization: String?, connection: NWConnection) {
        guard isAuthorized(method: method, url: url, authorization: authorization) else {
            respond(connection, status: "401 Unauthorized", cseq: cseq, headers: challengeHeaders)
            return
        }
        switch method {
        case "OPTIONS":
            respond(connection, cseq: cseq, headers: ["Public": "OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN"])
        case "DESCRIBE":
            var lines = [
                "v=0",
                "o=- 0 0 IN IP4 127.0.0.1",
                "s=Mock Camera",
                "t=0 0",
                "a=control:*",
                "m=video 0 RTP/AVP 96",
                "a=rtpmap:96 H264/90000",
                "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString())",
                "a=control:trackID=0",
            ]
            if let audio {
                lines += audio.sdpLines
            }
            lines.append("")
            let sdp = lines.joined(separator: "\r\n")
            respond(connection, cseq: cseq, headers: ["Content-Type": "application/sdp"], body: Data(sdp.utf8))
        case "SETUP":
            let isAudio = audio.map { url.contains($0.control) } ?? false
            respond(connection, cseq: cseq, headers: [
                "Transport": isAudio ? "RTP/AVP/TCP;unicast;interleaved=2-3" : "RTP/AVP/TCP;unicast;interleaved=0-1",
                "Session": "12345678;timeout=60",
            ])
        case "PLAY":
            respond(connection, cseq: cseq, headers: ["Session": "12345678", "Range": "npt=0.000-"])
            sendPackets(connection)
        default:
            respond(connection, cseq: cseq)
        }
    }

    private func sendPackets(_ connection: NWConnection) {
        var frames: [(channel: UInt8, packet: Data)] = rtpPackets.map { (0, $0) }
        if let audio {
            frames += audio.rtpPackets.map { (2, $0) }
        }
        for (index, entry) in frames.enumerated() {
            var frame = Data([0x24, entry.channel, UInt8((entry.packet.count >> 8) & 0xFF), UInt8(entry.packet.count & 0xFF)])
            frame.append(entry.packet)
            let isLast = index == frames.count - 1
            connection.send(content: frame, completion: .contentProcessed { _ in
                if isLast {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                    }
                }
            })
        }
    }
}

private final class PortContinuation: @unchecked Sendable {
    private var continuation: CheckedContinuation<Int, Error>?
    private let lock = NSLock()

    func resume(port: Int) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(returning: port)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let current = continuation
        continuation = nil
        lock.unlock()
        current?.resume(throwing: error)
    }

    func wait() async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }
    }
}

// MARK: - Tests

@Suite("Capture")
struct CaptureTests {
    @Test("RTSP URL parsing keeps credentials out of the request URL")
    func urlParsing() throws {
        let url = try RTSPURL("rtsp://admin:secret@192.168.1.42:554/h264Preview_01_sub")
        #expect(url.host == "192.168.1.42")
        #expect(url.port == 554)
        #expect(url.path == "/h264Preview_01_sub")
        #expect(url.baseURL == "rtsp://192.168.1.42/h264Preview_01_sub")
        #expect(url.authorization == "Basic " + Data("admin:secret".utf8).base64EncodedString())
        #expect(throws: (any Error).self) { try RTSPURL("http://example.com/stream") }
        #expect(throws: (any Error).self) { try RTSPURL("rtsp:///nohost") }

        // Percent-encoded credentials are decoded.
        let encoded = try RTSPURL("rtsp://admin:p%40ss%3A1@192.168.0.169:554/Streaming/Channels/101")
        #expect(encoded.username == "admin")
        #expect(encoded.password == "p@ss:1")
        #expect(encoded.host == "192.168.0.169")
        #expect(encoded.port == 554)
        #expect(encoded.path == "/Streaming/Channels/101")
        #expect(encoded.authorization == "Basic " + Data("admin:p@ss:1".utf8).base64EncodedString())

        // Raw special characters in the password are tolerated (credentials end at the last @).
        let lenient = try RTSPURL("rtsp://admin:p@ss:1@192.168.0.169/stream")
        #expect(lenient.username == "admin")
        #expect(lenient.password == "p@ss:1")
        #expect(lenient.host == "192.168.0.169")
    }

    private func makeRTPPackets(for stream: H264TestEncoder.Stream) -> [Data] {
        var sequence: UInt16 = 1
        var timestamp: UInt32 = 90000
        var packets: [Data] = []
        for (index, accessUnit) in stream.accessUnits.enumerated() {
            let nals = index == 0 ? [stream.sps, stream.pps] + accessUnit : accessUnit
            packets += RTPTestPacketizer.packets(for: nals, timestamp: timestamp, sequenceStart: &sequence)
            timestamp += 3000
        }
        return packets
    }

    @Test("brand presets build encoded main and detection RTSP URLs")
    func brandPresets() throws {
        let reolink = try #require(CameraBrandPreset.preset(id: "reolink"))
        let main = reolink.rtspURL(host: "192.168.0.169", username: "admin", password: "p@ss:word/1")
        #expect(main == "rtsp://admin:p%40ss%3Aword%2F1@192.168.0.169/Preview_01_main")
        let sub = reolink.rtspURL(host: "192.168.0.169", username: "admin", password: "p@ss:word/1", useSubstream: true)
        #expect(sub == "rtsp://admin:p%40ss%3Aword%2F1@192.168.0.169/Preview_01_sub")
        let parsed = try RTSPURL(main)
        #expect(parsed.username == "admin")
        #expect(parsed.password == "p@ss:word/1")

        let hik = try #require(CameraBrandPreset.preset(id: "hikvision"))
        #expect(hik.rtspURL(host: "10.0.0.5", username: "admin", password: "pw", port: 8554) == "rtsp://admin:pw@10.0.0.5:8554/Streaming/Channels/101")
        #expect(hik.rtspURL(host: "10.0.0.5", username: "admin", password: "", useSubstream: true) == "rtsp://admin@10.0.0.5/Streaming/Channels/102")

        let dahua = try #require(CameraBrandPreset.preset(id: "dahua"))
        #expect(dahua.rtspURL(host: "cam.local", username: "", password: "") == "rtsp://cam.local/cam/realmonitor?channel=1&subtype=0")

        #expect(CameraBrandPreset.cleanedHost("rtsp://admin:pw@192.168.1.50:554/stream") == "192.168.1.50")
        #expect(CameraBrandPreset.guessBrand(from: "Reolink RLC-810A")?.id == "reolink")
        #expect(CameraBrandPreset.guessBrand(from: "CX810")?.id == "reolink")
        #expect(CameraBrandPreset.guessBrand(from: "P334")?.id == "reolink")
        #expect(CameraBrandPreset.guessBrand(from: "E1Zoom")?.id == "reolink")
        #expect(CameraBrandPreset.guessBrand(from: "C222")?.id == "tapo")
        #expect(CameraBrandPreset.guessBrand(from: "C320WS")?.id == "tapo")
        #expect(CameraBrandPreset.guessBrand(from: "HIKVISION DS-2CD")?.id == "hikvision")
        #expect(CameraBrandPreset.guessBrand(from: "IPC-HDW2431T")?.id == "dahua")
        #expect(CameraBrandPreset.guessBrand(from: "Some Camera") == nil)
    }

    @Test("Digest authorization matches the RFC 2617 example")
    func digestAuthVector() throws {
        let challenge = try #require(RTSPAuth.parseDigestChallenge(
            "Digest realm=\"testrealm@host.com\", qop=\"auth,auth-int\", nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""
        ))
        #expect(challenge.realm == "testrealm@host.com")
        #expect(challenge.nonce == "dcd98b7102dd2f0e8b11d0f600bfb0c093")
        #expect(challenge.qop == "auth,auth-int")
        #expect(challenge.algorithm == "MD5")
        #expect(challenge.opaque == "5ccc069c403ebaf9f0171e9517f40e41")

        let header = try #require(RTSPAuth.digestAuthorization(
            challenge: challenge,
            username: "Mufasa",
            password: "Circle Of Life",
            method: "GET",
            uri: "/dir/index.html",
            nonceCount: 1,
            cnonce: "0a4f113b"
        ))
        #expect(header.hasPrefix("Digest "))
        #expect(header.contains("response=\"6629fae49393a05397450978507c4ef1\""))
        #expect(header.contains("qop=auth"))
        #expect(header.contains("nc=00000001"))
        #expect(header.contains("cnonce=\"0a4f113b\""))
        #expect(header.contains("opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""))
        // The optional algorithm parameter is omitted: some cameras reject `algorithm=MD5`.
        #expect(!header.lowercased().contains("algorithm="))

        // Without qop the legacy RFC 2069 formula is used.
        func md5(_ text: String) -> String {
            Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let legacy = try #require(RTSPAuth.parseDigestChallenge("Digest realm=\"r\", nonce=\"n\", algorithm=MD5"))
        let legacyHeader = try #require(RTSPAuth.digestAuthorization(
            challenge: legacy, username: "u", password: "p", method: "OPTIONS", uri: "rtsp://h/x", nonceCount: 1, cnonce: "c"
        ))
        let expected = md5("\(md5("u:r:p")):n:\(md5("OPTIONS:rtsp://h/x"))")
        #expect(legacyHeader.contains("response=\"\(expected)\""))
        #expect(!legacyHeader.contains("qop="))

        #expect(RTSPAuth.parseDigestChallenge("Basic realm=\"MockCam\"") == nil)
        #expect(RTSPAuth.parseDigestChallenge("Digest realm=\"r\"") == nil)
    }

    @Test("RTSP client authenticates with Basic and Digest challenges")
    func rtspAuthentication() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 2)
        let packets = makeRTPPackets(for: stream)
        let password = "p@ss:word"

        for auth in [
            MockRTSPCamera.Auth.basic(username: "admin", password: password),
            .digest(username: "admin", password: password),
        ] {
            let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: packets, auth: auth)
            let port = try await camera.start()
            defer { camera.stop() }

            let client = RTSPClient(url: try RTSPURL("rtsp://admin:p%40ss%3Aword@127.0.0.1:\(port)/cam"))
            defer { client.stop() }
            let info = try await client.start()
            #expect(info.payloadType == 96)
            #expect(info.control == "trackID=0")
            let packet = try await client.nextPacket()
            #expect(packet != nil)
        }
    }

    @Test("wrong credentials surface a helpful 401 error")
    func rtspWrongCredentials() async throws {
        let camera = try MockRTSPCamera(
            sps: Data([0x67]), pps: Data([0x68]), rtpPackets: [],
            auth: .digest(username: "admin", password: "right-password")
        )
        let port = try await camera.start()
        defer { camera.stop() }

        let client = RTSPClient(url: try RTSPURL("rtsp://admin:wrong-password@127.0.0.1:\(port)/cam"))
        defer { client.stop() }
        do {
            _ = try await client.start()
            Issue.record("Expected RTSPClient.start() to throw for wrong credentials")
        } catch let error as CaptureError {
            guard case .rtspError(let method, let status) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(status == 401)
            #expect(!method.isEmpty)
            #expect(error.localizedDescription.contains("username and password"))
        }
    }

    @Test("RTSP receive buffer compacts consumed prefix storage")
    func rtspBufferCompaction() {
        var buffer = Data()
        let chunk = Data(repeating: 0x5A, count: 64 * 1024)
        for _ in 0..<20 {
            buffer.append(chunk)
            RTSPClient.consume(chunk.count, from: &buffer)
        }
        #expect(buffer.isEmpty)
        #expect(buffer.startIndex == 0)

        // A partially consumed buffer keeps its remaining bytes when compacted.
        buffer = Data(repeating: 9, count: RTSPClient.bufferCompactionThreshold) + Data([1, 2, 3]) + Data([7, 8])
        RTSPClient.consume(RTSPClient.bufferCompactionThreshold, from: &buffer)
        #expect(buffer.count == 5)
        #expect(buffer.startIndex == 0)
        #expect(Array(buffer) == [1, 2, 3, 7, 8])
    }

    @Test("SDP parser extracts the H.264 track, control URL and parameter sets")
    func sdpParsing() throws {
        let sps = Data([0x67, 0x42, 0x00, 0x1F])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let sdp = [
            "v=0",
            "o=- 0 0 IN IP4 192.168.1.42",
            "s=Media Server",
            "t=0 0",
            "m=audio 0 RTP/AVP 97",
            "a=rtpmap:97 MPEG4-GENERIC/16000",
            "a=control:trackID=1",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString()); profile-level-id=42001F",
            "a=framesize:96 640-360",
            "a=control:trackID=0",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        #expect(info.payloadType == 96)
        #expect(info.clockRate == 90000)
        #expect(info.control == "trackID=0")
        #expect(info.width == 640)
        #expect(info.height == 360)
        #expect(info.sps == [sps])
        #expect(info.pps == [pps])
        #expect(info.audio?.payloadType == 97)
        #expect(info.audio?.clockRate == 16000)
        #expect(info.audio?.control == "trackID=1")

        let audioOnly = "v=0\r\nm=audio 0 RTP/AVP 97\r\na=rtpmap:97 MPEG4-GENERIC/16000\r\n"
        #expect(SDPParser.parse(audioOnly) == nil)
    }

    @Test("SDP parser extracts AAC-hbr audio config, channels and control URL")
    func sdpAudioParsing() throws {
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=control:track1",
            "m=audio 0 RTP/AVP 97",
            "a=rtpmap:97 MPEG4-GENERIC/16000",
            "a=fmtp:97 streamtype=5;profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;indexdeltalength=3;config=1408",
            "a=control:track2",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        let audio = try #require(info.audio)
        #expect(audio.control == "track2")
        #expect(audio.payloadType == 97)
        #expect(audio.clockRate == 16000)
        #expect(audio.channels == 1)
        #expect(audio.config == Data([0x14, 0x08]))
        #expect(audio.sizeLength == 13)
        #expect(audio.indexLength == 3)
        #expect(audio.indexDeltaLength == 3)
        #expect(AACDecoder(sampleRate: 16000, channels: 1, config: audio.config) != nil)
    }

    @Test("SDP parser recognizes G.711 PCMA audio tracks (TP-Link/Tapo)")
    func parsesPCMAAudio() throws {
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=control:track1",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=Z2QAMqzSAKAC1oQAAA+kAAG18hA=,aOqPLA==",
            "m=audio 0 RTP/AVP 8",
            "a=control:track2",
            "a=rtpmap:8 PCMA/8000"
        ].joined(separator: "\r\n")
        let info = try #require(SDPParser.parse(sdp))
        #expect(info.payloadType == 96)
        #expect(info.control == "track1")
        let audio = try #require(info.audio)
        #expect(audio.codec == .pcma)
        #expect(audio.payloadType == 8)
        #expect(audio.clockRate == 8000)
        #expect(audio.channels == 1)
        #expect(audio.control == "track2")
    }

    @Test("G.711 RTP depacketizer and decoder handle PCMA and PCMU")
    func g711Audio() throws {
        let payload = Data([0xD5, 0x55, 0xD5, 0xFF])
        let packet = RTPTestPacketizer.packet(payload: payload, marker: true, timestamp: 16000, sequence: 1, payloadType: 8)
        var depacketizer = G711Depacketizer(payloadType: 8, codec: .pcma)
        let pushedOptional = depacketizer.push(packet)
        let pushed = try #require(pushedOptional)
        #expect(pushed.payload == payload)
        #expect(pushed.timestamp == 16000)

        let decoder = G711Decoder(codec: .pcma, sampleRate: 8000, channels: 1)
        let chunk = try #require(decoder.decode(pushed.payload))
        #expect(chunk.sampleRate == 16000)
        #expect(chunk.frameCount == 8)
        #expect(chunk.channels[0].count == 8 * MemoryLayout<Float>.size)
        let floats = chunk.channels[0].withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        #expect(floats[0] > 0)
        #expect(floats[2] < 0)
        #expect(G711Decoder.linearSample(for: 0xFF, codec: .pcmu) == 0)

        var wrongType = G711Depacketizer(payloadType: 0, codec: .pcma)
        #expect(wrongType.push(packet) == nil)
    }

    @Test("AAC depacketizer splits RFC 3640 AAC-hbr access units")
    func aacDepacketization() throws {
        let first = Data([0x11, 0x22, 0x33])
        let second = Data([0x44, 0x55])
        // AU-headers-length = 32 bits (two 16-bit AU headers: 13-bit size + 3-bit index 0).
        var payload = Data([0x00, 0x20])
        let size1 = UInt16(first.count) << 3
        let size2 = UInt16(second.count) << 3
        payload.append(UInt8(size1 >> 8)); payload.append(UInt8(size1 & 0xFF))
        payload.append(UInt8(size2 >> 8)); payload.append(UInt8(size2 & 0xFF))
        payload.append(first)
        payload.append(second)

        let packet = RTPTestPacketizer.packet(payload: payload, marker: true, timestamp: 48000, sequence: 1, payloadType: 97)
        var depacketizer = AACDepacketizer(payloadType: 97)
        let pushed = depacketizer.push(packet)
        let result = try #require(pushed)
        #expect(result.frames == [first, second])
        #expect(result.timestamp == 48000)

        // Wrong payload type / truncated packets are ignored.
        var otherType = AACDepacketizer(payloadType: 96)
        #expect(otherType.push(packet) == nil)
        #expect(depacketizer.push(Data([0x80, 0x60, 0x00, 0x01])) == nil)
    }

    @Test("depacketizer reassembles STAP-A, single NAL and FU-A packets")
    func depacketization() throws {
        let sps = Data([0x67, 0x42, 0x00, 0x1F, 0xAA, 0xBB])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        var large = Data([0x65])
        large.append(Data(repeating: 0x5A, count: 3000))
        let small = Data([0x41, 0x9A, 0x01, 0x02])

        var sequence: UInt16 = 1
        var depacketizer = H264Depacketizer()

        // STAP-A carrying SPS + PPS.
        var stapPayload = Data([24])
        for nal in [sps, pps] {
            let length = UInt16(nal.count)
            stapPayload.append(UInt8(length >> 8))
            stapPayload.append(UInt8(length & 0xFF))
            stapPayload.append(nal)
        }
        let stapPacket = RTPTestPacketizer.packet(payload: stapPayload, marker: false, timestamp: 100, sequence: sequence)
        sequence &+= 1
        let stapOptional = depacketizer.push(stapPacket)
        let stapResult = try #require(stapOptional)
        #expect(stapResult.nalUnits == [sps, pps])
        #expect(!stapResult.endOfAccessUnit)

        // FU-A for the large NAL, then a single-NAL packet for the small one; marker on the last packet.
        let packets = RTPTestPacketizer.packets(for: [large, small], timestamp: 100, sequenceStart: &sequence)
        var output: [Data] = []
        var lastTimestamp: UInt32 = 0
        var sawEnd = false
        for packet in packets {
            guard let result = depacketizer.push(packet) else { continue }
            output += result.nalUnits
            lastTimestamp = result.timestamp
            if result.endOfAccessUnit { sawEnd = true }
        }
        #expect(output == [large, small])
        #expect(sawEnd)
        #expect(lastTimestamp == 100)
        #expect(depacketizer.push(Data([0x00, 0x01, 0x02])) == nil) // not RTP
    }

    @Test("VideoToolbox decoder turns an encoded H.264 stream into pixel buffers")
    func videoToolboxRoundTrip() throws {
        let stream = try H264TestEncoder.makeStream()
        #expect(stream.accessUnits.count == 4)

        let decoder = H264Decoder()
        // Parameter sets from the SDP configure the decoder and produce no frame.
        #expect(try decoder.decode(accessUnit: [stream.sps, stream.pps]).isEmpty)
        #expect(decoder.dimensions?.width == 640)
        #expect(decoder.dimensions?.height == 360)

        var frames: [CVPixelBuffer] = []
        for accessUnit in stream.accessUnits {
            frames += try decoder.decode(accessUnit: accessUnit)
        }
        #expect(frames.count == stream.accessUnits.count)
        let first = try #require(frames.first)
        #expect(CVPixelBufferGetWidth(first) == 640)
        #expect(CVPixelBufferGetHeight(first) == 360)
        #expect(CVPixelBufferGetPixelFormatType(first) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }

    @Test("mock RTSP camera → TCP-interleaved RTP → H.264 decode, end to end")
    func rtspEndToEnd() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 3)

        var sequence: UInt16 = 1
        var timestamp: UInt32 = 90000
        var rtpPackets: [Data] = []
        for (index, accessUnit) in stream.accessUnits.enumerated() {
            // Repeat SPS/PPS in-band on the first access unit; later units carry slices only.
            let nals = index == 0 ? [stream.sps, stream.pps] + accessUnit : accessUnit
            rtpPackets += RTPTestPacketizer.packets(for: nals, timestamp: timestamp, sequenceStart: &sequence)
            timestamp += 3000
        }

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: rtpPackets)
        let port = try await camera.start()
        defer { camera.stop() }

        let client = RTSPClient(url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"))
        defer { client.stop() }
        let info = try await client.start()
        #expect(info.payloadType == 96)
        #expect(info.control == "trackID=0")
        #expect(info.sps == [stream.sps])
        #expect(info.pps == [stream.pps])

        let decoder = H264Decoder()
        var depacketizer = H264Depacketizer()
        var accessUnit: [Data] = []
        var frames = 0
        var accessUnitsSeen = 0

        while let packet = try await client.nextPacket() {
            guard let result = depacketizer.push(packet) else { continue }
            accessUnit += result.nalUnits
            if result.endOfAccessUnit {
                accessUnitsSeen += 1
                frames += try decoder.decode(accessUnit: accessUnit).count
                accessUnit = []
                if accessUnitsSeen == stream.accessUnits.count { break }
            }
        }

        #expect(accessUnitsSeen == stream.accessUnits.count)
        #expect(frames == stream.accessUnits.count)
        #expect(decoder.dimensions?.width == 640)
        #expect(decoder.dimensions?.height == 360)
    }

    @Test("SDP parser extracts H.265/HEVC track and binds fmtp/framesize to the chosen payload type")
    func sdpH265Parsing() throws {
        let vps = Data([0x40, 0x01, 0x0C, 0x01])
        let sps = Data([0x42, 0x01, 0x01, 0x01])
        let pps = Data([0x44, 0x01, 0xC1, 0x72])
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=fmtp:96 sprop-vps=\(vps.base64EncodedString()); sprop-sps=\(sps.base64EncodedString()); sprop-pps=\(pps.base64EncodedString())",
            "a=framesize:96 1920-1080",
            "a=rtpmap:96 H265/90000",
            "a=fmtp:97 sprop-parameter-sets=AAAA",
            "a=framesize:97 320-240",
            "a=control:trackID=0",
            "",
        ].joined(separator: "\r\n")

        let info = try #require(SDPParser.parse(sdp))
        #expect(info.codec == .h265)
        #expect(info.payloadType == 96)
        #expect(info.clockRate == 90000)
        #expect(info.control == "trackID=0")
        #expect(info.vps == [vps])
        #expect(info.sps == [sps])
        #expect(info.pps == [pps])
        #expect(info.width == 1920)
        #expect(info.height == 1080)
        #expect(!info.usesDONL)

        // Separate m=video sections reusing payload type 96 must never leak attributes.
        let dualTrackSDP = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H265/90000",
            "a=fmtp:96 sprop-vps=\(vps.base64EncodedString()); sprop-sps=\(sps.base64EncodedString()); sprop-pps=\(pps.base64EncodedString())",
            "a=framesize:96 3840-2160",
            "a=control:main",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H265/90000",
            "a=fmtp:96 sprop-max-don-diff=2; sprop-pps=AAAA",
            "a=framesize:96 640-360",
            "a=control:sub",
            "",
        ].joined(separator: "\r\n")
        let mainInfo = try #require(SDPParser.parse(dualTrackSDP))
        #expect(mainInfo.control == "main")
        #expect(mainInfo.width == 3840)
        #expect(mainInfo.height == 2160)
        #expect(mainInfo.pps == [pps])
        #expect(!mainInfo.usesDONL)

        let donlSDP = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H265/90000",
            "a=fmtp:96 sprop-max-don-diff=4",
            "",
        ].joined(separator: "\r\n")
        #expect(try #require(SDPParser.parse(donlSDP)).usesDONL)

        // Out-of-range RTP payload types (outside 0...127) must be rejected.
        for badPT in [-1, 128, 256] {
            let badSDP = [
                "v=0",
                "m=video 0 RTP/AVP \(badPT)",
                "a=rtpmap:\(badPT) H265/90000",
                "",
            ].joined(separator: "\r\n")
            #expect(SDPParser.parse(badSDP) == nil)
        }
    }

    @Test("H.265 depacketizer reassembles single NAL, AP and FU packets and drops broken fragments")
    func h265Depacketization() throws {
        // VPS (32), SPS (33), PPS (34)
        let vps = Data([0x40, 0x01, 0x0C, 0x01])
        let sps = Data([0x42, 0x01, 0x01, 0x01, 0xAA])
        let pps = Data([0x44, 0x01, 0xC1, 0x72])
        // Large IDR_W_RADL (type 19 -> header byte0 = 19 << 1 = 0x26, byte1 = 0x01)
        var largeIDR = Data([0x26, 0x01])
        largeIDR.append(Data(repeating: 0x3C, count: 2500))
        // Small TRAIL_R (type 1 -> header byte0 = 0x02, byte1 = 0x01)
        let smallSlice = Data([0x02, 0x01, 0xDE, 0xAD])

        var depacketizer = H265Depacketizer()
        var sequence: UInt16 = 10

        // AP (type 48 -> byte0 = 48 << 1 = 0x60, byte1 = 0x01)
        var apPayload = Data([0x60, 0x01])
        for nal in [vps, sps, pps] {
            let len = UInt16(nal.count)
            apPayload.append(UInt8(len >> 8))
            apPayload.append(UInt8(len & 0xFF))
            apPayload.append(nal)
        }
        let apPacket = RTPTestPacketizer.packet(payload: apPayload, marker: false, timestamp: 500, sequence: sequence)
        sequence &+= 1
        let apOptional = depacketizer.push(apPacket)
        let apResult = try #require(apOptional)
        #expect(apResult.nalUnits == [vps, sps, pps])
        #expect(!apResult.endOfAccessUnit)
        #expect(!apResult.hadDiscontinuity)

        // FU (type 49 -> byte0 = 49 << 1 = 0x62, byte1 = 0x01) for largeIDR + single NAL for smallSlice
        let body = [UInt8](largeIDR.dropFirst(2))
        let fuHeader0: UInt8 = (largeIDR[0] & 0x81) | (49 << 1)
        let fuHeader1: UInt8 = largeIDR[1]
        let fuType: UInt8 = (largeIDR[0] >> 1) & 0x3F
        let split = body.count / 2
        var fuStart = Data([fuHeader0, fuHeader1, 0x80 | fuType])
        fuStart.append(contentsOf: body[..<split])
        var fuEnd = Data([fuHeader0, fuHeader1, 0x40 | fuType])
        fuEnd.append(contentsOf: body[split...])

        #expect(depacketizer.push(RTPTestPacketizer.packet(payload: fuStart, marker: false, timestamp: 500, sequence: sequence)) == nil)
        sequence &+= 1
        let idrOptional = depacketizer.push(RTPTestPacketizer.packet(payload: fuEnd, marker: false, timestamp: 500, sequence: sequence))
        let idrResult = try #require(idrOptional)
        sequence &+= 1
        #expect(idrResult.nalUnits == [largeIDR])
        // Intermediate FU suppression must NOT be reported as a discontinuity.
        #expect(!idrResult.hadDiscontinuity)

        let sliceOptional = depacketizer.push(RTPTestPacketizer.packet(payload: smallSlice, marker: true, timestamp: 500, sequence: sequence))
        let sliceResult = try #require(sliceOptional)
        sequence &+= 1
        #expect(sliceResult.nalUnits == [smallSlice])
        #expect(sliceResult.endOfAccessUnit)

        // Sequence gap mid-FU discards the incomplete fragment cleanly.
        #expect(depacketizer.push(RTPTestPacketizer.packet(payload: fuStart, marker: false, timestamp: 900, sequence: sequence)) == nil)
        sequence &+= 2 // simulate lost packet
        #expect(depacketizer.push(RTPTestPacketizer.packet(payload: fuEnd, marker: false, timestamp: 900, sequence: sequence)) == nil)

        // Truncated AP is rejected atomically with no partial NALs emitted.
        var badAP = Data([0x60, 0x01])
        badAP.append(contentsOf: [0x00, 0x04, 0x40, 0x01, 0x0C, 0x01]) // valid NAL
        badAP.append(contentsOf: [0x00, 0x10, 0x42, 0x01]) // truncated length
        #expect(depacketizer.push(RTPTestPacketizer.packet(payload: badAP, marker: true, timestamp: 1200, sequence: sequence)) == nil)
    }

    @Test("VideoToolbox H.265 decoder turns an encoded HEVC stream into pixel buffers")
    func videoToolboxH265RoundTrip() throws {
        let stream = try H265TestEncoder.makeStream(frameCount: 4)
        #expect(stream.accessUnits.count == 4)

        let decoder = H265Decoder()
        #expect(try decoder.decode(accessUnit: [stream.vps, stream.sps, stream.pps]).isEmpty)
        #expect(decoder.dimensions?.width == 640)
        #expect(decoder.dimensions?.height == 360)

        // Non-IRAP slices before the first keyframe are skipped without failing.
        if stream.accessUnits.count > 1 {
            #expect(try decoder.decode(accessUnit: stream.accessUnits[1]).isEmpty)
        }

        var frames: [CVPixelBuffer] = []
        for accessUnit in stream.accessUnits {
            frames += try decoder.decode(accessUnit: accessUnit)
        }
        #expect(frames.count == stream.accessUnits.count)
        let first = try #require(frames.first)
        #expect(CVPixelBufferGetWidth(first) == 640)
        #expect(CVPixelBufferGetHeight(first) == 360)
        #expect(CVPixelBufferGetPixelFormatType(first) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        // Resetting retains cached parameter sets and rebuilds the session on identical sets.
        decoder.reset()
        #expect(decoder.dimensions == nil)
        var afterReset: [CVPixelBuffer] = []
        for accessUnit in stream.accessUnits {
            afterReset += try decoder.decode(accessUnit: accessUnit)
        }
        #expect(afterReset.count == stream.accessUnits.count)
        #expect(decoder.dimensions?.width == 640)
        #expect(decoder.dimensions?.height == 360)
    }
}

// MARK: - H.265 test encoder (VideoToolbox)

/// Produces a real H.265 (HEVC) elementary stream with VideoToolbox so capture and recorder
/// tests need no binary fixtures.
final class H265TestEncoder: @unchecked Sendable {
    struct Stream {
        let vps: Data
        let sps: Data
        let pps: Data
        /// NAL units per frame (video slices only).
        let accessUnits: [[Data]]
    }

    private let lock = NSLock()
    private var encoded: [CMSampleBuffer] = []

    static func makeStream(width: Int = 640, height: Int = 360, frameCount: Int = 4) throws -> Stream {
        try H265TestEncoder().encode(width: width, height: height, frameCount: frameCount)
    }

    private func encode(width: Int, height: Int, frameCount: Int) throws -> Stream {
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw NSError(domain: "H265TestEncoder", code: Int(createStatus), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed"])
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 5))
        VTCompressionSessionPrepareToEncodeFrames(session)

        for frameIndex in 0..<frameCount {
            let pixelBuffer = try Self.makePixelBuffer(width: width, height: height, frameIndex: frameIndex)
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: CMTimeValue(frameIndex), timescale: 30),
                duration: CMTime(value: 1, timescale: 30),
                frameProperties: nil,
                infoFlagsOut: nil
            ) { [weak self] status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer, let self else { return }
                self.lock.lock()
                self.encoded.append(sampleBuffer)
                self.lock.unlock()
            }
            guard status == noErr else {
                throw NSError(domain: "H265TestEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionEncodeFrame failed"])
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)

        var buffers: [CMSampleBuffer] = []
        for _ in 0..<100 {
            lock.lock()
            buffers = encoded
            lock.unlock()
            if buffers.count >= frameCount { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard let first = buffers.first else {
            throw NSError(domain: "H265TestEncoder", code: -1, userInfo: [NSLocalizedDescriptionKey: "No HEVC frames were encoded"])
        }
        let (vps, sps, pps, _) = Self.parse(first)
        guard let vps, let sps, let pps else {
            throw NSError(domain: "H265TestEncoder", code: -2, userInfo: [NSLocalizedDescriptionKey: "Encoded HEVC stream has no VPS/SPS/PPS"])
        }

        var accessUnits: [[Data]] = []
        for buffer in buffers {
            let (_, _, _, nals) = Self.parse(buffer)
            if !nals.isEmpty { accessUnits.append(nals) }
        }
        return Stream(vps: vps, sps: sps, pps: pps, accessUnits: accessUnits)
    }

    private static func makePixelBuffer(width: Int, height: Int, frameIndex: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw NSError(domain: "H265TestEncoder", code: Int(status))
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else {
            throw NSError(domain: "H265TestEncoder", code: -3)
        }
        let shade = 0.15 + 0.18 * CGFloat(frameIndex % 4)
        context.setFillColor(CGColor(red: shade, green: 0.35, blue: 0.55, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.92, green: 0.85, blue: 0.72, alpha: 1))
        context.fill(CGRect(x: 60 + 50 * (frameIndex % 4), y: 40, width: 160, height: 100))
        return buffer
    }

    private static func parse(_ sampleBuffer: CMSampleBuffer) -> (vps: Data?, sps: Data?, pps: Data?, nalUnits: [Data]) {
        var vps: Data?
        var sps: Data?
        var pps: Data?
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                guard status == noErr, let pointer else { continue }
                let data = Data(bytes: pointer, count: size)
                guard let first = data.first else { continue }
                switch (first >> 1) & 0x3F {
                case 32: vps = data
                case 33: sps = data
                case 34: pps = data
                default: break
                }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return (vps, sps, pps, []) }
        let totalLength = CMBlockBufferGetDataLength(block)
        guard totalLength > 0 else { return (vps, sps, pps, []) }
        var bytes = [UInt8](repeating: 0, count: totalLength)
        let copyStatus = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLength, destination: &bytes)
        guard copyStatus == kCMBlockBufferNoErr else { return (vps, sps, pps, []) }
        var nalUnits: [Data] = []
        var offset = 0
        while offset + 4 <= totalLength {
            let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, offset + length <= totalLength else { break }
            nalUnits.append(Data(bytes[offset..<(offset + length)]))
            offset += length
        }
        return (vps, sps, pps, nalUnits)
    }
}
