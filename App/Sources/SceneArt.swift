import SwiftUI
import SwiftNVRKit

/// Placeholder camera scenes for M0, drawn entirely with SwiftUI Canvas.
/// They stand in for real VideoToolbox-decoded frames until the capture pipeline lands.
struct SceneArt: View {
    let kind: SceneKind

    var body: some View {
        Canvas(opaque: true) { context, size in
            var ctx = context
            let scale = max(size.width / 640.0, size.height / 360.0)
            ctx.transform = CGAffineTransform(
                translationX: (size.width - 640 * scale) / 2,
                y: (size.height - 360 * scale) / 2
            ).scaledBy(x: scale, y: scale)

            switch kind {
            case .porch: Self.drawPorch(&ctx)
            case .driveway: Self.drawDriveway(&ctx)
            case .yard: Self.drawYard(&ctx)
            case .gate: Self.drawGate(&ctx)
            case .garage: Self.drawGarage(&ctx)
            case .living: Self.drawLiving(&ctx)
            }
        }
        .background(Color.black)
    }
}

// MARK: - Drawing helpers

private func fill(_ ctx: inout GraphicsContext, _ path: Path, _ color: Color) {
    ctx.fill(path, with: .color(color))
}

private func linear(_ ctx: inout GraphicsContext, _ path: Path, _ stops: [(CGFloat, UInt32)], from: CGPoint, to: CGPoint) {
    let gradient = Gradient(stops: stops.map { .init(color: Color(hex: $0.1), location: $0.0) })
    ctx.fill(path, with: .linearGradient(gradient, startPoint: from, endPoint: to))
}

private func radial(_ ctx: inout GraphicsContext, center: CGPoint, radius: CGFloat, _ stops: [(CGFloat, UInt32, Double)]) {
    let gradient = Gradient(stops: stops.map { .init(color: Color(hex: $0.1, opacity: $0.2), location: $0.0) })
    let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    ctx.fill(Path(ellipseIn: rect), with: .radialGradient(gradient, center: center, startRadius: 0, endRadius: radius))
}

private func poly(_ points: [(CGFloat, CGFloat)]) -> Path {
    var path = Path()
    guard let first = points.first else { return path }
    path.move(to: CGPoint(x: first.0, y: first.1))
    for point in points.dropFirst() {
        path.addLine(to: CGPoint(x: point.0, y: point.1))
    }
    path.closeSubpath()
    return path
}

private func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat = 0) -> Path {
    let rect = CGRect(x: x, y: y, width: width, height: height)
    return radius > 0 ? Path(roundedRect: rect, cornerRadius: radius) : Path(rect)
}

