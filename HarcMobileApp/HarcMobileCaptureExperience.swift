import Foundation
import HarcPresenceUI
import SwiftUI
import UIKit

enum HarcMobilePalette {
    static let action = HarcTideStyle.cyan
    static let actionText = HarcTideStyle.cyan
    static let indigo = Color(red: 0.20, green: 0.18, blue: 0.55)
    static let violet = Color(red: 0.47, green: 0.22, blue: 0.72)
    static let cyan = Color(red: 0.10, green: 0.58, blue: 0.75)
    static let coral = HarcTideStyle.now
    // token-exempt: a darker control fill than the decorative Tide coral keeps Stop legible.
    static let stopFill = Color(red: 0.74, green: 0.16, blue: 0.17)
    static let amber = Color(red: 0.86, green: 0.47, blue: 0.08)
    static let success = Color(red: 0.08, green: 0.55, blue: 0.34)
}

struct HarcMobileCaptureStatusPresentation: Equatable {
    enum Tone: Equatable {
        case neutral
        case checking
        case healthy
        case caution
        case critical
    }

    enum RelativeMoment: Equatable {
        case seen(Date)
        case checked(Date)
        case updated(Date)
    }

    let title: String
    let detail: String
    let systemImage: String
    let tone: Tone
    let relativeMoment: RelativeMoment?

    static func host(
        status: HarcMobileHostHealthStatus,
        hostName: String?,
        lastVerifiedAt: Date?
    ) -> Self {
        let name = hostName?.nonemptyTrimmed ?? "Your Mac"
        switch status {
        case .unpaired:
            return Self(
                title: "No Mac paired",
                detail: "Recording stays protected on this iPhone",
                systemImage: "macmini",
                tone: .neutral,
                relativeMoment: nil
            )
        case .checking:
            return Self(
                title: "Checking \(name)…",
                detail: "Verifying an authenticated connection",
                systemImage: "checkmark.shield",
                tone: .checking,
                relativeMoment: lastVerifiedAt.map(RelativeMoment.seen)
            )
        case .connected(let verifiedAt):
            return Self(
                title: name,
                detail: "Authenticated Mac",
                systemImage: "checkmark.shield.fill",
                tone: .healthy,
                relativeMoment: .seen(verifiedAt)
            )
        case .unavailable(let attemptedAt):
            return Self(
                title: "\(name) unavailable",
                detail: "Local recording remains ready",
                systemImage: "macmini",
                tone: .caution,
                relativeMoment: lastVerifiedAt.map(RelativeMoment.seen)
                    ?? .checked(attemptedAt)
            )
        case .pairingRepairRequired(let attemptedAt):
            return Self(
                title: "Pairing with \(name) needs repair",
                detail: "Recordings are safe · forget this Mac and pair again",
                systemImage: "lock.trianglebadge.exclamationmark",
                tone: .critical,
                relativeMoment: lastVerifiedAt.map(RelativeMoment.seen)
                    ?? .checked(attemptedAt)
            )
        }
    }

