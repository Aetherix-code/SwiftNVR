import SwiftUI
import SwiftNVRKit

struct AskScreen: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""

    private var porchEvents: [DetectionEvent] {
        Array(model.events(forCamera: "Front Porch").prefix(2))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Ask", subtitle: "Questions about what your cameras saw · answered on-device") {
                Tag(text: "Private · no cloud", kind: .calm)
            }

            ScrollView {
                VStack(spacing: 12) {
                    HStack(spacing: 6) {
                        ChipButton(title: "Did anyone come to the front door after 6pm?", isOn: false) {}
                        ChipButton(title: "When was the last delivery?", isOn: false) {}
                        ChipButton(title: "Show every car in the driveway today", isOn: false) {}
                        Spacer(minLength: 0)
                    }

                    HStack {
                        Spacer(minLength: 0)
                        Text("Did anyone come to the front door after 6pm?")
                            .font(.system(size: 13))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(Theme.blue.opacity(0.22), in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 5, topTrailingRadius: 16))
                            .overlay(UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 5, topTrailingRadius: 16).strokeBorder(Theme.blue.opacity(0.38), lineWidth: 1))
                    }

                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(LinearGradient(colors: [Color(hex: 0x2F6DFF), Color(hex: 0x7A4DFF)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 26, height: 26)
                            .overlay(Image(systemName: "sparkles").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white))

                        VStack(alignment: .leading, spacing: 9) {
                            Text("Yes — two people came to the **Front Porch** after 18:00. Both walked up, stayed under a minute, and left. Nothing else was detected at the door.")
                                .font(.system(size: 13))
                                .lineSpacing(2)
                            if porchEvents.count == 2 {
                                HStack(alignment: .top, spacing: 8) {
                                    ForEach(Array(porchEvents.enumerated()), id: \.element.id) { index, event in
                                        AskEventCard(event: event, time: index == 0 ? "18:42" : "19:10", caption: index == 0 ? "Visitor with a package" : "Person at the door")
                                    }
                                }
                            }
                        }
                        .padding(11)
                        .padding(.trailing, 4)
                        .background(Theme.card, in: UnevenRoundedRectangle(topLeadingRadius: 5, bottomLeadingRadius: 16, bottomTrailingRadius: 16, topTrailingRadius: 16))
                        .overlay(UnevenRoundedRectangle(topLeadingRadius: 5, bottomLeadingRadius: 16, bottomTrailingRadius: 16, topTrailingRadius: 16).strokeBorder(Theme.line, lineWidth: 1))
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 12)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)

            VStack(spacing: 8) {
                HStack(spacing: 9) {
                    Image(systemName: "sparkles").font(.system(size: 13)).foregroundStyle(Theme.blue2)
                    TextField("Ask about anything your cameras saw…", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                    Button {} label: { Image(systemName: "mic").font(.system(size: 12)).foregroundStyle(Theme.text2) }
                        .buttonStyle(ChromeButtonStyle(kind: .ghost, small: true, iconOnly: true))
                    Button {} label: { Image(systemName: "arrow.up").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white) }
                        .buttonStyle(ComposerSendStyle())
                }
                .padding(.leading, 14)
                .padding(.trailing, 7)
                .frame(height: 44)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.lineStrong, lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 15, y: 6)

                HStack(spacing: 6) {
                    Image(systemName: "lock").font(.system(size: 9))
                    Text("Runs on-device with Apple Foundation Models · no data leaves this Mac")
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.text3)
            }
            .frame(maxWidth: 776)
            .padding(.horizontal, 22)
            .padding(.bottom, 16)
        }
    }
}

struct ComposerSendStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 30, height: 30)
            .background(Theme.blue.opacity(configuration.isPressed ? 0.75 : 1), in: RoundedRectangle(cornerRadius: 9))
    }
}

struct AskEventCard: View {
    let event: DetectionEvent
    let time: String
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FeedView(scene: event.scene, boxes: event.boxes, showBoxLabels: false) {
                VStack(spacing: 0) {
                    HStack {
                        FeedPill(text: time, mono: true)
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
                .padding(6)
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line, lineWidth: 1))

            Text(caption).font(.system(size: 11.5, weight: .semibold))
            Text("\(time) · \(event.timeLabel == "18:42" ? "14 s · person 0.94" : "8 s · person 0.90")")
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.text3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
