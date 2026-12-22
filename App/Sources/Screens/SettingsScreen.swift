import SwiftUI
import SwiftNVRKit

struct SettingsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Settings", subtitle: "Everything is edited here and applied live — no config files") {
                Button {} label: { Text("Export backup…") }
                    .buttonStyle(ChromeButtonStyle(kind: .ghost))
            }

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SettingsPanel.allCases) { panel in
                        SettingsNavButton(panel: panel, isActive: model.settingsPanel == panel) {
                            model.settingsPanel = panel
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 190)

                ScrollView {
                    VStack(spacing: 12) {
                        switch model.settingsPanel {
                        case .detection:
                            DetectionSettingsPanel()
                        case .cameras:
                            CamerasSettingsPanel()
                        case .recording:
                            RecordingSettingsPanel()
                        case .zones:
                            ZonesSettingsPanel()
                        case .access:
                            AccessSettingsPanel()
                        }
                    }
                    .padding(.bottom, 18)
                    .padding(.trailing, 2)
                }
                .scrollIndicators(.hidden)
            }
            .padding(.horizontal, 22)
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

struct SettingsNavButton: View {
    let panel: SettingsPanel
    let isActive: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: panel.icon)
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 16)
                    .foregroundStyle(isActive ? Theme.blue2 : Theme.text2)
                Text(panel.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isActive ? Theme.text : Theme.text2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8).fill(
                    isActive ? Color.white.opacity(0.085) : (hovering ? Color.white.opacity(0.05) : Color.clear)
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct CardHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .semibold)).tracking(-0.1)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Theme.text3).lineSpacing(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.bottom, 10)
    }
}

extension CardHeader where Trailing == EmptyView {
    init(title: String, subtitle: String = "") {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

struct StatView: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 10.5)).foregroundStyle(Theme.text3)
            Text(value).font(.system(size: 13.5, weight: .medium, design: .monospaced))
        }
    }
}

struct DetectedCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10.5)).foregroundStyle(Theme.text3)
            Text(value).font(.system(size: 12, weight: .semibold)).lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct SliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let display: String

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.text2)
                .frame(width: 118, alignment: .leading)
            Slider(value: $value, in: range)
                .tint(Theme.blue)
                .controlSize(.small)
            Text(display)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.text)
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.vertical, 5)
    }
}

struct NumberStepper: View {
    let label: String
    @Binding var value: Int