    static func transfer(
        state: HarcMobileTransferCoordinator.State,
        pendingCount: Int,
        localRecordings: [HarcMobileLocalRecording],
        hostName: String? = nil
    ) -> Self {
        let locallyPending = localRecordings.count {
            $0.transferState != .committed
        }
        let pending = max(pendingCount, locallyPending)
        let destination = hostName?.nonemptyTrimmed ?? "your Mac"

        switch state {
        case .encoding:
            return preparingTransfer(
                pending: pending,
                detail: "Preparing to send to \(destination)…"
            )
        case .connecting:
            return preparingTransfer(
                pending: pending,
                detail: "Connecting securely to \(destination)…"
            )
        case .uploading:
            return preparingTransfer(
                pending: pending,
                detail: "Sending to \(destination)…"
            )
        case .backgroundScheduled(_, let taskCount):
            return preparingTransfer(
                pending: max(pending, taskCount),
                detail: "Sending to \(destination) in the background…"
            )
        case .uploaded:
            return Self(
                title: hostName?.nonemptyTrimmed.map {
                    "All recordings verified on \($0)"
                } ?? "All recordings verified on Mac",
                detail: "Verified durable receipt received",
                systemImage: "checkmark",
                tone: .healthy,
                relativeMoment: nil
            )
        case .securityBlocked:
            return Self(
                title: "Transfer paused — security review required",
                detail: protectedTitle(max(pending, 1)),
                systemImage: "lock.trianglebadge.exclamationmark",
                tone: .critical,
                relativeMoment: nil
            )
        case .codecQualificationRequired:
            let protectedCount = max(pending, localRecordings.count)
            return Self(
                title: protectedCount > 0
                    ? protectedTitle(protectedCount)
                    : "New recordings stay safe on this iPhone",
                detail: "Open Setup & Sync to review sending status.",
                systemImage: "iphone",
                tone: .neutral,
                relativeMoment: nil
            )
        case .retryNeeded:
            return Self(
                title: protectedTitle(max(pending, 1)),
                detail: "Transfers paused · Mac transfer will retry",
                systemImage: "iphone",
                tone: .neutral,
                relativeMoment: nil
            )
        case .waitingForPairing(let waiting):
            return Self(
                title: protectedTitle(max(max(pending, waiting), 1)),
                detail: "Transfers paused · pair a Mac when ready",
                systemImage: "iphone",
                tone: .neutral,
                relativeMoment: nil
            )
        case .idle:
            if pending > 0 {
                return Self(
                    title: protectedTitle(pending),
                    detail: "Transfers paused · they move to \(destination) when ready",
                    systemImage: "iphone",
                    tone: .neutral,
                    relativeMoment: nil
                )
            }
            return Self(
                title: hostName?.nonemptyTrimmed.map {
                    "All recordings verified on \($0)"
                } ?? "No recordings waiting to transfer",
                detail: hostName?.nonemptyTrimmed == nil
                    ? "New recordings stay protected on this iPhone"
                    : "Verified durable receipts are up to date",
                systemImage: "checkmark",
                tone: .healthy,
                relativeMoment: nil
            )
        }
    }

    static func library(
        state: HarcMobileLibraryCoordinator.State,
        recordingCount: Int,
        lastUpdatedAt: Date?
    ) -> Self {
        switch state {
        case .loadingCache, .refreshing:
            return Self(
                title: "Library",
                detail: "Refreshing protected index…",
                systemImage: "rectangle.stack",
                tone: .checking,
                relativeMoment: lastUpdatedAt.map(RelativeMoment.updated)
            )
        case .unpaired:
            return Self(
                title: "Library",
                detail: "Available after Mac pairing",
                systemImage: "rectangle.stack",
                tone: .neutral,
                relativeMoment: nil
            )
        case .accessNotGranted:
            return Self(
                title: "Library access not granted",
                detail: "Recording and Mac transfer remain available",
                systemImage: "lock",
                tone: .caution,
                relativeMoment: nil
            )
        case .cancelled:
            return Self(
                title: "Library refresh cancelled",
                detail: recordingCount > 0
                    ? "Showing cached recordings · Refresh Library to try again"
                    : "Refresh Library to try again",
                systemImage: "arrow.clockwise",
                tone: .neutral,
                relativeMoment: lastUpdatedAt.map(RelativeMoment.updated)
            )
        case .ready:
            return Self(
                title: "Library",
                detail: count(recordingCount, singular: "recording"),
                systemImage: "rectangle.stack.fill",
                tone: .neutral,
                relativeMoment: lastUpdatedAt.map(RelativeMoment.updated)
            )
        case .offline:
            return Self(
                title: "Library available offline",
                detail: count(recordingCount, singular: "cached recording"),
                systemImage: "rectangle.stack",
                tone: .caution,
                relativeMoment: lastUpdatedAt.map(RelativeMoment.updated)
            )
        case .failed:
            return Self(
                title: "Library needs attention",
                detail: recordingCount > 0
                    ? count(recordingCount, singular: "cached recording")
                    : "No protected index is available",
                systemImage: "exclamationmark.triangle",
                tone: .caution,
                relativeMoment: lastUpdatedAt.map(RelativeMoment.updated)
            )
        }
    }

