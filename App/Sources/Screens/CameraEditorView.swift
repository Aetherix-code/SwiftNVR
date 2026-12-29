import SwiftUI
import SwiftNVRKit

/// Sheet for editing an existing camera: name, RTSP source, detection and the per-camera
/// confidence override. Changes are validated, written to SQLite and applied live.
struct CameraEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let cameraID: String

    @State private var name = ""
    @State private var rtspURL = ""
    @State private var detectionURL = ""
    @State private var isDetecting = true
    @State private var useCustomDetection = false
    @State private var customObjects: [ObjectClass] = []
    @State private var classConfidences: [ObjectClass: Double] = [:]
    @State private var minObjectSizeOverride = 0.1
    @State private var fpsIndex = 1
    @State private var recordingMode: RecordingMode = .off
    @State private var useONVIFMotionTrigger = false
    @State private var homeKitEnabled: Bool = false
    @State private var isDoorbell = false
    @State private var tlsModeIndex = 0
    @State private var tlsPin = ""
    @State private var fetchingPin = false
    @State private var pinMessage: String?
    @State private var errorMessage: String?
    @State private var loaded = false
    @State private var confirmDelete = false

    private var camera: Camera? { model.camera(withID: cameraID) }

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Rectangle().fill(Theme.line).frame(height: 1)

                ScrollView {
                    VStack(spacing: 12) {
                        if let camera {
                            preview(camera)
                        }
                        generalCard
                        detectionCard
                        recordingCard
                        homeKitCard
                        if let errorMessage {
                            HStack(spacing: 7) {
                                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                                Text(errorMessage).font(.system(size: 12))
                            }
                            .foregroundStyle(Theme.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Theme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.red.opacity(0.3), lineWidth: 1))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                }
                .scrollIndicators(.hidden)

                Rectangle().fill(Theme.line).frame(height: 1)
                footer
            }
        }
        .frame(width: 580, height: 900)
        .preferredColorScheme(model.preferredColorScheme)
        .onAppear(perform: load)
        .confirmationDialog(
            "Remove \(camera?.name ?? "camera")?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Remove Camera and Its Events", role: .destructive) {
                model.removeCamera(cameraID)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops the camera and deletes its events, snapshots and zones.")
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 10) {
            Text("Edit Camera").font(.system(size: 17, weight: .semibold)).tracking(-0.2)
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true, iconOnly: true))
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private func preview(_ camera: Camera) -> some View {
        let hasFrame = model.hasLiveFrame(for: camera.id)
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true
        return VStack(spacing: 8) {
            FeedView(liveCameraID: camera.id, store: model.frameStore, boxes: model.displayBoxes(for: camera)) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        FeedPill(text: "LIVE", leadingDot: streaming, dotColor: Theme.green)
                        FeedPill(text: camera.name)
                        Spacer(minLength: 0)
                    }
                    if !hasFrame {
                        Spacer(minLength: 0)
                        Text(model.statusText(for: camera))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text2)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                            .padding(.horizontal, 20)
                        Spacer(minLength: 0)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .padding(9)
            }
            .aspectRatio(16.0 / 7.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))

            HStack(spacing: 8) {
                StatusDot(color: model.statusDotColor(for: camera))
                Text(model.statusText(for: camera))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    model.reconnectCamera(camera.id)
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
                .buttonStyle(ChromeButtonStyle(small: true))
            }
        }
    }

    private var generalCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                CardHeader(title: "General")
                labeledField("Name", text: $name)
                labeledField("RTSP URL", text: $rtspURL, monospaced: true)
                if usesTLSURL {
                    tlsSection
                }
                labeledField("Detection stream URL (optional)", text: $detectionURL, monospaced: true)
                Text("Leave the detection stream empty to run detection on the main stream. Point it at the camera's H.264 substream (640–1280 px, same aspect ratio) to keep the main stream smooth for live view and recording. Changing a URL reconnects the camera when you save.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(1)
            }
        }
    }

    private var usesTLSURL: Bool {
        rtspURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("rtsps://")
    }

    private var tlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TLS certificate verification")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Theme.text2)
            Picker("", selection: $tlsModeIndex) {
                Text("Verify").tag(0)
                Text("Pin certificate").tag(1)
                Text("Allow untrusted").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch tlsModeIndex {
            case 1:
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TextField("SHA-256 fingerprint (64 hex characters)", text: $tlsPin)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
                        Button {
                            fetchPin()
                        } label: {
                            Text(fetchingPin ? "Fetching…" : "Fetch")
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                        .disabled(fetchingPin)
                    }
                    if let pinMessage {
                        Text(pinMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.red)
                    }
                    Text("Fetches the camera's current certificate fingerprint once, without verifying it, so you can decide whether to trust it. Streams then connect only while the camera presents this exact certificate.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                }
            case 2:
                Text("Disables certificate verification for this camera. The connection is still encrypted, but anyone able to impersonate the camera on your network could intercept it. Prefer pinning the certificate unless the camera rotates certificates frequently.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(1)
            default:
                Text("Uses standard system verification. Self-signed cameras (most LAN cameras and NVRs) will fail to connect — pin the camera's certificate instead.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(1)
            }
        }
    }

    private func fetchPin() {
        let trimmed = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = try? RTSPURL(trimmed) else {
            pinMessage = "Enter a valid rtsps:// URL first."
            return
        }
        pinMessage = nil
        fetchingPin = true
        Task {
            do {
                let pin = try await RTSPClient.captureTLSPin(url: url)
                tlsPin = pin.hexString
            } catch {
                pinMessage = error.localizedDescription
            }
            fetchingPin = false
        }
    }

    private var detectionCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Detection")
                InlineSwitchRow(label: "Detect objects", isOn: $isDetecting, tint: Theme.blue, showsDivider: false)
                InlineSwitchRow(label: "Use custom detection settings for this camera", isOn: $useCustomDetection, tint: Theme.blue)
                if useCustomDetection {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Objects")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.text2)
                        HStack(spacing: 6) {
                            ForEach(ObjectClass.allCases, id: \.self) { object in
                                ChipButton(title: object.title, isOn: customObjects.contains(object)) {
                                    toggleCustomObject(object)
                                }
                            }
                        }
                        .padding(.bottom, 4)

                        ForEach([ObjectClass.person, .animal, .vehicle, .text], id: \.self) { objectClass in
                            SliderRow(
                                label: "\(objectClass.title) confidence",
                                value: Binding(
                                    get: { classConfidences[objectClass] ?? model.settings.confidence(for: objectClass) },
                                    set: { classConfidences[objectClass] = $0 }
                                ),
                                range: 0.1...0.95,
                                display: String(format: "%.2f", classConfidences[objectClass] ?? model.settings.confidence(for: objectClass))
                            )
                        }
                        Text("Lower confidence is more sensitive (more detections, more false positives); higher is stricter.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                            .padding(.top, 1)
                            .padding(.bottom, 5)
                        SliderRow(
                            label: "Min object size",
                            value: $minObjectSizeOverride,
                            range: 0.05...2.0,
                            display: String(format: "%.1f%%", minObjectSizeOverride)
                        )
                        MinObjectSizePreview(cameraID: cameraID, minObjectSizePercent: $minObjectSizeOverride)
                            .padding(.top, 2)
                        HStack(spacing: 10) {
                            Text("Detection rate").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                            Spacer(minLength: 8)
                            SegmentedPicker(options: ["2 fps", "5 fps", "10 fps"], selection: $fpsIndex)
                        }
                        .padding(.vertical, 7)

                        if customObjects.isEmpty {
                            Text("No classes enabled — this camera will not detect anything.")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text3)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.top, 8)
                } else {
                    Text(globalDetectionSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                        .padding(.top, 6)
                }
            }
        }
    }

    private var globalDetectionSummary: String {
        let objects = model.settings.enabledObjects.map(\.title).joined(separator: ", ")
        let objectText = objects.isEmpty ? "none" : objects
        let thresholds = [ObjectClass.person, .animal, .vehicle, .text]
            .map { "\($0.title) \(String(format: "%.2f", model.settings.confidence(for: $0)))" }
            .joined(separator: " · ")
        return "Uses the global settings from Settings → Detection: \(objectText); thresholds \(thresholds); min size \(String(format: "%.1f%%", model.settings.minObjectSize)), \(model.settings.detectionFPS) fps."
    }

    private func toggleCustomObject(_ object: ObjectClass) {
        if let index = customObjects.firstIndex(of: object) {
            customObjects.remove(at: index)
        } else {
            customObjects.append(object)
        }
        let order = ObjectClass.allCases
        customObjects.sort { (order.firstIndex(of: $0) ?? Int.max) < (order.firstIndex(of: $1) ?? Int.max) }
    }

    private var recordingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(title: "Recording", subtitle: "The H.264 stream is saved as MP4 files without re-encoding")
                ForEach(RecordingMode.allCases, id: \.self) { option in
                    recordingOption(option)
                }
                if recordingMode == .events {
                    Rectangle().fill(Theme.line).frame(height: 1)
                    if detectionURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Add a detection stream URL above to wake detection from the camera's ONVIF motion events.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                            .lineSpacing(1)
                    } else {
                        InlineSwitchRow(
                            label: "Wake detection from camera ONVIF motion",
                            isOn: $useONVIFMotionTrigger,
                            tint: Theme.blue,
                            showsDivider: false
                        )
                        Text("Keeps the detection stream stopped while the scene is quiet and starts Vision detection only when the camera reports motion. Falls back to always-on detection if ONVIF is unavailable.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                            .lineSpacing(1)
                        if let statusText = onvifStatusText {
                            Text(statusText)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(onvifStatusColor)
                                .lineSpacing(1)
                        }
                    }
                }
                Text("Files are kept for \(model.settings.recordingRetentionDays) days (Settings → Recording).")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .padding(.top, 2)
            }
        }
    }

    private var homeKitCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(
                    title: "HomeKit",
                    subtitle: "Expose this camera to Apple Home through the SwiftNVR bridge"
                )
                InlineSwitchRow(
                    label: "Show in Apple Home",
                    isOn: $homeKitEnabled,
                    tint: Theme.green,
                    showsDivider: false
                )
                Text("Adds live H.264 video and audio, snapshots, motion notifications and HomeKit Secure Video recording (up to 1080p) through the HomeKit bridge.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(1)
                if homeKitEnabled {
                    Rectangle().fill(Theme.line).frame(height: 1)
                    InlineSwitchRow(
                        label: "Video doorbell (ring button)",
                        isOn: $isDoorbell,
                        tint: Theme.blue,
                        showsDivider: false
                    )
                    Text("Adds a HomeKit Doorbell service. Button presses are read from the camera's ONVIF Visitor event and trigger a doorbell notification and HKSV recording.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                    if isDoorbell {
                        doorbellStatusText
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var doorbellStatusText: some View {
        let status = model.doorbellTriggerStatuses[cameraID]
        switch status {
        case .connected:
            Text("Doorbell trigger connected — ONVIF Visitor events will ring HomeKit.")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.green)
                .lineSpacing(1)
        case .connecting:
            Text("Connecting to the camera's ONVIF event service…")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text3)
                .lineSpacing(1)
        case .unavailable(let reason):
            Text("Doorbell trigger unavailable: \(reason)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.red)
                .lineSpacing(1)
        case nil:
            EmptyView()
        }
    }

    private var onvifStatusText: String? {
        guard let camera, camera.useONVIFMotionTrigger,
              let status = model.onvifTriggerStatuses[camera.id] else { return nil }
        switch status {
        case .connecting:
            return "Connecting to the camera's ONVIF event service…"
        case .connected:
            return "ONVIF connected — detection wakes on camera motion."
        case .unavailable(let reason):
            return "\(reason) Falling back to always-on detection."
        }
    }

    private var onvifStatusColor: Color {
        guard let camera, let status = model.onvifTriggerStatuses[camera.id] else { return Theme.text3 }
        switch status {
        case .connected: return Theme.green
        case .connecting: return Theme.text2
        case .unavailable: return Theme.amber
        }
    }

    private func recordingOption(_ option: RecordingMode) -> some View {
        let selected = recordingMode == option
        return Button {
            recordingMode = option
        } label: {
            HStack(alignment: .top, spacing: 9) {
                ZStack {
                    Circle()
                        .strokeBorder(selected ? Theme.blue : Theme.lineStrong, lineWidth: 1.5)
                        .frame(width: 16, height: 16)
                    if selected {
                        Circle().fill(Theme.blue).frame(width: 8, height: 8)
                    }
                }
                .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(option.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                    Text(recordingDescription(option))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .multilineTextAlignment(.leading)
                        .lineSpacing(1)
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(Theme.fill(selected ? 0.06 : 0.025), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? Theme.blue.opacity(0.6) : Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func recordingDescription(_ option: RecordingMode) -> String {
        switch option {
        case .off:
            "Nothing is recorded."
        case .continuous:
            "Records continuously in MP4 files (\(model.settings.recordingSegmentMinutes) min each, set in Settings → Recording)."
        case .events:
            "Records only while objects are detected, including 5 seconds before and after."
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                confirmDelete = true
            } label: {
                Label("Remove Camera…", systemImage: "trash")
            }
            .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Text("Cancel")
            }
            .buttonStyle(ChromeButtonStyle(kind: .ghost))

            Button {
                save()
            } label: {
                Text("Save Changes")
            }
            .buttonStyle(ChromeButtonStyle(kind: .primary))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func labeledField(_ title: String, text: Binding<String>, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: monospaced ? .monospaced : .default))
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        }
    }

    // MARK: - State

    private func load() {
        guard !loaded, let camera else { return }
        loaded = true
        name = camera.name
        rtspURL = camera.rtspURL
        detectionURL = camera.detectionURL ?? ""
        isDetecting = camera.isDetecting
        recordingMode = camera.recordingMode
        useONVIFMotionTrigger = camera.useONVIFMotionTrigger
        homeKitEnabled = camera.homeKitEnabled
        isDoorbell = camera.isDoorbell
        let resolved = camera.resolvedDetectionOverride(global: model.settings)
        useCustomDetection = camera.hasCustomDetection
        customObjects = Camera.normalizedObjects(resolved.enabledObjects)
        classConfidences = resolved.classConfidences
        minObjectSizeOverride = resolved.minObjectSize
        fpsIndex = [2, 5, 10].firstIndex(of: resolved.detectionFPS) ?? 1
        switch camera.rtspTLSTrust {
        case .system:
            tlsModeIndex = 0
        case .pinnedSHA256(let digest):
            tlsModeIndex = 1
            tlsPin = digest.hexString
        case .allowUntrusted:
            tlsModeIndex = 2
        }
    }

    private func save() {
        guard camera != nil else { return }
        let override: DetectionOverride? = useCustomDetection
            ? DetectionOverride(
                enabledObjects: customObjects,
                classConfidences: classConfidences,
                minObjectSize: minObjectSizeOverride,
                detectionFPS: [2, 5, 10][fpsIndex]
            )
            : nil
        let tlsPolicy: RTSPTLSTrustPolicy
        switch tlsModeIndex {
        case 1:
            let trimmedPin = tlsPin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let digest = Data(hexString: trimmedPin), digest.count == 32 else {
                errorMessage = "Enter the certificate's SHA-256 fingerprint (64 hex characters), or use Fetch."
                return
            }
            tlsPolicy = .pinnedSHA256(digest)
        case 2:
            tlsPolicy = .allowUntrusted
        default:
            tlsPolicy = .system
        }
        do {
            try model.updateCamera(
                cameraID,
                name: name,
                rtspURL: rtspURL,
                detectionURL: detectionURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : detectionURL,
                isDetecting: isDetecting,
                detectionOverride: override,
                recordingMode: recordingMode,
                useONVIFMotionTrigger: useONVIFMotionTrigger,
                homeKitEnabled: homeKitEnabled,
                rtspTLSTrust: tlsPolicy,
                isDoorbell: homeKitEnabled && isDoorbell
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Snapshot of the camera being edited with a box whose area equals the chosen
/// minimum object size, so the slider's effect is visible before saving. Uses the
/// camera's most recent event snapshot; when it has none, a fresh frame is
/// captured from the live stream instead of showing a stock image.
struct MinObjectSizePreview: View {
    @Environment(AppModel.self) private var model
    let cameraID: String
    @Binding var minObjectSizePercent: Double

    /// Fresh frame captured from the live stream when no event snapshot exists.
    @State private var capturedImage: CGImage?

    /// Most recent snapshot captured from this camera.
    private var cameraSnapshot: CGImage? {
        guard let event = model.events(forCamera: cameraID).first(where: { $0.snapshotPath != nil }) else {
            return nil
        }
        return model.snapshotImage(for: event)
    }

    private var displayImage: CGImage? { cameraSnapshot ?? capturedImage }

    private func captureLiveFrame() {
        if cameraSnapshot == nil {
            capturedImage = model.frameStore.latestImage(for: cameraID)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack {
                    if let displayImage {
                        // Fit, never fill: a snapshot with a non-16:9 aspect (e.g. 4:3)
                        // letterboxes instead of being cropped.
                        Image(decorative: displayImage, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        Color(hex: 0x0B0F15)
                        Text("Waiting for a live frame…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text2)
                    }
                    // The image is centered and letterboxed; measure the box against
                    // the displayed image rect, not the container.
                    let imageAspect = displayImage.map { Double($0.width) / Double($0.height) } ?? 16.0 / 9.0
                    let containerAspect = Double(geo.size.width) / max(1, Double(geo.size.height))
                    let displayedSize: CGSize = imageAspect > containerAspect
                        ? CGSize(width: geo.size.width, height: geo.size.width / imageAspect)
                        : CGSize(width: geo.size.height * imageAspect, height: geo.size.height)
                    // Box area = minObjectSizePercent of the displayed frame, person-like aspect.
                    let fraction = min(1, max(0, minObjectSizePercent / 100))
                    let aspect: CGFloat = 0.55
                    let height = min(displayedSize.height, sqrt(displayedSize.width * displayedSize.height * fraction / aspect))
                    let width = min(displayedSize.width, height * aspect)
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Theme.amber, lineWidth: 2)
                        .frame(width: width, height: height)
                        .background(Theme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    Text(String(format: "%.1f%%", minObjectSizePercent))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(Theme.amber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0x0B0F15).opacity(0.75), in: Capsule())
                        .position(x: geo.size.width / 2, y: geo.size.height / 2 - height / 2 - 10)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))

            Text(cameraSnapshot != nil
                 ? "Snapshot from this camera: detections smaller than this box are ignored."
                 : capturedImage != nil
                    ? "Live frame captured just now: detections smaller than this box are ignored."
                    : "Waiting for a live frame from this camera.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
        }
        .onAppear(perform: captureLiveFrame)
    }
}
