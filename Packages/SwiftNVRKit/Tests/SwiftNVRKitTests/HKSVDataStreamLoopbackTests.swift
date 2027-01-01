import CoreMedia
import Foundation
import Network
import Testing
@testable import SwiftNVRKit

// MARK: - Test support

private final class HDSOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func run(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return }
        fired = true
        body()
    }
}

/// Minimal independent HDS client built on Network.framework. It performs the same key
/// derivation and frame encryption the controller does, so the tests exercise the real wire
/// protocol rather than server internals.
private actor HDSTestClient {
    private let connection: NWConnection
    let keyMaterial: HDSKeyMaterial
    private let queue = DispatchQueue(label: "com.swiftnvr.hds.test-client")
    private var frameBuffer = HDSFrameBuffer()
    private var readCounter: UInt64 = 0
    private var writeCounter: UInt64 = 0

    init(port: UInt16, keyMaterial: HDSKeyMaterial) {
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        self.connection = NWConnection(to: endpoint, using: .tcp)
        self.keyMaterial = keyMaterial
    }

    var sentFrames: UInt64 { writeCounter }
    var receivedFrames: UInt64 { readCounter }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = HDSOnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case .failed(let error):
                    once.run { continuation.resume(throwing: error) }
                case .waiting(let error):
                    once.run { continuation.resume(throwing: error) }
                case .cancelled:
                    once.run { continuation.resume(throwing: HAPDataStreamError.connectionClosed) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() {
        connection.cancel()
    }

    func send(_ message: HDSMessage) async throws {
        let frame = try HDSFrameCodec.encodeFrame(
            payload: message.encodedPayload,
            key: keyMaterial.controllerToAccessoryKey,
            counter: writeCounter
        )
        writeCounter += 1
        try await sendRaw(frame)
    }

    /// Sends a frame with an explicit counter (used to provoke authentication failures).
    func sendMessageWithCounter(_ message: HDSMessage, key: Data, counter: UInt64) async throws {
        let frame = try HDSFrameCodec.encodeFrame(payload: message.encodedPayload, key: key, counter: counter)
        try await sendRaw(frame)
    }

    /// Sends arbitrary bytes, for example two frames concatenated or a deliberately bad header.
    func sendRawBytes(_ data: Data) async throws {
        try await sendRaw(data)
    }

    private func sendRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receiveMessage() async throws -> HDSMessage {
        while true {
            if let frame = try frameBuffer.nextFrame() {
                if frame.payloadType != HDSFrameCodec.payloadType { continue }
                let plaintext = try HDSFrameCodec.decryptFrame(
                    payloadType: frame.payloadType,
                    payloadLength: frame.payloadLength,
                    header: frame.header,
                    ciphertextAndTag: frame.ciphertextAndTag,
                    key: keyMaterial.accessoryToControllerKey,
                    counter: readCounter
                )
                readCounter += 1
                return try HDSMessage(decodingPayload: plaintext)
            }
            let (data, isComplete) = try await receiveChunk()
            if let data, !data.isEmpty {
                frameBuffer.append(data)
                continue
            }
            if isComplete {
                throw HAPDataStreamError.connectionClosed
            }
        }
    }

    /// Reads from the socket expecting the server to close it; returns true when closed.
    func waitForServerClose() async -> Bool {
        do {
            _ = try await receiveMessage()
            return false
        } catch {
            return true
        }
    }

    private func receiveChunk() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }
}