    static func effectivePendingCount(
        pendingCount: Int,
        localRecordings: [HarcMobileLocalRecording]
    ) -> Int {
        max(
            pendingCount,
            localRecordings.count { $0.transferState != .committed }
        )
    }

    private static func preparingTransfer(
        pending: Int,
        detail: String
    ) -> Self {
        Self(
            title: protectedTitle(max(pending, 1)),
            detail: detail,
            systemImage: "iphone",
            tone: .checking,
            relativeMoment: nil
        )
    }

    private static func protectedTitle(_ value: Int) -> String {
        count(value, singular: "recording") + " safe on this iPhone"
    }

    private static func count(_ value: Int, singular: String) -> String {
        "\(value) \(singular)\(value == 1 ? "" : "s")"
    }
}

struct HarcMobileHostPillPresentation: Equatable {
    enum Tone: Equatable {
        case connected
        case unavailable
        case neutral
    }

    let title: String
    let accessibilityValue: String
    let tone: Tone

    static func make(
        status: HarcMobileHostHealthStatus,
        hostName: String?
    ) -> Self {
        let name = hostName?.nonemptyTrimmed ?? "Your Mac"
        switch status {
        case .unpaired:
            return Self(
                title: "Pair a Mac",
                accessibilityValue: "No Mac paired",
                tone: .neutral
            )
        case .checking:
            return Self(
                title: "Checking…",
                accessibilityValue: "Checking \(name)",
                tone: .neutral
            )
        case .connected:
            return Self(
                title: name,
                accessibilityValue: "\(name), connected",
                tone: .connected
            )
        case .unavailable:
            return Self(
                title: name,
                accessibilityValue: "\(name), unavailable",
                tone: .unavailable
            )
        case .pairingRepairRequired:
            return Self(
                title: "Repair pairing",
                accessibilityValue:
                    "Pairing with \(name) needs repair; recordings remain safe",
                tone: .unavailable
            )
        }
    }
}
struct HarcMobileCaptureHeroView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pairedMac: String?
    let state: HarcMobileCaptureCoordinator.State
    let audioLevel: () -> Double
    let start: () -> Void
    let stop: () -> Void
    let reset: () -> Void

    var body: some View {
        Group {
            switch state {
            case .idle:
                VStack(spacing: 20) {
                    control
                    VStack(spacing: 6) {
                        Text("Tap to record")
                            .font(HarcTideStyle.callToAction)
                        Text(pairedMac.map { "Saved on this iPhone first. Paired with \($0)." }
                             ?? "Recordings stay on this iPhone. Pair a Mac later if you like.")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(uiColor: .label))
                            .frame(maxWidth: 270)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .multilineTextAlignment(.center)
                }
            case .recording:
                VStack(spacing: 20) {
                    control
                    VStack(spacing: 6) {
                        Text("Stop and save")
                            .font(.subheadline.weight(.semibold))
                        Text("Protected on this iPhone")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            default:
                VStack(spacing: 16) {
                    control
                    terminalStatus
                }
            }
        }
        .frame(maxWidth: .infinity)
        .contentTransition(.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: state.presentationKey)
    }

    @ViewBuilder
    private var control: some View {
        switch state {
        case .idle:
            Button {
                HarcMobileHaptics.emit(.startRequested)
                start()
            } label: {
                HarcPresenceBlob(
                    state: state.harcPresenceState,
                    size: .hero,
                    motion: .classic,
                    audioLevel: audioLevel
                )
            }
            .buttonStyle(HarcMobileBlobButtonStyle(fluid: true))
            .accessibilityLabel("Start Recording")
            .accessibilityHint(
                "Starts a protected microphone recording on this iPhone."
            )
            .accessibilityIdentifier(HarcMobileAccessibilityID.startRecording)
        case .recording:
            Button {
                stop()
            } label: {
                HarcPresenceBlob(
                    state: state.harcPresenceState,
                    size: .hero,
                    motion: .classic,
                    audioLevel: audioLevel
                )
            }
            .buttonStyle(HarcMobileBlobButtonStyle(fluid: true))
            .accessibilityLabel("Stop Recording")
            .accessibilityHint(
                "Stops and saves the recording on this iPhone."
            )
            .accessibilityIdentifier(HarcMobileAccessibilityID.stopRecording)
        default:
            HarcPresenceBlob(
                state: state.harcPresenceState,
                size: .hero,
                motion: .classic,
                audioLevel: audioLevel
            )
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var terminalStatus: some View {
        switch state {
        case .requestingPermission:
            ProgressView("Waiting for microphone permission…")
        case .starting:
            ProgressView("Starting protected recording…")
        case .stopping:
            ProgressView("Saving recording…")
        case .saved:
            Label("Saved on this iPhone", systemImage: "checkmark.circle.fill")
                .font(.title2.weight(.semibold))
            Button("Back to Record", action: reset)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(HarcTideStyle.onAccent)
        case .storageExhausted:
            Label(
                "iPhone storage is full",
                systemImage: "externaldrive.badge.exclamationmark"
            )
            .font(.title2.weight(.semibold))
            .foregroundStyle(HarcMobilePalette.amber)
            Text("Recording stopped. Audio up to the last save is on this iPhone.")
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            Button("Back to Record", action: reset)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(HarcTideStyle.onAccent)
        case .microphoneDenied:
            Text("Microphone access is off")
                .font(.title2.weight(.semibold))
            Text("Allow microphone access for Harc in Settings, then tap Record.")
                .multilineTextAlignment(.center)
            if let url = URL(string: UIApplication.openSettingsURLString) {
                Button("Open Settings") { openURL(url) }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
            }
            Button("Back to Record", action: reset)
        case .failed(let message):
            Text("Recording needs attention")
                .font(.title2.weight(.semibold))
            Text(message)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            Button("Back to Record", action: reset)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(HarcTideStyle.onAccent)
        case .idle, .recording:
            EmptyView()
        }
    }
}
private struct HarcMobileBlobButtonStyle: ButtonStyle {
    let fluid: Bool

    init(fluid: Bool = false) {
        self.fluid = fluid
    }

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if fluid {
            configuration.label
                .environment(
                    \.harcPresenceIsPressed,
                    configuration.isPressed
                )
        } else {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
                .animation(
                    .easeOut(duration: 0.12),
                    value: configuration.isPressed
                )
        }
    }
}

struct HarcMobileHostPill: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let presentation: HarcMobileHostPillPresentation
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if dynamicTypeSize.isAccessibilitySize && !compact {
                    ViewThatFits(in: .horizontal) {
                        inlineLabel.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                statusDot
                                Spacer(minLength: 8)
                                disclosure
                            }
                            // Full row width prevents glyphs squeezing the name
                            // into broken words. Short names keep the inline row.
                            hostName
                        }
                    }
                } else {
                    inlineLabel
                }
            }
            .accessibilityHidden(true)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .frame(minHeight: 44)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(.primary.opacity(0.08), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityValue(presentation.accessibilityValue)
        .accessibilityHint("Opens Setup and Sync.")
        .accessibilityIdentifier(HarcMobileAccessibilityID.hostHealth)
    }

    private var inlineLabel: some View {
        HStack(spacing: 7) {
            statusDot
            if compact {
                Image(systemName: "gearshape").font(.body.weight(.semibold))
            } else {
                hostName
            }
            if !compact { disclosure }
        }
    }

    private var hostName: some View {
        Text(presentation.title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var statusDot: some View {
        Circle().fill(dotColor).frame(width: 8, height: 8)
    }

    private var disclosure: some View {
        Image(systemName: "chevron.down")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private var dotColor: Color {
        switch presentation.tone {
        case .connected:
            HarcMobilePalette.success
        case .unavailable:
            HarcMobilePalette.amber
        case .neutral:
            Color(uiColor: .systemGray)
        }
    }
}

struct HarcMobileHomeSyncPill: View {
    let presentation: HarcMobileHomeSyncPresentation
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if presentation.tone == .checking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: presentation.systemImage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iconColor)
                }
                Text(presentation.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22)
                    .stroke(.primary.opacity(0.08), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sync status")
        .accessibilityValue(presentation.title)
        .accessibilityHint("Opens sending details.")
        .accessibilityIdentifier("harc.mobile.home.sync")
    }

    private var iconColor: Color {
        switch presentation.tone {
        case .healthy:
            HarcMobilePalette.success
        case .attention:
            HarcMobilePalette.amber
        case .checking:
            HarcMobilePalette.action
        case .neutral:
            Color.secondary
        }
    }
}

