import AppKit
import SwiftUI

public enum ReadinessLevel: String, Codable, Sendable {
    case ready
    case degraded
    case blocked
    case optionalOff
    case checking
}

public enum ReadinessAction: String, Codable, Sendable {
    case chooseDestination
    case openMicrophonePrivacy
    case openScreenCapturePrivacy
    case installSTTModel
    case installSummarizer
    case openNotifications
    case openAccessibility
    case openRecoveryInbox

    var displayTitle: String {
        switch self {
        case .chooseDestination: return "Choose folder"
        case .openMicrophonePrivacy: return "Open microphone"
        case .openScreenCapturePrivacy: return "Open permissions"
        // The speech model downloads automatically; the button just shows
        // where its status lives. "Check setup" implied a user action that
        // doesn't exist.
        case .installSTTModel: return "Details"
        case .installSummarizer: return "Install model"
        case .openNotifications: return "Open notifications"
        case .openAccessibility: return "Open accessibility"
        case .openRecoveryInbox: return "Open recovery"
        }
    }
}

public struct CaptureReadinessItem: Identifiable, Equatable, Sendable {
    public enum ID: String, Codable, Sendable {
        case destination
        case microphone
        case systemAudio
        case localSTT
        case summarizer
        case speakerID
        case notifications
        case pastePermission
        case dictation
        case recovery
    }

    public var id: ID
    public var title: String
    public var detail: String
    public var level: ReadinessLevel
    public var action: ReadinessAction?

    public init(
        id: ID,
        title: String,
        detail: String,
        level: ReadinessLevel,
        action: ReadinessAction? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.level = level
        self.action = action
    }
}

/// Microphone, system audio and speech have independent readiness.
public struct CaptureInputState: Equatable, Sendable {
    public var permissionGranted: Bool
    public var micAvailable: Bool
    public var systemAudioEnabled: Bool
    public var systemAudioUnavailable: Bool

    public init(permissionGranted: Bool = true, micAvailable: Bool = true,
                systemAudioEnabled: Bool = true, systemAudioUnavailable: Bool = false) {
        self.permissionGranted = permissionGranted
        self.micAvailable = micAvailable
        self.systemAudioEnabled = systemAudioEnabled
        self.systemAudioUnavailable = systemAudioUnavailable
    }
    public var canCapture: Bool { permissionGranted && micAvailable }
    var systemAudioText: String {
        if !systemAudioEnabled { return "Off by choice · microphone only" }
        return systemAudioUnavailable ? "Unavailable · recording microphone only" : "System audio enabled"
    }
}

public enum PermissionState: Equatable, Sendable {
    case allowed
    case denied
    case checking
}

public struct CaptureReadinessInput: Equatable, Sendable {
    public var destinationReady: Bool
    public var destinationText: String
    public var microphone: PermissionState
    public var microphoneText: String
    public var systemAudio: PermissionState
    public var systemAudioText: String
    public var localSTTReady: Bool
    public var localSTTText: String
    public var summarizerReady: Bool
    /// Whether the *active* summarizer is on disk. Distinct from
    /// `summarizerReady`, which also requires auto-summary to be switched on.
    /// Collapsing the two made "you turned auto-summary off" offer an
    /// "Install model" button for a model already installed and in use.
    public var summarizerInstalled: Bool
    public var summarizerText: String
    public var speakerIDReady: Bool
    public var speakerIDText: String
    public var notificationsReady: Bool
    public var notificationsText: String
    public var dictationInsertsAtCursor = true
    public var autoPasteEnabled = true
    public var systemAudioEnabled = true
    public var pastePermissionReady: Bool
    public var pastePermissionText: String
    /// A dictation shortcut is actually recorded (there's a shipped default,
    /// so this is only false when the user explicitly cleared it).
    public var dictationHotkeySet: Bool
    public var pendingRecoveryCount: Int

    public init(
        destinationReady: Bool,
        destinationText: String,
        microphone: PermissionState,
        microphoneText: String,
        systemAudio: PermissionState,
        systemAudioText: String,
        localSTTReady: Bool,
        localSTTText: String,
        summarizerReady: Bool,
        summarizerInstalled: Bool = true,
        summarizerText: String,
        speakerIDReady: Bool,
        speakerIDText: String,
        notificationsReady: Bool,
        notificationsText: String,
        pastePermissionReady: Bool,
        pastePermissionText: String,
        dictationHotkeySet: Bool = true,
        pendingRecoveryCount: Int = 0
    ) {
        self.destinationReady = destinationReady
        self.destinationText = destinationText
        self.microphone = microphone
        self.microphoneText = microphoneText
        self.systemAudio = systemAudio
        self.systemAudioText = systemAudioText
        self.localSTTReady = localSTTReady
        self.localSTTText = localSTTText
        self.summarizerReady = summarizerReady
        self.summarizerInstalled = summarizerInstalled
        self.summarizerText = summarizerText
        self.speakerIDReady = speakerIDReady
        self.speakerIDText = speakerIDText
        self.notificationsReady = notificationsReady
        self.notificationsText = notificationsText
        self.pastePermissionReady = pastePermissionReady
        self.pastePermissionText = pastePermissionText
        self.dictationHotkeySet = dictationHotkeySet
        self.pendingRecoveryCount = pendingRecoveryCount
    }
}

