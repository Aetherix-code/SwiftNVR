import Foundation

/// Packet data type in a `dataSend.data` recording packet (`metadata.dataType`).
public enum HDSDataSendPacketType: String, Sendable, Equatable {
    /// Initialization segment (`ftyp` + `moov`).
    case mediaInitialization
    /// Fragmented MP4 fragment (`prft` + `moof` + `mdat`).
    case mediaFragment
}

/// One packet dictionary inside a `dataSend.data` event.
public struct HDSDataPacket: Sendable, Equatable {
    public var data: Data
    /// `nil` for snapshot packets, which carry no `dataType` field.
    public var dataType: HDSDataSendPacketType?
    /// Starts at 1 for the initialization segment and increments for every fragment.
    public var dataSequenceNumber: UInt64
    /// Chunk number inside one packet, starting at 1.
    public var dataChunkSequenceNumber: UInt64
    public var isLastDataChunk: Bool
    /// Total packet size in bytes; carried on the first chunk only.
    public var dataTotalSize: Int?

    public init(
        data: Data,
        dataType: HDSDataSendPacketType?,
        dataSequenceNumber: UInt64,
        dataChunkSequenceNumber: UInt64 = 1,
        isLastDataChunk: Bool = true,
        dataTotalSize: Int? = nil
    ) {
        self.data = data
        self.dataType = dataType
        self.dataSequenceNumber = dataSequenceNumber
        self.dataChunkSequenceNumber = dataChunkSequenceNumber
        self.isLastDataChunk = isLastDataChunk
        self.dataTotalSize = dataTotalSize
    }

    /// Wire representation of one packet dictionary.
    public var value: HDSValue {
        var metadata: [String: HDSValue] = [
            "dataSequenceNumber": .int(Int64(bitPattern: dataSequenceNumber)),
            "isLastDataChunk": .bool(isLastDataChunk),
            "dataChunkSequenceNumber": .int(Int64(bitPattern: dataChunkSequenceNumber)),
        ]
        if let dataType { metadata["dataType"] = .string(dataType.rawValue) }
        if let dataTotalSize { metadata["dataTotalSize"] = .int(Int64(dataTotalSize)) }
        return .dictionary([
            "data": .data(data),
            "metadata": .dictionary(metadata),
        ])
    }

    public init?(value: HDSValue) {
        guard let data = value["data"]?.dataValue,
              let metadata = value["metadata"]?.dictionaryValue,
              let sequence = metadata["dataSequenceNumber"]?.intValue, sequence >= 0,
              let chunkSequence = metadata["dataChunkSequenceNumber"]?.intValue, chunkSequence >= 0,
              let isLast = metadata["isLastDataChunk"]?.boolValue else {
            return nil
        }
        self.data = data
        if let rawType = metadata["dataType"]?.stringValue {
            guard let dataType = HDSDataSendPacketType(rawValue: rawType) else { return nil }
            self.dataType = dataType
        } else {
            self.dataType = nil
        }
        self.dataSequenceNumber = UInt64(sequence)
        self.dataChunkSequenceNumber = UInt64(chunkSequence)
        self.isLastDataChunk = isLast
        if let total = metadata["dataTotalSize"]?.intValue, total >= 0 {
            self.dataTotalSize = Int(total)
        } else {
            self.dataTotalSize = nil
        }
    }
}

/// Parsed `dataSend.open` request.
public struct HDSOpenRequest: Sendable, Equatable {
    public var streamID: UInt64
    public var target: String
    public var type: String
    public var reason: String?
    public var metadata: HDSValue?

    public static let cameraRecordingType = "ipcamera.recording"
    public static let cameraSnapshotType = "ipcamera.snapshot"
    public static let controllerTarget = "controller"

    public init(
        streamID: UInt64,
        target: String = HDSOpenRequest.controllerTarget,
        type: String = HDSOpenRequest.cameraRecordingType,
        reason: String? = nil,
        metadata: HDSValue? = nil
    ) {
        self.streamID = streamID
        self.target = target
        self.type = type
        self.reason = reason
        self.metadata = metadata
    }

    public init?(message: HDSMessage) {
        guard message.type == .request,
              message.protocolName == HDSProtocolName.dataSend,
              message.topic == HDSTopic.open,
              let streamID = message.body["streamId"]?.intValue, streamID >= 0,
              let target = message.body["target"]?.stringValue,
              let type = message.body["type"]?.stringValue else {
            return nil
        }
        self.streamID = UInt64(streamID)
        self.target = target
        self.type = type
        self.reason = message.body["reason"]?.stringValue
        self.metadata = message.body["metadata"]
    }

