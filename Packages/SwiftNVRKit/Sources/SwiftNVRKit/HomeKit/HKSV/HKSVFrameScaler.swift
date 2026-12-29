import Accelerate
import CoreVideo
import Foundation
import VideoToolbox

// MARK: - Configuration and errors

/// How frames whose aspect ratio differs from the output size are fitted.
public enum HKSVFrameScalingMode: String, Sendable, Equatable, CaseIterable {
    /// Preserve the source aspect ratio and centre the scaled image with black bars (default).
    case letterbox
    /// Scale to the exact output size, distorting the image when the aspect ratio differs.
    case stretch
}

/// Output size and fitting mode for `HKSVFrameScaler`.
public struct HKSVFrameScalerConfiguration: Sendable, Equatable {
    /// Output width in pixels; must be even and between 16 and 8192.
    public var width: Int
    /// Output height in pixels; must be even and between 16 and 8192.
    public var height: Int
    public var mode: HKSVFrameScalingMode

    public init(width: Int = 1280, height: Int = 720, mode: HKSVFrameScalingMode = .letterbox) {
        self.width = width
        self.height = height
        self.mode = mode
    }

    public var validationError: String? {
        guard width >= 16, height >= 16, width <= 8_192, height <= 8_192 else {
            return "width and height must be between 16 and 8192 pixels"
        }
        guard width % 2 == 0, height % 2 == 0 else {
            return "width and height must be even for 4:2:0 encoding"
        }
        return nil
    }
}

public enum HKSVFrameScalerError: Error, LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case unsupportedPixelFormat(OSType)
    case invalidPixelBuffer
    case pixelBufferAllocationFailed(CVReturn)
    case poolCreationFailed(CVReturn)
    case scaleFailed(plane: Int, status: vImage_Error)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            "Invalid HKSV frame scaler configuration: \(message)."
        case .unsupportedPixelFormat(let format):
            "Unsupported pixel buffer format \(format); use 32BGRA, 420f or 420v."
        case .invalidPixelBuffer:
            "The decoded pixel buffer has no usable base address or dimensions."
        case .pixelBufferAllocationFailed(let status):
            "Could not allocate a scaled CVPixelBuffer (status \(status))."
        case .poolCreationFailed(let status):
            "Could not create the scaled CVPixelBuffer pool (status \(status))."
        case .scaleFailed(let plane, let status):
            "vImage failed to scale plane \(plane) (error \(status))."
        }
    }
}

// MARK: - Scaler

/// Scales decoded camera frames to the configured HKSV recording size using vImage only (no
/// CoreImage/CGContext). Accepts 32BGRA, 420f and 420v pixel buffers and produces a buffer in the
/// same format whose dimensions match the configuration, backed by an IOSurface via a
/// `CVPixelBufferPool` so VideoToolbox can consume it directly.
///
/// Letterboxing preserves the source aspect ratio: the frame is scaled to fit inside the output
/// size (dimensions rounded down to even numbers for 4:2:0 chroma alignment) and centred, with
/// the remaining area filled with black. Frames whose aspect ratio already matches the output are
/// scaled edge to edge with no bars.
public final class HKSVFrameScaler: @unchecked Sendable {
    public let configuration: HKSVFrameScalerConfiguration

    private let lock = NSLock()
    private var pools: [OSType: CVPixelBufferPool] = [:]
    private let transferLock = NSLock()
    private var transferSessions: [OSType: VTPixelTransferSession] = [:]

    public init(configuration: HKSVFrameScalerConfiguration = HKSVFrameScalerConfiguration()) throws {
        if let error = configuration.validationError {
            throw HKSVFrameScalerError.invalidConfiguration(error)
        }
        self.configuration = configuration
    }

