import SwiftUI
import SwiftNVRKit

struct SettingsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Settings", subtitle: "Cameras, detection and zones")

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(SettingsPanel.allCases) { panel in
                        SettingsNavButton(panel: panel, isActive: model.settingsPanel == panel) {
                            if panel == .zones, model.zonesCameraID == nil {
                                model.zonesCameraID = model.cameras.first?.id
                            }
                            model.settingsPanel = panel
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 190)

                ScrollView {
                    VStack(spacing: 12) {
                        switch model.settingsPanel {
                        case .general:
                            GeneralSettingsPanel()
                        case .detection:
                            DetectionSettingsPanel()
                        case .cameras:
                            CamerasSettingsPanel()
                        case .zones:
                            ZonesSettingsPanel()
                        case .recording:
                            SettingsRecordingPanel()
                        case .backup:
                            SettingsBackupPanel()
                        case .homeKit:
                            HomeKitSettingsPanel()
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
                    isActive ? Theme.fill(0.085) : (hovering ? Theme.fill(0.05) : Color.clear)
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
    let trailing: () -> Trailing

    init(title: String, subtitle: String = "", @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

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
                    .overlay(Image(systemName: "viewfinder").font(.system(size: 18, weight: .medium)).foregroundStyle(Color(hex: 0x8FB8FF)))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Vision").font(.system(size: 14, weight: .semibold))
                    Text("Object detection on this Mac").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                }

                Spacer(minLength: 12)

                HStack(spacing: 22) {
                    StatView(label: "Classes", value: "\(model.settings.enabledObjects.count) of \(ObjectClass.allCases.count)")
                    StatView(label: "Rate", value: "\(model.settings.detectionFPS) fps")
                    StatView(label: "Avg detection", value: model.detectionLatencyMs.map { String(format: "%.0f ms", $0) } ?? "—")
                }
                .padding(.trailing, 4)
            }
        }

        HStack(alignment: .top, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 0) {
                    CardHeader(title: "Objects", subtitle: "Classes detected on every camera unless detection is off")
                    HStack(spacing: 6) {
                        ForEach(ObjectClass.allCases, id: \.self) { object in
                            ChipButton(title: object.title, isOn: model.settings.isObjectEnabled(object)) {
                                model.toggleObject(object)
                            }
                        }
                    }
                    .padding(.top, 2)

                    if model.settings.enabledObjects.isEmpty {
                        Text("No classes enabled — cameras will not detect anything.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text3)
                            .padding(.top, 10)
                    } else {
                        Text("Enabled: " + model.settings.enabledObjects.map(\.title).joined(separator: ", "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text3)
                            .padding(.top, 10)
                    }
                }
            }

            Card {
                VStack(alignment: .leading, spacing: 0) {
                    CardHeader(title: "Sensitivity", subtitle: "Applies to all cameras unless overridden in the camera editor")
                    // Per-class confidence thresholds; lower = more sensitive. Motion has
                    // no Vision confidence, so it is not listed here.
                    ForEach([ObjectClass.person, .animal, .vehicle, .text], id: \.self) { objectClass in
                        SliderRow(
                            label: "\(objectClass.title) confidence",
                            value: Binding(
                                get: { model.settings.confidence(for: objectClass) },
                                set: { newValue in
                                    model.settings.classConfidences[objectClass] = newValue
                                    model.saveSettings()
                                }
                            ),
                            range: 0.1...0.95,
                            display: String(format: "%.2f", model.settings.confidence(for: objectClass))
                        )
                    }
                    Text("Lower confidence is more sensitive (more detections, more false positives); higher is stricter.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .padding(.top, 1)
                        .padding(.bottom, 5)
                    SliderRow(
                        label: "Min object size",
                        value: model.settingsBinding(\.minObjectSize),
                        range: 0.05...2.0,
                        display: String(format: "%.1f%%", model.settings.minObjectSize)
                    )
                    HStack(spacing: 10) {
                        Text("Detection rate").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 8)
                        SegmentedPicker(options: ["2 fps", "5 fps", "10 fps"], selection: fpsIndex)
                    }
                    .padding(.vertical, 7)
                    HStack(spacing: 10) {
                        Text("Motion sensitivity").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                        Spacer(minLength: 8)
                        SegmentedPicker(options: MotionSensitivity.allCases.map(\.title), selection: Binding(
                            get: { MotionSensitivity.allCases.firstIndex(of: model.settings.motionSensitivity) ?? 0 },
                            set: { index in
                                model.settings.motionSensitivity = MotionSensitivity.allCases[index]
                                model.saveSettings()
                            }
                        ))
                    }
                    .padding(.vertical, 7)
                }
            }
        }

        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Cameras")
                if model.cameras.isEmpty {
                    Text("No cameras yet.").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                }
                ForEach(model.cameras) { camera in
                    HStack(spacing: 8) {
                        StatusDot(color: camera.runsDetection ? Theme.green : Theme.text3)
                        Text(camera.name).font(.system(size: 12.5))
                        Spacer(minLength: 8)
                        if !camera.runsDetection {
                            Tag(text: "Detection off", kind: .calm)
                        } else if camera.hasCustomDetection {
                            let resolved = camera.resolvedDetectionOverride(global: model.settings)
                            Text("Custom · \(resolved.enabledObjects.count) classes, \(resolved.classConfidences.count) thresholds, \(resolved.detectionFPS) fps")
                                .font(.system(size: 12, weight: .medium))
                        } else {
                            Tag(text: "Default · \(String(format: "%.2f", model.settings.confidence))", kind: .calm)
                        }
                        Button {
                            model.beginEditingCamera(camera.id)
                        } label: {
                            Text("Edit")
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    }
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                }
            }
        }
    }
}

