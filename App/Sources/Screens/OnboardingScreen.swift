import SwiftUI
import SwiftNVRKit

struct OnboardingScreen: View {
    @Environment(AppModel.self) private var model

    struct DiscoveredCamera: Identifiable {
        let id: String
        let name: String
        let model: String
        let tags: [String]
        let scene: SceneKind
        var isOn: Bool
    }

    @State private var cameras: [DiscoveredCamera] = [
        .init(id: "front-porch", name: "Front Porch", model: "Reolink RLC-810A · 192.168.1.42", tags: ["ONVIF", "4K", "H.265"], scene: .porch, isOn: true),
        .init(id: "driveway", name: "Driveway", model: "Reolink RLC-820A · 192.168.1.43", tags: ["ONVIF", "4K", "H.265"], scene: .driveway, isOn: true),
        .init(id: "backyard", name: "Backyard", model: "Reolink RLC-520A · 192.168.1.44", tags: ["ONVIF", "2K", "H.265"], scene: .yard, isOn: true),
        .init(id: "side-gate", name: "Side Gate", model: "Tapo C120 · 192.168.1.51", tags: ["ONVIF", "2K", "H.264"], scene: .gate, isOn: true),
        .init(id: "garage", name: "Garage", model: "Amcrest IP5M · 192.168.1.52", tags: ["ONVIF", "2K", "H.265"], scene: .garage, isOn: true),
        .init(id: "living-room", name: "Living Room", model: "Tapo C210 · 192.168.1.61", tags: ["ONVIF", "2K", "H.264"], scene: .living, isOn: false),
    ]

    @State private var showManualForm = false
    @State private var manualName = ""
    @State private var manualURL = ""
    @State private var manualError: String?

    private var selectedCount: Int {
        cameras.filter(\.isOn).count
    }

    private func addManualCamera() {
        let url = manualURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            manualError = "Enter the camera's RTSP URL."
            return
        }
        do {
            let camera = try model.addCamera(name: manualName, rtspURL: url)
            manualError = nil
            manualURL = ""
            manualName = ""
            model.openCamera(camera.id)
        } catch {
            manualError = error.localizedDescription
        }
    }

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            RadialGradient(
                colors: [Theme.blue.opacity(0.16), .clear],
                center: UnitPoint(x: 0.5, y: -0.1),
                startRadius: 0,
                endRadius: 640
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button {
                        model.route = .live
                    } label: {
                        Text("Skip setup")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
                }
                .padding(.horizontal, 28)
                .padding(.top, 44)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        stepsRow

                        VStack(alignment: .leading, spacing: 6) {
                            Text("We found \(cameras.count) cameras on your network")
                                .font(.system(size: 24, weight: .semibold))
                                .tracking(-0.4)
                            Text("Pick the ones SwiftNVR should watch. Streams, substreams and detection are set up for you — you can change anything later.")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.text2)
                                .lineSpacing(2)
                        }

                        HStack(spacing: 8) {
                            Image(systemName: "folder").font(.system(size: 12)).foregroundStyle(Theme.text2)
                            Text("Recordings will be saved to").font(.system(size: 12)).foregroundStyle(Theme.text2)
                            Text("~/Movies/SwiftNVR").font(.system(size: 12, weight: .semibold))
                            Text("· 2.4 TB free").font(.system(size: 12)).foregroundStyle(Theme.text3)
                        }
                        .padding(.horizontal, 11)
                        .frame(height: 32)
                        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))

                        VStack(spacing: 7) {
                            ForEach(Array(cameras.enumerated()), id: \.element.id) { index, camera in
                                DiscoveredCameraRow(camera: camera) {
                                    cameras[index].isOn.toggle()
                                }
                            }
                        }

                        if showManualForm {
                            manualAddForm
                        }

                        HStack(spacing: 10) {
                            Button {
                                withAnimation(.easeOut(duration: 0.15)) { showManualForm.toggle() }
                            } label: {
                                Text(showManualForm ? "Hide manual setup" : "Add manually…")
                            }
                            .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
                            Spacer(minLength: 8)
                            Text("\(selectedCount) selected")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.text3)
                            Button {
                                model.route = .live
                            } label: {
                                Text("Add \(selectedCount) camera\(selectedCount == 1 ? "" : "s")")
                            }
                            .buttonStyle(ChromeButtonStyle(kind: .primary))
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: 700, alignment: .leading)
                    .background(Color(hex: 0x131822).opacity(0.78), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.lineStrong, lineWidth: 1))
                    .padding(.top, 22)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 26)
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private var manualAddForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add an RTSP camera").font(.system(size: 13.5, weight: .semibold))
            Text("Paste the camera's RTSP URL (for example rtsp://user:pass@192.168.1.50/stream1). Use its H.264 substream, 640–1280 px wide, for detection.")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.text3)
                .lineSpacing(1)

            HStack(spacing: 8) {
                TextField("Name", text: $manualName)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 10)
                    .frame(width: 160, height: 32)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))

                TextField("rtsp://user:pass@192.168.1.50/stream1", text: $manualURL)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))

                Button {
                    addManualCamera()
                } label: {
                    Text("Connect")
                }
                .buttonStyle(ChromeButtonStyle(kind: .primary))
            }

            if let manualError {
                Text(manualError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(hex: 0xFF9A92))
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
    }

    private var stepsRow: some View {
        HStack(spacing: 8) {
            StepBadge(number: 1, title: "Storage", state: .done)
            StepLine()
            StepBadge(number: 2, title: "Cameras", state: .now)
            StepLine()
            StepBadge(number: 3, title: "AI", state: .upcoming)
            StepLine()
            StepBadge(number: 4, title: "Ready", state: .upcoming)
        }
    }
}

struct StepLine: View {
    var body: some View {
        Rectangle().fill(Theme.lineStrong).frame(height: 1).frame(maxWidth: .infinity)
    }
}

struct StepBadge: View {
    enum State { case done, now, upcoming }
    let number: Int
    let title: String
    let state: State

    var body: some View {
        HStack(spacing: 7) {
            ZStack {
                Circle().fill(circleBackground).frame(width: 20, height: 20)
                switch state {
                case .done:
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                case .now:
                    Text("\(number)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(Color(hex: 0x0A0C10))
                case .upcoming:
                    Text("\(number)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(Theme.text3)
                }
            }
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(state == .now ? Theme.text : (state == .done ? Theme.text2 : Theme.text3))
                .fixedSize()
        }
    }

    private var circleBackground: Color {
        switch state {
        case .done: Theme.blue.opacity(0.85)
        case .now: .white
        case .upcoming: Color.white.opacity(0.07)
        }
    }
}

struct DiscoveredCameraRow: View {
    let camera: OnboardingScreen.DiscoveredCamera
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                FeedView(scene: camera.scene, boxes: [], showBoxLabels: false)
                    .frame(width: 62, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 1) {
                    Text(camera.name).font(.system(size: 13, weight: .semibold))
                    Text(camera.model)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    ForEach(camera.tags, id: \.self) { tag in
                        Tag(text: tag)
                    }
                }
                ZStack {
                    Circle().fill(camera.isOn ? Theme.blue : Color.clear).frame(width: 21, height: 21)
                    Circle()
                        .strokeBorder(camera.isOn ? Color.clear : Color.white.opacity(0.25), lineWidth: 1.5)
                        .frame(width: 21, height: 21)
                    if camera.isOn {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    }
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 12)
            .frame(height: 54)
            .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
