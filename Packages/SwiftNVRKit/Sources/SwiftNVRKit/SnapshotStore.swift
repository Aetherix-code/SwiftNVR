import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Saves and loads event snapshots (JPEG) in `~/Library/Application Support/SwiftNVR/snapshots`.
public enum SnapshotStore {
    public static func save(_ image: CGImage, eventID: String) -> String? {
        let directory = AppPaths.snapshotsDirectory()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let url = directory.appendingPathComponent("\(eventID).jpg")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return url.path
    }

    public static func load(path: String, maxPixelSize: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public static func delete(path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Encodes a CGImage as JPEG, optionally downscaling so its largest side is at most
    /// `maxPixelSize` (used for HomeKit camera snapshot responses and thumbnails).
    public static func jpegData(from image: CGImage, maxPixelSize: Int? = nil, quality: Double = 0.82) -> Data? {
        var output = image
        if let maxPixelSize, maxPixelSize > 0 {
            let longest = max(image.width, image.height)
            if longest > maxPixelSize {
                let scale = Double(maxPixelSize) / Double(longest)
                let width = max(1, Int((Double(image.width) * scale).rounded()))
                let height = max(1, Int((Double(image.height) * scale).rounded()))
                if let context = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) {
                    context.interpolationQuality = .high
                    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                    output = context.makeImage() ?? image
                }
            }
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, output, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