private func ellipse(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Path {
    Path(ellipseIn: CGRect(x: x, y: y, width: width, height: height))
}

private func line(_ ctx: inout GraphicsContext, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ color: Color, width: CGFloat = 1) {
    var path = Path()
    path.move(to: CGPoint(x: x1, y: y1))
    path.addLine(to: CGPoint(x: x2, y: y2))
    ctx.stroke(path, with: .color(color), lineWidth: width)
}

/// A cat silhouette seen by a night-vision camera (body, head with ears, legs, tail).
private func catPath(in rect: CGRect) -> Path {
    var path = Path()
    let w = rect.width
    let h = rect.height
    // Body and head.
    path.addEllipse(in: CGRect(x: rect.minX + 0.24 * w, y: rect.minY + 0.44 * h, width: 0.60 * w, height: 0.38 * h))
    path.addEllipse(in: CGRect(x: rect.minX + 0.02 * w, y: rect.minY + 0.22 * h, width: 0.34 * w, height: 0.38 * h))
    // Ears.
    path.move(to: CGPoint(x: rect.minX + 0.06 * w, y: rect.minY + 0.30 * h))
    path.addLine(to: CGPoint(x: rect.minX + 0.08 * w, y: rect.minY + 0.04 * h))
    path.addLine(to: CGPoint(x: rect.minX + 0.22 * w, y: rect.minY + 0.22 * h))
    path.closeSubpath()
    path.move(to: CGPoint(x: rect.minX + 0.22 * w, y: rect.minY + 0.22 * h))
    path.addLine(to: CGPoint(x: rect.minX + 0.34 * w, y: rect.minY + 0.05 * h))
    path.addLine(to: CGPoint(x: rect.minX + 0.38 * w, y: rect.minY + 0.26 * h))
    path.closeSubpath()
    // Legs.
    for x in [0.28, 0.44, 0.60, 0.72] {
        path.addRoundedRect(
            in: CGRect(x: rect.minX + x * w, y: rect.minY + 0.72 * h, width: 0.085 * w, height: 0.28 * h),
            cornerSize: CGSize(width: 0.03 * w, height: 0.03 * w)
        )
    }
    // Tail.
    path.addRoundedRect(
        in: CGRect(x: rect.minX + 0.80 * w, y: rect.minY + 0.24 * h, width: 0.09 * w, height: 0.42 * h),
        cornerSize: CGSize(width: 0.045 * w, height: 0.045 * w)
    )
    return path
}

private func personPath(in rect: CGRect) -> Path {
    var path = Path()
    let w = rect.width
    let h = rect.height
    path.addEllipse(in: CGRect(x: rect.minX + 0.34 * w, y: rect.minY + 0.015 * h, width: 0.32 * w, height: 0.19 * h))
    path.addRoundedRect(in: CGRect(x: rect.minX + 0.24 * w, y: rect.minY + 0.23 * h, width: 0.52 * w, height: 0.40 * h), cornerSize: CGSize(width: 0.14 * w, height: 0.14 * w))
    path.addRoundedRect(in: CGRect(x: rect.minX + 0.10 * w, y: rect.minY + 0.275 * h, width: 0.16 * w, height: 0.35 * h), cornerSize: CGSize(width: 0.08 * w, height: 0.08 * w))
    path.addRoundedRect(in: CGRect(x: rect.minX + 0.74 * w, y: rect.minY + 0.275 * h, width: 0.16 * w, height: 0.35 * h), cornerSize: CGSize(width: 0.08 * w, height: 0.08 * w))
    path.addRoundedRect(in: CGRect(x: rect.minX + 0.27 * w, y: rect.minY + 0.58 * h, width: 0.19 * w, height: 0.42 * h), cornerSize: CGSize(width: 0.07 * w, height: 0.07 * w))
    path.addRoundedRect(in: CGRect(x: rect.minX + 0.54 * w, y: rect.minY + 0.58 * h, width: 0.19 * w, height: 0.42 * h), cornerSize: CGSize(width: 0.07 * w, height: 0.07 * w))
    return path
}

/// Car silhouette, drawn from a 244×92 design box mapped into `rect`.
private func drawCar(_ ctx: inout GraphicsContext, in rect: CGRect, color: Color) {
    let sx = rect.width / 244.0
    let sy = rect.height / 92.0
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
    }
    let body = poly([(4, 64), (10, 48), (58, 41), (84, 20), (100, 13), (150, 13), (172, 17), (206, 42), (234, 48), (240, 62), (240, 71), (228, 76), (40, 76), (8, 72)])
        .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: sx, y: sy))
    fill(&ctx, body, color)

    let glass = Color(red: 150 / 255, green: 180 / 255, blue: 215 / 255).opacity(0.22)
    let windows: [[(CGFloat, CGFloat)]] = [
        [(72, 38), (92, 23), (96, 20), (107, 19), (118, 19), (118, 38)],
        [(126, 19), (150, 19), (164, 22), (187, 38), (126, 38)],
    ]
    for window in windows {
        fill(&ctx, poly(window).applying(CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: sx, y: sy)), glass)
    }

    for wheelX in [66.0, 178.0] {
        let center = pt(CGFloat(wheelX), 75)
        let outer = 17 * sx
        let inner = 7 * sx
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2)), with: .color(Color(hex: 0x04060A)))
        ctx.fill(Path(ellipseIn: CGRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2)), with: .color(Color(hex: 0x2A3340)))
    }
}

// MARK: - Scenes