public enum CaptureReadinessResolver {
    public static func resolve(_ input: CaptureReadinessInput) -> [CaptureReadinessItem] {
        var items: [CaptureReadinessItem] = [
            CaptureReadinessItem(
                id: .destination,
                title: "Destination",
                detail: input.destinationText,
                level: input.destinationReady ? .ready : .blocked,
                action: input.destinationReady ? nil : .chooseDestination
            ),
            permissionItem(
                id: .microphone,
                title: "Microphone",
                detail: input.microphoneText,
                permission: input.microphone,
                deniedLevel: .blocked,
                action: .openMicrophonePrivacy
            ),
            input.systemAudioEnabled ? permissionItem(
                id: .systemAudio,
                title: "System Audio",
                detail: input.systemAudioText,
                permission: input.systemAudio,
                deniedLevel: .degraded,
                action: .openScreenCapturePrivacy
            ) : CaptureReadinessItem(
                id: .systemAudio, title: "System Audio", detail: input.systemAudioText, level: .optionalOff
            ),
            CaptureReadinessItem(
                id: .localSTT,
                title: "Transcription",
                detail: input.localSTTText,
                // The WAV is the product-critical artifact. A cold or
                // recovering speech engine is a visible processing
                // degradation, never a reason to miss the meeting audio.
                level: input.localSTTReady ? .ready : .degraded,
                action: input.localSTTReady ? nil : .installSTTModel
            ),
            optionalItem(
                id: .summarizer,
                title: "Summaries",
                detail: input.summarizerText,
                ready: input.summarizerReady,
                // Only an absent model is something the user can install.
                // With the model present and auto-summary simply off, the row
                // is reporting a preference, and offering a download for a
                // 3 GB model already on disk reads as the app losing track.
                action: input.summarizerInstalled ? nil : .installSummarizer
            ),
            optionalItem(
                id: .speakerID,
                title: "Speaker ID",
                detail: input.speakerIDText,
                ready: input.speakerIDReady,
                action: nil
            ),
            optionalItem(
                id: .notifications,
                title: "Notifications",
                detail: input.notificationsText,
                ready: input.notificationsReady,
                action: .openNotifications
            ),
            optionalItem(
                id: .pastePermission,
                title: "Paste",
                detail: input.pastePermissionText,
                ready: input.pastePermissionReady,
                action: .openAccessibility
            ),
            dictationItem(input),
        ]

        if !input.dictationInsertsAtCursor && !input.autoPasteEnabled {
            items.removeAll { $0.id == .pastePermission }
        }
        if input.pendingRecoveryCount > 0 {
            items.append(
                CaptureReadinessItem(
                    id: .recovery,
                    title: "Recovery",
                    detail: "\(input.pendingRecoveryCount) recording recovery item\(input.pendingRecoveryCount == 1 ? "" : "s") pending",
                    level: .degraded,
                    action: .openRecoveryInbox
                )
            )
        }

        return items
    }

    public static func summary(for items: [CaptureReadinessItem]) -> String {
        if items.contains(where: { $0.level == .blocked }) {
            return "Recording blocked"
        }
        if items.contains(where: { $0.id == .recovery && $0.level != .ready }) {
            return "Recovery needed"
        }
        if items.contains(where: { $0.id == .systemAudio && $0.level == .degraded }) {
            return "Mic only"
        }
        if items.contains(where: { $0.level == .checking }) {
            return "Checking"
        }
        if items.contains(where: { $0.level == .degraded }) {
            return "Capture degraded"
        }
        if items.contains(where: { $0.level == .optionalOff }) {
            return "Capture ready"
        }
        return "Ready to record"
    }

    private static func permissionItem(
        id: CaptureReadinessItem.ID,
        title: String,
        detail: String,
        permission: PermissionState,
        deniedLevel: ReadinessLevel,
        action: ReadinessAction
    ) -> CaptureReadinessItem {
        switch permission {
        case .allowed:
            return CaptureReadinessItem(id: id, title: title, detail: detail, level: .ready)
        case .denied:
            return CaptureReadinessItem(id: id, title: title, detail: detail, level: deniedLevel, action: action)
        case .checking:
            return CaptureReadinessItem(id: id, title: title, detail: detail, level: .checking)
        }
    }

