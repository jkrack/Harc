import SwiftUI
import HarcAudio

/// Amber countdown card shown inside the tray popover when the auto-stop
/// watcher enters its warning window. Mirrors the `Auto-Stop Safety UX` design
/// — 52×52 progress ring, Keep Recording primary, Stop Now secondary,
/// aria-live announcement, and a microcopy footer that nudges the "do nothing"
/// safe default.
public struct CountdownWarningPanel: View {
    public let secondsLeft: Int
    public let totalSeconds: Int
    public let reason: AutoStopController.StopReason
    public let thresholdMinutes: Int
    public let micDb: Float
    public let systemDb: Float

    public let onKeepRecording: () -> Void
    public let onStopNow: () -> Void
    public let onOpenSettings: () -> Void

    public init(
        secondsLeft: Int,
        totalSeconds: Int,
        reason: AutoStopController.StopReason,
        thresholdMinutes: Int,
        micDb: Float,
        systemDb: Float,
        onKeepRecording: @escaping () -> Void,
        onStopNow: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.secondsLeft = secondsLeft
        self.totalSeconds = totalSeconds
        self.reason = reason
        self.thresholdMinutes = thresholdMinutes
        self.micDb = micDb
        self.systemDb = systemDb
        self.onKeepRecording = onKeepRecording
        self.onStopNow = onStopNow
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            HStack(alignment: .top, spacing: HarcSpacing.md) {
                CountdownRing(secondsLeft: secondsLeft, totalSeconds: totalSeconds)
                    .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    Text(headline)
                        .font(.harcLabel.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text(subheadline)
                        .font(.harcCaption)
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    levelReadout
                        .padding(.top, HarcSpacing.sm)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: HarcSpacing.sm) {
                if reason == .silence {
                    Button("Keep Recording", action: onKeepRecording)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(" ", modifiers: [])
                }
                Button("Stop and save", action: onStopNow)
                    .buttonStyle(.bordered)
                Spacer()
                Button(action: onOpenSettings) {
                    Label("Recording settings", systemImage: "gearshape").labelStyle(.iconOnly)
                }
            }
        }
        .padding(.horizontal, HarcSpacing.lg)
        .padding(.vertical, HarcSpacing.lg)
        .glassEffect(in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.harc(.attention).opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private var headline: String {
        "Auto-stop in \(secondsLeft)s"
    }

    private var subheadline: String {
        switch reason {
        case .silence: return "No audio for \(thresholdMinutes) min. Harc will stop and save unless audio resumes."
        case .hardCap: return "Maximum recording length reached. Harc will stop and save."
        case .captureStalled: return "Audio input stopped responding. Harc will try to save what it captured."
        }
    }

    @ViewBuilder
    private var levelReadout: some View {
        HStack(spacing: HarcSpacing.md) {
            HStack(spacing: 5) {
                Image(systemName: "mic")
                    .font(.harcCaption.weight(.medium))
                Text("mic \(dbText(micDb))")
                    .font(.harcCaption.monospaced())
            }
            HStack(spacing: 5) {
                Image(systemName: "speaker.wave.2")
                    .font(.harcCaption.weight(.medium))
                Text("sys \(dbText(systemDb))")
                    .font(.harcCaption.monospaced())
            }
        }
        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
    }

    private func dbText(_ db: Float) -> String {
        if !db.isFinite || db <= -100 { return "−∞ dB" }
        return String(format: "%d dB", Int(db.rounded()))
    }

}

// MARK: - Ring

private struct CountdownRing: View {
    let secondsLeft: Int
    let totalSeconds: Int

    private var progress: Double {
        guard totalSeconds > 0 else { return 0 }
        return max(0, min(1, Double(secondsLeft) / Double(totalSeconds)))
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.harc(.attention).opacity(0.18), lineWidth: 3)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(
                    Color.harc(.attention),
                    style: StrokeStyle(lineWidth: 3, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.9), value: progress)
            Text("\(secondsLeft)")
                .font(.harcTitle.monospaced().weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Color.harc(.attention))
        }
    }
}