private extension SceneArt {
    static func drawPorch(_ ctx: inout GraphicsContext) {
        linear(&ctx, box(0, 0, 640, 360), [(0, 0x141D36), (0.5, 0x343A60), (0.78, 0x8E5B57), (1, 0xC68A63)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 360))
        fill(&ctx, poly([(0, 196), (80, 175), (150, 170), (230, 164), (306, 166), (306, 250), (0, 250)]), Color(hex: 0x0B1320))
        linear(&ctx, box(0, 218, 640, 142), [(0, 0x121A22), (1, 0x070A0E)], from: CGPoint(x: 0, y: 218), to: CGPoint(x: 0, y: 360))
        fill(&ctx, poly([(320, 360), (356, 246), (478, 246), (532, 360)]), Color(hex: 0x1B232B))
        fill(&ctx, box(372, 30, 268, 230), Color(hex: 0x241F1C))
        fill(&ctx, poly([(322, 44), (660, 16), (660, 42), (328, 64)]), Color(hex: 0x110E0C))
        for y in [74.0, 100.0, 126.0, 152.0] {
            line(&ctx, 372, y, 640, y, Color.black.opacity(0.22))
        }
        fill(&ctx, box(350, 64, 9, 158), Color(hex: 0x191512))
        fill(&ctx, box(506, 96, 68, 78), Color(hex: 0x0D1523))
        ctx.stroke(box(506, 96, 68, 78), with: .color(Color(hex: 0x3A2F27)), lineWidth: 4)
        line(&ctx, 540, 96, 540, 174, Color(hex: 0x3A2F27), width: 3)
        line(&ctx, 506, 134, 574, 134, Color(hex: 0x3A2F27), width: 3)
        fill(&ctx, box(404, 120, 66, 134), Color(hex: 0x0D0906))
        linear(&ctx, box(410, 126, 54, 128), [(0, 0xFFC27A), (1, 0x8F4C24)], from: CGPoint(x: 0, y: 126), to: CGPoint(x: 0, y: 254))
        ctx.stroke(box(408, 122, 58, 132), with: .color(Color(hex: 0x130E0A)), lineWidth: 5)
        fill(&ctx, ellipse(449, 193, 6, 6), Color(hex: 0x3A2412))
        fill(&ctx, ellipse(385, 87, 26, 26), Color(hex: 0xFFE3B5))
        radial(&ctx, center: CGPoint(x: 398, y: 100), radius: 46, [(0, 0xFFD9A0, 0.6), (0.4, 0xFF9D4D, 0.25), (1, 0xFF9D4D, 0)])
        radial(&ctx, center: CGPoint(x: 436, y: 198), radius: 130, [(0, 0xFFD9A0, 0.5), (0.45, 0xFF9D4D, 0.18), (1, 0xFF9D4D, 0)])
        fill(&ctx, box(392, 250, 98, 8), Color(hex: 0x2B2622))
        fill(&ctx, box(384, 258, 114, 8), Color(hex: 0x221E1B))
        fill(&ctx, box(376, 266, 130, 8), Color(hex: 0x191614))
        fill(&ctx, poly([(576, 300), (584, 262), (592, 242), (600, 286), (602, 300)]), Color(hex: 0x0B1310))
        fill(&ctx, box(580, 296, 26, 18), Color(hex: 0x1A1613))
        fill(&ctx, personPath(in: CGRect(x: 380, y: 196, width: 48, height: 92)), Color(hex: 0x06080B))
    }

    static func drawDriveway(_ ctx: inout GraphicsContext) {
        linear(&ctx, box(0, 0, 640, 360), [(0, 0x1D2C44), (0.6, 0x4F6887), (1, 0x93A5BC)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 360))
        fill(&ctx, poly([(0, 180), (100, 162), (200, 152), (300, 150), (300, 240), (0, 240)]), Color(hex: 0x101A28))
        fill(&ctx, box(0, 206, 640, 154), Color(hex: 0x1A232C))
        fill(&ctx, box(40, 96, 238, 150), Color(hex: 0x1F2A38))
        linear(&ctx, poly([(22, 102), (158, 44), (300, 102), (288, 110), (158, 58), (36, 110)]), [(0, 0x161C26), (1, 0x0C1017)], from: CGPoint(x: 0, y: 44), to: CGPoint(x: 0, y: 110))
        fill(&ctx, box(118, 150, 112, 96), Color(hex: 0x2C3747))
        for y in [170.0, 190.0, 210.0, 230.0] {
            line(&ctx, 118, y, 230, y, Color(hex: 0x1A2230), width: 2)
        }
        fill(&ctx, box(66, 128, 34, 40), Color(hex: 0x0E1725))
        ctx.stroke(box(66, 128, 34, 40), with: .color(Color(hex: 0x31405A)), lineWidth: 2)
        linear(&ctx, poly([(112, 246), (236, 246), (640, 360), (200, 360)]), [(0, 0x39424F), (1, 0x20262F)], from: CGPoint(x: 0, y: 246), to: CGPoint(x: 0, y: 360))
        line(&ctx, 260, 260, 520, 360, Color.white.opacity(0.05), width: 2)
        line(&ctx, 300, 254, 640, 330, Color.white.opacity(0.05), width: 2)
        fill(&ctx, poly([(0, 250), (50, 236), (90, 246), (126, 256), (126, 300), (0, 300)]), Color(hex: 0x0C151C))
        drawCar(&ctx, in: CGRect(x: 356, y: 196, width: 244, height: 92), color: Color(hex: 0x0B1017))
        fill(&ctx, personPath(in: CGRect(x: 300, y: 190, width: 46, height: 88)), Color(hex: 0x0B1017))
        radial(&ctx, center: CGPoint(x: 612, y: 136), radius: 90, [(0, 0xFFD9A0, 0.12), (1, 0xFFD9A0, 0)])
    }

