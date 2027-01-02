import AppKit
import SwiftUI
import SwiftNVRKit

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    private var liveActive: Bool {
        switch model.route {
        case .live, .camera: true
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Room for the window's traffic lights (hidden title bar).
            Color.clear.frame(height: 30)

            brand
                .padding(.bottom, 12)

            SidebarNavButton(title: "Live", systemImage: "square.grid.2x2", isActive: liveActive) {
                model.route = .live
            }
            SidebarNavButton(
                title: "Inbox",
                systemImage: "tray",
                badge: model.unreviewedCount > 0 ? "\(model.unreviewedCount)" : nil,
                isActive: model.route == .inbox
            ) {
                model.route = .inbox
            }
            SidebarNavButton(title: "History", systemImage: "clock.arrow.circlepath", isActive: model.route == .history) {
                model.route = .history
            }

            HStack {
                Eyebrow(text: "Cameras")
                Spacer()
                Text("\(model.cameras.count)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.text3)
            }
            .padding(.horizontal, 9)
            .padding(.top, 16)
            .padding(.bottom, 6)

            if model.cameras.isEmpty {
                Text("No cameras yet")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.text3)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 1) {
                    ForEach(model.cameras) { camera in
                        SidebarCameraRow(camera: camera, isActive: model.route == .camera(camera.id)) {
                            model.openCamera(camera.id)
                        }
                    }
                }
            }

            Button {
                model.route = .onboarding
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 18)
                    Text("Add camera")
                    Spacer(minLength: 0)
                }
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 9)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            Spacer(minLength: 8)

            SidebarStatusCard()
                .padding(.bottom, 8)

            SidebarNavButton(title: "Settings", systemImage: "slider.horizontal.3", isActive: model.route == .settings) {
                model.openSettings(.general)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(width: 232)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            LinearGradient(colors: [Theme.sidebarTop, Theme.sidebarBottom], startPoint: .top, endPoint: .bottom)
        )
        .overlay(alignment: .trailing) {
            Rectangle().fill(Theme.line).frame(width: 1)
        }
    }

    private var brand: some View {
        HStack(spacing: 8) {
            // The actual app icon from the bundle (includes the red record dot).
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 28, height: 28)
            Text("SwiftNVR").font(.system(size: 14, weight: .semibold)).tracking(0.1)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 4)
    }
}

struct SidebarStatusCard: View {
    @Environment(AppModel.self) private var model

