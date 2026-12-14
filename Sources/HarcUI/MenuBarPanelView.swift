import SwiftUI
import AppKit
import KeyboardShortcuts
import HarcCore
import HarcPresenceUI
import HarcStore

/// Slim MenuBarExtra panel: recording state + level bars + Start/Stop + Open + post-stop tray.
/// Replaces the 520-line PopoverRootView.
public struct MenuBarPanelView: View {
    @ObservedObject var recordingState: RecordingState
    @ObservedObject var trayState: PostStopTrayState
    @ObservedObject private var meters: RecordingMeterState
    private var amplitudeHistory: [Float] { meters.amplitudeHistory }
    let todayRecordingIntervals: [DateInterval]?
    @ObservedObject private var bridge: HarcAppBridge
    let isClient: Bool
    let onOpenWindow: () -> Void
    let onCopy: () -> Void
    let onPasteIntoFrontmost: () -> Void
    let onOpenLastRecording: () -> Void
    let frontmostAppName: String?
    let frontmostPasteDenied: Bool
    let pasteStatusMessage: String?
    let autoStopPhase: AutoStopController.Phase
    let autoStopWarningSeconds: Int
    let autoStopThresholdMinutes: Int
    let autoStopMicDb: Float
    let autoStopSystemDb: Float
    let autoStopLastDurationText: String?
    let stopRecovery: StopRecoveryInfo?
    let onKeepRecording: () -> Void
    let onStopNow: () -> Void
    let onOpenSettings: () -> Void
    /// Opens the Library's Activity surface — the destination for every
    /// conditional detail this panel no longer renders inline.
    let onOpenActivity: () -> Void
    private var captureReadinessText: String { bridge.captureReadinessText }
    private var captureIntegrityWarning: String? { bridge.captureIntegrityWarning }
    private var preRollStatus: PreRollStatus? { bridge.preRollStatus }
    let dictationActive: Bool
    let dictationStatusText: String?
    let onStartDictation: (() -> Void)?
    let onStopDictation: (() -> Void)?
    let onCancelDictation: (() -> Void)?
    let dictationModes: [DictationMode]
    let activeDictationModeID: String?
    let onSelectDictationMode: ((String) -> Void)?
    let dictationHistory: [DictationHistoryEntry]
    let onCopyDictationHistoryEntry: ((DictationHistoryEntry) -> Void)?
    let onClearDictationHistory: (() -> Void)?
    let onOpenDictationHistory: (() -> Void)?
    let availableUpdate: AvailableUpdate?
    /// Hand the click off to Sparkle's install flow; nil falls back to
    /// opening the release page in the browser.
    let onInstallUpdate: (() -> Void)?

    @State private var elapsedText: String = "0:00"
    @State private var ticker: Timer?
    @State private var modePickerHovering = false