private actor HDSRecorder {
    private(set) var opens: [HDSOpenRequest] = []
    private(set) var acks: [(streamID: UInt64, endOfStream: Bool?)] = []
    private(set) var closes: [(streamID: UInt64, reason: HDSCloseReason?)] = []
    private(set) var closedConnectionIDs: [UUID] = []

    func recordOpen(_ open: HDSOpenRequest) { opens.append(open) }
    func recordAck(streamID: UInt64, endOfStream: Bool?) { acks.append((streamID, endOfStream)) }
    func recordClose(streamID: UInt64, reason: HDSCloseReason?) { closes.append((streamID, reason)) }
    func recordClosedConnection(_ id: UUID) { closedConnectionIDs.append(id) }
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

private func expectEventually(
    timeout: Duration = .seconds(5),
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let met = await waitUntil(timeout: timeout, condition)
    #expect(met, "condition not met within \(timeout)", sourceLocation: sourceLocation)
}

private let testSharedSecret = Data((1...32).map { UInt8($0) })
private let testControllerSalt = Data(repeating: 0x11, count: 32)

private func makeServer(
    configuration: HAPDataStreamServerConfiguration = HAPDataStreamServerConfiguration(
        helloTimeout: .seconds(3), preparedSessionTimeout: .seconds(3)
    )
) -> HAPDataStreamServer {
    HAPDataStreamServer(configuration: configuration)
}

/// Registers handlers that answer `dataSend.open` with a short recording: one initialization
/// event, a 10-byte fragment split into three chunks, and a final fragment marked end of stream.
private func installRecordingHandlers(
    on server: HAPDataStreamServer,
    recorder: HDSRecorder,
    fragmentChunkSize: Int = 4
) async {
    await server.setConnectionCloseHandler { id in
        Task { await recorder.recordClosedConnection(id) }
    }
    await server.setRequestHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.open) { connection, message in
        guard let id = message.id, let open = HDSOpenRequest(message: message) else {
            if let id = message.id {
                try? await connection.sendResponse(
                    protocolName: message.protocolName, topic: message.topic, requestID: id, status: .payloadError
                )
            }
            return
        }
        await recorder.recordOpen(open)
        do {
            try await connection.sendResponse(
                protocolName: HDSProtocolName.dataSend,
                topic: HDSTopic.open,
                requestID: id,
                status: .success,
                body: .dictionary(["status": .int(HDSStatus.success.rawValue)])
            )
            var events = HDSDataSend.dataEvents(
                streamID: open.streamID, dataType: .mediaInitialization, dataSequenceNumber: 1,
                data: Data("ftypmoov".utf8), endOfStream: false
            )
            events += HDSDataSend.dataEvents(
                streamID: open.streamID, dataType: .mediaFragment, dataSequenceNumber: 2,
                data: Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]), endOfStream: true, maxChunkSize: fragmentChunkSize
            )
            events += HDSDataSend.dataEvents(
                streamID: open.streamID, dataType: .mediaFragment, dataSequenceNumber: 3,
                data: Data("last".utf8), endOfStream: true, maxChunkSize: fragmentChunkSize
            )
            for event in events {
                try await connection.send(event)
            }
        } catch {
            // The test observes the missing messages through timeouts/failures.
        }
    }
    await server.setEventHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.ack) { _, message in
        if let ack = HDSDataSend.parseAckEvent(message) {
            await recorder.recordAck(streamID: ack.streamID, endOfStream: ack.endOfStream)
        }
    }
    await server.setEventHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.close) { _, message in
        if let close = HDSDataSend.parseCloseEvent(message) {
            await recorder.recordClose(streamID: close.streamID, reason: close.reason)
        }
    }
}

private func performSetup(server: HAPDataStreamServer, context: String? = nil) async throws -> (port: UInt16, response: HAPDataStreamSetupResponse) {
    let request = HAPDataStreamSetupRequest(controllerKeySalt: testControllerSalt)
    let responseData = try await server.handleSetupDataStreamTransportWrite(request.encoded, hapSharedSecret: testSharedSecret, context: context)
    let response = try HAPDataStreamSetupResponse.decode(responseData)
    guard response.status == .success, let port = response.listeningPort else {
        throw HAPDataStreamError.internalError("setup failed with \(response.status)")
    }
    return (port, response)
}

private func connectClient(port: UInt16, response: HAPDataStreamSetupResponse) async throws -> HDSTestClient {
    let accessorySalt = try #require(response.accessoryKeySalt)
    let keys = try HDSKeyMaterial.derive(
        hapSharedSecret: testSharedSecret,
        controllerKeySalt: testControllerSalt,
        accessoryKeySalt: accessorySalt
    )
    let client = HDSTestClient(port: port, keyMaterial: keys)
    try await client.start()
    return client
}

// MARK: - Tests

