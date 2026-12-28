import AppKit
import SwiftUI
import SwiftNVRKit

/// Software-update card for Settings → General: current version, last check,
/// and download-and-install for a newer GitHub release.
struct SoftwareUpdateCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(
                    title: "Software Update",
                    subtitle: "SwiftNVR checks GitHub for new releases in the background"
                )
                HStack(spacing: 8) {
                    Text("Version \(model.currentAppVersion?.description ?? "—")")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                    Spacer(minLength: 8)
                    switch model.updateStatus {
                    case .idle:
                        Button("Check for Updates") {
                            Task { await model.checkForUpdates(manual: true) }
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    case .checking:
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking…")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.text2)
                    case .upToDate(let date):
                        Text("Up to date · checked \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.text2)
                        Button("Check Again") {
                            Task { await model.checkForUpdates(manual: true) }
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    case .available(let release):
                        Text("Version \(release.version?.description ?? release.tagName) is available")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.blue2)
                        Button("Download & Install") {
                            Task { await model.installAvailableUpdate() }
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                        Button("Download Manually") {
                            if let url = URL(string: release.htmlURL) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    case .downloading(let fraction):
                        ProgressBar(fraction: fraction)
                            .frame(width: 140)
                        Text("Downloading… \(Int(fraction * 100))%")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.text2)
                    case .installing:
                        Text("Installing — SwiftNVR will restart.")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.text)
                    case .failed(let message):
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Try Again") {
                            Task { await model.checkForUpdates(manual: true) }
                        }
                        .buttonStyle(ChromeButtonStyle(small: true))
                    }
                }
                HStack(spacing: 8) {
                    Text("Channel")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.text2)
                    SegmentedPicker(
                        options: UpdateChannel.allCases.map(\.title),
                        selection: Binding(
                            get: { UpdateChannel.allCases.firstIndex(of: model.updateChannel) ?? 0 },
                            set: { index in
                                if let channel = UpdateChannel.allCases[safe: index] {
                                    model.setUpdateChannel(channel)
                                }
                            }
                        )
                    )
                    Text(model.updateChannel.description)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text3)
                }
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
