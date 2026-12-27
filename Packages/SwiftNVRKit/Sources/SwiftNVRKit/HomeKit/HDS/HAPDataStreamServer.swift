import Foundation
import Network

// MARK: - Public support types

/// Server tuning parameters.
public struct HAPDataStreamServerConfiguration: Sendable, Equatable {
    /// How long a freshly accepted TCP connection may take to identify itself and send the
    /// `control.hello` request.
    public var helloTimeout: Duration
    /// How long a prepared session waits for its controller to connect (reference: 10 seconds).
    public var preparedSessionTimeout: Duration
    /// Maximum number of prepared-but-not-yet-connected sessions.
    public var maxPreparedSessions: Int
    /// Maximum number of concurrent HDS TCP connections.
    public var maxConnections: Int

    public init(
        helloTimeout: Duration = .seconds(10),
        preparedSessionTimeout: Duration = .seconds(10),
        maxPreparedSessions: Int = 8,
        maxConnections: Int = 16
    ) {
        self.helloTimeout = helloTimeout
        self.preparedSessionTimeout = preparedSessionTimeout
        self.maxPreparedSessions = maxPreparedSessions
        self.maxConnections = maxConnections
    }
}

/// A prepared HomeKit Data Stream session: the answer to a `Setup Data Stream Transport` write.
public struct HAPDataStreamPreparedSession: Sendable, Equatable {
    public let id: UUID
    /// TCP port the accessory's HDS listener accepts the controller's connection on.
    public let port: UInt16
    public let accessoryKeySalt: Data
    public let keyMaterial: HDSKeyMaterial
    /// Opaque owner tag supplied by the accessory (for camera HDS, the camera ID), exposed to
    /// HDS message handlers on the identified connection.
    public let context: String?

    public init(
        id: UUID,
        port: UInt16,
        accessoryKeySalt: Data,
        keyMaterial: HDSKeyMaterial,
        context: String? = nil
    ) {
        self.id = id
        self.port = port
        self.accessoryKeySalt = accessoryKeySalt
        self.keyMaterial = keyMaterial
        self.context = context
    }
}

/// Result of matching the first HDS frame to a prepared session.
struct HAPDataStreamIdentifiedSession: Sendable {
    let sessionID: UUID
    let keyMaterial: HDSKeyMaterial
    let context: String?
}

/// Handler for incoming HDS events and requests.
public typealias HAPDataStreamMessageHandler = @Sendable (HAPDataStreamConnection, HDSMessage) async -> Void

// MARK: - Server

