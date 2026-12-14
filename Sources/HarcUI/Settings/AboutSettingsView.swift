import SwiftUI
import AppKit

public struct AboutSettingsView: View {
    @EnvironmentObject private var prefs: HarcPreferences
    @EnvironmentObject private var bridge: HarcAppBridge

    /// Permission repair lives here rather than in Recording: it's a recovery
    /// tool for a broken install, not something to walk past every time you
    /// adjust a hotkey.
    public init() {}

    public var body: some View {
        Section {
            heroRow
            updatesBlock
            privacyBlock
            footerRow
        } header: {
            Text("About")
        }

        StorageSettingsSection()

        troubleshootingSection
        Section {
            DisclosureGroup("Technical details") { architectureBlock }
        }
    }

    // MARK: - Troubleshooting

    private var troubleshootingSection: some View {
        Section {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Toggle("Save local hang reports", isOn: $prefs.localHangDiagnosticsEnabled)
                    .settingsAnchor(.hangs)
                Text("If Harc stops responding, save a short stack sample on this Mac. Reports may contain local file paths and system details. They are never uploaded or synced.")
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Hang Reports") { bridge.onRevealHangReports() }
                    .controlSize(.small)
            }
            .padding(.vertical, HarcSpacing.xs)

            HStack(alignment: .top, spacing: HarcSpacing.md) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    Text("Permissions")
                        .settingsAnchor(.permissions)
                        .font(.harcBody)
                    Text("Use this when macOS shows Harc enabled but recording, dictation, or pasting still says permission is missing — most often after reinstalling or updating, when the grants get attached to the old copy of the app.")
                        .font(.harcLabel)
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(RecordingPermissionService.allCases, id: \.rawValue) { service in
                        HStack(spacing: HarcSpacing.sm) {
                            Image(systemName: service.isGranted ? "checkmark.circle.fill" : "xmark.circle")
                                .foregroundStyle(service.isGranted ? Color.harc(.ready) : Color.secondary)
                            Text(service.displayName)
                                .font(.harcCaption)
                            Spacer()
                            if !service.isGranted {
                                Button("Open Settings") {
                                    RecordingPermissionRepair.openSettings(for: service)
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    RestartControls(bridge: bridge, resetPermissions: true)
                }
            }
            .padding(.vertical, HarcSpacing.xs)
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text("Reset clears Harc's Microphone, Screen & System Audio, and Accessibility grants, then restarts Harc automatically and walks you through granting them again. Restarting is required — macOS keeps the old answer until the app relaunches.")
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
        }
    }

    // MARK: - Sub-views

    private var heroRow: some View {
        HStack(spacing: HarcSpacing.md) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(HarcBrand.gradient)
                .frame(width: 44, height: 44)
                .overlay(
                    Image(systemName: "waveform")
                        .font(.harcTitle.weight(.semibold))
                        .foregroundStyle(.white)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text("Harc")
                    .font(.harcTitle)
                    .fontWeight(.semibold)
                Text("Local-first speech-to-text for meetings.")
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
                Text(versionLine)
                    .font(.harcMono)
                    .foregroundStyle(Color.secondary)
                // Read from the bundle rather than hard-coded, for the same
                // reason the version is: a second copy of a fact drifts.
                Text(copyrightLine)
                    .font(.harcCaption)
                    .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private var updatesBlock: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            Text("Updates")
                .font(.harcTitle)
            Toggle("Check for updates automatically", isOn: $prefs.updateChecksEnabled)
                .settingsAnchor(.updates)
            Text("Review updates before installing them.")
                .font(.harcCaption)
                .foregroundStyle(Color.secondary)
            HStack(spacing: HarcSpacing.md) {
                Button("Check for Updates") {
                    bridge.onCheckForUpdates?()
                }
                .disabled(bridge.onCheckForUpdates == nil)
                if let update = bridge.availableUpdate {
                    HStack(spacing: HarcSpacing.xs) {
                        Text("Harc \(update.version) available —")
                            .font(.harcLabel)
                        if bridge.onInstallUpdate != nil {
                            Button("Review update…") { bridge.onInstallUpdate?() }
                                .buttonStyle(.link)
                                .font(.harcLabel)
                        } else {
                            Link("View release", destination: update.url)
                                .font(.harcLabel)
                        }
                    }
                }
            }
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private var architectureBlock: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            Text("Architecture")
                .font(.harcTitle)
            bullet("Apple Silicon native with on-device inference.")
            bullet("Speech-to-text defaults to Apple SpeechTranscriber in a separate daemon. Legacy Parakeet engines remain explicit development options, not automatic fallbacks.")
            bullet("Harc writes microphone and optional system audio to a WAV file. Check Activity for interrupted recordings.")
            bullet("Speech processing can continue after you stop. Timing varies with your Mac and the length of the recording.")
            bullet("Diarization and speaker re-identification group the transcript by voice and remember speakers across meetings.")
            bullet("Optional summaries use your selected on-device model. The Library is stored in SQLite on this Mac.")
            // Moved here from the Library footer: static for the lifetime of
            // an install, so it reads as reference, not status.
            bullet("Runs on \(HardwareInfo.appleSiliconDisplayName). Apple manages speech assets and may download or update them; transcription runs on-device.")
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private var privacyBlock: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(Color.harc(.ready))
                Text("Local-first")
                    .font(.harcTitle)
            }
            Text("No cloud STT, external telemetry, or account. In Standalone mode, recordings and derived content stay on this Mac. If you explicitly adopt a Host, Harc can synchronize authorized encrypted content to that computer; optional Harc Remote relays only the already-encrypted connection.")
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private var footerRow: some View {
        HStack {
            Text("Made for macOS 26.")
                .font(.harcCaption)
                .foregroundStyle(Color.secondary)
            Spacer()
            Link("github.com/jkrack/Harc", destination: URL(string: "https://github.com/jkrack/Harc")!)
                .font(.harcCaption)
        }
        .padding(.top, HarcSpacing.xs)
    }

    // MARK: - Helpers

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.sm) {
            Text("•")
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
            Text(text)
                .font(.harcLabel)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var copyrightLine: String {
        Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String
            ?? "Copyright © 2026 CloudArchitech LLC"
    }

    private var versionLine: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "Version \(short) (\(build))"
    }
}


/// Both restart paths recheck after modal confirmation. A shortcut can start
/// capture while the panel is up, even when the original button was enabled.
struct RestartControls: View {
    @ObservedObject var bridge: HarcAppBridge
    @ObservedObject private var recording: RecordingState
    let resetPermissions: Bool
    @State private var error: String?