    private static func optionalItem(
        id: CaptureReadinessItem.ID,
        title: String,
        detail: String,
        ready: Bool,
        action: ReadinessAction?
    ) -> CaptureReadinessItem {
        CaptureReadinessItem(
            id: id,
            title: title,
            detail: detail,
            level: ready ? .ready : .optionalOff,
            action: ready ? nil : action
        )
    }

    /// Dictation readiness is derived: it needs local STT, the Accessibility
    /// (paste) permission to insert at the cursor, and an actual recorded
    /// hotkey (there's a shipped default, but the user can clear it).
    /// Optional — a missing piece never makes core capture look blocked.
    private static func dictationItem(_ input: CaptureReadinessInput) -> CaptureReadinessItem {
        let needsAccess = input.dictationInsertsAtCursor && !input.pastePermissionReady
        let ready = input.localSTTReady && !needsAccess && input.dictationHotkeySet
        let detail: String
        if ready {
            detail = input.dictationInsertsAtCursor
                ? "Use the dictation shortcut to insert text"
                : "Dictated text is copied to the clipboard"
        } else if !input.localSTTReady {
            detail = "Waiting for the speech model"
        } else if needsAccess {
            detail = "Needs Accessibility to insert text"
        } else {
            detail = "Set a dictation hotkey in Settings"
        }
        return CaptureReadinessItem(
            id: .dictation,
            title: "Dictation",
            detail: detail,
            level: ready ? .ready : .optionalOff,
            action: (input.localSTTReady && needsAccess) ? .openAccessibility : nil
        )
    }
}

enum LocalStackHealthState: Equatable {
    case ready
    case warning
    case muted

    init(readinessLevel: ReadinessLevel) {
        switch readinessLevel {
        case .ready:
            self = .ready
        case .degraded, .blocked, .checking:
            self = .warning
        case .optionalOff:
            self = .muted
        }
    }

    var iconName: String {
        switch self {
        case .ready: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .muted: return "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .ready: return .harc(.ready)
        case .warning: return .harc(.attention)
        case .muted: return .secondary
        }
    }
}

struct LocalStackHealthInput: Equatable {
    var destinationReady: Bool
    var destinationText: String
    var captureReady: Bool
    var captureText: String
    var systemAudioEnabled: Bool = true
    var dictationInsertsAtCursor: Bool = true
    var autoPasteEnabled: Bool = true
    var systemAudioReady: Bool = true
    var systemAudioText: String = "System audio ready"
    var sttReady: Bool
    var sttText: String
    var summarizerReady: Bool
    var summarizerInstalled: Bool = true
    var summarizerText: String
    var speakerIDReady: Bool
    var speakerIDText: String
    var notificationsReady: Bool
    var notificationsText: String
    var accessibilityReady: Bool
    var accessibilityText: String
    var dictationHotkeySet: Bool = true
    var pendingRecoveryCount: Int = 0
}

struct LocalStackHealthItem: Identifiable, Equatable {
    enum ID: String {
        case destination
        case capture
        case systemAudio
        case stt
        case summarizer
        case speakerID
        case notifications
        case accessibility
        case dictation
        case recovery
    }

    var id: ID
    var title: String
    var detail: String
    var state: LocalStackHealthState
    var fixTitle: String?
}

enum LocalStackHealthModel {
    enum Group: String, CaseIterable {
        case required
        case quality
        case afterRecording
        case dictation
        case recovery

        var title: String {
            switch self {
            case .required: return "Required for capture"
            case .quality: return "Quality"
            case .afterRecording: return "After recording"
            case .dictation: return "Dictation"
            case .recovery: return "Recovery"
            }
        }
    }

    static func items(for input: LocalStackHealthInput) -> [LocalStackHealthItem] {
        items(for: CaptureReadinessResolver.resolve(captureReadinessInput(for: input)))
    }

    static func items(for readinessItems: [CaptureReadinessItem]) -> [LocalStackHealthItem] {
        readinessItems.map { item in
            LocalStackHealthItem(
                id: localID(for: item.id),
                title: item.title,
                detail: item.detail,
                state: LocalStackHealthState(readinessLevel: item.level),
                fixTitle: item.action?.displayTitle
            )
        }
    }

    static func summary(for readinessItems: [CaptureReadinessItem]) -> String {
        CaptureReadinessResolver.summary(for: readinessItems)
    }