// MARK: - General

struct GeneralSettingsPanel: View {
    @Environment(AppModel.self) private var model

    private var current: AppAppearance { model.settings.appearance }

    var body: some View {
        VStack(spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    CardHeader(
                        title: "Startup",
                        subtitle: "SwiftNVR keeps detecting and recording in the menu bar when its window is closed"
                    )
                    InlineSwitchRow(
                        label: "Launch SwiftNVR at login",
                        isOn: Binding(
                            get: { model.launchAtLogin },
                            set: { model.setLaunchAtLogin($0) }
                        ),
                        tint: Theme.blue,
                        showsDivider: false
                    )
                    Text("Also accessible from the SwiftNVR icon in the menu bar.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                    if let launchAtLoginError = model.launchAtLoginError {
                        Text(launchAtLoginError)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            SoftwareUpdateCard()
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    CardHeader(
                        title: "Appearance",
                        subtitle: "Choose how SwiftNVR looks. System follows your Mac's light/dark setting."
                    )
                    HStack(spacing: 10) {
                        ForEach(AppAppearance.allCases, id: \.self) { option in
                            appearanceOption(option)
                        }
                    }
                }
            }
        }
    }

    private func appearanceOption(_ option: AppAppearance) -> some View {
        let selected = current == option
        let icon: String
        let description: String
        switch option {
        case .system:
            icon = "circle.lefthalf.filled"
            description = "Match macOS"
        case .light:
            icon = "sun.max.fill"
            description = "Bright surfaces"
        case .dark:
            icon = "moon.fill"
            description = "Dark video-first UI"
        }
        return Button {
            model.settings.appearance = option
            model.saveSettings()
        } label: {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? Theme.blue.opacity(0.18) : Theme.fill(0.04))
                    .frame(height: 62)
                    .overlay {
                        Image(systemName: icon)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(selected ? Theme.blue2 : Theme.text2)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Theme.blue.opacity(0.5) : Theme.line, lineWidth: 1))
                VStack(spacing: 1) {
                    Text(option.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.text)
                    Text(description)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.text3)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 12).fill(selected ? Theme.fill(0.04) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? Theme.blue.opacity(0.6) : Theme.line, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Cameras

struct CamerasSettingsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Cameras") {
                    Button {
                        model.route = .onboarding
                    } label: {
                        Label("Add camera", systemImage: "plus")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .primary))
                }

                if model.cameras.isEmpty {
                    Text("No cameras yet. Add an RTSP camera to start.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text3)
                        .padding(.vertical, 8)
                }

                ForEach(model.cameras) { camera in
                    HStack(spacing: 11) {
                        FeedView(
                            image: model.sidebarFrame(for: camera.id)?.image,
                            boxes: [],
                            showBoxLabels: false
                        )
                        .frame(width: 60, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 7))

                        VStack(alignment: .leading, spacing: 1) {
                            Text(camera.name).font(.system(size: 12.5, weight: .semibold))
                            Text("\(camera.host) · \(model.statusText(for: camera))")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text3)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if camera.hasCustomDetection {
                            Tag(text: "Custom detection", kind: .blue)
                        }
                        if !camera.runsDetection {
                            Tag(text: "Detection off", kind: .calm)
                        }
                        Button {
                            model.beginEditingCamera(camera.id)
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

enum RegionDrawMode {
    case select, zone, mask
}

struct ZonesSettingsPanel: View {
    @Environment(AppModel.self) private var model

    @State private var mode: RegionDrawMode = .select
    @State private var draftPoints: [NormalizedPoint] = []
    @State private var selectedRegionID: String?

    // Point editing while drawing.
    @State private var draggingPointIndex: Int?
    @State private var hoveredPointIndex: Int?
    @State private var dragStartLocation: CGPoint?
    @State private var lastPointClickIndex: Int?
    @State private var lastPointClickTime = Date.distantPast

    private var camera: Camera? {
        if let id = model.zonesCameraID, let camera = model.camera(withID: id) {
            return camera
        }
        return model.cameras.first
    }

    var body: some View {
        if let camera {
            VStack(spacing: 12) {
                cameraSelector(current: camera)
                HStack(alignment: .top, spacing: 12) {
                    canvasArea(for: camera)
                    VStack(spacing: 10) {
                        regionList(kind: .zone, camera: camera)
                        regionList(kind: .mask, camera: camera)
                    }
                }
            }
            .onChange(of: camera.id) { _, _ in
                resetDraft()
                selectedRegionID = nil
            }
        } else {
            Card {
                VStack(spacing: 8) {
                    Image(systemName: "video.badge.plus")
                        .font(.system(size: 22))
                        .foregroundStyle(Theme.text3)
                    Text("Add a camera first").font(.system(size: 13, weight: .semibold))
                    Text("Zones and masks are drawn on a camera's video frame.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text3)
                    Button {
                        model.route = .onboarding
                    } label: {
                        Label("Add Camera", systemImage: "plus")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .primary))
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
        }
    }

    // MARK: Camera selector

    private func cameraSelector(current: Camera) -> some View {
        HStack(spacing: 8) {
            Text("Camera")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Theme.text2)
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(model.cameras) { candidate in
                        ChipButton(title: candidate.name, isOn: candidate.id == current.id) {
                            model.zonesCameraID = candidate.id
                        }
                    }
                }
                .padding(.vertical, 1)
            }
            .scrollIndicators(.hidden)
            Spacer(minLength: 0)
        }
    }

    // MARK: Canvas

    private func canvasArea(for camera: Camera) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    hitLayer(camera: camera, size: size)
                    VStack {
                        HStack(spacing: 6) {
                            toolbar(camera: camera)
                            Spacer(minLength: 0)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                }
            }
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))

            Text(hintText)
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
        }
    }

    private var hintText: String {
        switch mode {
        case .select:
            return "Select a zone or mask to highlight it, or start drawing a new one."
        case .zone:
            return "Click to add zone points. Drag a point to move it, double-click a point to delete it, then choose Finish (at least 3 points)."
        case .mask:
            return "Click to add mask points. Drag a point to move it, double-click a point to delete it, then choose Finish (at least 3 points)."
        }
    }

    private func hitLayer(camera: Camera, size: CGSize) -> some View {
        ZStack {
            if let image = model.sidebarFrame(for: camera.id)?.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                Color.black.opacity(0.15)
            } else {
                Color(hex: 0x0B0F15)
                VStack(spacing: 6) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.text3)
                    Text("No frame from \(camera.name) yet")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                }
            }

            Canvas { context, canvasSize in
                drawRegions(in: &context, size: canvasSize, camera: camera)
            }
            .allowsHitTesting(false)

            regionLabels(camera: camera, size: size)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                hoveredPointIndex = draftPointIndex(near: location, size: size)
            case .ended:
                hoveredPointIndex = nil
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    handleDragChanged(value, size: size)
                }
                .onEnded { value in
                    handleDragEnded(value, size: size, cameraID: camera.id)
                }
        )
    }

    private func drawRegions(in context: inout GraphicsContext, size: CGSize, camera: Camera) {
        for region in model.regions(forCamera: camera.id) {
            let path = polygonPath(region.points, in: size, closed: true)
            let selected = region.id == selectedRegionID
            let base: Color = region.kind == .zone ? Theme.blue2 : Color(hex: 0xFF6B61)
            context.fill(path, with: .color(base.opacity(region.enabled ? 0.16 : 0.05)))
            context.stroke(
                path,
                with: .color(base.opacity(region.enabled ? 0.95 : 0.35)),
                style: StrokeStyle(lineWidth: selected ? 2.2 : 1.2, dash: region.kind == .mask ? [5, 4] : [])
            )
        }
        if !draftPoints.isEmpty {
            let base: Color = mode == .mask ? Color(hex: 0xFF6B61) : Theme.blue2
            let path = polygonPath(draftPoints, in: size, closed: draftPoints.count >= 3)
            context.fill(path, with: .color(base.opacity(0.12)))
            context.stroke(path, with: .color(base), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            for (index, point) in draftPoints.enumerated() {
                let active = index == draggingPointIndex || index == hoveredPointIndex
                let radius: CGFloat = active ? 7.5 : 5.5
                let center = CGPoint(x: point.x * size.width, y: point.y * size.height)
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                let circle = Path(ellipseIn: rect)
                context.fill(circle, with: .color(active ? Color.white : base))
                context.stroke(
                    circle,
                    with: .color(active ? base : Color.black.opacity(0.65)),
                    style: StrokeStyle(lineWidth: active ? 2.5 : 1.5)
                )
            }
        }
    }

    @ViewBuilder
    private func regionLabels(camera: Camera, size: CGSize) -> some View {
        ForEach(model.regions(forCamera: camera.id)) { region in
            if let center = centroid(of: region.points) {
                Text(region.name)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(region.kind == .zone ? Color(hex: 0x9CCBFF) : Color(hex: 0xFF9A92))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
                    .position(x: center.x * size.width, y: center.y * size.height)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func toolbar(camera: Camera) -> some View {
        Button {
            resetDraft()
        } label: {
            Label("Select", systemImage: "cursorarrow")
        }
        .buttonStyle(ChromeButtonStyle(kind: mode == .select ? .primary : .standard, small: true))

        Button {
            mode = .zone
            resetDraftPointsOnly()
        } label: {
            Label("Draw zone", systemImage: "pentagon")
        }
        .buttonStyle(ChromeButtonStyle(kind: mode == .zone ? .primary : .standard, small: true))

        Button {
            mode = .mask
            resetDraftPointsOnly()
        } label: {
            Label("Draw mask", systemImage: "eye.slash")
        }
        .buttonStyle(ChromeButtonStyle(kind: mode == .mask ? .primary : .standard, small: true))

        if mode != .select {
            Button {
                finishDrawing(cameraID: camera.id)
            } label: {
                Label("Finish", systemImage: "checkmark")
            }
            .buttonStyle(ChromeButtonStyle(kind: draftPoints.count >= 3 ? .primary : .standard, small: true))
            .disabled(draftPoints.count < 3)
            .opacity(draftPoints.count >= 3 ? 1 : 0.5)

            Button("Cancel") {
                resetDraft()
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
        }
    }

    // MARK: Region list

    private func regionList(kind: RegionKind, camera: Camera) -> some View {
        let regions = model.regions(forCamera: camera.id).filter { $0.kind == kind }
        return Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(
                    title: kind == .zone ? "Zones" : "Masks",
                    subtitle: kind == .zone
                        ? "A detection only becomes an event inside an enabled zone"
                        : "Detections inside an enabled mask are ignored"
                )
                if regions.isEmpty {
                    Text(kind == .zone ? "No zones yet." : "No masks yet.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                } else {
                    ForEach(regions) { region in
                        regionRow(region)
                    }
                }
            }
        }
    }

    private func regionRow(_ region: CameraRegion) -> some View {
        let color: Color = region.kind == .zone ? Theme.blue2 : Color(hex: 0xFF6B61)
        let selected = region.id == selectedRegionID
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 10, height: 10)

            TextField(
                "Name",
                text: Binding(
                    get: { region.name },
                    set: { newValue in
                        var updated = region
                        updated.name = newValue
                        model.updateRegion(updated)
                    }
                )
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(Theme.fill(selected ? 0.08 : 0.035), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? color.opacity(0.7) : Theme.line, lineWidth: 1))

            ToggleSwitch(
                isOn: Binding(
                    get: { region.enabled },
                    set: { newValue in
                        var updated = region
                        updated.enabled = newValue
                        model.updateRegion(updated)
                    }
                ),
                tint: Theme.blue
            )

            Button {
                if selectedRegionID == region.id { selectedRegionID = nil }
                model.deleteRegion(region.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Interaction

    private func normalizedPoint(_ location: CGPoint, size: CGSize) -> NormalizedPoint {
        NormalizedPoint(
            x: min(max(Double(location.x / max(size.width, 1)), 0), 1),
            y: min(max(Double(location.y / max(size.height, 1)), 0), 1)
        )
    }

    /// Index of a draft point near `location` (within a comfortable grab radius in points).
    private func draftPointIndex(near location: CGPoint, size: CGSize) -> Int? {
        guard mode == .zone || mode == .mask,
              size.width > 0, size.height > 0,
              !draftPoints.isEmpty else { return nil }
        var best: (index: Int, distance: CGFloat)?
        for (index, point) in draftPoints.enumerated() {
            let candidate = CGPoint(x: point.x * size.width, y: point.y * size.height)
            let distance = hypot(candidate.x - location.x, candidate.y - location.y)
            guard distance <= 14 else { continue }
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        return best?.index
    }

    private func handleDragChanged(_ value: DragGesture.Value, size: CGSize) {
        if dragStartLocation == nil {
            dragStartLocation = value.startLocation
            if let index = draftPointIndex(near: value.startLocation, size: size) {
                draggingPointIndex = index
                // Keep lastPointClickIndex so the second click of a double-click can still
                // see which point was clicked first; it is cleared on a real drag or another click.
            }
        }
        guard mode == .zone || mode == .mask,
              let index = draggingPointIndex,
              draftPoints.indices.contains(index),
              size.width > 0, size.height > 0 else { return }
        draftPoints[index] = normalizedPoint(value.location, size: size)
    }

    private func handleDragEnded(_ value: DragGesture.Value, size: CGSize, cameraID: String) {
        let start = dragStartLocation ?? value.startLocation
        dragStartLocation = nil
        hoveredPointIndex = nil
        let distance = hypot(value.location.x - start.x, value.location.y - start.y)

        if let index = draggingPointIndex {
            draggingPointIndex = nil
            if distance < 4 {
                // A click (not a drag) on an existing point: second click deletes it.
                let now = Date()
                if lastPointClickIndex == index, now.timeIntervalSince(lastPointClickTime) <= 0.6 {
                    if draftPoints.indices.contains(index) {
                        draftPoints.remove(at: index)
                    }
                    lastPointClickIndex = nil
                    lastPointClickTime = .distantPast
                } else {
                    lastPointClickIndex = index
                    lastPointClickTime = now
                }
            } else {
                lastPointClickIndex = nil
            }
            return
        }

        // Not started on an existing point: treat a short press as a click.
        if distance < 4 {
            handleTap(value.location, size: size, cameraID: cameraID)
        }
    }

    private func handleTap(_ location: CGPoint, size: CGSize, cameraID: String) {
        guard size.width > 0, size.height > 0 else { return }
        let point = normalizedPoint(location, size: size)
        switch mode {
        case .zone, .mask:
            draftPoints.append(point)
            lastPointClickIndex = nil
            lastPointClickTime = .distantPast
        case .select:
            lastPointClickIndex = nil
            lastPointClickTime = .distantPast
            let hits = model.regions(forCamera: cameraID).filter { $0.contains(point) }
            selectedRegionID = hits.min { $0.points.count < $1.points.count }?.id
        }
    }

    private func resetDraftPointsOnly() {
        draftPoints = []
        draggingPointIndex = nil
        hoveredPointIndex = nil
        dragStartLocation = nil
        lastPointClickIndex = nil
        lastPointClickTime = .distantPast
    }

    private func resetDraft() {
        resetDraftPointsOnly()
        mode = .select
    }

    private func finishDrawing(cameraID: String) {
        guard draftPoints.count >= 3 else { return }
        let kind: RegionKind = mode == .mask ? .mask : .zone
        let region = model.addRegion(cameraID: cameraID, kind: kind, points: draftPoints)
        resetDraft()
        selectedRegionID = region.id
    }

    private func polygonPath(_ points: [NormalizedPoint], in size: CGSize, closed: Bool) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: CGPoint(x: first.x * size.width, y: first.y * size.height))
        for point in points.dropFirst() {
            path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height))
        }
        if closed {
            path.closeSubpath()
        }
        return path
    }

    private func centroid(of points: [NormalizedPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sumX = points.reduce(0.0) { $0 + $1.x }
        let sumY = points.reduce(0.0) { $0 + $1.y }
        return CGPoint(x: sumX / Double(points.count), y: sumY / Double(points.count))
    }
}
