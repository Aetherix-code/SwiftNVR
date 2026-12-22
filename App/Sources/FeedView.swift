import AppKit
import QuartzCore
import SwiftUI
import SwiftNVRKit

/// A camera frame (or a dark placeholder when no frame is available) with vignette,
/// detection boxes and arbitrary overlay content.
struct FeedView<Overlay: View>: View {
    let image: CGImage?
    let boxes: [BoundingBox]
    var showBoxLabels = true
    let overlay: () -> Overlay

    init(
        image: CGImage?,
        boxes: [BoundingBox],
        showBoxLabels: Bool = true,
        @ViewBuilder overlay: @escaping () -> Overlay
    ) {
        self.image = image
        self.boxes = boxes
        self.showBoxLabels = showBoxLabels
        self.overlay = overlay
    }

    var body: some View {
        GeometryReader { geo in
            let imageSize = image.map { CGSize(width: $0.width, height: $0.height) }
            let contentRect = Self.aspectFitRect(imageSize: imageSize, in: geo.size)

            ZStack(alignment: .topLeading) {
                Color(hex: 0x0B0F15)

                if let image {
                    CameraImageView(image: image)
                        .frame(width: contentRect.width, height: contentRect.height)
                        .position(x: contentRect.midX, y: contentRect.midY)
                    RadialGradient(
                        colors: [.clear, .black.opacity(0.45)],
                        center: .center,
                        startRadius: min(contentRect.width, contentRect.height) * 0.38,
                        endRadius: max(contentRect.width, contentRect.height) * 0.78
                    )
                    .frame(width: contentRect.width, height: contentRect.height)
                    .position(x: contentRect.midX, y: contentRect.midY)
                    .allowsHitTesting(false)
                }

                ForEach(Array(boxes.enumerated()), id: \.offset) { _, box in
                    BBoxOverlay(box: box, showLabel: showBoxLabels, size: contentRect.size, origin: contentRect.origin)
                }

                overlay()
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color(hex: 0x0B0F15))
        .clipped()
    }

    /// Largest rect with the image's aspect ratio that fits inside the view (letterboxing / pillarboxing).
    static func aspectFitRect(imageSize: CGSize?, in bounds: CGSize) -> CGRect {
        guard let imageSize, imageSize.width > 0, imageSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }
}

extension FeedView where Overlay == EmptyView {
    init(image: CGImage?, boxes: [BoundingBox], showBoxLabels: Bool = true) {
        self.init(image: image, boxes: boxes, showBoxLabels: showBoxLabels) { EmptyView() }
    }
}

/// Layer-backed live image view. Assigns the CGImage directly to CALayer.contents so live
/// previews bypass SwiftUI's per-frame Image preparation / vImage conversion pipeline.
struct CameraImageView: NSViewRepresentable {
    let image: CGImage?

    final class ImageLayerView: NSView {
        override var isFlipped: Bool { true }

        override func makeBackingLayer() -> CALayer {
            let layer = CALayer()
            layer.contentsGravity = .resizeAspect
            layer.magnificationFilter = .linear
            layer.minificationFilter = .linear
            layer.actions = ["contents": NSNull()]
            return layer
        }

        func setImage(_ image: CGImage?) {
            layer?.contents = image
        }
    }

    func makeNSView(context: Context) -> ImageLayerView {
        let view = ImageLayerView()
        view.wantsLayer = true
        view.setImage(image)
        return view
    }

    func updateNSView(_ view: ImageLayerView, context: Context) {
        view.setImage(image)
    }
}

struct BBoxOverlay: View {
    let box: BoundingBox
    let showLabel: Bool
    let size: CGSize
    var origin: CGPoint = .zero

    var body: some View {
        let rect = CGRect(
            x: origin.x + box.x * size.width,
            y: origin.y + box.y * size.height,
            width: max(1, box.width * size.width),
            height: max(1, box.height * size.height)
        )
        ZStack(alignment: box.alignRight ? .topTrailing : .topLeading) {
            Color.clear
            if showLabel {
                Text(box.label)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color(hex: 0x0B1402))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Theme.lime)
                    .clipShape(UnevenRoundedRectangle(
                        topLeadingRadius: 4,
                        bottomLeadingRadius: box.alignRight ? 4 : 0,
                        bottomTrailingRadius: box.alignRight ? 0 : 4,
                        topTrailingRadius: 4
                    ))
                    .fixedSize()
                    .offset(y: -18)
            }
        }
        .frame(width: rect.width, height: rect.height, alignment: box.alignRight ? .topTrailing : .topLeading)
        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.lime, lineWidth: 1.5))
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
    }
}

// MARK: - Feed overlays

struct FeedPill: View {
    var text: String? = nil
    var systemImage: String? = nil
    var leadingDot = false
    var dotColor: Color = Theme.red
    var mono = false
    var foreground: Color = Color(hex: 0xEEF2F8)
    var background: Color = Color(hex: 0x07090D).opacity(0.62)

    var body: some View {
        HStack(spacing: 5) {
            if leadingDot {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
            }
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
            }
            if let text {
                Text(text)
                    .font(.system(size: mono ? 9.5 : 10.5, weight: mono ? .medium : .semibold, design: mono ? .monospaced : .default))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .frame(height: 21)
        .background(background, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .fixedSize()
    }
}

struct FeedTimestamp: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.white.opacity(0.86))
            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
            .fixedSize()
    }
}

extension ObjectClass {
    /// Pill colours per class: amber for people, green for animals, purple for faces, blue for text.
    var badgeColors: (foreground: Color, background: Color) {
        switch self {
        case .person: (Color(hex: 0x1C1000), Theme.amber.opacity(0.9))
        case .animal: (Color(hex: 0x06170A), Theme.green.opacity(0.85))
        case .face: (Color(hex: 0x1C1000), Theme.amber.opacity(0.9))
        case .text: (.white, Theme.blue.opacity(0.9))
        case .motion: (.white, Theme.purple.opacity(0.9))
        case .vehicle: (Color(hex: 0x06171F), Color(hex: 0x5AC8FA).opacity(0.9))
        }
    }
}

/// "Person · 0.94" badge, tinted by object class.
struct EventClassPill: View {
    let event: DetectionEvent

    var body: some View {
        let colors = event.objectClass.badgeColors
        return FeedPill(
            text: "\(event.objectLabel) · \(event.confidenceText)",
            foreground: colors.foreground,
            background: colors.background
        )
    }
}

struct EventClassBadge: View {
    let event: DetectionEvent

    var body: some View {
        let colors = event.objectClass.badgeColors
        return FeedPill(
            text: event.objectLabel,
            foreground: colors.foreground,
            background: colors.background
        )
    }
}

/// Small snapshot thumbnail for an event (or a plain placeholder when no snapshot exists).
struct EventThumbnail: View {
    @Environment(AppModel.self) private var model
    let event: DetectionEvent

    var body: some View {
        if let image = model.snapshotImage(for: event) {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFill()
                .clipped()
        } else {
            ZStack {
                LinearGradient(
                    colors: [event.objectClass.timelineColor.opacity(0.32), Theme.card],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: event.objectClass.thumbnailSymbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(event.objectClass.timelineColor)
            }
        }
    }
}