    var body: some View {
        HStack {
            Text(label).font(.system(size: 12.5)).foregroundStyle(Theme.text2)
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                Button {
                    if value > 1 { value -= 1 }
                } label: {
                    Image(systemName: "minus").font(.system(size: 9, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Text("\(value)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .frame(minWidth: 34)
                Button {
                    value += 1
                } label: {
                    Image(systemName: "plus").font(.system(size: 9, weight: .semibold)).frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

struct InlineSwitchRow: View {
    let label: String
    @Binding var isOn: Bool
    var tint: Color = Theme.green
    var showsDivider = true

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(Theme.text2)
            Spacer(minLength: 8)
            ToggleSwitch(isOn: $isOn, tint: tint)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            if showsDivider {
                Rectangle().fill(Theme.line).frame(height: 1)
            }
        }
    }
}

// MARK: - Detection

struct DetectionSettingsPanel: View {
    @Environment(AppModel.self) private var model

    private var fpsIndex: Binding<Int> {
        Binding(
            get: { [2, 5, 10].firstIndex(of: model.settings.detectionFPS) ?? 1 },
            set: { model.setDetectionFPS([2, 5, 10][$0]) }
        )
    }

    var body: some View {
        Card {
            HStack(spacing: 13) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: [Color(hex: 0x1C2942), Color(hex: 0x111725)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 42, height: 42)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(hex: 0x78AAFF).opacity(0.28), lineWidth: 1))
                    .overlay(Image(systemName: "cpu").font(.system(size: 19, weight: .medium)).foregroundStyle(Color(hex: 0x8FB8FF)))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Neural Engine").font(.system(size: 14, weight: .semibold))
                    Text("Apple M2 · Core AI · 16-core ANE · GPU idle").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                }

                Spacer(minLength: 12)

                HStack(spacing: 22) {
                    StatView(label: "Inference", value: "1.8 ms")
                    StatView(label: "Throughput", value: "12 / s")
                    StatView(label: "Detector", value: model.settings.detectorModel)
                }
                .padding(.trailing, 4)
            }
        }

        HStack(alignment: .top, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    CardHeader(title: "Model", subtitle: "Runs on the Neural Engine, stays in memory") {
                        Button {} label: { Text("Change…") }.buttonStyle(ChromeButtonStyle(small: true))
                    }
                    KeyValueRow(key: "Detector", value: "YOLO26n · NMS-free")
                    KeyValueRow(key: "Precision", value: "FP16 · 640 px")
                    KeyValueRow(key: "Runtime", value: model.settings.detectorRuntime)

                    HStack(alignment: .top, spacing: 10) {
                        Text("Objects")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.text2)
                            .padding(.top, 6)
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 6) {
                            HStack(spacing: 6) {
                                ForEach([ObjectClass.person, .vehicle, .animal, .package], id: \.self) { object in
                                    ChipButton(title: object.title, isOn: model.settings.isObjectEnabled(object)) {
                                        model.toggleObject(object)
                                    }
                                }
                            }
                            HStack(spacing: 6) {
                                ForEach([ObjectClass.licensePlate, .face], id: \.self) { object in
                                    ChipButton(title: object.title, isOn: model.settings.isObjectEnabled(object)) {
                                        model.toggleObject(object)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                }
            }

            Card {
                VStack(alignment: .leading, spacing: 0) {
                    CardHeader(title: "Sensitivity", subtitle: "Defaults for every camera — override per camera below")
                    SliderRow(
                        label: "Confidence",
                        value: model.settingsBinding(\.confidence),
                        range: 0.1...0.95,
                        display: String(format: "%.2f", model.settings.confidence)
                    )
                    SliderRow(
                        label: "Min object size",
                        value: model.settingsBinding(\.minObjectSize),
                        range: 0.05...2.0,
                        display: String(format: "%.1f%%", model.settings.minObjectSize)
                    )
                    InlineSwitchRow(label: "Detect only on motion", isOn: model.settingsBinding(\.detectOnMotionOnly), tint: Theme.blue)
                    HStack(spacing: 10) {
                        Text("Detection rate").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 8)
                        SegmentedPicker(options: ["2 fps", "5 fps", "10 fps"], selection: fpsIndex)
                    }
                    .padding(.vertical, 7)
                }
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Per-camera overrides", subtitle: "Cameras inherit the defaults unless changed")
                ForEach(model.cameras) { camera in
                    HStack(spacing: 8) {
                        StatusDot(color: camera.isDetecting ? Theme.green : Theme.text3)
                        Text(camera.name).font(.system(size: 12.5))
                        Spacer()
                        if let value = camera.detectionConfidenceOverride {
                            Text("Custom · \(String(format: "%.2f", value)) confidence")
                                .font(.system(size: 12, weight: .medium))
                        } else {
                            Tag(text: "Inherit defaults", kind: .calm)
                        }
                    }
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                }
            }
        }
    }
}

// MARK: - Cameras

struct CamerasSettingsPanel: View {
    @Environment(AppModel.self) private var model

    private var firstCamera: Camera? { model.cameras.first }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Cameras", subtitle: "Discovered on your network or added by address · changes apply without restarting") {
                    Button {
                        model.route = .onboarding
                    } label: {
                        Label("Add camera", systemImage: "plus")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .primary))
                }
                ForEach(model.cameras) { camera in
                    HStack(spacing: 11) {
                        FeedView(scene: camera.scene, boxes: [], showBoxLabels: false)
                            .frame(width: 60, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(camera.name).font(.system(size: 12.5, weight: .semibold))
                            Text("\(camera.model) · \(camera.host) · \(camera.statusLine)")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text3)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Tag(text: "ONVIF")
                        Tag(text: camera.codec)
                        Button {
                            model.openCamera(camera.id)
                        } label: {
                            Text("Edit")
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    }
                    .padding(.vertical, 7)
                    .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                }
            }
        }

        if let camera = firstCamera {
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    CardHeader(
                        title: "\(camera.name) · Streams",
                        subtitle: "\(camera.model) · \(camera.host) · ONVIF"
                    ) {
                        Button {} label: { Text("Test stream") }.buttonStyle(ChromeButtonStyle(small: true))
                    }
                    KeyValueRow(key: "Main stream", value: "rtsp://…/h264Preview_01_main · \(camera.resolution) · \(camera.codec)", monospaced: true)
                    KeyValueRow(key: "Detection substream", value: "rtsp://…/h264Preview_01_sub · 640×360 · H.264", monospaced: true)
                    KeyValueRow(key: "Recording", value: "Stream copy · no transcode")
                }
            }
        }
    }
}