private func feedHKSVTestMedia(
    _ pipeline: HKSVRecordingPipeline,
    startFrameIndex: Int,
    frameCount: Int,
    startAudioChunkIndex: Int,
    audioChunkCount: Int
) async throws {
    var nextAudio = startAudioChunkIndex
    let audioEnd = startAudioChunkIndex + audioChunkCount
    func feedAudio(upTo frameEnd: Double) async throws {
        while nextAudio < audioEnd, Double(nextAudio - startAudioChunkIndex + 1) * 0.02 <= frameEnd + 1e-9 {
            let chunkIndex = nextAudio - startAudioChunkIndex
            let chunk = hksvRecordingSineChunk(sampleIndex: chunkIndex * 320, frameCount: 320, sampleRate: 16_000)
            try await pipeline.ingest(
                audio: chunk,
                timestamp: CMTime(value: CMTimeValue(chunkIndex * 320), timescale: 16_000)
            )
            nextAudio += 1
        }
    }
    for offset in 0..<frameCount {
        let frameIndex = startFrameIndex + offset
        try await pipeline.ingest(
            pixelBuffer: hksvMakePixelBuffer(width: 640, height: 360, frameIndex: frameIndex),
            timestamp: CMTime(value: CMTimeValue(frameIndex * 3_000), timescale: 90_000)
        )
        try await feedAudio(upTo: Double(frameIndex + 1) / 30.0)
    }
    try await feedAudio(upTo: .infinity)
}

