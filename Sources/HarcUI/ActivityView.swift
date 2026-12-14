import SwiftUI
import KeyboardShortcuts

public extension NSNotification.Name {
    /// Posted by AppDelegate when the menu-bar panel's status row asks for
    /// the full Activity surface. `HarcWindowRootView` observes it.
    static let harcLibraryShowActivity = NSNotification.Name("HarcLibraryShowActivity")
}

/// The one place system state is told in full.
///
/// Readiness used to be narrated four times — a collapsed summary row, an
/// expandable nine-row list in the menu-bar panel, the Settings panes, and a
/// recovery card — with suppression logic (`pendingRecoveryCount: 0`) whose
/// nine-line comment existed to stop the panel saying the same thing twice.
/// That comment was the bug report. The panel now shows one status row;
/// tapping it lands here, where readiness, recovery, and running jobs each
/// have a single renderer.
public struct ActivityView: View {
    @ObservedObject var bridge: HarcAppBridge
    @ObservedObject var importState: MediaImportState
    let onDismiss: () -> Void
    let onCancelImport: (() -> Void)?
    let onImportFiles: (([URL]) -> Void)?
    @State private var hidingRecovery: RecoveryInboxRowState?

    @EnvironmentObject private var postProcessing: RecordingPostProcessingState

    public init(
        bridge: HarcAppBridge,
        importState: MediaImportState,
        onCancelImport: (() -> Void)? = nil,
        onImportFiles: (([URL]) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.bridge = bridge
        self.importState = importState
        self.onDismiss = onDismiss
        self.onImportFiles = onImportFiles
        self.onCancelImport = onCancelImport
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Activity")
                    .font(.harcTitle.weight(.semibold))
                Spacer()
                Button("Done") { onDismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: HarcSpacing.lg) {
                        if let recovery = bridge.stopRecovery {
                            stopRecoverySection(recovery)
                        }
                        if !RecoveryInboxModel.rows(for: bridge.recoveryArtifacts).isEmpty {
                            recoverySection.id("recovery")
                        }
                        jobsSection
                        if !importState.outcomes.isEmpty { importResults }
                        if let warning = bridge.captureIntegrityWarning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.harcBody)
                                .foregroundStyle(Color.harc(.attention))
                                .accessibilityIdentifier("harc.capture.integrityWarning")
                        }
                        if let clientState = bridge.clientRecoverSyncState {
                            clientRecoverSyncSection(clientState)
                        }
                        LocalStackHealthView(
                            items: LocalStackHealthModel.items(for: bridge.localStackHealthInput()),
                            compact: false,
                            onFix: { item in
                                if item.id == .recovery {
                                    proxy.scrollTo("recovery", anchor: .top)
                                } else {
                                    fix(item)
                                }
                            }
                        )
                        if bridge.clientRecoverSyncState != nil {
                            DisclosureGroup("Diagnostics") {
                                ClientDeveloperLogView(entries: bridge.clientDiagnosticLogEntries,
                                                       onClear: bridge.onClearClientDiagnosticLog)
                            }
                        }
                    }
                    .padding()
                }
            }
        }
        .alert("Hide this recovery?", isPresented: Binding(
            get: { hidingRecovery != nil },
            set: { if !$0 { hidingRecovery = nil } }
        ), presenting: hidingRecovery) { item in
            Button("Hide from Recovery", role: .destructive) {
                bridge.onDiscardRecoveryArtifact(item.id)
            }
            Button("Cancel", role: .cancel) { }
        } message: { item in
            Text("Harc will stop offering to recover “\(item.title)”. The source file stays on disk. Reveal the file first if you want to keep a copy.")
        }
        .frame(width: 480, height: 520)
    }

    // MARK: Client archive recovery

    private func clientRecoverSyncSection(
        _ state: ClientRecoverSyncState
    ) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Label("Client Recover & Sync", systemImage: "arrow.triangle.2.circlepath")
                    .font(.harcCaption.weight(.semibold))
                switch state {
                case .ready:
                    Text("Restore recordings to this Mac’s Library, transcribe them here and retry delivery to your Host.")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                case .running:
                    HStack(spacing: HarcSpacing.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking recordings on this Mac…")
                            .font(.harcCaption)
                    }
                case .completed(let report):
                    Text("Last archive check: \(report.completedAt.formatted(date: .omitted, time: .standard))")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Label(
                        report.headline,
                        systemImage: report.issues.isEmpty && report.securityBlocked == 0
                            ? "checkmark.circle.fill"
                            : "exclamationmark.triangle.fill"
                    )
                    .font(.harcCaption.weight(.semibold))
                    .foregroundStyle(
                        report.issues.isEmpty && report.securityBlocked == 0
                            ? Color.harc(.ready)
                            : Color.harc(.attention)
                    )
                    Text(report.detail)
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(report.issues) { issue in
                        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                            Text("Recording \(issue.recording)")
                                .font(.harcCaption.weight(.semibold))
                            Text(issue.message)
                                .font(.harcCaption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if report.retryRequested > 0 {
                        Text("The archive check has finished. Host delivery continues separately; its current status is shown below.")
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let transfer = bridge.clientTransferStatusText {
                        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                            Text("Host delivery")
                                .font(.harcCaption.weight(.semibold))
                            Text(transfer)
                                .font(.harcCaption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                case .failed(let message):
                    Label("Recover & Sync could not finish", systemImage: "exclamationmark.triangle.fill")
                        .font(.harcCaption.weight(.semibold))
                        .foregroundStyle(Color.harc(.attention))
                    Text(message)
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Button(state.isRunning ? "Recovering…" : "Recover & Sync") {
                    bridge.onRecoverAndSyncClient()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(state.isRunning)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Jobs

    @ViewBuilder
    private var jobsSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Label("Now", systemImage: "clock")
                    .font(.harcCaption.weight(.semibold))
                if let job = currentJobText {
                    HStack(spacing: HarcSpacing.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text(job)
                            .font(.harcCaption)
                        if importState.isActive, let onCancelImport {
                            Button("Cancel batch", role: .cancel, action: onCancelImport)
                                .controlSize(.small)
                        }
                    }
                } else {
                    Text("No local processing running")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var importResults: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack {
                    Text("Import results").font(.harcLabel)
                    Spacer()
                    Button("Clear results") { importState.dismissOutcomes() }
                        .controlSize(.small)
                }
                ForEach(importState.outcomes) { result in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(result.filename).font(.harcLabel)
                            Text(result.detail).font(.harcCaption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let url = result.retrySource, let onImportFiles {
                            Button("Retry") {
                                importState.clearOutcome(id: result.id)
                                onImportFiles([url])
                            }
                            .disabled(importState.isActive)
                        }
                    }
                }
            }
        }
    }

    private var currentJobText: String? {
        if let job = importState.current {
            let phase = job.phaseText.isEmpty ? "Importing" : job.phaseText
            return "\(phase) — \(job.filename)"
        }
        if importState.isActive {
            return "Importing…"
        }
        if case .identifying = postProcessing.current?.phase {
            return "Identifying speakers…"
        }
        return nil
    }

    // MARK: Recovery — the single renderer for interrupted artifacts.

    private var recoverySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.md) {
                Label("Recovery", systemImage: "arrow.counterclockwise.circle")
                    .font(.harcCaption.weight(.semibold))
                ForEach(RecoveryInboxModel.rows(for: bridge.recoveryArtifacts)) { row in
                    VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                        HStack(spacing: HarcSpacing.sm) {
                            Text(row.title)
                                .font(.harcCaption.weight(.semibold))
                            Spacer()
                            Text(row.statusText)
                                .font(.harcCaption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text(row.sourcePath)
                            .font(.harcCaption.monospaced())
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !row.detail.isEmpty, row.detail != row.title {
                            Text(row.detail)
                                .font(.harcCaption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: HarcSpacing.sm) {
                            Button("Recover") { bridge.onRecoverRecoveryArtifact(row.id) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(!row.canRecover)
                            Button("Reveal") { bridge.onRevealRecoveryArtifact(row.id) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!row.canReveal)
                            Button("Hide…") { hidingRecovery = row }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!row.canDiscard)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A stop that failed mid-finalize — the most urgent thing this surface
    /// can show, since a recording is sitting in cache waiting to be saved.
    private func stopRecoverySection(_ recovery: StopRecoveryInfo) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Label(recovery.title, systemImage: "exclamationmark.triangle.fill")
                    .font(.harcCaption.weight(.semibold))
                    .foregroundStyle(Color.harc(.attention))
                Text(recovery.message)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: HarcSpacing.sm) {
                    Button(recovery.isRecovering ? "Retrying…" : "Retry") { bridge.onRetryStopRecovery() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(recovery.isRecovering)
                    Button("Reveal") { bridge.onRevealStopRecovery() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Dismiss") { bridge.onDismissStopRecovery() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Fix routing — the same remedies the panel used to own.

    private func fix(_ item: LocalStackHealthItem) {
        switch item.id {
        case .capture where bridge.captureInputState.permissionGranted:
            bridge.onOpenSettingsPane(.recording)
        case .capture:
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .systemAudio:
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .accessibility, .dictation:
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .notifications:
            openSystemSettings("x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        case .destination:
            bridge.onOpenSettingsPane(.recording)
        case .stt, .speakerID:
            bridge.onOpenSettingsPane(.transcription)
        case .summarizer:
            bridge.onOpenSettingsPane(.ai)
        case .recovery:
            break // Handled by the recovery scroll target above.
        }
    }

    private func openSystemSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }
}

extension HarcAppBridge {
    /// The full readiness input, assembled once — the Activity view and the
    /// panel's status row both derive from this, so recovery is counted
    /// honestly everywhere and no renderer needs to zero a field to avoid
    /// contradicting another.
    func localStackHealthInput() -> LocalStackHealthInput {
        LocalStackHealthInput(
            destinationReady: destinationReady,
            destinationText: destinationReady
                ? "Saving to \(destinationPath.isEmpty ? "Harc" : (destinationPath as NSString).abbreviatingWithTildeInPath)"
                : "Destination missing",
            captureReady: captureInputState.canCapture,
            captureText: activeMicrophoneName ?? captureReadinessText,
            systemAudioEnabled: captureInputState.systemAudioEnabled,
            dictationInsertsAtCursor: dictationInsertsAtCursor,
            autoPasteEnabled: autoPasteEnabled,
            systemAudioReady: !captureInputState.systemAudioUnavailable,
            systemAudioText: captureInputState.systemAudioText,
            sttReady: sttReady,
            sttText: sttReadinessText,
            summarizerReady: summarizerReady,
            summarizerInstalled: summarizerInstalled,
            summarizerText: summarizerReadinessText,
            speakerIDReady: speakerIDReady,
            speakerIDText: speakerIDReadinessText,
            notificationsReady: notificationsReady,
            notificationsText: notificationsReadinessText,
            accessibilityReady: accessibilityReady,
            accessibilityText: accessibilityReadinessText,
            dictationHotkeySet: KeyboardShortcuts.getShortcut(for: .pushToTalkDictation) != nil,
            pendingRecoveryCount: RecoveryInboxModel.unresolvedCount(in: recoveryArtifacts)
        )
    }
}
