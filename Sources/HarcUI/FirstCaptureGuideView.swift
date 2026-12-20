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
    let blocker: FirstCaptureBlocker?

    static func blocker(bridge: HarcAppBridge) -> FirstCaptureBlocker? {
        FirstCaptureBlocker.resolve(
            busy: bridge.recordingState.isActiveOrPreparing || bridge.recordingStopInFlight,
            destination: bridge.destinationReady,
            microphoneAccess: bridge.captureInputState.permissionGranted
                || RecordingPermissionService.microphone.canPromptInProcess,
            input: bridge.captureInputState.micAvailable
        )
    }

    static func openRepair(bridge: HarcAppBridge) {
        switch blocker(bridge: bridge) {
        case .microphoneAccess:
            RecordingPermissionRepair.openSettings(for: .microphone)
        case .busy:
            return
        case .destination, .microphone, nil:
            bridge.onOpenSettingsPane(.recording)
        }
    }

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
                        detail: "Start, speak a few sentences, then choose Stop in the sidebar. Open the saved recording in the Library to play it back. Copy for Prompt includes your notes and any available transcript.",
                        action: "Start Recording", id: "recording", enabled: blocker == nil
                    ) { choose(.recording) }
                    if let blocker {
                        Label(blocker.message, systemImage: "exclamationmark.circle")
                            .fixedSize(horizontal: false, vertical: true)
                        if let action = blocker.action {
                            Button(action, action: openSetup)
                                .accessibilityIdentifier("harc.firstCapture.setup")
                        }
                    }
                    if offersThoughts {
                        choice(
                            "Quick Thought", symbol: "text.bubble",
                            detail: "Type a note or choose Speak. Your text stays in Quick Thoughts on this Mac. Choose Copy when you want to use it elsewhere.",
                            action: "Open Quick Thoughts", id: "thought", enabled: true
                        ) { choose(.quickThought) }
                        choice(
                            "Try dictation here", symbol: "mic",
                            detail: "In a new Quick Thought, choose Speak, say a sentence, then Stop and Add. Review the text and copy it. This trial needs no Accessibility permission or other app.",
                            action: "Try Dictation", id: "dictation", enabled: true
                        ) { choose(.dictation) }
                    }
                    Text("Microphone access and a recording folder are needed for recordings. Speech models prepare separately. Summaries and automatic paste are optional.")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    if blocker == nil {
                        Button("Recording Settings", systemImage: "gearshape", action: openSetup)
                            .accessibilityIdentifier("harc.firstCapture.setup")
                    }
                }
            }
            .accessibilityIdentifier("harc.firstCapture.content")
        }
        .padding(HarcSpacing.xl)
        .frame(width: 560, height: 590)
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


enum FirstCaptureBlocker: Equatable {
    case busy, destination, microphoneAccess, microphone

    static func resolve(busy: Bool, destination: Bool, microphoneAccess: Bool, input: Bool) -> Self? {
        if busy { return .busy }
        if !destination { return .destination }
        if !microphoneAccess { return .microphoneAccess }
        if !input { return .microphone }
        return nil
    }

    var message: String {
        switch self {
        case .busy: "Finish the current recording and save it first."
        case .destination: "Choose an available folder for your recordings."
        case .microphoneAccess: "Allow microphone access to record your voice."
        case .microphone: "Connect a microphone or select another input."
        }
    }

    var action: String? {
        switch self {
        case .busy: nil
        case .destination: "Choose Folder…"
        case .microphoneAccess: "Open Microphone Settings"
        case .microphone: "Choose Microphone…"
        }
    }
}