struct HarcMobileRecordingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TimelineView(
            .animation(minimumInterval: 1.0 / 60, paused: reduceMotion || scenePhase != .active)
        ) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 3.5
            let pulse = reduceMotion ? 0 : ((sin(phase) + 1) / 2)
            HStack(spacing: 10) {
                Circle()
                    .fill(HarcMobilePalette.coral)
                    .frame(width: 11, height: 11)
                    .scaleEffect(0.9 + (pulse * 0.35))
                    .opacity(0.75 + (pulse * 0.25))
                Text("Recording")
                    .font(HarcTideStyle.callToAction)
                    .foregroundStyle(.primary)
            }
        }
    }
}

private extension HarcMobileCaptureCoordinator.State {
    var harcPresenceState: HarcPresenceState {
        switch self {
        case .idle:
            .ready
        case .requestingPermission, .starting:
            .preparing
        case .recording:
            .recording
        case .stopping:
            .saving
        case .saved:
            .saved
        case .storageExhausted:
            .attention
        case .failed, .microphoneDenied:
            .failure
        }
    }
}

struct HarcMobileElapsedTime: View {
    enum Presentation {
        case hero
        case compact
    }

    let startedAt: Date
    var presentation: Presentation = .compact

    // token-exempt: Tide's 56pt display clock scales with Dynamic Type.
    @ScaledMetric(relativeTo: .largeTitle) private var heroSize = 56.0

