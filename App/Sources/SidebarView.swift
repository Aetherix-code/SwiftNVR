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
            SidebarNavButton(title: "Inbox", systemImage: "tray", badge: model.unreviewedCount > 0 ? "\(model.unreviewedCount)" : nil, isActive: model.route == .inbox) {
                model.route = .inbox
            }
            SidebarNavButton(title: "History", systemImage: "clock.arrow.circlepath", isActive: model.route == .history) {
                model.route = .history
            }
            SidebarNavButton(title: "Ask", systemImage: "sparkles", isActive: model.route == .ask) {
                model.route = .ask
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

            VStack(spacing: 1) {
                ForEach(model.cameras) { camera in
                    SidebarCameraRow(camera: camera, isActive: model.route == .camera(camera.id)) {
                        model.openCamera(camera.id)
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

            systemCard
                .padding(.bottom, 8)

            SidebarNavButton(title: "Settings", systemImage: "slider.horizontal.3", isActive: model.route == .settings) {
                model.route = .settings
            }
            SidebarNavButton(title: "First-run flow", systemImage: "shield.lefthalf.filled", isActive: false) {
                model.route = .onboarding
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
            RoundedRectangle(cornerRadius: 6.5)
                .fill(LinearGradient(colors: [Color(hex: 0x4DA3FF), Color(hex: 0x2F55FF)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 24, height: 24)
                .overlay {
                    Circle().strokeBorder(.white, lineWidth: 1.8).frame(width: 11, height: 11)
                        .overlay(Circle().fill(.white).frame(width: 3.5, height: 3.5))
                }
            Text("SwiftNVR").font(.system(size: 14, weight: .semibold)).tracking(0.1)
            Spacer(minLength: 4)
            Text("macOS")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.text3)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.white.opacity(0.06), in: Capsule())
        }
        .padding(.horizontal, 4)
    }

    private var systemCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Neural Engine").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                HStack(spacing: 5) {
                    Text("1.8 ms").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(hex: 0xB9E8C2))
                    StatusDot()
                }
            }
            ProgressBar(fraction: 0.34, height: 4)
            HStack {
                Text("Recordings").font(.system(size: 11.5)).foregroundStyle(Theme.text3)
                Spacer()
                Text("1.1 TB · 2.4 TB free").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.text2)
            }
            ProgressBar(
                fraction: 0.31,
                height: 4,
                tint: LinearGradient(colors: [Color(hex: 0xC77B12), Color(hex: 0xFFB340)], startPoint: .leading, endPoint: .trailing)
            )
        }
        .padding(10)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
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
                        .foregroundStyle(Color(hex: 0xCFE4FF))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.blue.opacity(0.32), in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8).fill(
                    isActive ? Color.white.opacity(0.085) : (hovering ? Color.white.opacity(0.05) : Color.clear)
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
                    scene: camera.scene,
                    boxes: [],
                    liveImage: model.liveFrame(for: camera.id)?.image,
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
                    isActive ? Color.white.opacity(0.085) : (hovering ? Color.white.opacity(0.05) : Color.clear)
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