    static func summary(for items: [LocalStackHealthItem]) -> String {
        if items.contains(where: { ($0.id == .destination || $0.id == .capture) && $0.state == .warning }) {
            return "Recording blocked"
        }
        if items.contains(where: { $0.id == .recovery && $0.state == .warning }) {
            return "Recovery needed"
        }
        if items.contains(where: { $0.id == .systemAudio && $0.state == .warning }) {
            return "Mic only"
        }
        if items.contains(where: { $0.state == .warning }) {
            return "Capture degraded"
        }
        if items.contains(where: { $0.state == .muted }) {
            return "Capture ready"
        }
        return "Ready to record"
    }

    static func group(for item: LocalStackHealthItem) -> Group {
        switch item.id {
        case .destination, .capture:
            return .required
        case .systemAudio, .stt, .speakerID:
            return .quality
        case .summarizer, .notifications, .accessibility:
            return .afterRecording
        case .dictation:
            return .dictation
        case .recovery:
            return .recovery
        }
    }

    static func groupedItems(_ items: [LocalStackHealthItem]) -> [(Group, [LocalStackHealthItem])] {
        Group.allCases.compactMap { group in
            let groupItems = items.filter { self.group(for: $0) == group }
            return groupItems.isEmpty ? nil : (group, groupItems)
        }
    }

    private static func captureReadinessInput(for input: LocalStackHealthInput) -> CaptureReadinessInput {
        var result = CaptureReadinessInput(
            destinationReady: input.destinationReady,
            destinationText: input.destinationText,
            microphone: input.captureReady ? .allowed : .denied,
            microphoneText: input.captureText,
            systemAudio: input.systemAudioReady ? .allowed : .denied,
            systemAudioText: input.systemAudioText,
            localSTTReady: input.sttReady,
            localSTTText: input.sttText,
            summarizerReady: input.summarizerReady,
            summarizerInstalled: input.summarizerInstalled,
            summarizerText: input.summarizerText,
            speakerIDReady: input.speakerIDReady,
            speakerIDText: input.speakerIDText,
            notificationsReady: input.notificationsReady,
            notificationsText: input.notificationsText,
            pastePermissionReady: input.accessibilityReady,
            pastePermissionText: input.accessibilityText,
            dictationHotkeySet: input.dictationHotkeySet,
            pendingRecoveryCount: input.pendingRecoveryCount
        )
        result.systemAudioEnabled = input.systemAudioEnabled
        result.dictationInsertsAtCursor = input.dictationInsertsAtCursor
        result.autoPasteEnabled = input.autoPasteEnabled
        return result
    }

    private static func localID(for id: CaptureReadinessItem.ID) -> LocalStackHealthItem.ID {
        switch id {
        case .destination: return .destination
        case .microphone: return .capture
        case .systemAudio: return .systemAudio
        case .localSTT: return .stt
        case .summarizer: return .summarizer
        case .speakerID: return .speakerID
        case .notifications: return .notifications
        case .pastePermission: return .accessibility
        case .dictation: return .dictation
        case .recovery: return .recovery
        }
    }
}

struct LocalStackHealthView: View {
    let items: [LocalStackHealthItem]
    var compact: Bool = false
    var onFix: (LocalStackHealthItem) -> Void

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack {
                    Label("Local Stack", systemImage: "checklist.checked")
                        .font(compact ? .caption.weight(.semibold) : .headline)
                    Spacer()
                    Text(summaryText)
                        .font(.harcCaption)
                        .foregroundStyle(summaryColor)
                }

                if compact {
                    ForEach(items) { item in
                        row(for: item)
                    }
                } else {
                    ForEach(LocalStackHealthModel.groupedItems(items), id: \.0) { group, groupItems in
                        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                            Text(group.title)
                                .font(.harcCaption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(groupItems) { item in
                                row(for: item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func row(for item: LocalStackHealthItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.sm) {
            Image(systemName: item.state.iconName)
                .font(.harcCaption.weight(.semibold))
                .foregroundStyle(item.state.color)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.harcCaption.weight(.semibold))
                Text(item.detail)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    // These are sentences, not paths. Middle truncation on a
                    // single line inside the 320pt panel — with a fix button
                    // taking the trailing space — produced "Paste needs…lity
                    // permission" and "Needs Acces…to insert text", which read
                    // as corruption rather than as guidance. Wrap instead.
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            if let fixTitle = item.fixTitle {
                HoverPillButton(title: fixTitle) { onFix(item) }
            }
        }
        .help(item.detail)
    }

    private var summaryText: String {
        LocalStackHealthModel.summary(for: items)
    }

    private var summaryColor: Color {
        if items.contains(where: { $0.state == .warning }) { return .harc(.attention) }
        if items.contains(where: { $0.state == .muted }) { return .secondary }
        return .harc(.ready)
    }
}
