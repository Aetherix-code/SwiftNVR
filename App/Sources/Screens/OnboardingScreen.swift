import SwiftUI
import SwiftNVRKit

/// Adds a camera via a brand preset or a custom RTSP URL, with local network discovery.
struct OnboardingScreen: View {
    @Environment(AppModel.self) private var model

    @State private var brandID = "custom"
    @State private var name = ""
    @State private var rtspURL = ""
    @State private var host = ""
    @State private var port = ""
    @State private var streamPath = ""
    @State private var username = ""
    @State private var password = ""
    @State private var useSubstreamForDetection = true
    @State private var errorMessage: String?

    @State private var isDiscovering = false
    @State private var discovered: [DiscoveredCamera] = []
    @State private var hasDiscovered = false

    private var preset: CameraBrandPreset? { CameraBrandPreset.preset(id: brandID) }

    private var mainURL: String? {
        guard let preset else { return nil }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return nil }
        return preset.rtspURL(
            host: trimmedHost,
            username: username,
            password: password,
            port: Int(port.trimmingCharacters(in: .whitespacesAndNewlines)),
            useSubstream: false,
            pathOverride: preset.pathLabel != nil ? streamPath : nil
        )
    }

    private var detectionURL: String? {
        guard let preset, useSubstreamForDetection, preset.subPath != nil else { return nil }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return nil }
        return preset.rtspURL(
            host: trimmedHost,
            username: username,
            password: password,
            port: Int(port.trimmingCharacters(in: .whitespacesAndNewlines)),
            useSubstream: true,
            pathOverride: preset.pathLabel != nil ? streamPath : nil
        )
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
                        Text("Cancel")
                    }
                    .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true))
                }
                .padding(.horizontal, 28)
                .padding(.top, 44)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Add a camera")
                                .font(.system(size: 24, weight: .semibold))
                                .tracking(-0.4)
                            Text("Pick a brand preset and enter the camera's address, or enter a full RTSP URL. Presets with a substream use the lower-resolution stream for detection automatically.")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.text2)
                                .lineSpacing(2)
                        }

                        discoverySection

                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Brand").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
                                ScrollView(.horizontal) {
                                    HStack(spacing: 6) {
                                        ChipButton(title: "Custom URL", isOn: brandID == "custom") {
                                            brandID = "custom"
                                        }
                                        ForEach(CameraBrandPreset.all) { option in
                                            ChipButton(title: option.name, isOn: brandID == option.id) {
                                                brandID = option.id
                                                if port.isEmpty { port = "" }
                                            }
                                        }
                                    }
                                }
                                .scrollIndicators(.hidden)
                            }

                            labeledField("Name", text: $name, placeholder: "Optional", monospaced: false)

                            if let preset {
                                presetFields(preset)
                            } else {
                                labeledField("RTSP URL", text: $rtspURL, placeholder: "rtsp://user:password@192.168.1.50/stream1", monospaced: true)
                                    .onChange(of: rtspURL) { _, newValue in
                                        autoDetectBrand(from: newValue)
                                    }
                                Text("Percent-encode special characters in the password (for example @ → %40).")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Theme.text3)
                            }

                            if let errorMessage {
                                HStack(alignment: .top, spacing: 7) {
                                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).padding(.top, 1)
                                    Text(errorMessage).font(.system(size: 12)).lineSpacing(1)
                                }
                                .foregroundStyle(Theme.red)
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
                    .frame(maxWidth: 660, alignment: .leading)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.lineStrong, lineWidth: 1))
                    .padding(.top, 22)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 26)
                    .frame(maxWidth: .infinity)
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    // MARK: - Preset fields

    @ViewBuilder
    private func presetFields(_ preset: CameraBrandPreset) -> some View {
        HStack(alignment: .top, spacing: 10) {
            labeledField("Host / IP", text: $host, placeholder: "192.168.1.50", monospaced: true)
            VStack(alignment: .leading, spacing: 5) {
                Text("Port").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
                TextField(String(preset.defaultPort), text: $port)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 10)
                    .frame(width: 74, height: 34)
                    .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
            }
        }
        if let pathLabel = preset.pathLabel {
            labeledField(pathLabel, text: $streamPath, placeholder: "A1B2C3D4E5F6", monospaced: true)
        }
        HStack(alignment: .top, spacing: 10) {
            labeledField("Username", text: $username, placeholder: "admin", monospaced: false)
            labeledSecureField("Password", text: $password, placeholder: "Password")
        }

        if preset.subPath != nil {
            Toggle(isOn: $useSubstreamForDetection) {
                Text("Use the substream for detection")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.text2)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Theme.blue)
        }

        VStack(alignment: .leading, spacing: 5) {
            Text(preset.notes)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.text3)
                .lineSpacing(1)
            if let mainURL {
                Text("Main: \(mainURL)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if let detectionURL {
                Text("Detection: \(detectionURL)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Discovery

    private var discoverySection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cameras on your network")
                        .font(.system(size: 13, weight: .semibold))
                    Text("ONVIF WS-Discovery and Bonjour — cameras are found by IP; credentials are still required.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                }
                Spacer(minLength: 8)
                Button {
                    discover()
                } label: {
                    if isDiscovering {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Searching…")
                        }
                    } else {
                        Label("Discover Cameras", systemImage: "wifi")
                    }
                }
                .buttonStyle(ChromeButtonStyle())
                .disabled(isDiscovering)
            }

            if hasDiscovered {
                if discovered.isEmpty {
                    Text("No cameras responded. Make sure the Mac and cameras are on the same network, or enter the URL manually.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                } else {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(sortedDiscovered) { camera in
                                let added = isAlreadyPresent(camera)
                                HStack(spacing: 8) {
                                    StatusDot(color: added ? Theme.text3 : Theme.green)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(camera.name)
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .lineLimit(1)
                                        Text("\(camera.host)\(camera.port.map { ":\($0)" } ?? "") · \(camera.source)")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Theme.text3)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    if added {
                                        Tag(text: "Already added", kind: .calm)
                                    } else if let brand = camera.suggestedBrandID.flatMap(CameraBrandPreset.preset(id:)) {
                                        Tag(text: brand.name, kind: .blue)
                                    }
                                    Button(added ? "Added" : "Use") {
                                        applyDiscovered(camera)
                                    }
                                    .buttonStyle(ChromeButtonStyle(small: true))
                                    .disabled(added)
                                    .opacity(added ? 0.45 : 1)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(Theme.fill(0.03), in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
                                .opacity(added ? 0.6 : 1)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                    .scrollIndicators(.hidden)
                }
            }
        }
        .padding(12)
        .background(Theme.fill(0.025), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
    }

    /// Cameras already configured in SwiftNVR (matched by host) are listed last and disabled.
    private var sortedDiscovered: [DiscoveredCamera] {
        let available = discovered.filter { !isAlreadyPresent($0) }
        let existing = discovered.filter { isAlreadyPresent($0) }
        return available + existing
    }

    private func isAlreadyPresent(_ camera: DiscoveredCamera) -> Bool {
        let host = camera.host.lowercased()
        return model.cameras.contains { $0.host.lowercased() == host }
    }

    private func discover() {
        guard !isDiscovering else { return }
        isDiscovering = true
        hasDiscovered = false
        discovered = []
        Task { @MainActor in
            let found = await CameraDiscovery.discover(timeout: 2.5)
            discovered = found
            hasDiscovered = true
            isDiscovering = false
        }
    }

    private func applyDiscovered(_ camera: DiscoveredCamera) {
        guard !isAlreadyPresent(camera) else { return }
        host = camera.host
        if let suggested = camera.suggestedBrandID, CameraBrandPreset.preset(id: suggested) != nil {
            brandID = suggested
        } else if brandID == "custom" {
            // No brand hint; pre-fill the host and let the user pick a preset or finish the URL.
            rtspURL = "rtsp://\(camera.host)/"
        }
        errorMessage = nil
    }

    /// When a pasted custom URL matches a known brand pattern (currently UniFi Protect's
    /// rtsps:// on port 7441), switches to that preset and pre-fills its fields.
    private func autoDetectBrand(from rawURL: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard brandID == "custom",
              let detected = CameraBrandPreset.guessBrand(fromURL: trimmed),
              let parsed = try? RTSPURL(trimmed) else { return }
        brandID = detected.id
        host = parsed.host
        port = parsed.port == detected.defaultPort ? "" : String(parsed.port)
        username = parsed.username ?? ""
        password = parsed.password ?? ""
        // The path is the per-camera ID; drop any query (e.g. ?enableSrtp, which the preset
        // replaces with the detection-stream quality parameter).
        streamPath = parsed.path.split(separator: "?", maxSplits: 1).first
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) } ?? ""
        errorMessage = nil
    }

    // MARK: - Fields

    private func labeledField(_ title: String, text: Binding<String>, placeholder: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: monospaced ? .monospaced : .default))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .frame(maxWidth: .infinity)
                .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func labeledSecureField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
            SecureField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .padding(.horizontal, 10)
                .frame(height: 34)
                .frame(maxWidth: .infinity)
                .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Add

    private func add() {
        errorMessage = nil
        do {
            let camera: Camera
            if let preset {
                let trimmedHost = CameraBrandPreset.cleanedHost(host)
                guard !trimmedHost.isEmpty else {
                    errorMessage = "Enter the camera's IP address or hostname."
                    return
                }
                if let pathLabel = preset.pathLabel,
                   streamPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    errorMessage = "Enter the \(pathLabel)."
                    return
                }
                host = trimmedHost
                let url = preset.rtspURL(
                    host: trimmedHost,
                    username: username,
                    password: password,
                    port: Int(port.trimmingCharacters(in: .whitespacesAndNewlines)),
                    useSubstream: false,
                    pathOverride: preset.pathLabel != nil ? streamPath : nil
                )
                let detection = detectionURL
                let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? preset.name : name
                camera = try model.addCamera(name: finalName, rtspURL: url, detectionURL: detection)
            } else {
                let url = rtspURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !url.isEmpty else {
                    errorMessage = "Enter the camera's RTSP URL."
                    return
                }
                camera = try model.addCamera(name: name, rtspURL: url)
            }
            name = ""
            rtspURL = ""
            host = ""
            port = ""
            streamPath = ""
            username = ""
            password = ""
            model.openCamera(camera.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
