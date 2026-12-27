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
    @State private var confidenceOverride = 0.55
    @State private var minObjectSizeOverride = 0.3
    @State private var fpsIndex = 1
    @State private var recordingMode: RecordingMode = .off
    @State private var useONVIFMotionTrigger = false
    @State private var homeKitMode: HomeKitMode = .off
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
        let liveImage = model.liveFrame(for: camera.id)?.image
        let streaming = model.cameraStatus[camera.id]?.isStreaming == true
        return VStack(spacing: 8) {
            FeedView(image: liveImage, boxes: model.displayBoxes(for: camera)) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        FeedPill(text: "LIVE", leadingDot: streaming, dotColor: Theme.green)
                        FeedPill(text: camera.name)
                        Spacer(minLength: 0)
                    }
                    if liveImage == nil {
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
                labeledField("Detection stream URL (optional)", text: $detectionURL, monospaced: true)
                Text("Leave the detection stream empty to run detection on the main stream. Point it at the camera's H.264 substream (640–1280 px, same aspect ratio) to keep the main stream smooth for live view and recording. Changing a URL reconnects the camera when you save.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(1)
            }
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

                        SliderRow(
                            label: "Confidence",
                            value: $confidenceOverride,
                            range: 0.1...0.95,
                            display: String(format: "%.2f", confidenceOverride)
                        )
                        SliderRow(
                            label: "Min object size",
                            value: $minObjectSizeOverride,
                            range: 0.05...2.0,
                            display: String(format: "%.1f%%", minObjectSizeOverride)
                        )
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
        return "Uses the global settings from Settings → Detection: \(objectText), confidence \(String(format: "%.2f", model.settings.confidence)), \(model.settings.detectionFPS) fps."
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
                    subtitle: "How this camera is exposed to Apple Home through the SwiftNVR bridge"
                )
                ForEach(HomeKitMode.allCases, id: \.self) { option in
                    homeKitModeOption(option)
                }
            }
        }
    }

    private func homeKitModeOption(_ option: HomeKitMode) -> some View {
        let selected = homeKitMode == option
        return Button {
            homeKitMode = option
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
                    Text(option.description)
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
        homeKitMode = camera.homeKitMode
        let resolved = camera.resolvedDetectionOverride(global: model.settings)
        useCustomDetection = camera.hasCustomDetection
        customObjects = Camera.normalizedObjects(resolved.enabledObjects)
        confidenceOverride = resolved.confidence
        minObjectSizeOverride = resolved.minObjectSize
        fpsIndex = [2, 5, 10].firstIndex(of: resolved.detectionFPS) ?? 1
    }

    private func save() {
        guard camera != nil else { return }
        let override: DetectionOverride? = useCustomDetection
            ? DetectionOverride(
                enabledObjects: customObjects,
                confidence: confidenceOverride,
                minObjectSize: minObjectSizeOverride,
                detectionFPS: [2, 5, 10][fpsIndex]
            )
            : nil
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
                homeKitMode: homeKitMode
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