    /// Recording packet request naming a sensor (metadata carries `sensorUUID` on multi-sensor
    /// cameras). `sensorUUID` is the 16 raw UUID bytes.
    public func message(id: UInt64, sensorUUID: UUID? = nil) -> HDSMessage {
        var body: [String: HDSValue] = [
            "target": .string(target),
            "type": .string(type),
            "streamId": .int(Int64(bitPattern: streamID)),
        ]
        if let reason { body["reason"] = .string(reason) }
        if var metadataDictionary = metadata?.dictionaryValue {
            if let sensorUUID { metadataDictionary["sensorUUID"] = .data(HAPUUIDBytes.data(from: sensorUUID)) }
            body["metadata"] = .dictionary(metadataDictionary)
        } else if let metadata {
            body["metadata"] = metadata
        } else if let sensorUUID {
            body["metadata"] = .dictionary(["sensorUUID": .data(HAPUUIDBytes.data(from: sensorUUID))])
        }
        return .request(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.open, id: id, body: .dictionary(body))
    }
}

/// Parsed `dataSend.data` event.
public struct HDSDataSendEvent: Sendable, Equatable {
    public var streamID: UInt64
    public var packets: [HDSDataPacket]
    public var endOfStream: Bool?

    public init(streamID: UInt64, packets: [HDSDataPacket], endOfStream: Bool? = nil) {
        self.streamID = streamID
        self.packets = packets
        self.endOfStream = endOfStream
    }

    public init?(message: HDSMessage) {
        guard message.type == .event,
              message.protocolName == HDSProtocolName.dataSend,
              message.topic == HDSTopic.data,
              let streamID = message.body["streamId"]?.intValue, streamID >= 0,
              let packetValues = message.body["packets"]?.arrayValue else {
            return nil
        }
        var packets: [HDSDataPacket] = []
        for packetValue in packetValues {
            guard let packet = HDSDataPacket(value: packetValue) else { return nil }
            packets.append(packet)
        }
        self.streamID = UInt64(streamID)
        self.packets = packets
        self.endOfStream = message.body["endOfStream"]?.boolValue
    }
}

/// Builders and parsers for the `dataSend` HDS protocol used by HKSV recordings and snapshots.
public enum HDSDataSend {
    /// Maximum payload per data packet chunk used by the reference implementation (256 KiB).
    public static let maxChunkSize = 0x40000

    // MARK: control.hello

    public static func helloRequest(id: UInt64) -> HDSMessage {
        .request(protocolName: HDSProtocolName.control, topic: HDSTopic.hello, id: id)
    }

    public static func helloResponse(requestID: UInt64) -> HDSMessage {
        .response(protocolName: HDSProtocolName.control, topic: HDSTopic.hello, id: requestID)
    }

    // MARK: dataSend.open

    public static func openRequest(
        id: UInt64,
        streamID: UInt64,
        type: String = HDSOpenRequest.cameraRecordingType,
        target: String = HDSOpenRequest.controllerTarget,
        reason: String? = nil,
        metadata: HDSValue? = nil
    ) -> HDSMessage {
        HDSOpenRequest(streamID: streamID, target: target, type: type, reason: reason, metadata: metadata).message(id: id)
    }

    /// Success response to `dataSend.open`: header status success and body `{ "status": 0 }`.
    public static func openResponse(requestID: UInt64, streamStatus: HDSStatus = .success) -> HDSMessage {
        .response(
            protocolName: HDSProtocolName.dataSend,
            topic: HDSTopic.open,
            id: requestID,
            status: .success,
            body: .dictionary(["status": .int(streamStatus.rawValue)])
        )
    }

    /// Refusal of `dataSend.open`: header status `.protocolSpecificError` and body
    /// `{ "status": closeReason }` (for example `.notAllowed`, `.busy` or `.unexpectedFailure`).
    public static func openProtocolErrorResponse(requestID: UInt64, reason: HDSCloseReason) -> HDSMessage {
        .response(
            protocolName: HDSProtocolName.dataSend,
            topic: HDSTopic.open,
            id: requestID,
            status: .protocolSpecificError,
            body: .dictionary(["status": .int(reason.rawValue)])
        )
    }

    // MARK: dataSend.data

    public static func dataEvent(streamID: UInt64, packets: [HDSDataPacket], endOfStream: Bool? = nil) -> HDSMessage {
        var body: [String: HDSValue] = [
            "streamId": .int(Int64(bitPattern: streamID)),
            "packets": .array(packets.map(\.value)),
        ]
        if let endOfStream { body["endOfStream"] = .bool(endOfStream) }
        return .event(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.data, body: .dictionary(body))
    }