    public init(
        bridge: HarcAppBridge,
        isClient: Bool,
        dictationActive: Bool = false,
        dictationStatusText: String? = nil,
        onStartDictation: (() -> Void)? = nil,
        onStopDictation: (() -> Void)? = nil,
        onCancelDictation: (() -> Void)? = nil,
        dictationModes: [DictationMode] = [],
        activeDictationModeID: String? = nil,
        onSelectDictationMode: ((String) -> Void)? = nil,
        dictationHistory: [DictationHistoryEntry] = [],
        onCopyDictationHistoryEntry: ((DictationHistoryEntry) -> Void)? = nil,
        onClearDictationHistory: (() -> Void)? = nil,
        onOpenDictationHistory: (() -> Void)? = nil,
        availableUpdate: AvailableUpdate? = nil,
        onInstallUpdate: (() -> Void)? = nil
    ) {
        self.bridge = bridge
        self.isClient = isClient
        self.recordingState = bridge.recordingState
        self.trayState = bridge.trayState
        self.meters = bridge.recordingMeters
        self.todayRecordingIntervals = bridge.todayRecordingIntervals
        self.onOpenWindow = bridge.onOpenWindow
        self.onCopy = bridge.onCopyLastTranscript
        self.onPasteIntoFrontmost = bridge.onPasteIntoFrontmost
        self.onOpenLastRecording = bridge.onOpenLastRecording
        self.frontmostAppName = bridge.frontmostAppName
        self.frontmostPasteDenied = bridge.frontmostPasteDenied
        self.pasteStatusMessage = bridge.pasteStatusMessage
        self.autoStopPhase = bridge.autoStopPhase
        self.autoStopWarningSeconds = bridge.autoStopWarningSeconds
        self.autoStopThresholdMinutes = bridge.autoStopThresholdMinutes
        self.autoStopMicDb = bridge.autoStopMicDb
        self.autoStopSystemDb = bridge.autoStopSystemDb
        self.autoStopLastDurationText = bridge.autoStopLastDurationText
        self.stopRecovery = bridge.stopRecovery
        self.onKeepRecording = bridge.onKeepRecording
        self.onStopNow = bridge.onStopNow
        self.onOpenSettings = bridge.onOpenSettings
        self.onOpenActivity = bridge.onOpenActivity
        self.dictationActive = dictationActive
        self.dictationStatusText = dictationStatusText
        self.onStartDictation = onStartDictation
        self.onStopDictation = onStopDictation
        self.onCancelDictation = onCancelDictation
        self.dictationModes = dictationModes
        self.activeDictationModeID = activeDictationModeID
        self.onSelectDictationMode = onSelectDictationMode
        self.dictationHistory = dictationHistory
        self.onCopyDictationHistoryEntry = onCopyDictationHistoryEntry
        self.onClearDictationHistory = onClearDictationHistory
        self.onOpenDictationHistory = onOpenDictationHistory
        self.availableUpdate = availableUpdate
        self.onInstallUpdate = onInstallUpdate
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clearedBuffer = false

    private var blocked: Bool {
        !bridge.captureInputState.canCapture || !bridge.destinationReady
    }

    private var startTitle: String {
        if recordingState.isPreparing { return "Starting…" }
        if !bridge.captureInputState.permissionGranted { return "Allow microphone access" }
        if !bridge.captureInputState.micAvailable { return "Choose a microphone" }
        if !bridge.destinationReady { return "Choose a recording folder" }
        return "Record"
    }

    private var primaryControls: some View {
        HStack(spacing: HarcSpacing.sm) {
            if recordingState.isRecording && !recordingState.isStopping && !showsAutoStopSurface {
                Button(action: bridge.onStopRecording) {
                    Label("Stop and save", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(HarcBrand.captureAction)
                .controlSize(.large)
            }
            if let onStartDictation, !recordingState.isActiveOrPreparing && !dictationActive {
                Button(action: onStartDictation) {
                    Label("Dictate", systemImage: "mic.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!bridge.captureInputState.canCapture)
            }
        }
    }

    /// Live dictation status: shown for any non-idle phase — including the
    /// done/error afterglow, which isn't "active".
    private var dictationStatusRow: some View {
        HStack(spacing: HarcSpacing.sm) {
            Image(systemName: "mic.fill")
                .foregroundStyle(dictationActive ? HarcBrand.live : .secondary)
            Text(dictationStatusText ?? "Dictation")
                .font(.harcBody)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if dictationActive {
                if let onCancelDictation {
                    Button("Cancel") { onCancelDictation() }
                        .buttonStyle(.bordered)
                }
                if let onStopDictation {
                    Button("Stop") { onStopDictation() }
                        .buttonStyle(.borderedProminent)
                        .tint(HarcBrand.captureAction)
                }
            }
        }
        .frame(minHeight: 28)
    }

    /// Idle secondary row: library, dictation mode, and recent history —
    /// each with a full-size hover-highlighted target.
    private var secondaryControlsRow: some View {
        HStack(spacing: HarcSpacing.sm) {
            MenuPanelRowButton(
                icon: "books.vertical",
                title: "Library",
                detail: "⌘L"
            ) {
                onOpenWindow()
            }
            .keyboardShortcut("l", modifiers: .command)
            .frame(maxWidth: .infinity)

            if let onSelectDictationMode, !dictationModes.isEmpty {
                dictationModePicker(onSelectDictationMode)
            }
            if let onCopyDictationHistoryEntry, !dictationHistory.isEmpty {
                dictationHistoryMenu(onCopyDictationHistoryEntry)
            }
        }
    }

    private func dictationModePicker(_ onSelect: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(dictationModes) { mode in
                Button {
                    onSelect(mode.id)
                } label: {
                    if mode.id == activeDictationModeID {
                        Label(DictationHUDView.menuTitle(for: mode), systemImage: "checkmark")
                    } else {
                        Label(DictationHUDView.menuTitle(for: mode), systemImage: mode.symbolName)
                    }
                }
            }
        } label: {
            HStack(spacing: HarcSpacing.xs) {
                Image(systemName: "wand.and.stars")
                    .font(.harcCaption)
                Text(dictationModes.first { $0.id == activeDictationModeID }?.name ?? "Raw")
                    .font(.harcBody)
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, HarcSpacing.sm)
            .frame(minHeight: 28)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(modePickerHovering ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { modePickerHovering = $0 }
        .help("Dictation mode")
    }

    /// Recent dictations quick list (last 5) — click an entry to copy it back
    /// to the clipboard; the full window has search / re-process / delete.
    private func dictationHistoryMenu(_ onCopy: @escaping (DictationHistoryEntry) -> Void) -> some View {
        HoverIconButton(icon: "clock.arrow.circlepath", help: "Recent dictations — click to copy") {
            ForEach(dictationHistory.prefix(5)) { entry in
                Button {
                    onCopy(entry)
                } label: {
                    Text(Self.historyLabel(for: entry))
                        // Voice-vs-AI peek: raw transcript when a mode
                        // transformed the delivered text.
                        .help(entry.rawText.map { "Raw transcript: \($0)" } ?? "")
                }
            }
            Divider()
            if let onOpenDictationHistory {
                Button("Open History…") { onOpenDictationHistory() }
            }
            if let onClearDictationHistory {
                Button("Clear History", role: .destructive) {
                    onClearDictationHistory()
                }
            }
        }
    }

    static func historyLabel(for entry: DictationHistoryEntry) -> String {
        let preview = entry.text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = preview.count > 44 ? String(preview.prefix(44)) + "…" : preview
        let time = entry.date.formatted(.relative(presentation: .named))
        return "\(clipped) — \(entry.modeName), \(time)"
    }

    /// Idle pre-roll status. Present whenever the ring is running, because the
    /// mic being open is a fact the user should be able to see without opening
    /// Settings — and "Clear" is the escape hatch for the moment they say
    /// something they don't want kept.
    public static func formatBanked(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(whole)s" }
        let minutes = whole / 60
        let remainder = whole % 60
        return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
    }

    public var body: some View {
        ViewThatFits(in: .vertical) {
            panelContent(compact: false).fixedSize(horizontal: false, vertical: true)
            panelContent(compact: true)
        }
        .frame(width: 360)
        .frame(maxHeight: max(320, min(710, (NSScreen.main?.visibleFrame.height ?? 760) - 60)))
        .background { HarcTideBackground() }
        .onAppear { startTicker() }
        .onDisappear { stopTicker() }
        .onChange(of: recordingState.stopRequestedAt) { _, _ in
            if recordingState.isStopping {
                stopTicker()
                updateElapsed()
            }
        }
        .onChange(of: recordingState.isRecording) { _, recording in
            if recording {
                startTicker()
            } else {
                stopTicker()
                elapsedText = "0:00"
            }
        }
    }

    /// Keep the panel stationary on short screens. The compact arrangement
    /// drops the decorative trace and day map, never recovery or stop actions.
    private func panelContent(compact: Bool) -> some View {
        let gap = compact ? HarcSpacing.sm : HarcSpacing.md
        return VStack(alignment: .leading, spacing: gap) {
            VStack(alignment: .leading, spacing: gap) {
                if !showsAutoStopSurface || recordingState.isActiveOrPreparing {
                    presenceHero(compact: compact)
                }
                primaryControls
                if onStartDictation != nil, dictationActive || dictationStatusText != nil {
                    dictationStatusRow
                }
                if !dictationActive {
                    secondaryControlsRow
                }
            }

            if case .warning(let seconds, let reason) = autoStopPhase,
               recordingState.isRecording, !recordingState.isStopping {
                CountdownWarningPanel(
                    secondsLeft: seconds, totalSeconds: autoStopWarningSeconds, reason: reason,
                    thresholdMinutes: autoStopThresholdMinutes, micDb: autoStopMicDb,
                    systemDb: autoStopSystemDb, onKeepRecording: onKeepRecording,
                    onStopNow: onStopNow, onOpenSettings: { bridge.onOpenSettingsPane(.recording) }
                )
            } else if case .stoppedBanner(let reason, let at) = autoStopPhase {
                autoStoppedBanner(reason: reason, at: at)
            }
            HStack {
                statusRow
                if case .listening = preRollStatus {
                    Button("Clear") {
                        bridge.onClearPreRoll()
                        clearedBuffer = true
                    }
                    .help("Clear buffered audio without starting a recording")
                    .task(id: clearedBuffer) {
                        guard clearedBuffer else { return }
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { clearedBuffer = false }
                    }
                }
            }

            if !compact, !recordingState.isActiveOrPreparing, !dictationActive, !showsAutoStopSurface,
               !hasLastCapture, availableUpdate == nil,
               let intervals = todayRecordingIntervals {
                Button(action: onOpenWindow) {
                    VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                        HStack {
                            Text("Today").font(.harcTitle)
                            Spacer()
                            Text(intervals.count == 1 ? "1 recording" : "\(intervals.count) recordings")
                                .font(.harcCaption)
                        }
                        HarcTideDayTimeline(intervals: intervals)
                            .frame(height: 40) // token-exempt: compact panel day map.
                    }
                    .padding(HarcSpacing.sm)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .help("Open today's Library")
            }

            if recordingState.isRecording {
                durabilityLine
            }

            if hasLastCapture && !showsAutoStopSurface && !recordingState.isActiveOrPreparing {
                Divider()
                if trayState.isVisible && !compact {
                    tray
                        .transition(.opacity)
                } else {
                    compactLastCapture
                        .transition(.opacity)
                }
            }

            Divider()
            footer(compact: compact)
        }
        .padding(.horizontal, HarcSpacing.md)
        .padding(.top, HarcSpacing.md)
        .padding(.bottom, HarcSpacing.sm)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: trayState.isVisible)
    }

    // MARK: - Sub-views

    private func presenceHero(compact: Bool) -> some View {
        VStack(spacing: compact ? HarcSpacing.xs : HarcSpacing.md) {
            if !blocked || recordingState.isRecording {
                Text(captureReadinessText)
                    .font(.harcCaption)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            if recordingState.isStopping {
                Text(recordingState.elapsedText())
                    .font(.harcMono)
                ProgressView("Finishing…")
                    .font(.harcLabel)
                Text("Completing audio and transcript processing")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            } else if recordingState.isRecording {
                HStack(spacing: HarcSpacing.sm) {
                    HarcPresenceBlob(
                        state: microphoneIsSilent ? .recordingAttention : .recording,
                        size: .mini,
                        showsSymbol: false,
                        audioLevel: { currentAmplitude }
                    )
                    .accessibilityHidden(true)
                    Text(elapsedText)
                        .font(.system(size: 48, weight: .light, design: .rounded)) // token-exempt: Tide capture clock
                        .monospacedDigit()
                        .accessibilityLabel("Recording duration")
                }
                Text(presenceTitle)
                    .font(.harcLabel)
                    .foregroundStyle(microphoneIsSilent ? Color.harc(.attention) : .primary)
                if !compact {
                    HarcTideEnergyTrace(samples: amplitudeHistory, isLive: true)
                        .frame(height: 64)
                        .accessibilityLabel("Recent audio activity")
                }
            } else {
                Button(action: blocked ? bridge.onFixCapture : bridge.onStartRecording) {
                    VStack(spacing: HarcSpacing.sm) {
                        HarcPresenceBlob(
                            state: presenceState,
                            size: compact ? .compact : .standard,
                            audioLevel: { currentAmplitude }
                        )
                            .accessibilityHidden(true)
                        Text(startTitle).font(.harcTitle)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(recordingState.isPreparing || dictationActive || bridge.recordingStopInFlight)
                .accessibilityLabel(startTitle)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var presenceState: HarcPresenceState {
        if recordingState.isStopping { return .saving }
        if recordingState.isRecording {
            return microphoneIsSilent
                ? .recordingAttention
                : .recording
        }
        if recordingState.isPreparing { return .preparing }
        switch statusTone {
        case .ready: return .ready
        case .attention: return .attention
        case .broken: return .failure
        }
    }

    private var presenceTitle: String {
        if recordingState.isStopping { return "Finishing…" }
        if recordingState.isRecording {
            return microphoneIsSilent ? "Mic is silent" : "Recording"
        }
        if recordingState.isPreparing { return "Starting…" }
        switch statusTone {
        case .ready: return "Ready"
        case .attention: return "Ready with attention"
        case .broken: return "Recording unavailable"
        }
    }

    private var currentAmplitude: Double {
        Double(amplitudeHistory.last ?? 0)
    }

    private var microphoneIsSilent: Bool {
        guard amplitudeHistory.count >= 24 else { return false }
        return amplitudeHistory.suffix(24).allSatisfy { $0 < 0.02 }
    }



    /// Footer as proper menu rows: every action a full-width,
    /// hover-highlighted target — no more bare text links.
    private func footer(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            if let availableUpdate {
                MenuPanelRowButton(
                    icon: "arrow.down.circle.fill",
                    title: "Update available — Harc \(availableUpdate.version)",
                    tint: .accentColor
                ) {
                    if let onInstallUpdate {
                        onInstallUpdate()
                    } else {
                        NSWorkspace.shared.open(availableUpdate.url)
                    }
                }
                .help(onInstallUpdate != nil ? "Download and install the update" : "Open the release page on GitHub")
            }
            MenuPanelRowButton(icon: "gearshape", title: "Settings…", detail: "⌘,") {
                NSApp.sendAction(Selector(("harcShowSettingsWindow:")), to: nil, from: nil)
                NSApp.activate()
            }
            .keyboardShortcut(",", modifiers: .command)
            MenuPanelRowButton(icon: "hand.wave", title: "Welcome Guide") {
                NSApp.sendAction(Selector(("showWelcomeWindow:")), to: nil, from: nil)
                NSApp.activate()
            }
            MenuPanelRowButton(icon: "power", title: "Quit Harc", detail: "⌘Q") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)

            if !compact {
                Text(appVersionText)
                    .font(.harcCaption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, HarcSpacing.sm)
            }
        }
    }

    private var appVersionText: String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return Self.versionDisplayText(build: build)
    }

    static func versionDisplayText(build: String?) -> String {
        if let build, !build.isEmpty {
            return "Harc v\(HarcVersion.current) (\(build))"
        }
        return "Harc v\(HarcVersion.current)"
    }

    /// Readiness collapses to a one-line summary while everything is
    /// healthy — seven green rows are noise; problems auto-expand.
    // MARK: - Status row (the panel's one line of system state)

    private var healthItems: [LocalStackHealthItem] {
        LocalStackHealthModel.items(for: bridge.localStackHealthInput())
    }

    private var statusSummary: String {
        if captureIntegrityWarning != nil { return "Audio capture needs review" }
        if recordingState.isRecording && !bridge.sttReady { return "Recording audio · Transcription will retry" }
        if recordingState.isRecording && bridge.captureInputState.systemAudioUnavailable {
            return "Recording · Microphone only"
        }
        if recordingState.isRecording && statusSubtitle == nil { return "Recording audio" }
        return LocalStackHealthModel.summary(for: healthItems)
    }

    private enum StatusTone { case ready, attention, broken }

    private var statusTone: StatusTone {
        switch statusSummary {
        case "Recording blocked": return .broken
        case "Ready to record", "Capture ready", "Recording audio": return .ready
        default: return .attention
        }
    }

    /// The single most urgent transient, one line, under the summary. The
    /// full story lives in Activity; this is the trailer.
    private var statusSubtitle: String? {
        if let captureIntegrityWarning { return captureIntegrityWarning }
        if let stopRecovery { return stopRecovery.title }
        let pending = RecoveryInboxModel.unresolvedCount(in: bridge.recoveryArtifacts)
        if pending > 0 { return "\(Pluralize.count(pending, "recording")) awaiting recovery" }
        if case .failed(let reason) = preRollStatus { return "Retroactive record isn't running — \(reason)" }
        if clearedBuffer { return "Buffered audio cleared" }
        if !bridge.captureInputState.canCapture { return captureReadinessText }
        if case .listening(let banked) = preRollStatus {
            return "Holding the last \(Self.formatBanked(banked)) in memory"
        }
        return nil
    }

    private var statusRow: some View {
        Button {
            onOpenActivity()
        } label: {
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: statusTone == .ready
                      ? "checkmark.circle.fill"
                      : statusTone == .attention ? "exclamationmark.circle.fill" : "xmark.octagon.fill")
                    .font(.harcCaption)
                    .foregroundStyle(statusTone == .ready ? Color.harc(.ready)
                                     : statusTone == .attention ? Color.harc(.attention) : Color.harc(.failure))
                VStack(alignment: .leading, spacing: 1) {
                    Text(statusSummary)
                        .font(.harcCaption)
                        .foregroundStyle(.primary)
                    if let statusSubtitle {
                        Text(statusSubtitle)
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.harcCaption)
                    .foregroundStyle(.tertiary)
            }
            .padding(HarcSpacing.sm)
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Open Activity — readiness, recovery, and running jobs")
    }

    /// P1-8: durability reassurance in words, not debug output. The full
    /// paths live in Settings › About › Storage, where they always did.
    private var durabilityLine: some View {
        HStack(spacing: HarcSpacing.sm) {
            Image(systemName: "internaldrive")
                .font(.harcCaption)
                .foregroundStyle(.secondary)
            Text(isClient ? "Saved here first · Sends to your paired Mac" : "Saving on this Mac")
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var tray: some View {
        NativeStatusCallout(intent: trayIntent) {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                if let outcome = trayState.lastOutcome {
                    stopOutcomeView(outcome)
                }
                Text(trayState.lastTitle ?? "Last recording")
                    .font(.harcTitle)
                    .lineLimit(2)
                    .truncationMode(.tail)
                HStack(spacing: HarcSpacing.sm) {
                    if canOpenLastRecording {
                        Button("Open") { onOpenLastRecording() }
                            .buttonStyle(.bordered)
                    }
                    Button("Copy") { onCopy() }
                        .buttonStyle(.bordered)
                        .disabled((trayState.lastTranscript ?? "").isEmpty)
                    if let frontmostAppName {
                        Button {
                            onPasteIntoFrontmost()
                        } label: {
                            Text("Paste in \(frontmostAppName)")
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .disabled(frontmostPasteDenied || (trayState.lastTranscript ?? "").isEmpty)
                        .help(pasteHelpText(for: frontmostAppName))
                    }
                }
                if let pasteStatusMessage {
                    pasteStatus(pasteStatusMessage)
                } else if frontmostPasteDenied, let frontmostAppName {
                    pasteStatus("Paste blocked for \(frontmostAppName). Use Copy instead.")
                }
            }
        }
    }

    private var trayIntent: NativeStatusIntent {
        switch trayState.lastOutcome?.kind {
        case .savedSafely: return .success
        case .savedWithWarnings, .recoveryNeeded: return .warning
        case .transcriptPending, .summaryQueued, .speakerIDPending, .none: return .info
        }
    }

    private func autoStoppedBanner(reason: AutoStopController.StopReason, at: Date) -> some View {
        NativeStatusCallout(intent: .warning) {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack(spacing: HarcSpacing.sm) {
                    Image(systemName: "clock.badge.checkmark")
                        .foregroundStyle(Color.harc(.attention))
                    VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                        Text("Auto-stopped")
                            .font(.harcLabel.weight(.semibold))
                        Text(autoStopSummary(reason: reason, at: at))
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                HStack(spacing: HarcSpacing.sm) {
                    Button("Open", action: bridge.onOpenAutoStop)
                        .buttonStyle(.bordered)
                    Button("Dismiss", action: bridge.onDismissAutoStop)
                        .buttonStyle(.bordered)
                    Button("Resume", action: bridge.onStartRecording)
                        .disabled(blocked || recordingState.isActiveOrPreparing || dictationActive)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var compactLastCapture: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            if trayState.isVisible, let outcome = trayState.lastOutcome {
                stopOutcomeView(outcome)
            }
            Text(trayState.lastTitle ?? "Last recording")
                .font(.harcLabel)
                .lineLimit(1)
            HStack(spacing: HarcSpacing.sm) {
                if canOpenLastRecording { Button("Open", action: onOpenLastRecording) }
                Button("Copy", action: onCopy).disabled((trayState.lastTranscript ?? "").isEmpty)
                if let frontmostAppName {
                    Button("Paste in \(frontmostAppName)", action: onPasteIntoFrontmost)
                        .lineLimit(1)
                        .disabled(frontmostPasteDenied || (trayState.lastTranscript ?? "").isEmpty)
                        .help(pasteHelpText(for: frontmostAppName))
                }
            }
            .controlSize(.small)
            if let pasteStatusMessage {
                pasteStatus(pasteStatusMessage)
            } else if frontmostPasteDenied, let frontmostAppName {
                pasteStatus("Paste blocked for \(frontmostAppName). Use Copy instead.")
            }
        }
        .help("Last capture actions remain available after the expanded tray collapses.")
    }

    private func pasteStatus(_ text: String) -> some View {
        Text(text)
            .font(.harcCaption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func stopOutcomeView(_ outcome: StopOutcome) -> some View {
        HStack(alignment: .top, spacing: HarcSpacing.sm) {
            Image(systemName: stopOutcomeIcon(outcome.kind))
                .foregroundStyle(stopOutcomeColor(outcome.kind))
            VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                Text(outcome.title)
                    .font(.harcLabel.weight(.semibold))
                Text(outcome.detail)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func stopOutcomeIcon(_ kind: StopOutcome.Kind) -> String {
        switch kind {
        case .savedSafely: return "checkmark.circle.fill"
        case .transcriptPending, .summaryQueued, .speakerIDPending: return "clock.badge.checkmark"
        case .savedWithWarnings: return "exclamationmark.triangle.fill"
        case .recoveryNeeded: return "externaldrive.badge.exclamationmark"
        }
    }

    private func stopOutcomeColor(_ kind: StopOutcome.Kind) -> Color {
        switch kind {
        case .savedSafely: return .harc(.ready)
        case .transcriptPending, .summaryQueued, .speakerIDPending: return .accentColor
        case .savedWithWarnings, .recoveryNeeded: return .harc(.attention)
        }
    }

    private var hasLastCapture: Bool {
        trayState.lastOutcome != nil || trayState.lastTranscript?.isEmpty == false
    }

    private var canOpenLastRecording: Bool {
        trayState.lastRecordingID != nil || trayState.lastWavPath != nil
    }

    private var showsAutoStopSurface: Bool {
        switch autoStopPhase {
        case .warning, .stoppedBanner:
            return true
        case .idle, .watching:
            return false
        }
    }

    private func pasteHelpText(for appName: String) -> String {
        frontmostPasteDenied
            ? "Paste is blocked for \(appName). Use Copy instead."
            : "Paste into \(appName)"
    }

    private func autoStopSummary(reason: AutoStopController.StopReason, at: Date) -> String {
        let duration = autoStopLastDurationText.map { "\($0) · " } ?? ""
        let recency = RelativeTimeFormatter.format(at)
        switch reason {
        case .silence:
            return "\(duration)Stopped \(recency) after \(autoStopThresholdMinutes) min of silence."
        case .hardCap:
            return "\(duration)Stopped \(recency) at the hard duration cap."
        case .captureStalled:
            return "\(duration)Stopped \(recency) because the audio input stopped responding."
        }
    }

    // MARK: - Elapsed timer

    private func startTicker() {
        guard recordingState.isRecording, !recordingState.isStopping else { return }
        updateElapsed()
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in updateElapsed() }
        }
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func updateElapsed() {
        elapsedText = recordingState.elapsedText()
    }
}

private enum ReadinessStatus {
    case ready
    case warning
    case muted

    var color: Color {
        switch self {
        case .ready: return Color.harc(.ready)
        case .warning: return Color.harc(.attention)
        case .muted: return Color.secondary
        }
    }

    var textStyle: HierarchicalShapeStyle {
        switch self {
        case .ready, .warning: return .primary
        case .muted: return .secondary
        }
    }
}
