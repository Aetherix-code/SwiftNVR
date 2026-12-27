import AppKit
import CoreImage
import SwiftUI
import SwiftNVRKit

/// Settings pane for the HomeKit bridge and per-camera HomeKit modes.
struct HomeKitSettingsPanel: View {
    @Environment(AppModel.self) private var model

    @State private var bridgeName = ""
    @State private var confirmReset = false

    private var bridge: HomeKitBridgeState { model.homeKitBridge }
    private var isPaired: Bool { !model.homeKitPairings.isEmpty }

    var body: some View {
        VStack(spacing: 12) {
            bridgeCard
            if bridge.enabled {
                pairingCard
            }
            camerasCard
        }
        .onAppear {
            bridgeName = model.homeKitBridge.name
        }
        .confirmationDialog(
            "Reset HomeKit pairing?",
            isPresented: $confirmReset,
            titleVisibility: .visible
        ) {
            Button("Reset Pairing & Setup Code", role: .destructive) {
                model.resetHomeKitPairing()
                bridgeName = model.homeKitBridge.name
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes all paired controllers, rotates the setup code and restarts the bridge. You will need to add SwiftNVR to Apple Home again.")
        }
    }

    // MARK: - Bridge

    private var bridgeCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(
                    title: "HomeKit Bridge",
                    subtitle: "Publishes SwiftNVR and its cameras to Apple Home over the local network"
                ) {
                    HStack(spacing: 6) {
                        StatusDot(color: runtimeColor)
                        Text(runtimeLabel)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.text2)
                    }
                }

                InlineSwitchRow(
                    label: "Enable HomeKit bridge",
                    isOn: Binding(
                        get: { model.homeKitBridge.enabled },
                        set: { model.setHomeKitEnabled($0) }
                    ),
                    tint: Theme.green,
                    showsDivider: false
                )