/// HomeKit Data Stream (HDS) server transport.
///
/// HDS runs over its own TCP connection, not on the HAP HTTP port. The controller learns the port
/// and the two key salts from the `Setup Data Stream Transport` write response (see
/// ``HAPDataStreamSetupResponse``), opens a TCP connection, and immediately sends encrypted
/// frames keyed with ``HDSKeyMaterial``. The first frame must be a `control.hello` request.
///
/// Typical use from the app's HAP delegate:
///
/// ```swift
/// let responseTLV = try await hdsServer.handleSetupDataStreamTransportWrite(
///     value, hapSharedSecret: pairVerifySharedSecret
/// )
/// ```
///
/// The HAP core in this repository does not expose the Pair Verify shared secret of a HAP
/// connection to the delegate, so the app must supply it; HDS key derivation cannot be performed
/// from the derived HAP session keys.
///
/// Event and request handlers are registered per `(protocol, topic)`:
/// ```swift
/// await server.setRequestHandler(protocolName: "dataSend", topic: "open") { connection, message in
///     // Validate HDSOpenRequest(message: message) and answer with
///     // connection.send(HDSDataSend.openResponse(requestID: id))
/// }
/// await server.setEventHandler(protocolName: "dataSend", topic: "ack") { connection, message in ... }
/// await server.setEventHandler(protocolName: "dataSend", topic: "close") { connection, message in ... }
/// ```
public actor HAPDataStreamServer {
    public let configuration: HAPDataStreamServerConfiguration

    private let networkQueue: DispatchQueue
    private var listener: NWListener?
    private var listeningPort: UInt16?
    private var listenerStartTask: Task<UInt16, Error>?

    private struct PreparedEntry {
        let session: HAPDataStreamPreparedSession
        let timeoutTask: Task<Void, Never>
    }

    private var preparedSessions: [UUID: PreparedEntry] = [:]
    private var connections: [UUID: HAPDataStreamConnection] = [:]

    private struct HandlerKey: Hashable {
        let protocolName: String
        let topic: String
    }

    private var eventHandlers: [HandlerKey: HAPDataStreamMessageHandler] = [:]
    private var requestHandlers: [HandlerKey: HAPDataStreamMessageHandler] = [:]
    private var closeHandler: (@Sendable (UUID) -> Void)?

    public init(configuration: HAPDataStreamServerConfiguration = HAPDataStreamServerConfiguration()) {
        self.configuration = configuration
        self.networkQueue = DispatchQueue(label: "com.swiftnvr.hap-datastream", qos: .userInitiated)
    }

    // MARK: Handler registration

    /// Registers (or removes, with nil) the handler for incoming events of `protocolName.topic`.
    public func setEventHandler(protocolName: String, topic: String, handler: HAPDataStreamMessageHandler?) {
        let key = HandlerKey(protocolName: protocolName, topic: topic)
        eventHandlers[key] = handler
    }

    /// Registers (or removes, with nil) the handler for incoming requests of `protocolName.topic`.
    /// The handler is responsible for answering the request with
    /// ``HAPDataStreamConnection/sendResponse(protocolName:topic:requestID:status:body:)``.
    public func setRequestHandler(protocolName: String, topic: String, handler: HAPDataStreamMessageHandler?) {
        let key = HandlerKey(protocolName: protocolName, topic: topic)
        requestHandlers[key] = handler
    }

    /// Called with the connection ID whenever an HDS connection closes.
    public func setConnectionCloseHandler(_ handler: (@Sendable (UUID) -> Void)?) {
        closeHandler = handler
    }

    // MARK: Session setup

    /// Ensures the HDS TCP listener is running and returns its port.
    public func listenerPort() async throws -> UInt16 {
        try await ensureListener()
    }

    /// Prepares an HDS session for a `Start Session` setup request.
    ///
    /// - Parameters:
    ///   - hapSharedSecret: The 32-byte Pair Verify shared secret of the HAP connection that
    ///     received `Setup Data Stream Transport`.
    ///   - controllerKeySalt: The 32-byte salt from the setup write.
    public func prepareSession(
        hapSharedSecret: Data,
        controllerKeySalt: Data,
        context: String? = nil
    ) async throws -> HAPDataStreamPreparedSession {
        if preparedSessions.count >= configuration.maxPreparedSessions {
            throw HAPDataStreamError.sessionLimitReached
        }
        let port = try await ensureListener()
        let accessoryKeySalt = HAPCrypto.randomBytes(HAPDataStreamSetupRequest.keySaltLength)
        let keyMaterial = try HDSKeyMaterial.derive(
            hapSharedSecret: hapSharedSecret,
            controllerKeySalt: controllerKeySalt,
            accessoryKeySalt: accessoryKeySalt
        )
        let id = UUID()
        let session = HAPDataStreamPreparedSession(
            id: id,
            port: port,
            accessoryKeySalt: accessoryKeySalt,
            keyMaterial: keyMaterial,
            context: context
        )
        let timeout = configuration.preparedSessionTimeout
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.expirePreparedSession(id)
        }
        preparedSessions[id] = PreparedEntry(session: session, timeoutTask: timeoutTask)
        return session
    }

    /// Decodes a `Setup Data Stream Transport` write, prepares a session and returns the encoded
    /// write response TLV. TLV validation errors are thrown; session failures produce an error
    /// response TLV (`busy` or `genericError`).
    public func handleSetupDataStreamTransportWrite(
        _ writeValue: Data,
        hapSharedSecret: Data,
        context: String? = nil
    ) async throws -> Data {
        let request = try HAPDataStreamSetupRequest.decode(writeValue)
        guard request.transportType == HAPDataStreamSetupRequest.transportTypeHomeKitDataStream else {
            throw HAPTLVError.invalidValue(
                field: "Setup Data Stream Transport.Transport Type",
                value: "\(request.transportType)"
            )
        }
        do {
            let session = try await prepareSession(
                hapSharedSecret: hapSharedSecret,
                controllerKeySalt: request.controllerKeySalt,
                context: context
            )
            let response = HAPDataStreamSetupResponse(
                status: .success,
                listeningPort: session.port,
                accessoryKeySalt: session.accessoryKeySalt
            )
            return response.encoded
        } catch HAPDataStreamError.sessionLimitReached {
            return HAPDataStreamSetupResponse(status: .busy).encoded
        } catch {
            return HAPDataStreamSetupResponse(status: .genericError).encoded
        }
    }

    /// Stops the listener, drops prepared sessions and closes all connections.
    public func stop() async {
        for entry in preparedSessions.values { entry.timeoutTask.cancel() }
        preparedSessions.removeAll()
        let active = Array(connections.values)
        for connection in active { await connection.close() }
        listenerStartTask?.cancel()
        listenerStartTask = nil
        listener?.cancel()
        listener = nil
        listeningPort = nil
    }

    /// Number of currently open HDS connections.
    public func activeConnectionCount() -> Int {
        connections.count
    }

    /// Number of prepared sessions waiting for a TCP connection.
    public func preparedSessionCount() -> Int {
        preparedSessions.count
    }

    // MARK: Listener

    private func ensureListener() async throws -> UInt16 {
        if let listeningPort, listener != nil { return listeningPort }
        if let listenerStartTask { return try await listenerStartTask.value }
        let task = Task { try await self.startListener() }
        listenerStartTask = task
        do {
            let port = try await task.value
            listenerStartTask = nil
            return port
        } catch {
            listenerStartTask = nil
            throw error
        }
    }

    private func startListener() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let newListener = try NWListener(using: parameters)
        let queue = networkQueue
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = HDSOnceContinuation<UInt16>(continuation)
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let rawPort = newListener.port?.rawValue {
                        once.resume(.success(rawPort))
                    } else {
                        once.resume(.failure(HAPDataStreamError.internalError("HDS listener has no port")))
                    }
                case .failed(let error):
                    once.resume(.failure(error))
                case .cancelled:
                    once.resume(.failure(HAPDataStreamError.connectionClosed))
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                Task { await self.accept(connection) }
            }
            newListener.start(queue: queue)
        }
        listener = newListener
        listeningPort = port
        return port
    }

    private func accept(_ connection: NWConnection) async {
        guard connections.count < configuration.maxConnections, !preparedSessions.isEmpty else {
            connection.cancel()
            return
        }
        let id = UUID()
        let hdsConnection = HAPDataStreamConnection(
            id: id,
            connection: connection,
            server: self,
            queue: networkQueue,
            helloTimeout: configuration.helloTimeout
        )
        connections[id] = hdsConnection
        await hdsConnection.start()
    }

    // MARK: Connection callbacks

    /// Tries each prepared session's controller-to-accessory key against the first frame
    /// (counter 0). The matching session is consumed.
    func identify(frame: HDSRawFrame) -> HAPDataStreamIdentifiedSession? {
        guard frame.payloadType == HDSFrameCodec.payloadType else { return nil }
        for (id, entry) in preparedSessions {
            do {
                _ = try HDSFrameCodec.decryptFrame(
                    payloadType: frame.payloadType,
                    payloadLength: frame.payloadLength,
                    header: frame.header,
                    ciphertextAndTag: frame.ciphertextAndTag,
                    key: entry.session.keyMaterial.controllerToAccessoryKey,
                    counter: 0
                )
            } catch {
                continue
            }
            entry.timeoutTask.cancel()
            preparedSessions.removeValue(forKey: id)
            return HAPDataStreamIdentifiedSession(
                sessionID: id,
                keyMaterial: entry.session.keyMaterial,
                context: entry.session.context
            )
        }
        return nil
    }

    func dispatch(connection: HAPDataStreamConnection, message: HDSMessage) async {
        let key = HandlerKey(protocolName: message.protocolName, topic: message.topic)
        switch message.type {
        case .event:
            if let handler = eventHandlers[key] {
                await handler(connection, message)
            }
        case .request:
            guard let id = message.id else { return }
            if let handler = requestHandlers[key] {
                await handler(connection, message)
            } else {
                try? await connection.sendResponse(
                    protocolName: message.protocolName,
                    topic: message.topic,
                    requestID: id,
                    status: .missingProtocol,
                    body: .dictionary([:])
                )
            }
        case .response:
            // The accessory never sends HDS requests, so responses are ignored.
            break
        }
    }

    func connectionClosed(connectionID: UUID) {
        connections.removeValue(forKey: connectionID)
        closeHandler?(connectionID)
    }

    private func expirePreparedSession(_ id: UUID) {
        preparedSessions.removeValue(forKey: id)
    }
}