    /// Scales one pixel buffer into a new CVPixelBuffer of the configured size.
    public func scale(_ pixelBuffer: CVPixelBuffer) throws -> CVPixelBuffer {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let supported = format == kCVPixelFormatType_32BGRA
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard supported else {
            throw HKSVFrameScalerError.unsupportedPixelFormat(format)
        }
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
        let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard sourceWidth > 0, sourceHeight > 0 else {
            throw HKSVFrameScalerError.invalidPixelBuffer
        }

        let geometry = fitGeometry(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let destination = try makeDestinationBuffer(format: format)

        // 4:2:0 scaling is offloaded to VideoToolbox's pixel transfer session (GPU/hardware),
        // including letterbox/stretch fitting, avoiding vImage's CPU scaling for continuously
        // running HKSV prebuffers. BGRA keeps the vImage path below.
        if format != kCVPixelFormatType_32BGRA,
           transferWithVideoToolbox(format: format, source: pixelBuffer, destination: destination) {
            return destination
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }

        switch format {
        case kCVPixelFormatType_32BGRA:
            try scaleBGRA(
                source: pixelBuffer,
                destination: destination,
                sourceWidth: sourceWidth,
                sourceHeight: sourceHeight,
                geometry: geometry
            )
        default:
            try scaleBiPlanar420(
                source: pixelBuffer,
                destination: destination,
                format: format,
                sourceWidth: sourceWidth,
                sourceHeight: sourceHeight,
                geometry: geometry
            )
        }
        return destination
    }

    /// Scales source into destination with VTPixelTransferSession. Returns false when the
    /// session cannot be created or the transfer fails so the caller can fall back to vImage.
    private func transferWithVideoToolbox(
        format: OSType,
        source: CVPixelBuffer,
        destination: CVPixelBuffer
    ) -> Bool {
        transferLock.lock()
        defer { transferLock.unlock() }
        let session: VTPixelTransferSession
        if let existing = transferSessions[format] {
            session = existing
        } else {
            var created: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr,
                  let created else {
                return false
            }
            let scalingMode: CFString = configuration.mode == .letterbox
                ? kVTScalingMode_Letterbox
                : kVTScalingMode_Normal
            VTSessionSetProperty(
                created,
                key: kVTPixelTransferPropertyKey_ScalingMode,
                value: scalingMode
            )
            transferSessions[format] = created
            session = created
        }
        return VTPixelTransferSessionTransferImage(session, from: source, to: destination) == noErr
    }

    // MARK: Geometry

    struct FitGeometry: Equatable {
        let width: Int
        let height: Int
        let left: Int
        let top: Int
    }

    /// Computes the scaled content rectangle and its centred offset inside the output frame.
    func fitGeometry(sourceWidth: Int, sourceHeight: Int) -> FitGeometry {
        let outputWidth = configuration.width
        let outputHeight = configuration.height
        switch configuration.mode {
        case .stretch:
            return FitGeometry(width: outputWidth, height: outputHeight, left: 0, top: 0)
        case .letterbox:
            let scale = min(
                Double(outputWidth) / Double(sourceWidth),
                Double(outputHeight) / Double(sourceHeight)
            )
            // Round down to even dimensions so letterboxing stays chroma-aligned for 4:2:0.
            let fitWidth = max(2, min(outputWidth, (Int((Double(sourceWidth) * scale).rounded(.down)) / 2) * 2))
            let fitHeight = max(2, min(outputHeight, (Int((Double(sourceHeight) * scale).rounded(.down)) / 2) * 2))
            let left = ((outputWidth - fitWidth) / 2) & ~1
            let top = ((outputHeight - fitHeight) / 2) & ~1
            return FitGeometry(width: fitWidth, height: fitHeight, left: max(0, left), top: max(0, top))
        }
    }

    // MARK: Buffer pool

    private func makeDestinationBuffer(format: OSType) throws -> CVPixelBuffer {
        let pool = try pool(for: format)
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw HKSVFrameScalerError.pixelBufferAllocationFailed(status)
        }
        return buffer
    }

