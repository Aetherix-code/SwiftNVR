import CoreMedia
import Foundation
import Network
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers

private func cmafTime(_ seconds: Double, timescale: Int32 = 90_000) -> CMTime {
    CMTime(value: Int64((seconds * Double(timescale)).rounded()), timescale: timescale)
}

private func cmafBox(type: String, payload: Data) -> Data {
    var data = Data()
    data.append(contentsOf: [UInt8((8 + payload.count) >> 24), UInt8((8 + payload.count) >> 16),
                             UInt8((8 + payload.count) >> 8), UInt8(8 + payload.count)])
    data.append(contentsOf: type.utf8)
    data.append(payload)
    return data
}

private func cmafBoxTypes(_ data: Data) -> [String] {
    CMAFBoxSplitter.split(data)?.map(\.type) ?? []
}

private func cmafFTYPBrands(_ data: Data) throws -> (major: String, compatible: [String]) {
    let boxes = try #require(CMAFBoxSplitter.split(data))
    let ftyp = try #require(boxes.first)
    #expect(ftyp.type == "ftyp")
    let bytes = [UInt8](ftyp.data)
    let major = String(decoding: bytes[8..<12], as: UTF8.self)
    var compatible: [String] = []
    var offset = 16
    while offset + 4 <= bytes.count {
        compatible.append(String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self))
        offset += 4
    }
    return (major, compatible)
}

private struct BitWriter {
    private var bits: [UInt8] = []
    mutating func write(_ value: UInt64, count: Int) {
        for index in stride(from: count - 1, through: 0, by: -1) {
            bits.append(UInt8((value >> index) & 1))
        }
    }
    mutating func writeUE(_ value: UInt32) {
        let code = UInt64(value) + 1
        var length = 0
        var probe = code
        while probe > 0 { length += 1; probe >>= 1 }
        for _ in 0..<(length - 1) { bits.append(0) }
        write(code, count: length)
    }
    mutating func bytes() -> Data {
        var all = bits
        all.append(1) // stop bit
        while all.count % 8 != 0 { all.append(0) }
        var data = Data()
        for chunk in stride(from: 0, to: all.count, by: 8) {
            var byte: UInt8 = 0
            for bit in all[chunk..<(chunk + 8)] { byte = (byte << 1) | bit }
            data.append(byte)
        }
        return data
    }
}

/// Minimal HEVC SPS (type 33) that `HEVCSPSParser` accepts: Main profile,
/// level 120, 4:2:0, 8-bit, 64×48, no sub-layers.
private func syntheticHEVCParameterSets() -> HEVCParameterSets {
    var writer = BitWriter()
    writer.write(0, count: 4) // sps_video_parameter_set_id
    writer.write(0, count: 3) // maxNumSubLayersMinus1
    writer.write(1, count: 1) // temporalIdNestedFlag
    writer.write(0, count: 2) // profile_space
    writer.write(0, count: 1) // tier_flag
    writer.write(1, count: 5) // profile_idc (Main)
    writer.write(0x0000_0001, count: 32) // general_profile_compatibility_flags
    writer.write(0, count: 48) // general_constraint_indicator_flags
    writer.write(120, count: 8) // level_idc
    writer.writeUE(0) // sps_seq_parameter_set_id
    writer.writeUE(1) // chroma_format_idc
    writer.writeUE(64) // pic_width_in_luma_samples
    writer.writeUE(48) // pic_height_in_luma_samples
    writer.write(0, count: 1) // conformance_window_flag
    writer.writeUE(0) // bit_depth_luma_minus8
    writer.writeUE(0) // bit_depth_chroma_minus8
    var sps = Data([0x42, 0x01])
    sps.append(writer.bytes())
    return HEVCParameterSets(
        vps: Data([0x40, 0x01, 0x10, 0x00, 0x00, 0x00]),
        sps: sps,
        pps: Data([0x44, 0x01, 0x00, 0x00])
    )
}