// MARK: - Connection

/// One HomeKit Data Stream TCP connection.
///
/// Lifecycle (mirrors the reference implementation):
/// 1. The connection starts unidentified. The first frame is trial-decrypted against each
///    prepared session's controller-to-accessory key; a mismatch closes the connection.
/// 2. The first message must be a `control.hello` request, which is answered with a
///    `control.hello` response (status 0). A 10 second timer covers both steps.
/// 3. Subsequent messages are dispatched to the server's handlers. Events are one-way; requests
///    are answered through ``sendResponse(protocolName:topic:requestID:status:body:)``.
/// 4. Each direction uses its own key and a monotonically increasing frame counter starting at 0.
public actor HAPDataStreamConnection {
    public nonisolated let id: UUID
    /// Remote endpoint description, for diagnostics.
    public nonisolated let remoteAddress: String

    private enum State {
        case unidentified
        case expectingHello
        case ready
        case closed
    }

    private let connection: NWConnection
    private let server: HAPDataStreamServer
    private let queue: DispatchQueue
    private let helloTimeout: Duration

    private var frameBuffer = HDSFrameBuffer()
    private var keyMaterial: HDSKeyMaterial?
    /// Owner tag of the prepared session that authenticated this connection (camera ID for HDS
    /// sessions prepared by a camera's `Setup Data Stream Transport` handler).
    public private(set) var sessionContext: String?
    private var readCounter: UInt64 = 0
    private var writeCounter: UInt64 = 0
    private var state: State = .unidentified
    private var receiveTask: Task<Void, Never>?
    private var helloTask: Task<Void, Never>?

    init(id: UUID, connection: NWConnection, server: HAPDataStreamServer, queue: DispatchQueue, helloTimeout: Duration) {
        self.id = id
        self.remoteAddress = String(describing: connection.endpoint)
        self.connection = connection
        self.server = server
        self.queue = queue
        self.helloTimeout = helloTimeout
    }

    // MARK: Public API

    /// True once `control.hello` has been answered and messages can be sent.
    public var isReady: Bool { state == .ready }

    /// Number of encrypted frames decrypted from the controller so far.
    public var receivedFrameCount: UInt64 { readCounter }

    /// Number of encrypted frames sent to the controller so far.
    public var sentFrameCount: UInt64 { writeCounter }

    /// Sends an HDS event. Throws when the connection is not ready or the socket fails.
    public func sendEvent(protocolName: String, topic: String, body: HDSValue = .dictionary([:])) async throws {
        try await send(.event(protocolName: protocolName, topic: topic, body: body))
    }

    /// Sends the response to a controller request.
    public func sendResponse(
        protocolName: String,
        topic: String,
        requestID: UInt64,
        status: HDSStatus = .success,
        body: HDSValue = .dictionary([:])
    ) async throws {
        try await send(.response(protocolName: protocolName, topic: topic, id: requestID, status: status, body: body))
    }

    /// Sends an already-built HDS message.
    public func send(_ message: HDSMessage) async throws {
        guard state == .ready, let key = keyMaterial?.accessoryToControllerKey else {
            throw HAPDataStreamError.notReady
        }
        let payload = message.encodedPayload
        let frame = try HDSFrameCodec.encodeFrame(payload: payload, key: key, counter: writeCounter)
        writeCounter += 1
        try await writeFrame(frame)
    }

    /// Closes the connection and cancels its tasks.
    public func close() async {
        await closeInternal()
    }

    // MARK: Lifecycle

    func start() {
        connection.start(queue: queue)
        receiveTask = Task { await self.receiveLoop() }
        let timeout = helloTimeout
        helloTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.helloTimedOut()
        }
    }

    private func helloTimedOut() async {
        if state == .unidentified || state == .expectingHello {
            await closeInternal()
        }
    }

    private func closeInternal() async {
        guard state != .closed else { return }
        state = .closed
        receiveTask?.cancel()
        helloTask?.cancel()
        connection.cancel()
        await server.connectionClosed(connectionID: id)
    }

    private func receiveLoop() async {
        while state != .closed {
            let chunk: (data: Data?, isComplete: Bool)
            do {
                chunk = try await receiveChunk()
            } catch {
                break
            }
            if let data = chunk.data, !data.isEmpty {
                do {
                    try await processInbound(data)
                } catch {
                    break
                }
            }
            if chunk.isComplete { break }
        }
        await closeInternal()
    }

    private func receiveChunk() async throws -> (data: Data?, isComplete: Bool) {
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

    private func writeFrame(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func processInbound(_ data: Data) async throws {
        frameBuffer.append(data)
        while let frame = try frameBuffer.nextFrame() {
            if state == .closed { return }
            guard frame.payloadType == HDSFrameCodec.payloadType else { continue }

            if state == .unidentified {
                guard let identified = await server.identify(frame: frame) else {
                    throw HAPDataStreamError.authenticationFailed
                }
                keyMaterial = identified.keyMaterial
                sessionContext = identified.context
                readCounter = 0
                writeCounter = 0
                state = .expectingHello
            }

            let plaintext = try decrypt(frame)
            readCounter += 1
            let message = try HDSMessage(decodingPayload: plaintext)

            if state == .expectingHello {
                guard message.type == .request,
                      message.protocolName == HDSProtocolName.control,
                      message.topic == HDSTopic.hello,
                      let requestID = message.id else {
                    throw HAPDataStreamError.invalidPayload("first HDS message is not a control.hello request")
                }
                helloTask?.cancel()
                helloTask = nil
                state = .ready
                try await send(HDSDataSend.helloResponse(requestID: requestID))
                continue
            }

            await server.dispatch(connection: self, message: message)
        }
    }

    private func decrypt(_ frame: HDSRawFrame) throws -> Data {
        guard let key = keyMaterial?.controllerToAccessoryKey else {
            throw HAPDataStreamError.notIdentified
        }
        return try HDSFrameCodec.decryptFrame(
            payloadType: frame.payloadType,
            payloadLength: frame.payloadLength,
            header: frame.header,
            ciphertextAndTag: frame.ciphertextAndTag,
            key: key,
            counter: readCounter
        )
    }
}

// MARK: - Internal helpers

/// Resumes a continuation exactly once from Network.framework callback queues.
private final class HDSOnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let pending {
            pending.resume(with: result)
        }
    }
}