// MARK: - Recording & Storage

struct RecordingSettingsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Storage", subtitle: "Recordings live in a normal folder you can open in Finder") {
                    Button {} label: { Label("Change…", systemImage: "folder") }.buttonStyle(ChromeButtonStyle(small: true))
                }
                KeyValueRow(key: "Location", value: model.settings.recordingDirectory, monospaced: true)
                HStack(spacing: 10) {
                    ProgressBar(fraction: model.settings.storageUsedGB / max(model.settings.storageCapacityGB, 1))
                    Text("1.1 TB of 3.5 TB")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                        .fixedSize()
                }
                .padding(.top, 8)
                NumberStepper(label: "Keep recordings for", value: model.settingsBinding(\.retentionDays))
                    .padding(.top, 8)
                NumberStepper(label: "Keep events & snapshots for", value: model.settingsBinding(\.eventRetentionDays))
                InlineSwitchRow(label: "Overwrite oldest when full", isOn: model.settingsBinding(\.overwriteOldest))
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Recording per camera", subtitle: "Stream copy keeps CPU near zero — the media engine does the rest")
                ForEach(model.cameras) { camera in
                    HStack(spacing: 8) {
                        Text(camera.name).font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 8)
                        if camera.isRecording {
                            Tag(text: "Stream copy", kind: .calm)
                            Tag(text: camera.recordMode.title, kind: camera.recordMode == .continuous ? .green : .plain)
                        } else {
                            Tag(text: "Not recording", kind: .calm)
                        }
                        Button {
                            model.openCamera(camera.id)
                        } label: {
                            Text("Edit")
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    }
                    .padding(.vertical, 7)
                    .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                }
            }
        }
    }
}

// MARK: - Zones & Masks

struct ZonesSettingsPanel: View {
    @State private var zoneFrontSteps = true
    @State private var zoneDriveway = true
    @State private var maskBushes = true

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Card(padding: 10) {
                ZoneEditorCanvas()
            }

            VStack(spacing: 10) {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        CardHeader(title: "Zones", subtitle: "Events only count when an object is inside") {
                            Button {} label: { Image(systemName: "plus") }.buttonStyle(ChromeButtonStyle(small: true, iconOnly: true))
                        }
                        ZoneItemRow(swatch: Theme.blue2, title: "Front steps", subtitle: "Person · Package · Animal", isOn: $zoneFrontSteps)
                        ZoneItemRow(swatch: Theme.green, title: "Driveway", subtitle: "Vehicle · Person", isOn: $zoneDriveway)
                    }
                }
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        CardHeader(title: "Masks", subtitle: "Ignored areas — motion here never triggers")
                        ZoneItemRow(swatch: Color(hex: 0xFF6B61), title: "Bushes", subtitle: "Motion mask", isOn: $maskBushes)
                    }
                }
            }
        }
    }
}

struct ZoneItemRow: View {
    let swatch: Color
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 3).fill(swatch).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 0)
            ToggleSwitch(isOn: $isOn, tint: Theme.blue)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct ZoneEditorCanvas: View {
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            FeedView(scene: .porch, boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.94")]) {
                ZStack(alignment: .topLeading) {
                    zonePath(in: size)
                        .fill(Theme.blue.opacity(0.18))
                    zonePath(in: size)
                        .stroke(Theme.blue2, style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))

                    Text("Front steps")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(hex: 0x8CC4FF))
                        .position(x: 0.69 * size.width, y: 0.665 * size.height)

                    maskPath(in: size)
                        .fill(Color(hex: 0xFF6B61).opacity(0.14))
                    maskPath(in: size)
                        .stroke(Color(hex: 0xFF6B61), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))

                    Text("Mask · bushes")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xFF9A92))
                        .position(x: 0.085 * size.width, y: 0.71 * size.height)

                    VStack {
                        HStack(spacing: 6) {
                            Button {} label: { Label("Draw zone", systemImage: "pentagon") }
                                .buttonStyle(ChromeButtonStyle(kind: .primary, small: true))
                            Button {} label: { Text("Draw mask") }
                                .buttonStyle(ChromeButtonStyle(small: true))
                            Button {} label: { Text("Select") }
                                .buttonStyle(ChromeButtonStyle(small: true))
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        Spacer(minLength: 0)
                    }
                }
            }
            .aspectRatio(CGSize(width: max(size.width, 1), height: max(size.height, 1)), contentMode: .fit)
        }
        .aspectRatio(16.0 / 10.5, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func zonePath(in size: CGSize) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0.505 * size.width, y: 0.58 * size.height))
        path.addLine(to: CGPoint(x: 0.63 * size.width, y: 0.55 * size.height))
        path.addLine(to: CGPoint(x: 0.72 * size.width, y: 0.70 * size.height))
        path.addLine(to: CGPoint(x: 0.73 * size.width, y: 0.95 * size.height))
        path.addLine(to: CGPoint(x: 0.44 * size.width, y: 0.97 * size.height))
        path.addLine(to: CGPoint(x: 0.47 * size.width, y: 0.72 * size.height))
        path.closeSubpath()
        return path
    }

    private func maskPath(in size: CGSize) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0.0, y: 0.78 * size.height))
        path.addLine(to: CGPoint(x: 0.12 * size.width, y: 0.72 * size.height))
        path.addLine(to: CGPoint(x: 0.20 * size.width, y: 0.92 * size.height))
        path.addLine(to: CGPoint(x: 0.06 * size.width, y: 1.0 * size.height))
        path.addLine(to: CGPoint(x: 0.0, y: 1.0 * size.height))
        path.closeSubpath()
        return path
    }
}