    init(bridge: HarcAppBridge, resetPermissions: Bool = false) {
        self.bridge = bridge
        self.recording = bridge.recordingState
        self.resetPermissions = resetPermissions
    }

    static func mayRestart(_ bridge: HarcAppBridge) -> Bool {
        !bridge.recordingState.isActiveOrPreparing && !bridge.recordingState.isStopping
            && !bridge.recordingStopInFlight && bridge.discardCountdown == nil
            && !bridge.hostReceiptRepairInProgress && !bridge.hostLibraryMigrationInProgress
            && bridge.canRestartSafely()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            Button(resetPermissions ? "Reset All Permissions…" : "Restart Harc…") {
                restart()
            }
            .controlSize(.small)
            .disabled(recording.isActiveOrPreparing || recording.isStopping || bridge.recordingStopInFlight)
            if recording.isActiveOrPreparing || recording.isStopping || bridge.recordingStopInFlight {
                Text("Finish recording and saving before restarting.").font(.harcCaption)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.harcCaption)
                    .foregroundStyle(Color.harc(.attention))
            }
        }
    }

    private func restart() {
        error = nil
        guard checkIdle() else { return }
        let alert = NSAlert()
        alert.messageText = resetPermissions ? "Reset all Harc permissions?" : "Restart Harc now?"
        alert.informativeText = resetPermissions
            ? "This clears Harc’s microphone, screen and system audio, and Accessibility permissions. Harc will restart and reopen setup. Recordings and transcripts stay in place."
            : "Harc will quit and reopen with your new settings. Save open edits first."
        alert.addButton(withTitle: resetPermissions ? "Reset and Restart" : "Restart")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, checkIdle() else { return }

        if resetPermissions {
            guard let plan = RecordingPermissionRepairPlan.current() else {
                error = RecordingPermissionRepair.Error.missingBundleID.localizedDescription
                return
            }
            do {
                try RecordingPermissionRepair.reset(plan: plan)
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        guard RecordingPermissionRepair.scheduleRelaunch() else {
            error = (resetPermissions ? "Permissions were reset. " : "")
                + "Harc couldn’t schedule a restart. Quit and reopen Harc to finish."
            return
        }
        NSApp.terminate(nil)
    }

    private func checkIdle() -> Bool {
        guard Self.mayRestart(bridge) else {
            error = "Harc is busy. Finish recording, saving or repairing and try again."
            return false
        }
        return true
    }
}
