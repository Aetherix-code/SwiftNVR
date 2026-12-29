import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// One object found in a frame, normalized to the frame with a top-left origin.
public struct Detection: Sendable, Hashable, Codable {
    public let objectClass: ObjectClass
    public let confidence: Double
    public let boundingBox: CGRect
    /// Recognized text for `.text` detections; `nil` otherwise.
    public let text: String?
    /// Secondary attributes, e.g. "face" on a person or a vehicle type label.
    public let tags: [String]

    public init(
        objectClass: ObjectClass,
        confidence: Double,
        boundingBox: CGRect,
        text: String? = nil,
        tags: [String] = []
    ) {
        self.objectClass = objectClass
        self.confidence = confidence
        self.boundingBox = boundingBox
        self.text = text
        self.tags = tags
    }

    public var confidenceText: String { String(format: "%.2f", confidence) }

    public var label: String { "\(objectClass.identifier) \(confidenceText)" }

    public func asBoundingBox() -> BoundingBox {
        BoundingBox(
            x: Double(boundingBox.minX),
            y: Double(boundingBox.minY),
            width: Double(boundingBox.width),
            height: Double(boundingBox.height),
            label: label
        )
    }
}

/// Apple-native object detection built entirely on the Vision framework's on-device models:
///
/// - Person  → `DetectHumanRectanglesRequest` (+ `DetectFaceRectanglesRequest` to add a
///             `face` tag when a face falls inside a person box; isolated faces are ignored)
/// - Animal  → `RecognizeAnimalsRequest` (cats, dogs)
/// - Text    → `RecognizeTextRequest`
/// - Vehicle → `GenerateObjectnessBasedSaliencyImageRequest` to propose object boxes, then
///             `ClassifyImageRequest` on each region to check for car/vehicle labels
///
/// Only the enabled classes run. Results are converted to top-left normalized coordinates,
/// filtered by confidence and minimum area, and sorted by confidence.
public struct VisionDetector: Sendable {
    public var enabledClasses: Set<ObjectClass>
    /// Fallback minimum confidence for classes without a per-class entry.
    public var minimumConfidence: Float
    /// Minimum Vision confidence per class; takes precedence over `minimumConfidence`.
    public var classConfidences: [ObjectClass: Double]
    /// Minimum box area as a percentage of the frame (e.g. `0.3` = 0.3%).
    public var minimumAreaPercent: Double

    public init(
        enabledClasses: Set<ObjectClass> = Set(ObjectClass.allCases),
        minimumConfidence: Float = 0.5,
        classConfidences: [ObjectClass: Double] = [:],
        minimumAreaPercent: Double = 0
    ) {
        self.enabledClasses = enabledClasses
        self.minimumConfidence = minimumConfidence
        self.classConfidences = classConfidences
        self.minimumAreaPercent = minimumAreaPercent
    }

    public init(settings: AppSettings) {
        self.init(
            enabledClasses: Set(settings.enabledObjects),
            minimumConfidence: Float(settings.confidence),
            classConfidences: settings.classConfidences,
            minimumAreaPercent: settings.minObjectSize
        )
    }

    private func threshold(for objectClass: ObjectClass) -> Double {
        classConfidences[objectClass] ?? Double(minimumConfidence)
    }

    // MARK: - Detection

    // The class passes are independent, so they run concurrently instead of
    // serially awaiting each model in turn.
    public func detect(in image: CGImage, orientation: CGImagePropertyOrientation = .up) async throws -> [Detection] {
        let detections = try await withVisionGate {
            async let people = enabledClasses.contains(.person) ? personDetections(in: image, orientation: orientation) : []
            async let animals = enabledClasses.contains(.animal) ? animalDetections(in: image, orientation: orientation) : []
            async let texts = enabledClasses.contains(.text) ? textDetections(in: image, orientation: orientation) : []
            async let vehicles = enabledClasses.contains(.vehicle) ? vehicleDetections(in: image, orientation: orientation) : []
            return try await people + animals + texts + vehicles
        }
        return postprocess(detections)
    }