// MARK: - Access & Pairing

struct AccessSettingsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Pair a device", subtitle: "Enter this code on another Mac, iPhone, or Home Assistant — it expires in 4:31")
                HStack(spacing: 18) {
                    QRPlaceholder()
                        .frame(width: 104, height: 104)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("K7QM-42")
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                            .kerning(4)
                            .foregroundStyle(Color(hex: 0xEAF3FF))
                        Text("“SwiftNVR” will appear on Jerry’s iPhone or in Home Assistant → Add integration → SwiftNVR.")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.text3)
                            .lineSpacing(2)
                    }
                }
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Paired devices", subtitle: "Scoped tokens — revoke any time")
                PairedDeviceRow(name: "Jerry’s iPhone", detail: "Viewer · last seen 2 min ago")
                PairedDeviceRow(name: "Home Assistant", detail: "Integration · created 3 days ago")
                InlineSwitchRow(label: "Require Touch ID to change settings", isOn: model.settingsBinding(\.requireTouchID), tint: Theme.blue)
                    .padding(.top, 4)
            }
        }
    }
}

struct PairedDeviceRow: View {
    let name: String
    let detail: String

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12.5, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.text3)
            }
            Spacer(minLength: 8)
            Button {} label: { Text("Revoke") }.buttonStyle(ChromeButtonStyle(small: true))
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

/// Decorative QR-like placeholder for the pairing code (M0 fixture).
struct QRPlaceholder: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            let modules = 21
            let cell = size.width / CGFloat(modules)
            let pad = cell * 0.6

            func cellRect(_ row: Int, _ col: Int) -> CGRect {
                CGRect(x: pad + CGFloat(col) * cell * 0.86, y: pad + CGFloat(row) * cell * 0.86, width: cell * 0.86, height: cell * 0.86)
            }

            func fillCell(_ row: Int, _ col: Int) {
                context.fill(Path(cellRect(row, col)), with: .color(Color(hex: 0x0B0E14)))
            }

            for row in 0..<modules {
                for col in 0..<modules {
                    // Finder patterns in three corners.
                    let inTopLeft = row < 7 && col < 7
                    let inTopRight = row < 7 && col >= modules - 7
                    let inBottomLeft = row >= modules - 7 && col < 7
                    if inTopLeft || inTopRight || inBottomLeft { continue }
                    if (row * 7 + col * 13 + row * col * 3) % 5 < 2 {
                        fillCell(row, col)
                    }
                }
            }

            for (originRow, originCol) in [(0, 0), (0, modules - 7), (modules - 7, 0)] {
                let outer = CGRect(x: pad + CGFloat(originCol) * cell * 0.86, y: pad + CGFloat(originRow) * cell * 0.86, width: 7 * cell * 0.86, height: 7 * cell * 0.86)
                context.fill(Path(outer), with: .color(Color(hex: 0x0B0E14)))
                let inner = outer.insetBy(dx: cell * 0.86, dy: cell * 0.86)
                context.fill(Path(inner), with: .color(.white))
                let core = inner.insetBy(dx: cell * 0.86, dy: cell * 0.86)
                context.fill(Path(core), with: .color(Color(hex: 0x0B0E14)))
            }
        }
    }
}