private func syntheticH264ParameterSets() -> H264ParameterSets {
    H264ParameterSets(
        sps: Data([0x67, 0x42, 0x00, 0x1F]),
        pps: Data([0x68, 0xCE, 0x3C, 0x80])
    )
}

private func hevcAccessUnit(_ sets: HEVCParameterSets, keyframe: Bool) -> [Data] {
    let slice: Data = keyframe
        ? Data([0x26, 0x01, 0xAA, 0xBB]) // IRAP, type 19
        : Data([0x02, 0x01, 0xCC, 0xDD]) // coded slice, type 1
    return keyframe ? [sets.vps, sets.sps, sets.pps, slice] : [slice]
}

private func h264AccessUnit(_ sets: H264ParameterSets, keyframe: Bool) -> [Data] {
    let slice: Data = keyframe
        ? Data([0x65, 0xAA, 0xBB]) // IDR, type 5
        : Data([0x41, 0xCC, 0xDD]) // non-IDR, type 1
    guard keyframe, let sps = sets.sps.first, let pps = sets.pps.first else { return [slice] }
    return [sps, pps, slice]
}

/// Feeds 2.5 s at 10 fps with keyframes every 1 s and 20 ms audio
/// packets, interleaved by timestamp (video first on ties).
private func feedSynthetic(
    _ builder: CMAFChunkBuilder,
    sets: HEVCParameterSets?,
    h264Sets: H264ParameterSets?,
    seconds: Double = 2.5
) -> [Data] {
    var segments: [Data] = []
    let frameCount = Int((seconds * 10).rounded())
    let audioCount = Int((seconds * 50).rounded())
    var frameIndex = 0
    var audioIndex = 0
    while frameIndex < frameCount || audioIndex < audioCount {
        let nextVideo = frameIndex < frameCount ? Double(frameIndex) / 10.0 : .infinity
        let nextAudio = audioIndex < audioCount ? Double(audioIndex) * 0.02 : .infinity
        if nextVideo <= nextAudio {
            let keyframe = frameIndex % 10 == 0
            if let sets {
                segments.append(contentsOf: builder.appendVideo(
                    nalUnits: hevcAccessUnit(sets, keyframe: keyframe),
                    pts: cmafTime(nextVideo),
                    duration: cmafTime(0.1),
                    isKeyframe: keyframe
                ))
            } else if let h264Sets {
                segments.append(contentsOf: builder.appendVideo(
                    nalUnits: h264AccessUnit(h264Sets, keyframe: keyframe),
                    pts: cmafTime(nextVideo),
                    duration: cmafTime(0.1),
                    isKeyframe: keyframe
                ))
            }
            frameIndex += 1
        } else {
            segments.append(contentsOf: builder.appendAudio(
                data: Data([0xFF, 0xF3, 0x80, 0x01, 0x02]),
                pts: cmafTime(nextAudio, timescale: 48_000),
                duration: cmafTime(0.02, timescale: 48_000)
            ))
            audioIndex += 1
        }
    }
    return segments
}

// MARK: - Tests

struct CMAFTests {
    // (a) Box splitting.
    @Test func boxSplitterSeparatesInitFromFirstMediaSegment() {
        let ftyp = cmafBox(type: "ftyp", payload: Data("isom".utf8) + Data([0, 0, 0, 0]) + Data("dash".utf8))
        let moov = cmafBox(type: "moov", payload: Data([1, 2, 3]))
        let styp = cmafBox(type: "styp", payload: Data("dash".utf8))
        let moof = cmafBox(type: "moof", payload: Data([4, 5]))
        let mdat = cmafBox(type: "mdat", payload: Data([6, 7, 8]))
        let combined = ftyp + moov + styp + moof + mdat

        #expect(CMAFBoxSplitter.split(combined)?.map(\.type) == ["ftyp", "moov", "styp", "moof", "mdat"])

        let split = CMAFBoxSplitter.splitInitAndMedia(combined)
        #expect(split.initSegment == ftyp + moov)
        #expect(split.mediaSegment == styp + moof + mdat)

        // Media alone has no init to split.
        let mediaOnly = CMAFBoxSplitter.splitInitAndMedia(styp + moof + mdat)
        #expect(mediaOnly.initSegment.isEmpty)
        #expect(mediaOnly.mediaSegment == nil)
        // Truncated input is malformed, not silently accepted.
        #expect(CMAFBoxSplitter.split(Data(combined.prefix(combined.count - 1))) == nil)
    }