    init(startedAt: Date, presentation: Presentation = .compact) {
        self.startedAt = startedAt
        self.presentation = presentation
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(Self.text(from: startedAt, to: context.date))
                .font(font)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .accessibilityLabel("Elapsed recording time")
                .accessibilityValue(Self.text(from: startedAt, to: context.date))
        }
    }

    static func text(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private var font: Font {
        switch presentation {
        case .hero:
            .system(
                size: heroSize,
                weight: .bold,
                design: .rounded
            )
        case .compact:
            .body.monospacedDigit()
        }
    }
}

struct HarcMobileRecordTabLabel: View {
    let startedAt: Date?

    var body: some View {
        if let startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(
                    HarcMobileElapsedTime.text(
                        from: startedAt,
                        to: context.date
                    ),
                    systemImage: "mic.fill"
                )
            }
            .foregroundStyle(HarcMobilePalette.coral)
        } else {
            Label("Record", systemImage: "mic")
        }
    }
}

enum HarcMobileHostPresentationStore {
    private static let displayNamePrefix =
        "com.harc.mobile.host.display-name."
    private static let lastVerifiedPrefix =
        "com.harc.mobile.host.last-verified."

    static func displayName(hostAuthorityID: String) -> String? {
        UserDefaults.standard.string(
            forKey: displayNamePrefix + hostAuthorityID
        )?.nonemptyTrimmed
    }

    static func saveDisplayName(
        _ displayName: String,
        hostAuthorityID: String
    ) {
        guard let displayName = displayName.nonemptyTrimmed else { return }
        UserDefaults.standard.set(
            displayName,
            forKey: displayNamePrefix + hostAuthorityID
        )
    }

    static func lastVerifiedAt(hostAuthorityID: String) -> Date? {
        UserDefaults.standard.object(
            forKey: lastVerifiedPrefix + hostAuthorityID
        ) as? Date
    }

    static func saveLastVerifiedAt(
        _ date: Date,
        hostAuthorityID: String
    ) {
        UserDefaults.standard.set(
            date,
            forKey: lastVerifiedPrefix + hostAuthorityID
        )
    }
}

private extension String {
    var nonemptyTrimmed: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

private extension HarcMobileCaptureCoordinator.State {
    var presentationKey: Int {
        switch self {
        case .idle: 0
        case .requestingPermission: 1
        case .starting: 2
        case .recording: 3
        case .stopping: 4
        case .saved: 5
        case .storageExhausted: 6
        case .failed: 7
        case .microphoneDenied: 8
        }
    }
}
