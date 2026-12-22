import SwiftUI
import SwiftNVRKit

/// Adds a camera by RTSP URL. Reachable from "Add Camera" buttons and the sidebar.
struct OnboardingScreen: View {
    @Environment(AppModel.self) private var model

    @State private var name = ""
    @State private var rtspURL = ""
    @State private var errorMessage: String?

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
                        Text("Cancel")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
                }
                .padding(.horizontal, 28)
                .padding(.top, 44)

                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Add a camera")
                            .font(.system(size: 24, weight: .semibold))
                            .tracking(-0.4)
                        Text("Enter the camera's RTSP URL. Use an H.264 stream — for example the camera's substream at 640–1280 px wide.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.text2)
                            .lineSpacing(2)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        labeledField("Name", text: $name, placeholder: "Optional", monospaced: false)
                        labeledField("RTSP URL", text: $rtspURL, placeholder: "rtsp://user:password@192.168.1.50/stream1", monospaced: true)
                        Text("Percent-encode special characters in the password (for example @ → %40).")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.text3)

                        if let errorMessage {
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).padding(.top, 1)
                                Text(errorMessage).font(.system(size: 12)).lineSpacing(1)
                            }
                            .foregroundStyle(Color(hex: 0xFF9A92))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.red.opacity(0.3), lineWidth: 1))
                        }
                    }

                    HStack(spacing: 8) {
                        Spacer()
                        Button {
                            model.route = .live
                        } label: {
                            Text("Cancel")
                        }
                        .buttonStyle(ChromeButtonStyle(kind: .ghost))

                        Button {
                            add()
                        } label: {
                            Text("Add Camera")
                        }
                        .buttonStyle(ChromeButtonStyle(kind: .primary))
                    }
                }
                .padding(28)
                .frame(maxWidth: 620, alignment: .leading)
                .background(Color(hex: 0x131822).opacity(0.78), in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.lineStrong, lineWidth: 1))
                .padding(.top, 22)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                .padding(.bottom, 26)

                Spacer(minLength: 0)
            }
        }
    }

    private func labeledField(_ title: String, text: Binding<String>, placeholder: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: monospaced ? .monospaced : .default))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        }
    }

    private func add() {
        let url = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            errorMessage = "Enter the camera's RTSP URL."
            return
        }
        do {
            let camera = try model.addCamera(name: name, rtspURL: url)
            errorMessage = nil
            name = ""
            rtspURL = ""
            model.openCamera(camera.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