    // (b) CMAFChunkBuilder: HEVC + Opus.
    @Test func chunkBuilderHEVCAndOpus() throws {
        let sets = syntheticHEVCParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: .opus()
        )
        let initSegment = try #require(builder.initSegment)
        let (major, compatible) = try cmafFTYPBrands(initSegment)
        #expect(major == "isom")
        for brand in ["isom", "iso6", "dash", "mmp4"] {
            #expect(compatible.contains(brand), "ftyp missing \(brand)")
        }
        #expect(cmafBoxTypes(initSegment) == ["ftyp", "moov"])

        var segments = feedSynthetic(builder, sets: sets, h264Sets: nil)
        segments.append(contentsOf: builder.finish())

        #expect(segments.count >= 1)
        for segment in segments {
            // The init segment is never re-emitted with media segments.
            #expect(cmafBoxTypes(segment) == ["styp", "moof", "mdat"])
            let bytes = [UInt8](segment)
            #expect(String(decoding: bytes[8..<12], as: UTF8.self) == "dash")
        }
        #expect(builder.initSegment == initSegment)
    }

    // (b) CMAFChunkBuilder: H.264 + AAC.
    @Test func chunkBuilderH264AndAAC() throws {
        let sets = syntheticH264ParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .h264(parameterSets: sets, width: 64, height: 48),
            audioTrack: .aac(AACAudioConfiguration(sampleRate: 48_000, channels: 1))
        )
        let initSegment = try #require(builder.initSegment)
        let (major, compatible) = try cmafFTYPBrands(initSegment)
        #expect(major == "isom")
        #expect(compatible.contains("dash"))

        var segments = feedSynthetic(builder, sets: nil, h264Sets: sets)
        segments.append(contentsOf: builder.finish())
        #expect(segments.count >= 1)
        for segment in segments {
            #expect(cmafBoxTypes(segment) == ["styp", "moof", "mdat"])
        }
    }

    // (b) Video-only: missing audio must not block video segments.
    @Test func chunkBuilderVideoOnlyEmitsWithoutAudio() throws {
        let sets = syntheticHEVCParameterSets()
        let builder = try CMAFChunkBuilder(
            videoTrack: .hevc(parameterSets: sets, width: 64, height: 48),
            audioTrack: nil
        )
        var segments: [Data] = []
        for frame in 0..<25 {
            let keyframe = frame % 10 == 0
            segments.append(contentsOf: builder.appendVideo(
                nalUnits: hevcAccessUnit(sets, keyframe: keyframe),
                pts: cmafTime(Double(frame) / 10.0),
                duration: cmafTime(0.1),
                isKeyframe: keyframe
            ))
        }
        #expect(segments.count >= 1)
        #expect(cmafBoxTypes(segments[0]) == ["styp", "moof", "mdat"])
    }

    // (c) Ingest client against a local stub.
    @Test func ingestClientPublishesProbeInitThenSegmentsInOrder() async throws {
        let server = try CMAFStubHTTPServer()
        let port = try await server.start()
        defer { server.stop() }
        let client = CMAFIngestClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)

        try await client.publish(
            sessionID: 42,
            initSegment: Data([1, 2, 3]),
            segments: [Data([9, 9]), Data([8, 8, 8])]
        )

        let requests = server.requests
        #expect(requests.map(\.path) == ["/", "/video-42/init.mp4", "/video-42/seg-1.m4s", "/video-42/seg-2.m4s"])
        #expect(requests.allSatisfy { $0.method == "POST" })
        #expect(requests.allSatisfy { $0.headers["user-agent"] == "DASH-IF-Ingest/1.1 SwiftNVR" })
        #expect(requests[0].headers["content-type"] == "application/octet-stream")
        #expect(requests[0].body.isEmpty)
        #expect(requests.dropFirst().allSatisfy { $0.headers["content-type"] == "video/mp4" })
        #expect(requests[1].body == Data([1, 2, 3]))
        #expect(requests[2].body == Data([9, 9]))
        #expect(requests[3].body == Data([8, 8, 8]))
        #expect(client.baseURL.absoluteString.hasSuffix("/"))
    }

    @Test func ingestClientMaps404And500AndAborts() async throws {
        let notFound = try CMAFStubHTTPServer()
        notFound.setStatusHandler { $0.contains("init.mp4") ? 404 : 200 }
        let port404 = try await notFound.start()
        defer { notFound.stop() }
        let client404 = CMAFIngestClient(baseURL: URL(string: "http://127.0.0.1:\(port404)/")!)
        do {
            try await client404.publish(sessionID: 1, initSegment: Data([1]), segments: [Data([2])])
            Issue.record("expected httpNotFound")
        } catch let error as CMAFIngestError {
            #expect(error == .httpNotFound)
            #expect(error.code == 19)
        }
        #expect(notFound.requests.map(\.path) == ["/", "/video-1/init.mp4"])

        let serverError = try CMAFStubHTTPServer()
        serverError.setStatusHandler { $0.contains("seg-1") ? 500 : 200 }
        let port500 = try await serverError.start()
        defer { serverError.stop() }
        let client500 = CMAFIngestClient(baseURL: URL(string: "http://127.0.0.1:\(port500)/")!)
        do {
            try await client500.publish(sessionID: 2, initSegment: Data([1]), segments: [Data([2]), Data([3])])
            Issue.record("expected httpInternalServerError")
        } catch let error as CMAFIngestError {
            #expect(error == .httpInternalServerError)
            #expect(error.code == 24)
        }
        // seg-2 must not be attempted after seg-1 fails.
        #expect(serverError.requests.map(\.path) == ["/", "/video-2/init.mp4", "/video-2/seg-1.m4s"])
    }

    @Test func ingestErrorStatusMapping() {
        #expect(CMAFIngestError.fromHTTPStatus(400) == .httpBadRequest)
        #expect(CMAFIngestError.fromHTTPStatus(400).code == 15)
        #expect(CMAFIngestError.fromHTTPStatus(401) == .httpInvalidToken)
        #expect(CMAFIngestError.fromHTTPStatus(401).code == 16)
        #expect(CMAFIngestError.fromHTTPStatus(415) == .httpUnsupportedMediaType)
        #expect(CMAFIngestError.fromHTTPStatus(415).code == 21)
        #expect(CMAFIngestError.fromHTTPStatus(503) == .httpServiceUnavailable)
        #expect(CMAFIngestError.fromHTTPStatus(503).code == 25)
        #expect(CMAFIngestError.fromHTTPStatus(200) == .httpError(statusCode: 200))
    }

    @Test func ingestClientRejectsEmptyInitSegment() async throws {
        let server = try CMAFStubHTTPServer()
        let port = try await server.start()
        defer { server.stop() }
        let client = CMAFIngestClient(baseURL: URL(string: "http://127.0.0.1:\(port)/")!)
        do {
            try await client.publish(sessionID: 3, initSegment: Data(), segments: [Data([1])])
            Issue.record("expected httpInitMissing")
        } catch let error as CMAFIngestError {
            #expect(error == .httpInitMissing)
            #expect(error.code == 20)
        }
        #expect(server.requests.isEmpty)
    }

    // (d) Buffer ring and clip building.
    @Test func bufferRingDropsOldestAndBuildClipStartsOnKeyframe() async throws {
        let sets = syntheticH264ParameterSets()
        let buffer = HKSVBufferManager(
            videoTrack: .h264(parameterSets: sets, width: 64, height: 48),
            audioTrack: .opus()
        )
        for frame in 0..<150 { // 15 s at 10 fps, keyframe every 1 s
            let keyframe = frame % 10 == 0
            await buffer.appendVideo(EncodedVideoFrame(
                nalUnits: h264AccessUnit(sets, keyframe: keyframe),
                timestamp: cmafTime(Double(frame) / 10.0),
                isKeyframe: keyframe
            ))
        }
        // Last frame is at 14.9 s, so the 12 s window keeps 2.9 s onward.
        #expect(await buffer.videoSampleCount == 121)
        let oldest = try #require(await buffer.oldestPresentationTime)
        #expect(CMTimeGetSeconds(oldest) >= 2.9)
        #expect(CMTimeGetSeconds(oldest) < 3.1)
        #expect(await buffer.retainedParameterSets.count == 2)

        // 5.4 s and 5.0 s resolve to the same keyframe (5.0 s).
        let fromMidGOP = await buffer.buildClip(start: cmafTime(5.4), end: cmafTime(7.0))
        let fromKeyframe = await buffer.buildClip(start: cmafTime(5.0), end: cmafTime(7.0))
        #expect(!fromMidGOP.initSegment.isEmpty)
        #expect(!fromMidGOP.mediaSegments.isEmpty)
        #expect(fromMidGOP == fromKeyframe)
        #expect(fromMidGOP.mediaSegments.allSatisfy { cmafBoxTypes($0) == ["styp", "moof", "mdat"] })
        // A start before the oldest retained keyframe uses the first keyframe ≥ start.
        let beforeOldest = await buffer.buildClip(start: cmafTime(1.0), end: cmafTime(4.0))
        let atOldest = await buffer.buildClip(start: cmafTime(3.0), end: cmafTime(4.0))
        #expect(beforeOldest == atOldest)
    }

    // (d) Event queue: query / acknowledge / monotonic sequence.
    @Test func bufferEventQueueQueryAcknowledgeSequence() async throws {
        let buffer = HKSVBufferManager(
            videoTrack: .h264(parameterSets: syntheticH264ParameterSets(), width: 64, height: 48),
            audioTrack: nil
        )
        await buffer.recordMotion(active: true)
        await buffer.recordSessionStart(sessionID: 7)
        await buffer.recordMotion(active: false)
        await buffer.recordCMAFError(sessionID: 7, code: 24)
        #expect(await buffer.currentSequenceNumber == 4)

        let all = await buffer.query(after: 0, limit: 10)
        #expect(all.map(\.sequenceNumber) == [1, 2, 3, 4])
        #expect(all.map(\.type) == [.motion, .cmafSessionStart, .motion, .cmafError])
        #expect(all[0].motion?.active == true)
        #expect(all[1].sessionStart?.sessionID == 7)

        let window = await buffer.query(after: 2, limit: 1)
        #expect(window.map(\.sequenceNumber) == [3])

        await buffer.acknowledge(through: 2)
        #expect((await buffer.query(after: 0, limit: 10)).map(\.sequenceNumber) == [3, 4])

        // Sequence numbers are never reused after acknowledgement.
        await buffer.recordMotion(active: true)
        #expect(await buffer.currentSequenceNumber == 5)
        #expect((await buffer.query(after: 4, limit: 10)).map(\.sequenceNumber) == [5])

        // The queue caps at 256, keeping the newest events.
        for _ in 0..<260 { await buffer.recordMotion(active: true) }
        #expect(await buffer.eventCount == 256)
        #expect(await buffer.currentSequenceNumber == 265)
        let kept = await buffer.query(after: 0, limit: 300)
        #expect(kept.count == 256)
        #expect(kept.first?.sequenceNumber == 10)
    }

    @Test func bufferPublishClipUsesInjectedClosure() async throws {
        final class Capture: @unchecked Sendable {
            let lock = NSLock()
            var calls: [(UInt64, CMAFClip)] = []
            func record(_ sessionID: UInt64, _ clip: CMAFClip) {
                lock.lock(); calls.append((sessionID, clip)); lock.unlock()
            }
        }
        let capture = Capture()
        let sets = syntheticH264ParameterSets()
        let buffer = HKSVBufferManager(
            videoTrack: .h264(parameterSets: sets, width: 64, height: 48),
            audioTrack: nil
        ) { sessionID, clip in
            capture.record(sessionID, clip)
        }
        for frame in 0..<30 {
            let keyframe = frame % 10 == 0
            await buffer.appendVideo(EncodedVideoFrame(
                nalUnits: h264AccessUnit(sets, keyframe: keyframe),
                timestamp: cmafTime(Double(frame) / 10.0),
                isKeyframe: keyframe
            ))
        }
        let clip = try await buffer.publishClip(sessionID: 99)
        #expect(!clip.mediaSegments.isEmpty)
        #expect(capture.calls.count == 1)
        #expect(capture.calls.first?.0 == 99)
        #expect(capture.calls.first?.1 == clip)
    }
}