    public func detect(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .up) async throws -> [Detection] {
        // CVPixelBuffer is not Sendable; the box lets the class passes run as
        // concurrent async lets. Vision reads the buffer; callers keep it alive
        // until detect returns, as before.
        let box = PixelBufferBox(buffer: pixelBuffer)
        let detections = try await withVisionGate {
            async let people = enabledClasses.contains(.person) ? personDetections(in: box.buffer, orientation: orientation) : []
            async let animals = enabledClasses.contains(.animal) ? animalDetections(in: box.buffer, orientation: orientation) : []
            async let texts = enabledClasses.contains(.text) ? textDetections(in: box.buffer, orientation: orientation) : []
            async let vehicles = enabledClasses.contains(.vehicle) ? vehicleDetections(in: box.buffer, orientation: orientation) : []
            return try await people + animals + texts + vehicles
        }
        return postprocess(detections)
    }

    /// Caps how many cameras run Vision at once. With a dozen cameras waking
    /// together, unbounded requests thrash the cores and latency explodes
    /// (measured: single 25 ms, 8 concurrent p95 619 ms). Excess callers wait
    /// here; their pipelines drop stale frames in the meantime, so waiting
    /// costs less than thrashing.
    private func withVisionGate<T>(_ body: () async throws -> T) async throws -> T {
        await VisionGate.shared.acquire()
        do {
            let result = try await body()
            await VisionGate.shared.release()
            return result
        } catch {
            await VisionGate.shared.release()
            throw error
        }
    }