    @State private var cpuPercent: Double = 0
    @State private var memoryBytes: UInt64 = 0
    @State private var diskBytes: Int64 = 0
    @State private var helperNames: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Cameras").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                HStack(spacing: 5) {
                    Text("\(model.liveCameraCount) live of \(model.cameras.count)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.text2)
                    StatusDot(color: model.liveCameraCount > 0 ? Theme.green : Theme.text3)
                }
            }
            HStack {
                Text("Detection").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                Text(model.detectionLatencyMs.map { String(format: "%.0f ms avg", $0) } ?? "—")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.text2)
            }
            HStack {
                Text("Events today").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                Text("\(model.eventsTodayCount)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.text2)
            }

            Rectangle()
                .fill(Theme.line)
                .frame(height: 1)
                .padding(.vertical, 1)

            HStack {
                Text("CPU").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                Text(cpuText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.text2)
            }
            .help(cpuHelpText)
            HStack {
                Text("RAM").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                Text(memoryText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.text2)
            }
            .help(helperHelpText)
            HStack {
                Text("Disk").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                Text(diskText)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.text2)
            }
            .help("Total space used by SwiftNVR (recordings, snapshots and database)")
        }
        .padding(10)
        .background(Theme.fill(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
        .task(id: model.windowOnScreen) {
            await sampleResources()
        }
    }


    private var includedHelpersText: String {
        helperNames.isEmpty ? "" : " Includes helpers: \(helperNames.joined(separator: ", "))."
    }

    private var cpuHelpText: String {
        "Share of total CPU capacity across \(ProcessInfo.processInfo.activeProcessorCount) cores.\(includedHelpersText)"
    }

    private var helperHelpText: String {
        "SwiftNVR memory footprint\(helperNames.isEmpty ? "." : " plus related helper processes.")"
            + includedHelpersText
    }

    /// Process CPU usage normalized to total CPU capacity (100% = all cores busy).
    private var totalCpuPercent: Double {
        let cores = Double(max(ProcessInfo.processInfo.activeProcessorCount, 1))
        return min(cpuPercent / cores, 100)
    }

    private var cpuText: String { cpuText(for: cpuPercent) }

    private func cpuText(for percent: Double) -> String {
        let cores = Double(max(ProcessInfo.processInfo.activeProcessorCount, 1))
        let total = min(percent / cores, 100)
        return total < 10
            ? String(format: "%.1f%%", total)
            : String(format: "%.0f%%", total)
    }

    private var memoryText: String { memoryText(for: memoryBytes) }

    private func memoryText(for bytes: UInt64) -> String {
        guard bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    private var diskText: String {
        guard diskBytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file)
    }

    private func sampleResources() async {
        // Process enumeration walks every PID on the system; keep it off the main actor so the
        // sidebar refresh never competes with SwiftUI/live preview work.
        let first = await Task.detached(priority: .utility) { ResourceSampler.snapshot() }.value
        var lastCPU = first.cpuSeconds
        var lastDate = Date()
        if model.windowOnScreen {
            memoryBytes = first.memoryBytes
            helperNames = first.helperNames
            let recordingsDirectory = model.recordingsDirectory
            diskBytes = await Task.detached(priority: .utility) { AppPaths.storageUsageBytes(recordingsDirectory: recordingsDirectory) }.value
        }
        var tick = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { break }
            let snapshot = await Task.detached(priority: .utility) { ResourceSampler.snapshot() }.value
            let now = Date()
            let elapsed = max(now.timeIntervalSince(lastDate), 0.1)
            let newCPU = max(0, (snapshot.cpuSeconds - lastCPU) / elapsed * 100)
            let cpu = cpuText(for: newCPU)
            let memory = memoryText(for: snapshot.memoryBytes)
            if model.menuBarCPU != cpu { model.menuBarCPU = cpu }
            if model.menuBarMemory != memory { model.menuBarMemory = memory }
            lastCPU = snapshot.cpuSeconds
            lastDate = now
            // While the window is off screen its view graph is retained but hidden: don't
            // mutate view state (or walk the disk) until it is visible again.
            guard model.windowOnScreen else { continue }
            cpuPercent = newCPU
            memoryBytes = snapshot.memoryBytes
            helperNames = snapshot.helperNames
            tick += 1
            // Full storage walk over every recording/snapshot file; once a minute is enough.
            if tick % 30 == 0 {
                let recordingsDirectory = model.recordingsDirectory
                diskBytes = await Task.detached(priority: .utility) { AppPaths.storageUsageBytes(recordingsDirectory: recordingsDirectory) }.value
            }
        }
    }
}

struct SidebarNavButton: View {
    let title: String
    let systemImage: String
    var badge: String? = nil
    let isActive: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(isActive ? Theme.blue2 : Theme.text2)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isActive ? Theme.text : Theme.text2)
                Spacer(minLength: 0)
                if let badge {
                    Text(badge)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.blue.opacity(0.85), in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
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

struct SidebarCameraRow: View {
    @Environment(AppModel.self) private var model
    let camera: Camera
    let isActive: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                FeedView(
                    image: model.sidebarFrame(for: camera.id)?.image,
                    surface: model.sidebarFrame(for: camera.id)?.surface,
                    boxes: [],
                    showBoxLabels: false
                )
                .frame(width: 30, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                Text(camera.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isActive ? Theme.text : Theme.text2)
                    .lineLimit(1)
                Spacer(minLength: 0)
                StatusDot(color: model.statusDotColor(for: camera))
            }
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .frame(height: 28)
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