                if bridge.enabled {
                    if case .running = model.homeKitRuntime {
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text("Address")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.text2)
                                .fixedSize()
                            Text(model.homeKitAddresses.isEmpty ? "This Mac · port \(bridge.port)" : model.homeKitAddresses.joined(separator: "  ·  "))
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(Theme.text)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(.vertical, 8)
                        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Bridge name")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.text2)
                        HStack(spacing: 8) {
                            TextField("SwiftNVR", text: $bridgeName)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .background(Theme.fill(0.04), in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))
                                .onSubmit { model.setHomeKitBridgeName(bridgeName) }
                            Button("Rename") {
                                model.setHomeKitBridgeName(bridgeName)
                            }
                            .buttonStyle(ChromeButtonStyle(small: true))
                            .disabled(bridgeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || bridgeName == bridge.name)
                        }
                    }
                    .padding(.top, 8)
                } else {
                    Text("Enable the bridge, then add SwiftNVR in the Home app and choose a HomeKit mode for each camera below.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                        .lineSpacing(1)
                        .padding(.top, 6)
                }

                if case .failed(let message) = model.homeKitRuntime {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.red)
                        .lineLimit(2)
                        .padding(.top, 8)
                }
            }
        }
    }

    private var runtimeLabel: String {
        switch model.homeKitRuntime {
        case .stopped: "Off"
        case .starting: "Starting…"
        case .running(let port): "Running on port \(port)"
        case .failed: "Stopped"
        }
    }

    private var runtimeColor: Color {
        switch model.homeKitRuntime {
        case .running: Theme.green
        case .starting: Theme.amber
        case .stopped, .failed: Theme.text3
        }
    }

    // MARK: - Pairing

    private var pairingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                CardHeader(
                    title: isPaired ? "Paired" : "Add to Apple Home",
                    subtitle: isPaired
                        ? "SwiftNVR is paired with Apple Home."
                        : "In the Home app, tap + → Add Accessory, then scan this code or enter the setup code."
                ) {
                    Tag(text: isPaired ? "Paired" : "Ready", kind: isPaired ? .green : .blue)
                }

                if isPaired {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(model.homeKitPairings, id: \.id) { pairing in
                            HStack(spacing: 10) {
                                Image(systemName: pairing.isAdmin ? "person.badge.key.fill" : "person.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(pairing.isAdmin ? Theme.green : Theme.text3)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(pairing.id)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("\(pairing.isAdmin ? "Admin controller" : "Controller") · paired \(pairing.addedAt.formatted(.dateTime.day().month(.abbreviated).hour().minute()))")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Theme.text3)
                                }
                                Spacer(minLength: 8)
                                Button("Remove") {
                                    model.removeHomeKitPairing(pairing.id)
                                }
                                .buttonStyle(ChromeButtonStyle(small: true))
                            }
                            .padding(.vertical, 5)
                            if pairing.id != model.homeKitPairings.last?.id {
                                Rectangle().fill(Theme.line).frame(height: 1)
                            }
                        }
                        HStack(spacing: 12) {
                            Text("Pairing code: \(bridge.formattedSetupCode) · Setup ID: \(bridge.setupID)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Theme.text3)
                            Spacer(minLength: 12)
                            Button {
                                confirmReset = true
                            } label: {
                                Label("Reset Pairing…", systemImage: "arrow.counterclockwise")
                            }
                            .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))
                        }
                        .padding(.top, 4)
                    }
                } else {
                    HStack(alignment: .top, spacing: 18) {
                        HomeKitQRCodeView(payload: bridge.setupPayloadURI)
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Setup code")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.text2)
                                Text(bridge.formattedSetupCode)
                                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                                    .tracking(1)
                                    .textSelection(.enabled)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Setup ID")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.text2)
                                Text(bridge.setupID)
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            Text("Both the iPhone and this Mac must be on the same local network. If SwiftNVR was previously added to Home, remove it first or reset pairing above.")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.text3)
                                .lineSpacing(1)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                }

                HStack {
                    Spacer(minLength: 0)
                    if !isPaired {
                        Button {
                            confirmReset = true
                        } label: {
                            Label("Reset Setup Code…", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(ChromeButtonStyle(kind: .danger, small: true))
                    }
                }
            }
        }
    }

    // MARK: - Cameras

    private var camerasCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 0) {
                CardHeader(
                    title: "Cameras",
                    subtitle: "Choose how each camera is exposed to Apple Home — legacy RTP (H.264) or HKSV v2 (HomeKit Secure Video)"
                )

                Text("Pairing and accessory publication are active. Live video and HomeKit Secure Video media transport are still being wired, so live view/recording requests currently return unavailable.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineSpacing(1)
                    .padding(.bottom, 8)

                if model.cameras.isEmpty {
                    Text("No cameras configured yet.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text3)
                        .padding(.vertical, 8)
                } else {
                    ForEach(Array(model.cameras.enumerated()), id: \.element.id) { index, camera in
                        cameraRow(camera)
                            .padding(.vertical, 8)
                            .overlay(alignment: index == 0 ? .top : .bottom) {
                                if index > 0 {
                                    Rectangle().fill(Theme.line).frame(height: 1)
                                }
                            }
                    }
                }
            }
        }
    }

    private func cameraRow(_ camera: Camera) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(camera.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(camera.homeKitMode.description)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.text3)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            Menu {
                ForEach(HomeKitMode.allCases, id: \.self) { mode in
                    Button {
                        model.setCameraHomeKitMode(camera.id, mode)
                    } label: {
                        if camera.homeKitMode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(camera.homeKitMode.title)
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.text3)
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(Theme.fill(0.06), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line, lineWidth: 1))
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

/// Renders a HomeKit setup payload (`X-HM://...`) as a scannable QR code using Core Image.
private struct HomeKitQRCodeView: View {
    let payload: String

    private var image: NSImage? {
        guard let data = payload.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 156, height: 156)
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Theme.fill(0.05))
                    .frame(width: 156, height: 156)
                    .overlay {
                        Image(systemName: "qrcode")
                            .font(.system(size: 34))
                            .foregroundStyle(Theme.text3)
                    }
            }
        }
        .padding(8)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
        .accessibilityLabel("HomeKit pairing QR code")
    }
}
