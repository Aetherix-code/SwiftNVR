import CoreGraphics
import CoreVideo
import Foundation

/// Apple-native generic motion detection: adaptive background model on a downsampled luma grid,
/// followed by connected-component grouping into normalized bounding boxes. No third-party
/// models or frameworks.
public struct MotionDetector: Sendable {
    public var gridWidth: Int
    public var gridHeight: Int
    /// Per-cell luma difference (0...255) required to count as changed.
    public var pixelThreshold: Int
    /// Background adaptation rate for unchanged cells.
    public var learningRate: Double
    /// Minimum number of changed cells in a connected component.
    public var minimumCells: Int
    /// Minimum number of changed cells across the frame before any motion is reported.
    public var minimumTotalCells: Int

    /// Floating-point background model. Using UInt8 previously caused a rounding dead zone:
    /// small learning steps rounded back to the old value, so a static illumination change
    /// (light, IR mode, shadow) stayed "active" forever and kept emitting Motion forever.
    private var background: [Double]?

    public init(
        gridWidth: Int = 64,
        gridHeight: Int = 48,
        pixelThreshold: Int = 22,
        learningRate: Double = 0.04,
        minimumCells: Int = 4,
        minimumTotalCells: Int = 8
    ) {
        self.gridWidth = max(8, gridWidth)
        self.gridHeight = max(6, gridHeight)
        self.pixelThreshold = max(4, pixelThreshold)
        self.learningRate = min(max(learningRate, 0.001), 0.5)
        self.minimumCells = max(1, minimumCells)
        self.minimumTotalCells = max(1, minimumTotalCells)
    }

    /// Resets the background model, e.g. after a stream reconnect.
    public mutating func reset() {
        background = nil
    }

    public mutating func detect(
        in pixelBuffer: CVPixelBuffer,
        minimumAreaPercent: Double = 0
    ) -> [Detection] {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isBiPlanar420 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard format == kCVPixelFormatType_32BGRA || isBiPlanar420 else {
            return []
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return [] }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let bytesPerRow: Int
        let pixels: UnsafeMutablePointer<UInt8>
        if isBiPlanar420 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return [] }
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            pixels = base.assumingMemoryBound(to: UInt8.self)
        } else {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
            bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            pixels = base.assumingMemoryBound(to: UInt8.self)
        }

        let gw = gridWidth
        let gh = gridHeight
        var luma = [Int](repeating: 0, count: gw * gh)

        // Average four samples per cell (quadrant centers) to reduce noise and catch small motion.
        for gy in 0..<gh {
            let cellY0 = gy * height / gh
            let cellY1 = (gy + 1) * height / gh
            let yA = cellY0 + max(0, (cellY1 - cellY0) / 4)
            let yB = cellY0 + max(0, (cellY1 - cellY0) * 3 / 4)
            for gx in 0..<gw {
                let cellX0 = gx * width / gw
                let cellX1 = (gx + 1) * width / gw
                let xA = cellX0 + max(0, (cellX1 - cellX0) / 4)
                let xB = cellX0 + max(0, (cellX1 - cellX0) * 3 / 4)
                var sum = 0
                for (x, y) in [(xA, yA), (xB, yA), (xA, yB), (xB, yB)] {
                    if isBiPlanar420 {
                        // The NV12 luma plane is already the brightness value.
                        sum += Int(pixels[y * bytesPerRow + x])
                    } else {
                        let offset = y * bytesPerRow + x * 4
                        let b = Int(pixels[offset])
                        let g = Int(pixels[offset + 1])
                        let r = Int(pixels[offset + 2])
                        sum += (r * 77 + g * 150 + b * 29) >> 8
                    }
                }
                luma[gy * gw + gx] = sum / 4
            }
        }

        guard var bg = background else {
            background = luma.map(Double.init)
            return []
        }

        let count = gw * gh
        var active = [Bool](repeating: false, count: count)
        var differences = [Int](repeating: 0, count: count)
        var changedCells = 0

        for i in 0..<count {
            let current = Double(luma[i])
            let old = bg[i]
            let diff = abs(current - old)
            differences[i] = Int(diff.rounded())
            if diff > Double(pixelThreshold) {
                active[i] = true
                changedCells += 1
            }
            // Adapt every cell smoothly toward the current frame. Real movement moves on to new
            // cells, while static changes (lighting, IR switch, shadows) become background within
            // a few seconds instead of sticking as permanent motion.
            bg[i] = old + (current - old) * learningRate
        }
        background = bg

        // Ignore tiny flicker/noise across the whole frame.
        guard changedCells >= max(minimumCells, minimumTotalCells) else { return [] }

        var visited = [Bool](repeating: false, count: count)
        // Generic motion is reported as one region per frame so a single movement never spawns
        // multiple overlapping Motion tracks/events.
        var unionMinX = gw
        var unionMaxX = -1
        var unionMinY = gh
        var unionMaxY = -1
        var bestConfidence = 0.0
        var foundComponent = false

        for start in 0..<count where active[start] && !visited[start] {
            var stack = [start]
            visited[start] = true
            var minX = gw
            var maxX = -1
            var minY = gh
            var maxY = -1
            var cells = 0
            var differenceSum = 0

            while let index = stack.popLast() {
                let x = index % gw
                let y = index / gw
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
                cells += 1
                differenceSum += differences[index]

                if x > 0 {
                    let neighbor = index - 1
                    if active[neighbor] && !visited[neighbor] { visited[neighbor] = true; stack.append(neighbor) }
                }
                if x + 1 < gw {
                    let neighbor = index + 1
                    if active[neighbor] && !visited[neighbor] { visited[neighbor] = true; stack.append(neighbor) }
                }
                if y > 0 {
                    let neighbor = index - gw
                    if active[neighbor] && !visited[neighbor] { visited[neighbor] = true; stack.append(neighbor) }
                }
                if y + 1 < gh {
                    let neighbor = index + gw
                    if active[neighbor] && !visited[neighbor] { visited[neighbor] = true; stack.append(neighbor) }
                }
            }

            guard cells >= minimumCells else { continue }
            foundComponent = true
            unionMinX = min(unionMinX, minX)
            unionMaxX = max(unionMaxX, maxX)
            unionMinY = min(unionMinY, minY)
            unionMaxY = max(unionMaxY, maxY)

            let boxCells = Double((maxX - minX + 1) * (maxY - minY + 1))
            let fill = Double(cells) / max(boxCells, 1)
            let averageDifference = Double(differenceSum) / Double(cells)
            let confidence = min(0.99, max(0.5, 0.5 + fill * 0.25 + min(averageDifference / 100.0, 0.24)))
            bestConfidence = max(bestConfidence, confidence)
        }

        guard foundComponent, unionMaxX >= unionMinX, unionMaxY >= unionMinY else { return [] }
        let x0 = Double(unionMinX) / Double(gw)
        let x1 = Double(unionMaxX + 1) / Double(gw)
        let y0 = Double(unionMinY) / Double(gh)
        let y1 = Double(unionMaxY + 1) / Double(gh)
        let boxWidth = x1 - x0
        let boxHeight = y1 - y0
        guard boxWidth > 0, boxHeight > 0 else { return [] }
        guard Double(boxWidth * boxHeight) * 100 >= minimumAreaPercent else { return [] }
        return [Detection(
            objectClass: .motion,
            confidence: bestConfidence,
            boundingBox: CGRect(x: x0, y: y0, width: boxWidth, height: boxHeight)
        )]
    }
}