@Suite("HAP Data Stream loopback", .serialized)
struct HKSVDataStreamLoopbackTests {
    @Test("handshake, concurrent dataSend streams and teardown over loopback TCP")
    func handshakeAndStreams() async throws {
        let recorder = HDSRecorder()
        let server = makeServer()
        await installRecordingHandlers(on: server, recorder: recorder)

        let (port, response) = try await performSetup(server: server)
        #expect(response.status == .success)
        #expect(response.accessoryKeySalt?.count == 32)
        #expect(response.accessoryKeySalt != testControllerSalt)
        #expect(response.listeningPort == port)
        let awaited1 = (await server.preparedSessionCount()) == 1
        #expect(awaited1)
        let awaited2 = (await server.activeConnectionCount()) == 0
        #expect(awaited2)

        let client = try await connectClient(port: port, response: response)

        // 1. control.hello handshake.
        try await client.send(HDSDataSend.helloRequest(id: 7))
        let helloResponse = try await client.receiveMessage()
        #expect(helloResponse.type == .response)
        #expect(helloResponse.protocolName == "control")
        #expect(helloResponse.topic == "hello")
        #expect(helloResponse.id == 7)
        #expect(helloResponse.status == .success)
        #expect(helloResponse.body == .dictionary([:]))
        await expectEventually {
            let prepared = await server.preparedSessionCount()
            let active = await server.activeConnectionCount()
            return prepared == 0 && active == 1
        }

        // 2. First recording stream (streamId 9) opened by request id 42.
        let sensorUUID = UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283")!
        try await client.send(HDSOpenRequest(streamID: 9, reason: "record").message(id: 42, sensorUUID: sensorUUID))
        let openResponse = try await client.receiveMessage()
        #expect(openResponse.type == .response)
        #expect(openResponse.protocolName == "dataSend")
        #expect(openResponse.topic == "open")
        #expect(openResponse.id == 42)
        #expect(openResponse.status == .success)
        #expect(openResponse.body["status"] == .int(0))

        // Initialization segment.
        let initEvent = try #require(HDSDataSend.parseDataEvent(try await client.receiveMessage()))
        #expect(initEvent.streamID == 9)
        #expect(initEvent.packets.count == 1)
        #expect(initEvent.packets[0].data == Data("ftypmoov".utf8))
        #expect(initEvent.packets[0].dataType == .mediaInitialization)
        #expect(initEvent.packets[0].dataSequenceNumber == 1)
        #expect(initEvent.packets[0].dataChunkSequenceNumber == 1)
        #expect(initEvent.packets[0].isLastDataChunk)
        #expect(initEvent.packets[0].dataTotalSize == 8)
        #expect(initEvent.endOfStream == nil)

        // 10-byte fragment split into 4 + 4 + 2 byte chunks.
        var chunks: [HDSDataSendEvent] = []
        for _ in 0..<3 {
            chunks.append(try #require(HDSDataSend.parseDataEvent(try await client.receiveMessage())))
        }
        #expect(chunks.map { $0.packets[0].data } == [Data([0, 1, 2, 3]), Data([4, 5, 6, 7]), Data([8, 9])])
        #expect(chunks.map { $0.packets[0].dataChunkSequenceNumber } == [1, 2, 3])
        #expect(chunks.map { $0.packets[0].dataTotalSize } == [10, nil, nil])
        #expect(chunks.map { $0.packets[0].isLastDataChunk } == [false, false, true])
        #expect(chunks.map { $0.endOfStream } == [nil, nil, true])
        #expect(chunks.allSatisfy { $0.streamID == 9 && $0.packets[0].dataType == .mediaFragment && $0.packets[0].dataSequenceNumber == 2 })

        // Final fragment marked end of stream.
        let lastEvent = try #require(HDSDataSend.parseDataEvent(try await client.receiveMessage()))
        #expect(lastEvent.streamID == 9)
        #expect(lastEvent.packets[0].data == Data("last".utf8))
        #expect(lastEvent.packets[0].dataSequenceNumber == 3)
        #expect(lastEvent.packets[0].isLastDataChunk)
        #expect(lastEvent.endOfStream == true)

        // 3. A second stream (streamId 10) opens on the same HDS connection while stream 9 is
        // still open: concurrent streams on one connection.
        try await client.send(HDSOpenRequest(streamID: 10, type: HDSOpenRequest.cameraSnapshotType, reason: "snapshot").message(id: 43))
        let secondOpenResponse = try await client.receiveMessage()
        #expect(secondOpenResponse.id == 43)
        #expect(secondOpenResponse.status == .success)
        var secondStreamMessages: [HDSDataSendEvent] = []
        for _ in 0..<5 {
            secondStreamMessages.append(try #require(HDSDataSend.parseDataEvent(try await client.receiveMessage())))
        }
        #expect(secondStreamMessages.allSatisfy { $0.streamID == 10 })
        #expect(secondStreamMessages.count == 5)

        // 4. Hub events: ack and close for both streams.
        try await client.send(HDSDataSend.ackEvent(streamID: 9, endOfStream: true))
        try await client.send(HDSDataSend.closeEvent(streamID: 9, reason: .normal))
        try await client.send(HDSDataSend.ackEvent(streamID: 10, endOfStream: true))
        try await client.send(HDSDataSend.closeEvent(streamID: 10, reason: .cancelled))
        await expectEventually {
            let ackCount = await recorder.acks.count
            let closeCount = await recorder.closes.count
            return ackCount == 2 && closeCount == 2
        }

        let opens = await recorder.opens
        #expect(opens.map(\.streamID) == [9, 10])
        #expect(opens[0].reason == "record")
        #expect(opens[0].metadata?["sensorUUID"]?.dataValue == HAPUUIDBytes.data(from: sensorUUID))
        #expect(opens[1].type == "ipcamera.snapshot")
        #expect(opens[1].reason == "snapshot")
        #expect(opens[1].metadata == nil)
        let recordedAcks = await recorder.acks
        #expect(recordedAcks.map(\.streamID) == [9, 10])
        #expect(recordedAcks.map(\.endOfStream) == [true, true])
        let recordedCloses = await recorder.closes
        #expect(recordedCloses.map(\.streamID) == [9, 10])
        #expect(recordedCloses.map(\.reason) == [.normal, .cancelled])

        // 5. Closing the controller connection closes the server-side connection.
        let awaited3 = (await client.sentFrames) == 7
        #expect(awaited3)
        let awaited4 = (await client.receivedFrames) == 13
        #expect(awaited4) // hello + open + 5 data + open + 5 data
        await client.close()
        await expectEventually {
            let closedCount = await recorder.closedConnectionIDs.count
            let active = await server.activeConnectionCount()
            return closedCount == 1 && active == 0
        }
        await server.stop()
    }

    @Test("server sends an error response for unhandled requests")
    func unhandledRequest() async throws {
        let recorder = HDSRecorder()
        let server = makeServer()
        await installRecordingHandlers(on: server, recorder: recorder)
        let (port, response) = try await performSetup(server: server)
        let client = try await connectClient(port: port, response: response)
        try await client.send(HDSDataSend.helloRequest(id: 1))
        _ = try await client.receiveMessage()

        // Request nobody handles: connection answers with status missingProtocol (5).
        try await client.send(.request(protocolName: "unknown", topic: "query", id: 99, body: .dictionary([:])))

        // An unknown event produces no response and leaves the connection usable.
        try await client.send(.event(protocolName: "unknown", topic: "notice", body: .dictionary([:])))

        let reply = try await client.receiveMessage()
        #expect(reply.type == .response)
        #expect(reply.protocolName == "unknown")
        #expect(reply.topic == "query")
        #expect(reply.id == 99)
        #expect(reply.status == .missingProtocol)
        #expect(reply.body == .dictionary([:]))

        // Connection is still alive: a follow-up open succeeds.
        try await client.send(HDSOpenRequest(streamID: 1).message(id: 5))
        let openResponse = try await client.receiveMessage()
        #expect(openResponse.id == 5)
        #expect(openResponse.status == .success)

        await client.close()
        await expectEventually { await recorder.closedConnectionIDs.count == 1 }
        await server.stop()
    }

    @Test("an ipcamera.snapshot open is answered with one JPEG packet")
    func snapshot() async throws {
        let server = makeServer()
        let handler = HKSVRecordingDataStreamHandler()
        let jpeg = Data([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
        await server.setRequestHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.open) { connection, message in
            await handler.handleOpenRequest(
                connection: connection,
                message: message,
                snapshotProvider: { _, width, height in width == 640 && height == 360 ? jpeg : nil }
            ) { _ in nil }
        }
        let (port, response) = try await performSetup(server: server, context: "camera")
        let client = try await connectClient(port: port, response: response)
        try await client.send(HDSDataSend.helloRequest(id: 1))
        _ = try await client.receiveMessage()

        let size = HDSValue.dictionary(["imageWidth": .int(640), "imageHeight": .int(360)])
        try await client.send(HDSOpenRequest(streamID: 4, type: HDSOpenRequest.cameraSnapshotType, reason: "snapshot", metadata: size).message(id: 5))
        let open = try await client.receiveMessage()
        #expect(open.status == .success)
        #expect(open.body["status"] == .int(0))
        let event = try #require(HDSDataSend.parseDataEvent(try await client.receiveMessage()))
        #expect(event.streamID == 4)
        #expect(event.endOfStream == true)
        #expect(event.packets.map(\.data) == [jpeg])
        #expect(event.packets[0].dataType == nil)
        #expect(event.packets[0].dataSequenceNumber == 1)
        #expect(event.packets[0].dataChunkSequenceNumber == 1)
        #expect(event.packets[0].isLastDataChunk)
        #expect(event.packets[0].dataTotalSize == jpeg.count)

        try await client.send(HDSOpenRequest(streamID: 6, type: HDSOpenRequest.cameraSnapshotType, reason: "snapshot").message(id: 7))
        #expect(try await client.receiveMessage().status == .protocolSpecificError)
        await client.close()
        await server.stop()
    }

    @Test("a first frame encrypted with the wrong key closes the connection")
    func wrongKeyClosesConnection() async throws {
        let recorder = HDSRecorder()
        let server = makeServer(configuration: HAPDataStreamServerConfiguration(
            helloTimeout: .seconds(3), preparedSessionTimeout: .milliseconds(400)
        ))
        await installRecordingHandlers(on: server, recorder: recorder)
        let (port, response) = try await performSetup(server: server)

        let wrongKeys = try HDSKeyMaterial.derive(
            hapSharedSecret: Data(repeating: 0xFF, count: 32),
            controllerKeySalt: testControllerSalt,
            accessoryKeySalt: try #require(response.accessoryKeySalt)
        )
        let client = HDSTestClient(port: port, keyMaterial: wrongKeys)
        try await client.start()
        try await client.send(HDSDataSend.helloRequest(id: 1))
        let awaited5 = await client.waitForServerClose()
        #expect(awaited5)
        await expectEventually { await recorder.closedConnectionIDs.count == 1 }
        let awaited6 = await recorder.opens.isEmpty
        #expect(awaited6)
        let awaited7 = (await server.activeConnectionCount()) == 0
        #expect(awaited7)
        // The prepared session was never consumed and expires on its own timer.
        await expectEventually { await server.preparedSessionCount() == 0 }
        await server.stop()
    }

    @Test("a connection whose first message is not control.hello is closed")
    func missingHelloClosesConnection() async throws {
        let recorder = HDSRecorder()
        let server = makeServer()
        await installRecordingHandlers(on: server, recorder: recorder)
        let (port, response) = try await performSetup(server: server)
        let client = try await connectClient(port: port, response: response)
        // Valid key, wrong first message.
        try await client.send(HDSOpenRequest(streamID: 1).message(id: 1))
        let awaited8 = await client.waitForServerClose()
        #expect(awaited8)
        await expectEventually { await recorder.closedConnectionIDs.count == 1 }
        let awaited9 = await recorder.opens.isEmpty
        #expect(awaited9)
        await server.stop()
    }

    @Test("a connection that sends no hello is closed after the hello timeout")
    func helloTimeout() async throws {
        let recorder = HDSRecorder()
        let server = makeServer(configuration: HAPDataStreamServerConfiguration(
            helloTimeout: .milliseconds(300), preparedSessionTimeout: .seconds(3)
        ))
        await installRecordingHandlers(on: server, recorder: recorder)
        let (port, response) = try await performSetup(server: server)
        let client = try await connectClient(port: port, response: response)
        let started = ContinuousClock.now
        await expectEventually(timeout: .seconds(4)) { await recorder.closedConnectionIDs.count == 1 }
        #expect(ContinuousClock.now - started >= .milliseconds(250))
        let awaited10 = (await server.activeConnectionCount()) == 0
        #expect(awaited10)
        await client.close()
        await server.stop()
    }

    @Test("a frame with an unexpected counter fails authentication and closes the connection")
    func wrongCounterClosesConnection() async throws {
        let recorder = HDSRecorder()
        let server = makeServer()
        await installRecordingHandlers(on: server, recorder: recorder)
        let (port, response) = try await performSetup(server: server)
        let client = try await connectClient(port: port, response: response)

        try await client.send(HDSDataSend.helloRequest(id: 1))
        _ = try await client.receiveMessage()

        // The next frame should use counter 1; send it with counter 7 instead.
        try await client.sendMessageWithCounter(
            HDSOpenRequest(streamID: 1).message(id: 2),
            key: client.keyMaterial.controllerToAccessoryKey,
            counter: 7
        )
        let awaited11 = await client.waitForServerClose()
        #expect(awaited11)
        await expectEventually { await recorder.closedConnectionIDs.count == 1 }
        let awaited12 = await recorder.opens.isEmpty
        #expect(awaited12)
        await server.stop()
    }

    @Test("setup returns busy when too many sessions are prepared")
    func setupBusy() async throws {
        let server = makeServer(configuration: HAPDataStreamServerConfiguration(
            helloTimeout: .seconds(3), preparedSessionTimeout: .seconds(3), maxPreparedSessions: 1
        ))
        let first = try await performSetup(server: server)
        #expect(first.response.status == .success)
        let awaited13 = (await server.preparedSessionCount()) == 1
        #expect(awaited13)

        let secondRequest = HAPDataStreamSetupRequest(controllerKeySalt: Data(repeating: 0x33, count: 32))
        let secondData = try await server.handleSetupDataStreamTransportWrite(
            secondRequest.encoded, hapSharedSecret: testSharedSecret
        )
        let second = try HAPDataStreamSetupResponse.decode(secondData)
        #expect(second.status == .busy)
        #expect(second.listeningPort == nil)
        #expect(second.accessoryKeySalt == nil)

        // Invalid transport type is a TLV-level error rather than a busy response.
        let badTransport = HAPDataStreamSetupRequest(transportType: 1, controllerKeySalt: testControllerSalt)
        await #expect(throws: HAPTLVError.self) {
            _ = try await server.handleSetupDataStreamTransportWrite(
                badTransport.encoded, hapSharedSecret: testSharedSecret
            )
        }
        await server.stop()
        let awaited14 = (await server.preparedSessionCount()) == 0
        #expect(awaited14)
    }

    @Test("two prepared sessions are matched by their key material, and the listener restarts after stop")
    func sessionMatching() async throws {
        let recorder = HDSRecorder()
        let server = makeServer()
        await installRecordingHandlers(on: server, recorder: recorder)

        // Prepare two sessions with different salts; only the second controller connects.
        let firstRequest = HAPDataStreamSetupRequest(controllerKeySalt: Data(repeating: 0x44, count: 32))
        let firstResponse = try HAPDataStreamSetupResponse.decode(
            try await server.handleSetupDataStreamTransportWrite(firstRequest.encoded, hapSharedSecret: testSharedSecret)
        )
        let secondRequest = HAPDataStreamSetupRequest(controllerKeySalt: Data(repeating: 0x55, count: 32))
        let secondResponse = try HAPDataStreamSetupResponse.decode(
            try await server.handleSetupDataStreamTransportWrite(secondRequest.encoded, hapSharedSecret: testSharedSecret)
        )
        #expect(firstResponse.listeningPort == secondResponse.listeningPort)
        let awaited15 = (await server.preparedSessionCount()) == 2
        #expect(awaited15)

        let keys = try HDSKeyMaterial.derive(
            hapSharedSecret: testSharedSecret,
            controllerKeySalt: Data(repeating: 0x55, count: 32),
            accessoryKeySalt: try #require(secondResponse.accessoryKeySalt)
        )
        let client = HDSTestClient(port: try #require(secondResponse.listeningPort), keyMaterial: keys)
        try await client.start()
        try await client.send(HDSDataSend.helloRequest(id: 3))
        let helloResponse = try await client.receiveMessage()
        #expect(helloResponse.id == 3)
        #expect(helloResponse.status == .success)
        // Only the matching prepared session was consumed; the other stays until its timeout.
        await expectEventually { await server.preparedSessionCount() == 1 }

        await client.close()
        await expectEventually { await recorder.closedConnectionIDs.count == 1 }
        await server.stop()

        // After stop, a new setup starts a fresh listener.
        let restarted = try await performSetup(server: server)
        #expect(restarted.response.status == .success)
        #expect(restarted.port != 0)
        await server.stop()
    }

    @Test("classic HKSV dataSend recording streams init, prebuffer and live fragments over HDS")
    func classicHKSVRecordingStream() async throws {
        let selected = HKSVSelectedRecordingConfiguration(
            recording: .default(prebufferMs: 1000, fragmentMs: 1000),
            video: HKSVVideoRecordingConfiguration(
                codecType: .h264,
                profiles: [2],
                levels: [2],
                bitrateKbps: 800,
                iframeIntervalMs: 1000,
                attributes: [HKSVVideoAttributes(width: 640, height: 360, frameRate: 30)]
            ),
            audio: HKSVAudioRecordingConfiguration(
                codecType: .aacLC,
                channels: 1,
                bitrateMode: .variable,
                sampleRates: [.khz16],
                maxAudioBitrateKbps: 64
            )
        )
        let configuration = try #require(HKSVRecordingPipelineConfiguration(selected: selected))
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)
        defer { Task { await pipeline.stop() } }
        let server = makeServer()
        let handler = HKSVRecordingDataStreamHandler()
        await server.setRequestHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.open) { connection, message in
            await handler.handleOpenRequest(connection: connection, message: message) { cameraID in
                cameraID == "cam-test" ? pipeline : nil
            }
        }
        await server.setEventHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.close) { connection, message in
            await handler.handleCloseEvent(connection: connection, message: message)
        }
        await server.setEventHandler(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.ack) { connection, message in
            await handler.handleAckEvent(connection: connection, message: message)
        }
        await server.setConnectionCloseHandler { connectionID in
            Task { await handler.connectionClosed(connectionID: connectionID) }
        }
        // Buffer 2.3 seconds before the hub opens the stream (init + two fragments).
        try await feedHKSVTestMedia(
            pipeline,
            startFrameIndex: 0,
            frameCount: 69,
            startAudioChunkIndex: 0,
            audioChunkCount: 115
        )

        let request = HAPDataStreamSetupRequest(controllerKeySalt: testControllerSalt)
        let response = try HAPDataStreamSetupResponse.decode(
            try await server.handleSetupDataStreamTransportWrite(
                request.encoded,
                hapSharedSecret: testSharedSecret,
                context: "cam-test"
            )
        )
        let port = try #require(response.listeningPort)
        let accessorySalt = try #require(response.accessoryKeySalt)
        let keys = try HDSKeyMaterial.derive(
            hapSharedSecret: testSharedSecret,
            controllerKeySalt: testControllerSalt,
            accessoryKeySalt: accessorySalt
        )
        let client = HDSTestClient(port: port, keyMaterial: keys)
        try await client.start()
        try await client.send(HDSDataSend.helloRequest(id: 1))
        #expect(try await client.receiveMessage().id == 1)

        // Hub opens a recording stream.
        try await client.send(HDSDataSend.openRequest(id: 42, streamID: 7))
        let openResponse = try await client.receiveMessage()
        #expect(openResponse.type == .response)
        #expect(openResponse.id == 42)
        #expect(openResponse.status == .success)
        #expect(openResponse.body["status"]?.intValue == 0)

        struct Reassembled {
            var dataType: HDSDataSendPacketType?
            var chunks: [UInt64: Data] = [:]
            var isComplete = false
        }
        var packets: [UInt64: Reassembled] = [:]

        func receiveDataEvent() async throws -> HDSDataSendEvent {
            let message = try await client.receiveMessage()
            let event = try #require(HDSDataSend.parseDataEvent(message))
            #expect(event.streamID == 7)
            #expect(event.packets.count == 1)
            let packet = try #require(event.packets.first)
            var entry = packets[packet.dataSequenceNumber] ?? Reassembled()
            if entry.dataType == nil { entry.dataType = packet.dataType }
            entry.chunks[packet.dataChunkSequenceNumber] = packet.data
            if packet.isLastDataChunk { entry.isComplete = true }
            packets[packet.dataSequenceNumber] = entry
            return event
        }

        // Init + at least two prebuffer fragments.
        var seenSequences: Set<UInt64> = []
        while !(seenSequences.contains(1) && seenSequences.contains(2) && seenSequences.contains(3)) {
            _ = try await receiveDataEvent()
            seenSequences = Set(packets.keys)
        }
        let initData = try #require(packets[1]?.chunks.values.first)
        #expect(packets[1]?.dataType == .mediaInitialization)
        let initText = String(decoding: initData, as: UTF8.self)
        #expect(initText.contains("ftyp") && initText.contains("moov") && initText.contains("avc1"))
        let firstFragment = try #require(packets[2]?.chunks.values.first)
        #expect(packets[2]?.dataType == .mediaFragment)
        #expect(String(decoding: firstFragment.dropFirst(4).prefix(4), as: UTF8.self) == "moof")

        // Motion continues: newly produced fragments arrive live with increasing sequence numbers.
        try await feedHKSVTestMedia(
            pipeline,
            startFrameIndex: 70,
            frameCount: 36,
            startAudioChunkIndex: 116,
            audioChunkCount: 60
        )
        var liveSequence: UInt64?
        while liveSequence == nil {
            _ = try await receiveDataEvent()
            liveSequence = packets.keys.filter { $0 >= 4 }.max()
        }
        let live = try #require(liveSequence.flatMap { packets[$0] })
        #expect(live.dataType == .mediaFragment)
        #expect(live.isComplete)

        // Hub closes the stream when motion stops.
        try await client.send(HDSDataSend.closeEvent(streamID: 7, reason: .normal))
        await expectEventually { await handler.activeStreamCount() == 0 }

        // Open a second stream; the accessory closes it with a reason when recording is disabled.
        try await client.send(HDSDataSend.openRequest(id: 43, streamID: 8))
        let secondOpen = try await client.receiveMessage()
        #expect(secondOpen.id == 43)
        #expect(secondOpen.status == .success)
        await handler.closeStream(cameraID: "cam-test", reason: .notAllowed)
        var sawClose = false
        while !sawClose {
            let message = try await client.receiveMessage()
            if let close = HDSDataSend.parseCloseEvent(message), close.streamID == 8 {
                #expect(close.reason == .notAllowed)
                sawClose = true
            }
        }
        await expectEventually { await handler.activeStreamCount() == 0 }

        // A stream open for a camera without an armed pipeline is refused with notAllowed.
        let otherRequest = HAPDataStreamSetupRequest(controllerKeySalt: Data(repeating: 0x66, count: 32))
        let otherResponse = try HAPDataStreamSetupResponse.decode(
            try await server.handleSetupDataStreamTransportWrite(
                otherRequest.encoded,
                hapSharedSecret: testSharedSecret,
                context: "cam-unknown"
            )
        )
        let otherKeys = try HDSKeyMaterial.derive(
            hapSharedSecret: testSharedSecret,
            controllerKeySalt: Data(repeating: 0x66, count: 32),
            accessoryKeySalt: try #require(otherResponse.accessoryKeySalt)
        )
        let otherClient = HDSTestClient(port: try #require(otherResponse.listeningPort), keyMaterial: otherKeys)
        try await otherClient.start()
        try await otherClient.send(HDSDataSend.helloRequest(id: 1))
        _ = try await otherClient.receiveMessage()
        try await otherClient.send(HDSDataSend.openRequest(id: 9, streamID: 99))
        let rejected = try await otherClient.receiveMessage()
        #expect(rejected.status == .protocolSpecificError)
        #expect(rejected.body["status"]?.intValue == HDSCloseReason.notAllowed.rawValue)
        await otherClient.close()
        await client.close()
        await server.stop()
    }
}