    private actor VisionGate {
        static let shared = VisionGate()

        private let limit: Int
        private var running = 0
        private var waiters: [CheckedContinuation<Void, Never>] = []

        private init(limit: Int = VisionGate.defaultLimit) {
            self.limit = max(1, limit)
        }

        static var defaultLimit: Int {
            if let value = ProcessInfo.processInfo.environment["SWIFTNVR_VISION_CONCURRENCY"],
               let parsed = Int(value), parsed > 0 {
                return parsed
            }
            return 4
        }

        func acquire() async {
            if running < limit {
                running += 1
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            if let waiter = waiters.first {
                waiters.removeFirst()
                waiter.resume()
            } else {
                running = max(0, running - 1)
            }
        }
    }

    private struct PixelBufferBox: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    private func animalDetections(in image: CGImage, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let observations = try await RecognizeAnimalsRequest().perform(on: image, orientation: orientation)
        return observations.compactMap { observation in
            guard let label = observation.labels.max(by: { $0.confidence < $1.confidence }) else { return nil }
            // Observation confidence and the label distribution are independent
            // signals; multiplying them double-penalizes animals, so take the
            // stronger of the two instead.
            let confidence = max(Double(observation.confidence), Double(label.confidence))
            return makeDetection(.animal, confidence: confidence, from: observation.boundingBox)
        }
    }

    private func animalDetections(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let observations = try await RecognizeAnimalsRequest().perform(on: pixelBuffer, orientation: orientation)
        return observations.compactMap { observation in
            guard let label = observation.labels.max(by: { $0.confidence < $1.confidence }) else { return nil }
            // See the CGImage overload: take the stronger of the two signals.
            let confidence = max(Double(observation.confidence), Double(label.confidence))
            return makeDetection(.animal, confidence: confidence, from: observation.boundingBox)
        }
    }

    private func textDetections(in image: CGImage, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let observations = try await RecognizeTextRequest().perform(on: image, orientation: orientation)
        return observations.compactMap { observation in
            let transcript = observation.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { return nil }
            return makeDetection(.text, confidence: Double(observation.confidence), from: observation.boundingBox, text: transcript)
        }
    }

    private func textDetections(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let observations = try await RecognizeTextRequest().perform(on: pixelBuffer, orientation: orientation)
        return observations.compactMap { observation in
            let transcript = observation.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { return nil }
            return makeDetection(.text, confidence: Double(observation.confidence), from: observation.boundingBox, text: transcript)
        }
    }

    // MARK: - Vehicles (Apple Vision saliency + image classification)

    /// ImageNet-style labels that describe road vehicles. Apple Vision has no built-in vehicle
    /// bounding-box detector, so we combine objectness saliency boxes with region classification.
    private static let vehicleLabels: Set<String> = [
        "automobile", "car", "sportscar", "sports car", "vehicle", "convertible", "minivan",
        "pickup", "jeep", "cab", "limousine", "station wagon", "beach wagon", "moving van",
        "police van", "trailer truck", "tow truck", "truck", "bus", "school bus", "motorcycle",
        "bicycle", "suv", "coupe", "sedan", "hatchback", "van", "minibus", "fire engine",
    ]

    private func vehicleLabel(for results: [ClassificationObservation]) -> (confidence: Double, label: String)? {
        results
            .filter { Self.vehicleLabels.contains($0.identifier.lowercased()) }
            .max { $0.confidence < $1.confidence }
            .map { (Double($0.confidence), $0.identifier.lowercased()) }
    }

    /// Saliency can propose many regions; classifying all of them serially
    /// dominated detection latency (122 ms alone on a 640x360 frame with
    /// objects). Keep the strongest few and classify them concurrently.
    private static let maxVehicleRegions = 6

    private func classifyVehicleRegion(
        _ boundingBox: NormalizedRect, confidence: Float, in image: CGImage, orientation: CGImagePropertyOrientation
    ) async throws -> Detection? {
        var classify = ClassifyImageRequest()
        classify.regionOfInterest = boundingBox
        guard let match = vehicleLabel(for: try await classify.perform(on: image, orientation: orientation)) else { return nil }
        return makeDetection(.vehicle, confidence: max(match.confidence, Double(confidence)),
                             from: boundingBox, tags: [match.label])
    }

    private func classifyVehicleRegion(
        _ boundingBox: NormalizedRect, confidence: Float, in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation
    ) async throws -> Detection? {
        var classify = ClassifyImageRequest()
        classify.regionOfInterest = boundingBox
        guard let match = vehicleLabel(for: try await classify.perform(on: pixelBuffer, orientation: orientation)) else { return nil }
        return makeDetection(.vehicle, confidence: max(match.confidence, Double(confidence)),
                             from: boundingBox, tags: [match.label])
    }

    private func vehicleDetections(in image: CGImage, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let saliency = try await GenerateObjectnessBasedSaliencyImageRequest().perform(on: image, orientation: orientation)
        let candidates = saliency.salientObjects
            .filter { $0.boundingBox.width > 0.02 && $0.boundingBox.height > 0.02 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(Self.maxVehicleRegions)
        return try await withThrowingTaskGroup(of: Detection?.self) { group in
            for object in candidates {
                group.addTask { try await self.classifyVehicleRegion(object.boundingBox, confidence: object.confidence, in: image, orientation: orientation) }
            }
            var detections: [Detection] = []
            for try await detection in group { if let detection { detections.append(detection) } }
            return detections
        }
    }

    private func vehicleDetections(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let saliency = try await GenerateObjectnessBasedSaliencyImageRequest().perform(on: pixelBuffer, orientation: orientation)
        let candidates = saliency.salientObjects
            .filter { $0.boundingBox.width > 0.02 && $0.boundingBox.height > 0.02 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(Self.maxVehicleRegions)
        let box = PixelBufferBox(buffer: pixelBuffer)
        return try await withThrowingTaskGroup(of: Detection?.self) { group in
            for object in candidates {
                group.addTask { try await self.classifyVehicleRegion(object.boundingBox, confidence: object.confidence, in: box.buffer, orientation: orientation) }
            }
            var detections: [Detection] = []
            for try await detection in group { if let detection { detections.append(detection) } }
            return detections
        }
    }

    // MARK: - Geometry & filtering

    private func makeDetection(
        _ objectClass: ObjectClass,
        confidence: Double,
        from normalized: NormalizedRect,
        text: String? = nil,
        tags: [String] = []
    ) -> Detection {
        Detection(
            objectClass: objectClass,
            confidence: confidence,
            boundingBox: Self.topLeftNormalizedRect(from: normalized),
            text: text,
            tags: tags
        )
    }

    // MARK: - People (+ face attribute)

    private func personDetections(in image: CGImage, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let humans = try await DetectHumanRectanglesRequest().perform(on: image, orientation: orientation)
        // Faces only matter as a tag on a person; skip the second pass on empty scenes.
        guard !humans.isEmpty else { return [] }
        let faces = try await DetectFaceRectanglesRequest().perform(on: image, orientation: orientation)
        let faceBoxes = faces.map { Self.topLeftNormalizedRect(from: $0.boundingBox) }
        return humans.map { observation in
            let box = Self.topLeftNormalizedRect(from: observation.boundingBox)
            let hasFace = faceBoxes.contains { Self.face($0, belongsTo: box) }
            return makeDetection(
                .person,
                confidence: Double(observation.confidence),
                from: observation.boundingBox,
                tags: hasFace ? ["face"] : []
            )
        }
    }

    private func personDetections(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) async throws -> [Detection] {
        let humans = try await DetectHumanRectanglesRequest().perform(on: pixelBuffer, orientation: orientation)
        // Faces only matter as a tag on a person; skip the second pass on empty scenes.
        guard !humans.isEmpty else { return [] }
        let faces = try await DetectFaceRectanglesRequest().perform(on: pixelBuffer, orientation: orientation)
        let faceBoxes = faces.map { Self.topLeftNormalizedRect(from: $0.boundingBox) }
        return humans.map { observation in
            let box = Self.topLeftNormalizedRect(from: observation.boundingBox)
            let hasFace = faceBoxes.contains { Self.face($0, belongsTo: box) }
            return makeDetection(
                .person,
                confidence: Double(observation.confidence),
                from: observation.boundingBox,
                tags: hasFace ? ["face"] : []
            )
        }
    }

    /// A face belongs to a person when its center is inside the person box (with a small margin)
    /// or when a significant part of the face box overlaps the person box.
    private static func face(_ face: CGRect, belongsTo person: CGRect) -> Bool {
        let marginX = person.width * 0.08
        let marginY = person.height * 0.08
        let expanded = person.insetBy(dx: -marginX, dy: -marginY)
        let center = CGPoint(x: face.midX, y: face.midY)
        if expanded.contains(center) { return true }
        let intersection = face.intersection(person)
        guard !intersection.isNull else { return false }
        return intersection.width * intersection.height >= face.width * face.height * 0.3
    }

    /// Vision uses a bottom-left normalized origin; views and `BoundingBox` use top-left.
    static func topLeftNormalizedRect(from normalized: NormalizedRect) -> CGRect {
        let rect = normalized.cgRect
        let x = min(max(rect.minX, 0), 1)
        let y = min(max(1 - rect.maxY, 0), 1)
        let width = min(max(rect.width, 0), 1 - x)
        let height = min(max(rect.height, 0), 1 - y)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func postprocess(_ detections: [Detection]) -> [Detection] {
        let filtered = detections
            .filter { $0.confidence >= threshold(for: $0.objectClass) }
            .filter { $0.boundingBox.width > 0 && $0.boundingBox.height > 0 }
            .filter { Double($0.boundingBox.width * $0.boundingBox.height) * 100 >= minimumAreaPercent }
            .sorted { $0.confidence > $1.confidence }

        // Vision can return several overlapping observations for the same object/text; keep
        // only the highest-confidence one per class + text + region.
        var kept: [Detection] = []
        for detection in filtered {
            let duplicate = kept.contains { existing in
                existing.objectClass == detection.objectClass
                    && (existing.text ?? "") == (detection.text ?? "")
                    && Self.nearDuplicate(existing.boundingBox, detection.boundingBox)
            }
            if !duplicate { kept.append(detection) }
        }
        return kept
    }

    private static func nearDuplicate(_ a: CGRect, _ b: CGRect) -> Bool {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return false }
        let intersectionArea = intersection.width * intersection.height
        let union = a.width * a.height + b.width * b.height - intersectionArea
        if union > 0, intersectionArea / union > 0.4 { return true }
        let smaller = min(a.width * a.height, b.width * b.height)
        return smaller > 0 && intersectionArea / smaller > 0.6
    }
}
