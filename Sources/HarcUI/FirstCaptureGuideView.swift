import SwiftUI

enum FirstCaptureChoice: Equatable {
    case recording
    case quickThought
    case dictation
    case setup
}

/// Entry points only. Capture, permissions, persistence and recovery remain
/// owned by the existing recording and Quick Thoughts controllers.
struct FirstCaptureGuideView: View {
    let canStartRecording: Bool
    let offersThoughts: Bool
    let choose: (FirstCaptureChoice) -> Void
    let openSetup: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.lg) {
            HStack {
                Text("Your first capture").font(.harcTitle)
                Spacer()
                Button("Done", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("harc.firstCapture.done")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: HarcSpacing.lg) {
                    Text("Choose something small to try. Nothing records until you start it.")
                        .font(.harcBody)
                    choice(
                        "Record a meeting", symbol: "waveform",
                        detail: "Start, speak a few sentences, then choose Stop in the sidebar. Open the saved recording in the Library to play it back. The transcript can finish later; use Copy for Prompt when text is ready.",
                        action: "Start Recording", id: "recording", enabled: canStartRecording
                    ) { choose(.recording) }
                    if offersThoughts {
                        choice(
                            "Quick Thought", symbol: "text.bubble",
                            detail: "Type a note or choose Speak. Your text stays in Quick Thoughts on this Mac. Choose Copy when you want to use it elsewhere.",
                            action: "Open Quick Thoughts", id: "thought", enabled: true
                        ) { choose(.quickThought) }
                        choice(
                            "Try dictation here", symbol: "mic",
                            detail: "Practice in a new Quick Thought: choose Speak, say a sentence, then Stop and Add. Review the text and copy it. This trial needs no Accessibility permission or other app.",
                            action: "Try Dictation", id: "dictation", enabled: true
                        ) { choose(.dictation) }
                    }
                    Text("Microphone access and a recording folder are needed for recordings. Speech models prepare separately. Summaries and automatic paste are optional.")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Button("Check Setup", systemImage: "checklist", action: openSetup)
                        .accessibilityIdentifier("harc.firstCapture.setup")
                }
            }
            .accessibilityIdentifier("harc.firstCapture.content")
        }
        .padding(HarcSpacing.xl)
        .frame(width: 560, height: 590)
        .accessibilityIdentifier("harc.firstCapture.guide")
    }

    private func choice(
        _ title: String, symbol: String, detail: String,
        action: String, id: String, enabled: Bool, perform: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            Label(title, systemImage: symbol).font(.harcLabel.weight(.semibold))
            Text(detail).font(.harcBody).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(action, action: perform)
                .disabled(!enabled)
                .accessibilityIdentifier("harc.firstCapture.\(id)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