    static func drawYard(_ ctx: inout GraphicsContext) {
        linear(&ctx, box(0, 0, 640, 360), [(0, 0x1B2A23), (1, 0x080F0C)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 360))
        linear(&ctx, box(0, 214, 640, 146), [(0, 0x33483C), (1, 0x101A15)], from: CGPoint(x: 0, y: 214), to: CGPoint(x: 0, y: 360))
        fill(&ctx, box(0, 160, 480, 12), Color(hex: 0x3D5347))
        fill(&ctx, box(0, 196, 480, 10), Color(hex: 0x33473C))
        for index in 0..<12 {
            fill(&ctx, box(CGFloat(index) * 40 + 6, 148, 10, 84), Color(hex: 0x42594C))
        }
        fill(&ctx, box(478, 70, 162, 230), Color(hex: 0x26362D))
        fill(&ctx, poly([(462, 78), (640, 40), (640, 64), (470, 96)]), Color(hex: 0x141F19))
        fill(&ctx, box(520, 120, 56, 64), Color(hex: 0x0C1511))
        ctx.stroke(box(520, 120, 56, 64), with: .color(Color(hex: 0x3A4F43)), lineWidth: 3)
        fill(&ctx, box(84, 290, 18, 50), Color(hex: 0x070D0A))
        let canopy: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(56, 100, 104, 160), (30, 146, 84, 84), (86, 138, 88, 96)]
        for (x, y, w, h) in canopy {
            fill(&ctx, ellipse(x, y, w, h), Color(hex: 0x0A120E))
        }
        fill(&ctx, catPath(in: CGRect(x: 316, y: 204, width: 128, height: 78)), Color(hex: 0xA8BBAC))
        fill(&ctx, box(0, 0, 640, 360), Color(hex: 0x7FB08E).opacity(0.07))
        radial(&ctx, center: CGPoint(x: 160, y: 36), radius: 300, [(0, 0xCFE6D6, 0.22), (1, 0xCFE6D6, 0)])
    }

    static func drawGate(_ ctx: inout GraphicsContext) {
        linear(&ctx, box(0, 0, 640, 360), [(0, 0x1A1A3A), (0.55, 0x54406B), (0.85, 0xC06E63), (1, 0xE39A6B)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 360))
        linear(&ctx, poly([(0, 92), (330, 130), (330, 290), (0, 330)]), [(0, 0x4A3A3C), (1, 0x2A2024)], from: CGPoint(x: 0, y: 92), to: CGPoint(x: 0, y: 330))
        line(&ctx, 0, 150, 330, 164, Color.black.opacity(0.2))
        line(&ctx, 0, 215, 330, 212, Color.black.opacity(0.2))
        line(&ctx, 0, 280, 330, 262, Color.black.opacity(0.2))
        linear(&ctx, poly([(0, 330), (330, 290), (640, 250), (640, 360), (0, 360)]), [(0, 0x231D27), (1, 0x0C0B11)], from: CGPoint(x: 0, y: 250), to: CGPoint(x: 0, y: 360))
        fill(&ctx, box(236, 140, 16, 130), Color(hex: 0x1A1418))
        fill(&ctx, box(226, 108, 96, 26, radius: 2), Color(hex: 0x17121A))
        ctx.stroke(box(226, 108, 96, 26, radius: 2), with: .color(Color(hex: 0x6A5A66).opacity(0.7)), lineWidth: 1.5)
        ctx.draw(
            Text("PRIVATE").font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundStyle(Color(hex: 0xC9BDB2)),
            at: CGPoint(x: 274, y: 121),
            anchor: .center
        )
        fill(&ctx, box(330, 126, 90, 150), Color(hex: 0x0D0C14))
        fill(&ctx, poly([(346, 276), (346, 250), (430, 232), (430, 256)]), Color(hex: 0x211C29))
        radial(&ctx, center: CGPoint(x: 396, y: 196), radius: 46, [(0, 0xFFBF80, 0.2), (1, 0xFFBF80, 0)])
        fill(&ctx, ellipse(387, 173, 10, 10), Color(hex: 0xFFD9A8).opacity(0.9))
        fill(&ctx, poly([(540, 330), (566, 236), (600, 320), (600, 330)]), Color(hex: 0x140F18))
        fill(&ctx, personPath(in: CGRect(x: 356, y: 182, width: 52, height: 102)), Color(hex: 0x08070C))
    }

    static func drawGarage(_ ctx: inout GraphicsContext) {
        linear(&ctx, box(0, 0, 640, 360), [(0, 0x2F3742), (1, 0x1B2029)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 360))
        linear(&ctx, poly([(0, 250), (640, 228), (640, 360), (0, 360)]), [(0, 0x232932), (1, 0x0E1116)], from: CGPoint(x: 0, y: 228), to: CGPoint(x: 0, y: 360))
        fill(&ctx, box(250, 0, 140, 7), Color(hex: 0xEEF4FF).opacity(0.85))
        fill(&ctx, poly([(250, 7), (390, 7), (470, 250), (170, 250)]), Color.white.opacity(0.07))
        for y in [120.0, 176.0, 232.0] {
            fill(&ctx, box(26, y, 96, 8), Color(hex: 0x161B23))
        }
        for item in [(34.0, 96.0, 26.0, 24.0), (66.0, 88.0, 34.0, 32.0), (42.0, 152.0, 44.0, 24.0), (36.0, 206.0, 28.0, 26.0), (72.0, 200.0, 30.0, 32.0)] {
            fill(&ctx, box(item.0, item.1, item.2, item.3), Color(hex: 0x3A4452))
        }
        fill(&ctx, box(430, 92, 170, 150), Color(hex: 0x39424F))
        for y in [122.0, 152.0, 182.0, 212.0] {
            line(&ctx, 430, y, 600, y, Color(hex: 0x262E39), width: 2)
        }
        drawCar(&ctx, in: CGRect(x: 250, y: 170, width: 270, height: 102), color: Color(hex: 0x3C4757))
    }

    static func drawLiving(_ ctx: inout GraphicsContext) {
        linear(&ctx, box(0, 0, 640, 360), [(0, 0x4A3B31), (1, 0x2A211D)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 360))
        linear(&ctx, poly([(0, 262), (640, 250), (640, 360), (0, 360)]), [(0, 0x33261E), (1, 0x120D0A)], from: CGPoint(x: 0, y: 250), to: CGPoint(x: 0, y: 360))
        linear(&ctx, box(60, 72, 170, 150), [(0, 0x16233D), (1, 0x2C3F60)], from: CGPoint(x: 0, y: 72), to: CGPoint(x: 0, y: 222))
        ctx.stroke(box(60, 72, 170, 150), with: .color(Color(hex: 0x1B1410)), lineWidth: 8)
        line(&ctx, 145, 72, 145, 222, Color(hex: 0x1B1410), width: 6)
        line(&ctx, 60, 148, 230, 148, Color(hex: 0x1B1410), width: 6)
        fill(&ctx, ellipse(186, 94, 20, 20), Color(hex: 0xE9EDF6).opacity(0.8))
        fill(&ctx, box(300, 196, 270, 82, radius: 16), Color(hex: 0x3B302B))
        fill(&ctx, box(286, 214, 36, 70, radius: 12), Color(hex: 0x463932))
        fill(&ctx, box(548, 214, 36, 70, radius: 12), Color(hex: 0x463932))
        fill(&ctx, box(330, 170, 96, 44, radius: 10), Color(hex: 0x52433B))
        fill(&ctx, box(440, 170, 96, 44, radius: 10), Color(hex: 0x4A3C35))
        fill(&ctx, box(310, 276, 10, 16), Color(hex: 0x1A1411))
        fill(&ctx, box(550, 276, 10, 16), Color(hex: 0x1A1411))
        fill(&ctx, box(596, 150, 5, 120), Color(hex: 0x1B1512))
        fill(&ctx, poly([(566, 152), (628, 152), (614, 118), (580, 118)]), Color(hex: 0xFFD9A3))
        radial(&ctx, center: CGPoint(x: 597, y: 140), radius: 90, [(0, 0xFFD08A, 0.85), (1, 0xFFB35C, 0)])
        fill(&ctx, poly([(40, 290), (62, 214), (82, 290)]), Color(hex: 0x18251C))
        fill(&ctx, box(42, 286, 40, 26), Color(hex: 0x2E2119))
        fill(&ctx, box(262, 88, 64, 80), Color(hex: 0x201914))
        ctx.stroke(box(262, 88, 64, 80), with: .color(Color(hex: 0x6A5645)), lineWidth: 5)
    }
}