    private func pool(for format: OSType) throws -> CVPixelBufferPool {
        lock.lock()
        defer { lock.unlock() }
        if let existing = pools[format] {
            return existing
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: format,
            kCVPixelBufferWidthKey: configuration.width,
            kCVPixelBufferHeightKey: configuration.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            nil,
            attributes as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let created else {
            throw HKSVFrameScalerError.poolCreationFailed(status)
        }
        pools[format] = created
        return created
    }

    // MARK: Scaling

    private func scaleBGRA(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        sourceWidth: Int,
        sourceHeight: Int,
        geometry: FitGeometry
    ) throws {
        let sourceRowBytes = CVPixelBufferGetBytesPerRow(source)
        let destinationRowBytes = CVPixelBufferGetBytesPerRow(destination)
        guard let sourceBase = CVPixelBufferGetBaseAddress(source),
              let destinationBase = CVPixelBufferGetBaseAddress(destination),
              sourceRowBytes >= sourceWidth * 4,
              destinationRowBytes >= configuration.width * 4 else {
            throw HKSVFrameScalerError.invalidPixelBuffer
        }

        let outputBytes = destinationRowBytes * configuration.height
        if geometry.width != configuration.width || geometry.height != configuration.height {
            memset(destinationBase, 0, outputBytes)
        }

        var sourceBuffer = vImage_Buffer(
            data: sourceBase,
            height: vImagePixelCount(sourceHeight),
            width: vImagePixelCount(sourceWidth),
            rowBytes: sourceRowBytes
        )
        let destinationStart = destinationBase
            .advanced(by: geometry.top * destinationRowBytes)
            .advanced(by: geometry.left * 4)
        var destinationBuffer = vImage_Buffer(
            data: destinationStart,
            height: vImagePixelCount(geometry.height),
            width: vImagePixelCount(geometry.width),
            rowBytes: destinationRowBytes
        )
        let error = vImageScale_ARGB8888(
            &sourceBuffer,
            &destinationBuffer,
            nil,
            vImage_Flags(kvImageHighQualityResampling)
        )
        guard error == kvImageNoError else {
            throw HKSVFrameScalerError.scaleFailed(plane: 0, status: error)
        }
    }

    private func scaleBiPlanar420(
        source: CVPixelBuffer,
        destination: CVPixelBuffer,
        format: OSType,
        sourceWidth: Int,
        sourceHeight: Int,
        geometry: FitGeometry
    ) throws {
        guard let sourceY = CVPixelBufferGetBaseAddressOfPlane(source, 0),
              let sourceCbCr = CVPixelBufferGetBaseAddressOfPlane(source, 1),
              let destinationY = CVPixelBufferGetBaseAddressOfPlane(destination, 0),
              let destinationCbCr = CVPixelBufferGetBaseAddressOfPlane(destination, 1) else {
            throw HKSVFrameScalerError.invalidPixelBuffer
        }
        let sourceYRowBytes = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        let sourceCRowBytes = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        let destinationYRowBytes = CVPixelBufferGetBytesPerRowOfPlane(destination, 0)
        let destinationCRowBytes = CVPixelBufferGetBytesPerRowOfPlane(destination, 1)
        let destinationWidth = configuration.width
        let destinationHeight = configuration.height
        let sourceCWidth = (sourceWidth + 1) / 2
        let sourceCHeight = (sourceHeight + 1) / 2
        let destinationCWidth = (destinationWidth + 1) / 2
        let destinationCHeight = (destinationHeight + 1) / 2

        let hasBars = geometry.width != destinationWidth || geometry.height != destinationHeight
        if hasBars {
            // Black in YCbCr: luma 16 (video range) or 0 (full range), neutral chroma 128.
            let luma: UInt8 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16 : 0
            memset(destinationY, Int32(luma), destinationYRowBytes * destinationHeight)
            // Zero has luma 0 and chroma 0 (slightly green); only the padding rows matter, the
            // neutral fill keeps letterbox bars truly black.
            for row in 0..<destinationCHeight {
                memset(
                    destinationCbCr.advanced(by: row * destinationCRowBytes),
                    128,
                    destinationCWidth * 2
                )
            }
        }

        var sourceYBuffer = vImage_Buffer(
            data: sourceY,
            height: vImagePixelCount(sourceHeight),
            width: vImagePixelCount(sourceWidth),
            rowBytes: sourceYRowBytes
        )
        var destinationYBuffer = vImage_Buffer(
            data: destinationY
                .advanced(by: geometry.top * destinationYRowBytes)
                .advanced(by: geometry.left),
            height: vImagePixelCount(geometry.height),
            width: vImagePixelCount(geometry.width),
            rowBytes: destinationYRowBytes
        )
        let lumaError = vImageScale_Planar8(
            &sourceYBuffer,
            &destinationYBuffer,
            nil,
            vImage_Flags(kvImageHighQualityResampling)
        )
        guard lumaError == kvImageNoError else {
            throw HKSVFrameScalerError.scaleFailed(plane: 0, status: lumaError)
        }

        let chromaWidth = geometry.width / 2
        let chromaHeight = geometry.height / 2
        guard chromaWidth > 0, chromaHeight > 0 else { return }
        var sourceCbCrBuffer = vImage_Buffer(
            data: sourceCbCr,
            height: vImagePixelCount(sourceCHeight),
            width: vImagePixelCount(sourceCWidth),
            rowBytes: sourceCRowBytes
        )
        var destinationCbCrBuffer = vImage_Buffer(
            data: destinationCbCr
                .advanced(by: (geometry.top / 2) * destinationCRowBytes)
                .advanced(by: (geometry.left / 2) * 2),
            height: vImagePixelCount(chromaHeight),
            width: vImagePixelCount(chromaWidth),
            rowBytes: destinationCRowBytes
        )
        let chromaError = vImageScale_CbCr8(
            &sourceCbCrBuffer,
            &destinationCbCrBuffer,
            nil,
            vImage_Flags(kvImageHighQualityResampling)
        )
        guard chromaError == kvImageNoError else {
            throw HKSVFrameScalerError.scaleFailed(plane: 1, status: chromaError)
        }
    }
}