// MARK: - Stub HTTP server

private final class CMAFStubHTTPServer: @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "cmaf.stub.http")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var recorded: [RecordedRequest] = []
    private var statusHandler: @Sendable (String) -> Int = { _ in 200 }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func setStatusHandler(_ handler: @escaping @Sendable (String) -> Int) {
        lock.lock(); statusHandler = handler; lock.unlock()
    }

    var requests: [RecordedRequest] { lock.withLock { recorded } }

    func start() async throws -> Int {
        let once = CMAFOnceBox()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.claim() {
                        continuation.resume(returning: Int(self?.listener.port?.rawValue ?? 0))
                    }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        let active = lock.withLock { connections }
        lock.withLock { connections = [] }
        for connection in active { connection.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock(); connections.append(connection); lock.unlock()
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, error in
            guard let self else { return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            guard error == nil, let headerRange = accumulated.range(of: Data("\r\n\r\n".utf8)) else {
                if error == nil { self.receive(on: connection, buffer: accumulated) }
                return
            }
            let head = String(decoding: accumulated[accumulated.startIndex..<headerRange.lowerBound], as: UTF8.self)
            var contentLength = 0
            for line in head.components(separatedBy: "\r\n").dropFirst() where line.lowercased().hasPrefix("content-length:") {
                contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
            }
            let bodyStart = headerRange.upperBound
            guard accumulated.count >= bodyStart + contentLength else {
                self.receive(on: connection, buffer: accumulated)
                return
            }
            self.handle(head: head, body: accumulated[bodyStart..<(bodyStart + contentLength)], on: connection)
        }
    }

    private func handle(head: String, body: Data, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ").map(String.init)
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let method = parts.first ?? ""
        let path = parts.count > 1 ? parts[1] : "/"
        let handler = lock.withLock { statusHandler }
        lock.lock(); recorded.append(RecordedRequest(method: method, path: path, headers: headers, body: body)); lock.unlock()
        let status = handler(path)
        let phrase: String
        switch status {
        case 200: phrase = "OK"
        case 404: phrase = "Not Found"
        case 500: phrase = "Internal Server Error"
        default: phrase = "Status"
        }
        let response = Data("HTTP/1.1 \(status) \(phrase)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        connection.send(content: response, completion: .contentProcessed { [weak connection] _ in
            connection?.cancel()
        })
    }
}

private final class CMAFOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
