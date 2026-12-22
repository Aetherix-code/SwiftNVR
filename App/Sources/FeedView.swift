import SwiftUI
import SwiftNVRKit

/// A camera frame with vignette, detection boxes and arbitrary overlay content.
struct FeedView<Overlay: View>: View {
    let scene: SceneKind
    let boxes: [BoundingBox]
    /// When present, real decoded video is shown instead of the placeholder scene.
    let liveImage: CGImage?
    var showBoxLabels: Bool = true
    let overlay: () -> Overlay

    init(
        scene: SceneKind,
        boxes: [BoundingBox],
        liveImage: CGImage? = nil,
        showBoxLabels: Bool = true,
        @ViewBuilder overlay: @escaping () -> Overlay
    ) {
        self.scene = scene
        self.boxes = boxes
        self.liveImage = liveImage
        self.showBoxLabels = showBoxLabels
        self.overlay = overlay
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let liveImage {
                    Image(decorative: liveImage, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    SceneArt(kind: scene)
                }
                RadialGradient(
                    colors: [.clear, .black.opacity(0.5)],
                    center: .center,
                    startRadius: min(geo.size.width, geo.size.height) * 0.38,
                    endRadius: max(geo.size.width, geo.size.height) * 0.78
                )
                .allowsHitTesting(false)

                ForEach(Array(boxes.enumerated()), id: \.offset) { _, box in
                    BBoxOverlay(box: box, showLabel: showBoxLabels, size: geo.size)
                }

                overlay()
                    .frame(width: geo.size.width, height: geo.size.height)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
        .clipped()
    }
}

extension FeedView where Overlay == EmptyView {
    init(scene: SceneKind, boxes: [BoundingBox], liveImage: CGImage? = nil, showBoxLabels: Bool = true) {
        self.init(scene: scene, boxes: boxes, liveImage: liveImage, showBoxLabels: showBoxLabels) { EmptyView() }
    }
}

struct BBoxOverlay: View {
    let box: BoundingBox
    let showLabel: Bool
    let size: CGSize

    var body: some View {
        let rect = CGRect(
            x: box.x * size.width,
            y: box.y * size.height,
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
    var mono = false
    var foreground: Color = Color(hex: 0xEEF2F8)
    var background: Color = Color(hex: 0x07090D).opacity(0.62)

    var body: some View {
        HStack(spacing: 5) {
            if leadingDot {
                Circle()
                    .fill(Theme.red)
                    .frame(width: 6, height: 6)
                    .shadow(color: Theme.red.opacity(0.8), radius: 3)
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
        case .face: (.white, Theme.purple.opacity(0.9))
        case .text: (.white, Theme.blue.opacity(0.9))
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
