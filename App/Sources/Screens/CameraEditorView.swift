import SwiftUI
import SwiftNVRKit

/// Sheet for editing an existing camera: name, RTSP source, detection, recording preference and
/// per-camera confidence override. Changes are validated, written to SQLite and applied live.
struct CameraEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let cameraID: String

    @State private var name = ""
    @State private var rtspURL = ""
    @State private var isDetecting = true
    @State private var isRecording = true
    @State private var notify = true
    @State private var recordModeIndex = 0
    @State private var useCustomConfidence = false
    @State private var confidenceOverride = 0.55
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
                        if let errorMessage {
                            HStack(spacing: 7) {
                                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
                                Text(errorMessage).font(.system(size: 12))
                            }
                            .foregroundStyle(Color(hex: 0xFF9A92))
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
        .frame(width: 580, height: 700)
        .preferredColorScheme(.dark)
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
            Text("This stops the camera pipeline and deletes its saved events. Recordings are not deleted.")
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit Camera").font(.system(size: 17, weight: .semibold)).tracking(-0.2)
                Text("Changes are saved to the local database and applied live")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.text3)
            }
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
            FeedView(scene: camera.scene, boxes: model.displayBoxes(for: camera), liveImage: liveImage) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        if camera.isLive {
                            FeedPill(text: "LIVE", leadingDot: streaming)
                        } else {
                            FeedPill(text: "SAMPLE")
                        }
                        FeedPill(text: camera.name)
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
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
                if camera.isLive {
                    Button {
                        model.reconnectCamera(camera.id)
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(ChromeButtonStyle(small: true))
                }
            }
        }
    }

    private var generalCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                CardHeader(title: "General")
                labeledField("Name", text: $name)
                if camera?.isLive == true {
                    labeledField("RTSP URL", text: $rtspURL, monospaced: true)
                    Text("Use the camera's H.264 substream (640–1280 px) for detection. Changing the URL reconnects the pipeline when you save.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                } else {
                    Text("Sample camera — it shows a placeholder scene and has no stream URL. Use Add manually… to connect a real camera.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                }
            }
        }
    }

    private var detectionCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Detection", subtitle: "Apple Vision runs on this camera while detection is on")
                InlineSwitchRow(label: "Detect objects", isOn: $isDetecting, tint: Theme.blue, showsDivider: false)
                InlineSwitchRow(label: "Use a custom confidence for this camera", isOn: $useCustomConfidence, tint: Theme.blue)
                if useCustomConfidence {
                    SliderRow(
                        label: "Confidence",
                        value: $confidenceOverride,
                        range: 0.1...0.95,
                        display: String(format: "%.2f", confidenceOverride)
                    )
                } else {
                    Text("Using the global confidence from Settings → Detection (\(String(format: "%.2f", model.settings.confidence))). Enabled classes come from there too.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                        .padding(.top, 6)
                }
            }
        }
    }

    private var recordingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(title: "Recording & Alerts", subtitle: "Recording arrives with the recorder — these preferences are saved now")
                InlineSwitchRow(label: "Record this camera", isOn: $isRecording, showsDivider: false)
                HStack(spacing: 10) {
                    Text("Record mode").font(.system(size: 12.5)).foregroundStyle(Theme.text2)
                    Spacer(minLength: 8)
                    SegmentedPicker(options: RecordMode.allCases.map(\.title), selection: $recordModeIndex)
                }
                .padding(.vertical, 7)
                InlineSwitchRow(label: "Notify me about events", isOn: $notify)
            }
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
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        }
    }

    // MARK: - State

    private func load() {
        guard !loaded, let camera else { return }
        loaded = true
        name = camera.name
        rtspURL = camera.rtspURL
        isDetecting = camera.isDetecting
        isRecording = camera.isRecording
        notify = camera.notify
        recordModeIndex = RecordMode.allCases.firstIndex(of: camera.recordMode) ?? 0
        if let override = camera.detectionConfidenceOverride {
            useCustomConfidence = true
            confidenceOverride = override
        } else {
            useCustomConfidence = false
            confidenceOverride = model.settings.confidence
        }
    }

    private func save() {
        guard camera != nil else { return }
        do {
            let index = min(max(recordModeIndex, 0), RecordMode.allCases.count - 1)
            try model.updateCamera(
                cameraID,
                name: name,
                rtspURL: rtspURL,
                isDetecting: isDetecting,
                isRecording: isRecording,
                notify: notify,
                recordMode: RecordMode.allCases[index],
                confidenceOverride: useCustomConfidence ? confidenceOverride : nil
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