    /// Splits one initialization segment or fragment into `dataSend.data` events of at most
    /// `maxChunkSize` bytes. `endOfStream` is set to true only on the last chunk of the last packet.
    public static func dataEvents(
        streamID: UInt64,
        dataType: HDSDataSendPacketType?,
        dataSequenceNumber: UInt64,
        data: Data,
        endOfStream: Bool,
        maxChunkSize: Int = HDSDataSend.maxChunkSize
    ) -> [HDSMessage] {
        let chunkSize = max(1, maxChunkSize)
        let total = data.count
        var events: [HDSMessage] = []
        var offset = 0
        var chunkSequence: UInt64 = 1
        repeat {
            let end = min(offset + chunkSize, total)
            let chunk = Data(data[(data.startIndex + offset)..<(data.startIndex + end)])
            let isLastChunk = end >= total
            let packet = HDSDataPacket(
                data: chunk,
                dataType: dataType,
                dataSequenceNumber: dataSequenceNumber,
                dataChunkSequenceNumber: chunkSequence,
                isLastDataChunk: isLastChunk,
                dataTotalSize: chunkSequence == 1 ? total : nil
            )
            events.append(dataEvent(
                streamID: streamID,
                packets: [packet],
                endOfStream: isLastChunk && endOfStream ? true : nil
            ))
            offset = end
            chunkSequence += 1
        } while offset < total
        return events
    }

    /// One JPEG snapshot as a single `dataSend.data` event (`dataSequenceNumber` and
    /// `dataChunkSequenceNumber` 1, `isLastDataChunk` and `endOfStream` true, no `dataType`).
    public static func snapshotEvents(streamID: UInt64, jpeg: Data, maxChunkSize: Int = HDSDataSend.maxChunkSize) -> [HDSMessage] {
        dataEvents(
            streamID: streamID,
            dataType: nil,
            dataSequenceNumber: 1,
            data: jpeg,
            endOfStream: true,
            maxChunkSize: maxChunkSize
        )
    }

    // MARK: dataSend.ack / dataSend.close

    public static func ackEvent(streamID: UInt64, endOfStream: Bool? = nil) -> HDSMessage {
        var body: [String: HDSValue] = ["streamId": .int(Int64(bitPattern: streamID))]
        if let endOfStream { body["endOfStream"] = .bool(endOfStream) }
        return .event(protocolName: HDSProtocolName.dataSend, topic: HDSTopic.ack, body: .dictionary(body))
    }

    public static func closeEvent(streamID: UInt64, reason: HDSCloseReason) -> HDSMessage {
        .event(
            protocolName: HDSProtocolName.dataSend,
            topic: HDSTopic.close,
            body: .dictionary([
                "streamId": .int(Int64(bitPattern: streamID)),
                "reason": .int(reason.rawValue),
            ])
        )
    }

    // MARK: Parsing

    public static func parseOpenRequest(_ message: HDSMessage) -> HDSOpenRequest? {
        HDSOpenRequest(message: message)
    }

    public static func parseDataEvent(_ message: HDSMessage) -> HDSDataSendEvent? {
        HDSDataSendEvent(message: message)
    }

    /// Parses a hub `dataSend.ack` event: `{ streamId, endOfStream? }`.
    public static func parseAckEvent(_ message: HDSMessage) -> (streamID: UInt64, endOfStream: Bool?)? {
        guard message.type == .event,
              message.protocolName == HDSProtocolName.dataSend,
              message.topic == HDSTopic.ack,
              let streamID = message.body["streamId"]?.intValue, streamID >= 0 else {
            return nil
        }
        return (UInt64(streamID), message.body["endOfStream"]?.boolValue)
    }

    /// Parses a hub `dataSend.close` event: `{ streamId, reason? }`. A non-numeric reason is
    /// treated like a missing one.
    public static func parseCloseEvent(_ message: HDSMessage) -> (streamID: UInt64, reason: HDSCloseReason?)? {
        guard message.type == .event,
              message.protocolName == HDSProtocolName.dataSend,
              message.topic == HDSTopic.close,
              let streamID = message.body["streamId"]?.intValue, streamID >= 0 else {
            return nil
        }
        let reason = message.body["reason"]?.intValue.flatMap { HDSCloseReason(rawValue: $0) }
        return (UInt64(streamID), reason)
    }
}
