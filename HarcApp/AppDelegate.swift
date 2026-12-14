import AppKit
#if DEBUG
import GRDB
#endif
import CryptoKit
import HarcDomain
import HarcIdentity
import ApplicationServices
import AVFoundation
import Combine
import Sparkle
import SwiftUI
import UserNotifications
import HarcAudio
import HarcClient
import HarcClientTransport
import HarcCore
import HarcExport
import HarcHost
import HarcHostTransport
import HarcMeetingDetect
import HarcModels
import HarcProtocol
import HarcRemoteTransport
import HarcStore
import HarcUI
import HarcSummarize
import HarcVoiceprint
import IOKit.ps
import KeyboardShortcuts

/// Thrown by stopRecording's timeout race when session.stop() exceeds the cap.
/// First-resume-wins gate for racing unstructured tasks onto one continuation.
private final class ResumeOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

/// Internal-invariant fallback: still let `RecordingSession.stop()` close a
/// durable master, then fail publication without consuming it. This path
/// should never be selected in production, but it must be recovery-safe if
/// session/committer bookkeeping is ever corrupted.
private struct MissingRecordingCommitter: RecordingCommitter {
    struct CommitterMissingError: LocalizedError, Sendable {
        var errorDescription: String? {
            "The recording publisher was not initialized. The cache master was preserved for Recovery."
        }
    }

    func commit(_ captured: CapturedRecording) async throws -> RecordingCommitOutcome {
        throw CommitterMissingError()
    }
}

/// Publishes Sparkle's discovered updates onto the bridge so HarcUI stays
/// Sparkle-free. Delegate callbacks arrive off the main actor — primitives
/// are extracted before hopping.
final class HarcUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    weak var bridge: HarcAppBridge?

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        let url = item.infoURL ?? URL(string: "https://github.com/jkrack/Harc/releases/latest")!
        let bridge = bridge
        Task { @MainActor in
            bridge?.availableUpdate = AvailableUpdate(version: version, url: url)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        let bridge = bridge
        Task { @MainActor in
            bridge?.availableUpdate = nil
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, MeetingDetector.Delegate, UNUserNotificationCenterDelegate, NSMenuItemValidation {
    private var session: RecordingSession?
    /// Frozen alongside `session` so changing the destination preference while
    /// a recording is live cannot publish that recording somewhere other than
    /// the destination that was validated when capture began.
    private var sessionCommitter: (any RecordingCommitter)?
    private let launcher = DaemonLauncher()
    let state = RecordingState()
    let prefs = HarcPreferences.shared
    private var hangMonitor: HarcHangMonitor?
    private var hangSleepObservers: [NSObjectProtocol] = []

    // MARK: - Menu bar bridge
    let bridge: HarcAppBridge
    private let trayState = PostStopTrayState()
    private var statusItem: NSStatusItem?
    private var statusPopover: NSPopover?

    // MARK: - Dictation
    let dictationState = DictationState()
    lazy var dictationModeStore = DictationModeStore(prefs: prefs)
    lazy var dictationHistoryStore = DictationHistoryStore(prefs: prefs)
    private var dictationController: DictationController?
    private lazy var quickThoughts = QuickThoughtStore(
        fileURL: uiTestDatabaseURL?.deletingLastPathComponent().appending(path: "quick-thoughts.json")
    )
    private var dictationHUD: DictationHUDPanel?
    private var recordingIsland: RecordingIslandPanel?
    private let recordingIslandModel = RecordingIslandModel()
    private var quickCapturePanel: QuickCapturePanel?
    private var islandObservers: [AnyCancellable] = []
    private let dictationHUDPresentation = DictationHUDPresentationModel()
    /// Set by the idle pill's ✕ — keeps the pill hidden until the next
    /// dictation runs (not persisted; a fresh launch shows the pill again).
    private var pillHiddenUntilNextDictation = false
    private var dictationEscMonitor: DictationEscMonitor?
    private var dictationHistoryWindow: DictationHistoryWindowController?
    private var dictationKeepWarm: DictationKeepWarmController?
    /// Polls the daemon for honest speech-model readiness (fast until ready,
    /// slow heartbeat after). Owns `bridge.sttReady`/`sttReadinessText`.
    private var sttReadinessTask: Task<Void, Never>?
    /// Set once the model has been observed loaded on this Mac — later
    /// daemon idle-exits then read as "starts on demand", not "missing".
    private static var sttModelVerifiedKey: String { "harc.sttModelVerified.\(HarcVersion.sttEngineVersion)" }
    private var hudDismissTask: Task<Void, Never>?
    private var lastDictationPhase: DictationState.Phase = .idle
    /// Mode ids that already have per-mode hotkey handlers registered.
    /// KeyboardShortcuts has no per-name handler removal, so handlers are
    /// registered once per id and no-op when the mode no longer exists.
    private var registeredModeHotkeyIDs: Set<String> = []

    // MARK: - Media import
    let importState = MediaImportState()
    /// Serializes imports — one file converts/transcribes at a time so the
    /// daemon isn't juggling parallel chunk streams. Files picked/dropped
    /// while a batch runs are appended here and drained by the same task.
    private var importTask: Task<Void, Never>?
    private var pendingImports: [URL] = []

    override init() {
        bridge = HarcAppBridge(
            recordingState: state,
            trayState: trayState
        )
        super.init()
        bridge.onStartRecording = { [weak self] in
            Task { @MainActor [weak self] in
                // Recheck when the dispatched task actually executes, rather
                // than sending a delayed request through the toggle action.
                guard let self, !self.state.isActiveOrPreparing,
                      !self.bridge.recordingStopInFlight else { return }
                self.lastStartAttemptAt = Date()
                await self.startRecording()
            }
        }
        bridge.onStopRecording = { [weak self] in
            guard let self,
                  self.state.isActiveOrPreparing,
                  !self.bridge.recordingStopInFlight else {
                return
            }
            // Publish the saving state in the button's own event turn. If the
            // flag is first set inside the Task below, a busy main actor can
            // leave the live controls on screen after the click appears to do
            // nothing.
            self.state.markStopRequested()
            self.bridge.beginRecordingStop()
            if self.state.isPreparing && !self.state.isRecording {
                self.stopRequestedDuringStart = true
                return
            }
            Task { [weak self] in
                await self?.stopRecording(
                    autoStopReason: nil,
                    feedbackAlreadyStarted: true
                )
            }
        }
        bridge.onSelectMicrophone = { [weak self] uid in
            self?.selectMicrophone(uid: uid)
        }
        bridge.onStopAndChooseMicrophone = { [weak self] in
            Task { await self?.stopAndChooseMicrophone() }
        }
        bridge.onDiscardRecording = { [weak self] in
            Task { await self?.discardRecording() }
        }
        bridge.onUndoDiscard = { [weak self] in
            self?.undoDiscard()
        }
        bridge.onOpenWindow = { [weak self] in
            self?.openLibrary()
        }
        bridge.onCopyLastTranscript = { [weak self] in
            self?.copyLastTranscriptToPasteboard()
        }
        bridge.onPasteIntoFrontmost = { [weak self] in
            self?.pasteLastTranscriptIntoFrontmost()
        }
        bridge.onOpenLastRecording = { [weak self] in
            Task { await self?.openLastRecordingFromTray() }
        }
        bridge.onClearPreRoll = { [weak self] in
            self?.clearPreRollBuffer()
        }
        bridge.onKeepRecording = { [weak self] in
            self?.autoStop.keepRecording()
        }
        bridge.onStopNow = { [weak self] in
            self?.autoStop.stopNow()
        }
        bridge.onOpenSettings = { [weak self] in
            self?.openSettings()
        }
        bridge.canRestartSafely = { [weak self] in
            guard let self else { return false }
            return !self.isCacheRecoveryProtected && !self.bridge.recordingStopInFlight
                && !self.dictationState.isActive && !self.importState.isActive && self.bridge.discardCountdown == nil
        }
        bridge.onOpenSettingsPane = { [weak self] pane in
            self?.bridge.requestedSettingsPane = pane
            self?.openSettings()
        }
        bridge.onManageHostDevices = { [weak self] in self?.presentHostDevices(managing: true) }
        bridge.onFixCapture = { [weak self] in
            guard let self else { return }
            if !self.bridge.captureInputState.permissionGranted {
                RecordingPermissionRepair.openSettings(for: .microphone)
            } else {
                self.bridge.onOpenSettingsPane(.recording)
            }
        }
        bridge.onDismissAutoStop = { [weak self] in
            self?.autoStop.resetPostStop()
            AutoStopNotification.withdraw()
        }
        bridge.onOpenAutoStop = { [weak self] in
            guard let self else { return }
            self.bridge.onDismissAutoStop()
            self.openSavedRecording(self.autoStoppedRecordingID)
        }
        bridge.onOpenHostPairing = { [weak self] in
            self?.openRolePairing(nil)
        }
        bridge.inspectHostReceiptBinding = { [weak self] id in
            guard let self, let runtime = self.hostRuntime,
                  self.bridge.hostRuntimeReady,
                  !self.bridge.hostReceiptRepairInProgress,
                  !self.bridge.hostLibraryMigrationInProgress else {
                throw HarcHostError.processingSchedulerUnavailable
            }
            let report = try await runtime.inspectReceiptBinding(
                canonicalRecordingID: CanonicalRecordingID(id)
            )
            return HarcHostReceiptInspectionPresentation.message(report)
        }
        bridge.inspectHostPublicationBinding = { [weak self] id in
            guard let self, let runtime = self.hostRuntime,
                  self.bridge.hostRuntimeReady,
                  !self.bridge.hostReceiptRepairInProgress,
                  !self.bridge.hostLibraryMigrationInProgress else {
                throw HarcHostError.processingSchedulerUnavailable
            }
            return HarcHostReceiptInspectionPresentation.message(
                try await runtime.inspectPublicationBinding(uploadID: UploadID(id)))
        }
        bridge.onRepairHostReceipts = { [weak self] in
            guard let self, let runtime = self.hostRuntime,
                  !self.bridge.hostReceiptRepairInProgress,
                  !self.bridge.hostReceiptInspectionInProgress else { return }
            self.bridge.hostReceiptRepairInProgress = true
            self.bridge.hostReceiptRepairStatus = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.bridge.hostReceiptRepairInProgress = false }
                do {
                    let result = try await runtime.repairReceiptBindings { [weak self] checked, total in
                        await MainActor.run {
                            self?.bridge.hostReceiptRepairStatus = "Checking recording \(min(checked + 1, total)) of \(total). One owner approval will cover all verified bindings that need repair."
                        }
                    }
                    self.bridge.hostReceiptRepairStatus = "Checked \(result.checked) recording(s); repaired \(result.repaired); \(result.failed) still need attention. "
                        + (result.repaired == 0 ? "No receipt bindings were changed. " : "Clients will retry automatically. ")
                        + (result.failed > 0 ? "If the library was moved or copied, use Verify Moved Library. Files that fail verification remain protected." : "")
                } catch HarcHostError.localOSAuthenticationRequired {
                    self.bridge.hostReceiptRepairStatus = "Repair requires approval from this Mac's owner. Recording copies remain protected."
                } catch {
                    self.bridge.hostReceiptRepairStatus = "Receipt verification could not finish. Recording copies remain protected."
                }
            }
        }
        bridge.onMigrateHostLibraryBindings = { [weak self] in
            guard let self, let runtime = self.hostRuntime,
                  !self.bridge.hostLibraryMigrationInProgress,
                  !self.bridge.hostReceiptInspectionInProgress else { return }
            self.bridge.hostLibraryMigrationInProgress = true
            self.bridge.hostLibraryMigrationStatus = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.bridge.hostLibraryMigrationInProgress = false }
                do {
                    let result = try await runtime.migrateCanonicalLibraryBindings()
                    self.bridge.hostLibraryMigrationStatus =
                        "Checked \(result.checkedArtifactCount) recording(s); verified \(result.eligibleArtifactCount) moved binding(s); rebound \(result.reboundArtifactCount); recovered \(result.recoveredReceiptCount) pending receipt(s); \(result.failedUploadIDs.count) still need attention."
                } catch HarcHostError.localOSAuthenticationRequired {
                    self.bridge.hostLibraryMigrationStatus =
                        "Moved-library recovery requires approval from this Mac's owner. No binding was changed."
                } catch {
                    self.bridge.hostLibraryMigrationStatus =
                        "Moved-library verification could not finish. No unverified recording was rebound."
                }
            }
        }
        bridge.onRetryClientHostConnection = { [weak self] in
            self?.desktopClientRuntime?.handleConnectivityRestored()
        }
        bridge.onRecoverAndSyncClient = { [weak self] in
            self?.recoverAndSyncClient(nil)
        }
        bridge.onClearClientDiagnosticLog = { [weak self] in
            self?.desktopClientRuntime?.diagnosticLog.clear()
        }
        bridge.onOpenActivity = { [weak self] in
            self?.statusPopover?.performClose(nil)
            self?.openLibrary()
            NotificationCenter.default.post(name: .harcLibraryShowActivity, object: nil)
        }
        bridge.onAuthorizeRemoteRelay = { [weak self] in
            self?.authorizeRemoteRelayIdentity()
        }
        bridge.onRevealStopRecovery = {
            NSWorkspace.shared.activateFileViewerSelecting([RecordingDestination.cacheDirectory()])
        }
        bridge.onRetryStopRecovery = { [weak self] in
            Task { await self?.retryStopRecovery() }
        }
        bridge.onDismissStopRecovery = { [weak self] in
            self?.clearStopRecovery()
        }
        bridge.onRecoverRecoveryArtifact = { [weak self] id in
            Task { await self?.recoverRecoveryArtifact(id: id) }
        }
        bridge.onRevealRecoveryArtifact = { [weak self] id in
            self?.revealRecoveryArtifact(id: id)
        }
        bridge.onDiscardRecoveryArtifact = { [weak self] id in
            Task { await self?.discardRecoveryArtifact(id: id) }
        }
    }

    private func applyAppearance(_ pref: HarcPreferences.Appearance) {
        // Keep visual qualification isolated from the user's saved preference.
        if isUITesting {
            switch ProcessInfo.processInfo.environment["HARC_UI_TEST_APPEARANCE"] {
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua); return
            case "light": NSApp.appearance = NSAppearance(named: .aqua); return
            default: break
            }
        }
        switch pref {
        case .system: NSApp.appearance = nil
        case .light:  NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:   NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func copyLastTranscriptToPasteboard() {
        guard let text = trayState.lastTranscript, !text.isEmpty else { return }
        FrontmostAppPaster.copyOnly(text)
    }

    private func pasteLastTranscriptIntoFrontmost() {
        guard let text = trayState.lastTranscript, !text.isEmpty else { return }
        pastePromptString(text, shiftHeld: false)
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let popover = NSPopover()
        popover.behavior = .transient
        let hosting = PanelHostingController(
            rootView: StatusPopoverRoot(
                bridge: bridge,
                dictationState: dictationState,
                dictationModeStore: dictationModeStore,
                dictationHistoryStore: dictationHistoryStore,
                onStopDictation: { [weak self] in
                    self?.dictationController?.requestStop()
                },
                onCancelDictation: { [weak self] in
                    self?.dictationController?.requestCancellation()
                },
                onOpenDictationHistory: { [weak self] in
                    self?.statusPopover?.performClose(nil)
                    self?.openDictationHistoryWindow()
                }
            )
                .environmentObject(prefs)
        )
        // Let the SwiftUI content drive the popover's height. The size used to
        // be pinned at 320×260, which silently overrode the panel's own
        // `.frame(maxHeight: 480)`: rows were sliced in half at the bottom
        // edge with no scroll indicator, so a scrollable panel looked like a
        // broken one, and everything past the readiness list — including the
        // retroactive-record row — sat below the fold.
        hosting.sizingOptions = [.preferredContentSize]
        hosting.onCancel = { [weak self] in self?.statusPopover?.performClose(nil) }
        popover.contentViewController = hosting
        statusPopover = popover
        updateStatusIcon()
    }

    @objc private func handleStatusItemClick(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showQuickModeMenu()
            return
        }

        toggleStatusPopover(sender)
    }

    /// Right-click on the status item: quick mode switch + start dictation,
    /// without opening the full panel (mirrors SuperWhisper's mini-window
    /// context menu).
    private func showQuickModeMenu() {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        for mode in dictationModeStore.modes {
            let entry = NSMenuItem(
                title: mode.name,
                action: #selector(quickMenuSelectMode(_:)),
                keyEquivalent: ""
            )
            entry.target = self
            entry.representedObject = mode.id
            entry.state = mode.id == dictationModeStore.activeMode.id ? .on : .off
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let dictate = NSMenuItem(
            title: "Start Dictation",
            action: #selector(quickMenuStartDictation(_:)),
            keyEquivalent: ""
        )
        dictate.target = self
        menu.addItem(dictate)
        let history = NSMenuItem(
            title: "Dictation History…",
            action: #selector(quickMenuOpenHistory(_:)),
            keyEquivalent: ""
        )
        history.target = self
        menu.addItem(history)
        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(quickMenuOpenSettings(_:)),
            keyEquivalent: ""
        )
        settings.target = self
        menu.addItem(settings)
        if prefs.activeRuntimeRole == .host {
            let pair = NSMenuItem(
                title: "Pair a Device…",
                action: #selector(openRolePairing(_:)),
                keyEquivalent: ""
            )
            pair.target = self
            menu.addItem(pair)
        } else if prefs.activeRuntimeRole == .client {
            let status = NSMenuItem(
                title: desktopClientRuntime?.statusMessage
                    ?? bridge.runtimeStartupError
                    ?? "Starting Client storage…",
                action: nil,
                keyEquivalent: ""
            )
            status.isEnabled = false
            menu.addItem(status)
            let recover = NSMenuItem(
                title: bridge.clientRecoverSyncState?.isRunning == true
                    ? "Recovering & Syncing…"
                    : "Recover & Sync",
                action: #selector(recoverAndSyncClient(_:)),
                keyEquivalent: ""
            )
            recover.target = self
            recover.isEnabled = desktopClientRuntime != nil
                && bridge.clientRecoverSyncState?.isRunning != true
            menu.addItem(recover)
            let hostLibrary = NSMenuItem(
                title: "Host Library…",
                action: #selector(openDesktopHostLibrary(_:)),
                keyEquivalent: ""
            )
            hostLibrary.target = self
            menu.addItem(hostLibrary)
            let pair = NSMenuItem(
                title: "Pair with Host…",
                action: #selector(openRolePairing(_:)),
                keyEquivalent: ""
            )
            pair.target = self
            menu.addItem(pair)
        }

        // Assign-click-clear is the standard trick for a right-click-only
        // NSStatusItem menu alongside a left-click action.
        item.menu = menu
        item.button?.performClick(nil)
        DispatchQueue.main.async { [weak item] in item?.menu = nil }
    }

    @objc private func quickMenuSelectMode(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dictationModeStore.setActiveMode(id: id)
    }

    @objc private func quickMenuStartDictation(_ sender: NSMenuItem) {
        Task { await dictationController?.start() }
    }

    @objc private func quickMenuOpenHistory(_ sender: NSMenuItem) {
        openDictationHistoryWindow()
    }

    @objc private func quickMenuOpenSettings(_ sender: NSMenuItem) {
        bridge.onOpenSettings()
    }

    private func toggleStatusPopover(_ sender: Any?) {
        guard let button = statusItem?.button, let statusPopover else { return }
        if statusPopover.isShown {
            statusPopover.performClose(sender)
        } else {
            refreshMicrophoneDevices()
            statusPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            statusPopover.contentViewController?.view.window?.makeKey()
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let isRecording = bridge.iconState.isRecording
        let pasteFlash = bridge.iconState.pasteFlash
        button.image = menuBarHummingbirdImage()
        button.imagePosition = .imageOnly
        button.contentTintColor = statusIconTint(isRecording: isRecording, pasteFlash: pasteFlash)
        button.toolTip = statusIconToolTip(isRecording: isRecording)
    }

    private func statusIconToolTip(isRecording: Bool) -> String {
        switch dictationState.phase {
        case .listening: return "Harc is listening — dictation in progress."
        case .requestingMic, .loadingModel, .loadingTransformModel, .transcribing,
             .transforming, .inserting:
            return "Harc is processing your dictation."
        case .idle, .done, .error:
            return isRecording ? "Harc is recording. Click for controls." : "Harc. Click to record, right-click for modes."
        }
    }

    private func menuBarHummingbirdImage() -> NSImage {
        if let image = NSImage(named: "MenuBarIcon") {
            image.isTemplate = true
            return image
        }

        let fallback = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Harc") ?? NSImage()
        fallback.isTemplate = true
        return fallback
    }

    private func statusIconTint(isRecording: Bool, pasteFlash: PasteFlash?) -> NSColor? {
        if let pasteFlash {
            switch pasteFlash {
            case .success: return .systemGreen
            case .skipped: return .systemYellow
            case .failure: return .systemRed
            }
        }
        // Dictation mirrors SuperWhisper's menu-bar state colors: red while
        // listening, blue while processing, a green beat on success.
        switch dictationState.phase {
        case .listening: return .systemRed
        case .requestingMic, .loadingModel, .loadingTransformModel: return .systemYellow
        case .transcribing, .transforming, .inserting: return .systemBlue
        case .done(let outcome): return outcome.kind == .inserted ? .systemGreen : .systemYellow
        case .error: return .systemOrange
        case .idle: break
        }
        return isRecording ? .systemRed : nil
    }

    private var autoStoppedRecordingID: Int64?
    private let autoStop = AutoStopController()
    private var autoStopPhaseObserver: AnyCancellable?
    private var autoStopConfigObserver: AnyCancellable?
    private var stoppedFlashTask: Task<Void, Never>?
    private let modelManager = ModelManager()
    lazy var modelStore = ModelManagerStore(manager: modelManager)
    private var summarizerService: SummarizerService?
    private var summarizationQueue: SummarizationQueue?
    private var summarizationQueueStore: SummarizationQueueStore?
    /// Second queue instance for session (multi-recording) summaries. Shares
    /// the recording queue's `BackgroundWorkCoordinator`, so the one resident
    /// model never runs two jobs at once.
    private var sessionSummarizationQueue: SummarizationQueue?
    private var recoveryQueue: RecoveryQueue?
    private var memoryObservation: SummarizerService.MemoryPressureObservation?
    private let postProcessingState = RecordingPostProcessingState()
    /// Retained so runIdentifySpeakers can call diarize() outside of a recording session.
    private var sttClient: HarcSTTClient?
    /// Capture never waits for inference. This best-effort warmup normally
    /// finishes before the first long-form chunk becomes eligible.
    private let recordingWarmup = RecordingWarmupController()
    private var speakerReIDService: SpeakerReIDService?
    private var store: RecordingStore?
    /// Present only in Host role. It owns the canonical store above; no second
    /// RecordingStore is opened while this runtime is resident.
#if DEBUG
    // Synthetic UI qualification owns a fresh isolated database, not a resident
    // network Host. No keys, listeners or production authority are created.
    private var projectReviewUITestStore: RecordingStore?
    private var projectReviewUITestLease: HostWriterLease?
#endif
    private var hostRuntime: HarcResidentHostRuntimeV1?
    /// Non-fatal relay setup failures are kept separate from Host readiness:
    /// local capture, Library, LAN pairing, and upload recovery stay online.
    private var remoteRelayStartupIssue: String?
    private var remoteRelayStatusTask: Task<Void, Never>?
    /// Present only in Desktop Client role. The existing canonical store stays
    /// mounted separately as On This Mac; this runtime owns only ClientState.
    private var desktopClientRuntime: HarcDesktopClientRuntime?
    private var clientRecoverSyncTask: Task<Void, Never>?
    private var clientRecoverSyncRetryTask: Task<Void, Never>?
    private var clientRecoverSyncFailureCount = 0
    private var clientRecoverSyncRequestGate = HarcDesktopClientRecoveryRequestGate()
    private let localLibraryReprocessState = LocalLibraryReprocessState()
    private var localLibraryReprocessTask: Task<Void, Never>?
    private var hostProcessingWorker: HarcHostProcessingWorker?
    /// Same-UID, same-team, designated-requirement-validated local boundary
    /// used by the bundled MCP helper while this process owns the Host writer.
    private var hostMCPServer: HarcLocalMCPIPCServer?
    private var hostWakeToken: NSObjectProtocol?
    /// App termination is asynchronous in every role so the process-owned
    /// speech daemon receives a bounded shutdown request before Sparkle or the
    /// user replaces the application bundle.
    private var terminationInFlight = false
    /// Whole-library operations (re-transcribe, build search index). Created
    /// once the store exists; Settings observes it.
    private var maintenanceStore: LibraryMaintenanceStore?
    /// Always-on pre-roll ring, present only while the feature is enabled.
    private var preRollCapture: PreRollCapture?
    private var preRollTicker: Timer?
    private var microphoneDeviceObservers: [NSObjectProtocol] = []
    private var recordingsVM: RecordingsViewModel?
    private var harcWindow: HarcWindowController?
    private var settingsWindow: NSWindowController?
    private var hostPairingWindow: HostPairingWindowController?
    private var desktopClientPairingWindow:
        HarcDesktopClientPairingWindowController?
    /// A document/open-URL event may arrive before ClientState finishes
    /// opening. Keep only the memory-resident URI and present it once the
    /// Client runtime is ready; never log or persist the bearer secret.
    private var pendingDesktopPairingInvitationURI: String?
    private var desktopHostLibraryWindow:
        HarcDesktopHostLibraryWindowController?
    private var welcomeWindow: NSWindowController?
    /// Retained while the Welcome window is open so app activation can push a
    /// fresh permission read into it — the user grants in System Settings and
    /// comes back expecting the checkmarks to have moved.
    private var welcomeSetupModel: WelcomeSetupModel?
    /// Welcome-window-scoped subscriptions; cleared on close so the setup
    /// model can actually deallocate (see showWelcome).
    private var welcomeCancellables = Set<AnyCancellable>()
    private var previewTask: Task<Void, Never>?
    private var prefsObserver: AnyCancellable?
    private var modelPerformanceObserver: AnyCancellable?
    /// macOS-owned admission window for deferrable automatic summaries. The
    /// durable database job survives app restarts; this object only decides
    /// when one recording may run.
    private var summaryBackgroundActivity: NSBackgroundActivityScheduler?
    /// Main-actor admission token spanning the database claim and in-memory
    /// queue. Foreground work clears it before cancelling so a claim cannot
    /// race into the queue after recording or Client recovery starts.
    private var automaticSummaryClaimedRecordingID: Int64?
    private var pendingSkipPaste = false
    /// Set when Stop arrives while startRecording is still awaiting daemon
    /// launch / engine spin-up; honored the moment the session is fully up.
    private var stopRequestedDuringStart = false
    /// Recovery imports delete their cache source after making a canonical
    /// copy. Keep one token per stop pipeline so a timed-out stop can coexist
    /// safely with a newer recording while its late finalization/publication
    /// still owns the old cache master.
    private var cacheRecoveryProtectionTokens: Set<UUID> = []
    /// Monotonic owner for the recovery card. A late completion may clear only
    /// the timeout card it created, never a newer recording's failure UI.
    private var stopRecoveryPresentationGeneration: UInt64 = 0
    /// Launch-time recovery is best effort. If capture wins the startup race,
    /// defer the scan until the protected capture/publication pipeline drains.
    private var bootstrapRecoveryScanDeferred = false
    private var captureIntegritySessionID: UUID?
    private var uiTestRecordingStartedAt: Date?
    private var frontmostPoller: Timer?
    private var hasShownMicOnlyNotice = false

    private let meetingState = MeetingDetectionState()
    private let notificationPresenter = MeetingNotificationPresenter()
    private var detector: MeetingDetector?
    private var terminateToken: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []
    /// Sparkle. Held for the app's lifetime; nil under UI testing.
    private var updaterController: SPUStandardUpdaterController?
    private let updaterDelegate = HarcUpdaterDelegate()
    /// Managed windows awaiting presentation/focus completion. A set
    /// (rather than a presentation count) makes close/reopen idempotent for
    /// retained controllers such as the Library window.
    private var activeManagedWindows: Set<ObjectIdentifier> = []
    private var managedWindowCloseObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    /// Minimum transcript word count to actually call the summarizer.
    /// Below this, the prompt is too thin to constrain the model and
    /// it hallucinates plausible-but-fake meetings. Tuned conservatively;
    /// a real meeting will easily clear this in seconds.
    private static let minWordsToSummarize = 10

    func applicationDidFinishLaunching(_ notification: Notification) {
        refreshActivationPolicy()
        configureHangDiagnostics()
        if !isUITesting {
            Task.detached(priority: .utility) {
                let defaults = UserDefaults.standard
                let marker = "HarcTLSCertificateMigration.memoryIdentity.v1"
                guard !defaults.bool(forKey: marker) else { return }
                do {
                    let result = try HostTLSCertificateMigration.removeLegacyCertificates()
                    FileHandle.standardError.write(Data(
                        "harc: removed \(result.certificatesRemoved) legacy TLS certificates and \(result.orphanKeysRemoved) orphan keys\n".utf8
                    ))
                    defaults.set(true, forKey: marker)
                } catch {
                    FileHandle.standardError.write(Data(
                        "harc: TLS certificate cleanup failed; will retry: \(error)\n".utf8
                    ))
                }
            }
        }
        // A UI-test run that was killed rather than terminated never got to
        // put the user's preferences back. Replay the stash on the next
        // ordinary launch so a crashed test doesn't leave auto-summarize and
        // meeting detection switched off for good.
        if !isUITesting, UITestPreferenceRestore.hasPendingRestore() {
            UITestPreferenceRestore.restore(prefs)
        }
        applyUITestConfigurationIfNeeded()
        bridge.remoteRelayAvailable = Self.remoteRelayOrigin != nil
        bridge.remoteRelayStatusText = bridge.remoteRelayAvailable
            ? (prefs.remoteRelayEnabled ? "Starts after restart" : "Off")
            : "Not configured"
        installStatusItem()

        // A fresh install must be able to record immediately — create the
        // default destination folder if it's missing (never a custom one).
        prefs.ensureDefaultDestinationExists()

        Task { [weak self] in
            await self?.bootstrapStore()
        }

        // First-run assets still prepare eagerly. Once the selected engine has
        // been verified, leave the multi-GB helper cold unless the user opted
        // into dictation keep-warm; recording itself never waits for warmup.
        if !isUITesting {
            let verified = UserDefaults.standard.bool(forKey: Self.sttModelVerifiedKey)
            if STTReadiness.shouldPrelaunch(
                modelVerifiedBefore: verified,
                keepWarmEnabled: prefs.keepDictationWarm
            ) {
                Task { [launcher] in
                    do {
                        _ = try await launcher.ensureRunning()
                    } catch {
                        FileHandle.standardError.write(Data(
                            "harc: background daemon launch failed: \(error.localizedDescription)\n".utf8
                        ))
                    }
                }
            }
            startSTTReadinessPolling()
        }

        KeyboardShortcuts.onKeyDown(for: .toggleRecording) { [weak self] in
            Task { await self?.toggleRecording() }
        }

        setupDictation()

        // Dictation clips are disposable — sweep orphans left by a crash
        // mid-dictation. Never routed into the recording recovery inbox.
        if !isUITesting {
            Task.detached(priority: .utility) {
                _ = DictationCacheCleaner.cleanOrphans()
            }
        }

        UNUserNotificationCenter.current().delegate = self
        AutoStopNotification.registerCategories()
        setupMeetingDetector()
        registerTerminateWatchdog()
        registerHostWakeObserver()
        observeMeetingDetectionPref()
        observeMeetingStateForPulse()
        observePostProcessingState()
        applyAutoStopConfigFromPrefs()
        startMicrophoneDeviceObservation()
        refreshMicrophoneDevices()
        updateMenuBarReadiness()
        observeAutoStopPrefs()
        observeAutoStopPhase()
        setupRecordingIsland()
        registerQuickCaptureHotkey()
        autoStop.onAutoStop = { [weak self] reason in
            Task { @MainActor in
                await self?.stopRecording(autoStopReason: reason)
            }
        }

        // Seed install state from disk. Safe to call before any UI is shown;
        // the actor bootstrap is cheap (just reads a handful of dotfiles).
        Task { await modelManager.bootstrap() }

        // Apply persisted appearance pref to NSApp so AppKit-hosted windows
        // (HarcWindowController, etc.) follow Light/Dark/System the way SwiftUI
        // scenes already do via .preferredColorScheme.
        applyAppearance(prefs.appearance)
        prefs.$appearance
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] new in
                self?.applyAppearance(new)
            }
            .store(in: &cancellables)

        // Forward visual history into the narrow meter object. Broad Library
        // observers of the bridge must not re-render on each audio tick.
        autoStop.$amplitudeHistory
            .receive(on: DispatchQueue.main)
            .assign(to: \.amplitudeHistory, on: bridge)
            .store(in: &cancellables)
        autoStop.$microphoneAmplitudeHistory
            .receive(on: DispatchQueue.main)
            .assign(to: \.microphoneAmplitudeHistory, on: bridge)
            .store(in: &cancellables)
        autoStop.$lastMicDb
            .receive(on: DispatchQueue.main)
            .assign(to: \.autoStopMicDb, on: bridge)
            .store(in: &cancellables)
        autoStop.$lastSystemDb
            .receive(on: DispatchQueue.main)
            .assign(to: \.autoStopSystemDb, on: bridge)
            .store(in: &cancellables)

        // Mirror RecordingState.isRecording to bridge.iconState so the
        // always-visible menu-bar label updates on start/stop without
        // observing the high-frequency amplitudeHistory feed.
        state.$isRecording
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording in
                self?.bridge.iconState.isRecording = isRecording
                if !isRecording {
                    self?.bridge.activeMicrophoneName = nil
                }
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)

        bridge.iconState.$pasteFlash
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)

        prefs.$destinationPath
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)
        prefs.$systemAudioEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)
        prefs.$dictationInsertsAtCursor.assign(to: &bridge.$dictationInsertsAtCursor)
        prefs.$autoPasteEnabled.assign(to: &bridge.$autoPasteEnabled)
        prefs.$activeSummarizerID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)
        prefs.$autoSummarizeEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)
        prefs.$speakerReIDEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)
        prefs.$postStopNotificationEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)
        // Pre-roll holds the mic open, so it must follow the preference
        // immediately — a user switching it off expects the orange indicator
        // to go out, not to wait for the next launch.
        prefs.$preRollEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncPreRollCapture() }
            .store(in: &cancellables)
        prefs.$preRollMinutes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncPreRollCapture() }
            .store(in: &cancellables)
        prefs.$microphoneSelection
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshMicrophoneDevices()
                self?.restartPreRollForMicrophoneChange()
            }
            .store(in: &cancellables)
        // Release the mic the moment dictation wants it, and take it back when
        // dictation returns to idle.
        dictationState.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncPreRollCapture() }
            .store(in: &cancellables)
        modelStore.$states
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateMenuBarReadiness() }
            .store(in: &cancellables)

        if !isUITesting {
            syncPreRollCapture()
            startFrontmostPolling()
        }

        // Sparkle auto-updates. The updater delegate publishes discovered
        // updates onto the bridge for the panel/About rows; the pref is the
        // single user-facing switch for scheduled checks. System profiling
        // is off — checks send nothing about the user.
        if !isUITesting {
            updaterDelegate.bridge = bridge
            let controller = SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: updaterDelegate,
                userDriverDelegate: nil
            )
            controller.updater.automaticallyChecksForUpdates = prefs.updateChecksEnabled
            prefs.$updateChecksEnabled
                .receive(on: DispatchQueue.main)
                .sink { [weak controller] enabled in
                    controller?.updater.automaticallyChecksForUpdates = enabled
                }
                .store(in: &cancellables)
            controller.startUpdater()
            updaterController = controller
            let check: () -> Void = { [weak controller] in
                NSApp.activate()
                controller?.checkForUpdates(nil)
            }
            bridge.onCheckForUpdates = check
            bridge.onInstallUpdate = check
        }

        observePermissionChanges()
        showWelcomeIfNeeded()
    }

    /// Permissions are granted in System Settings, in another process. The
    /// moment the user switches back to Harc is exactly when every cached
    /// grant we display is most likely to be wrong — and until this existed,
    /// nothing re-read them, so granting a permission appeared to do nothing
    /// and the app looked broken to a user who had just fixed it.
    private func observePermissionChanges() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidBecomeActive()
            }
        }
    }

    private func handleDidBecomeActive() {
        refreshMicrophoneDevices()
        updateMenuBarReadiness()
        welcomeSetupModel?.refreshPermissions()
        let snapshot = PermissionSnapshot.current()
        // A repair that has since been satisfied shouldn't keep nagging.
        if snapshot.coreGrantsIntact {
            UserDefaults.standard.removeObject(forKey: RecordingPermissionRepair.pendingRepairKey)
        }
        CoreGrantHistory.noteGranted(snapshot)
    }

    private func registerHostWakeObserver() {
        hostWakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.desktopClientRuntime?.handleConnectivityRestored()
                if let runtime = self?.hostRuntime {
                    await runtime.handleSystemWake()
                }
            }
        }
    }

    private func configureHangDiagnostics() {
        // App-hosted/UI fixtures must never write normal-user diagnostics or
        // sample the test runner. Core tests use explicit disposable roots.
        guard !isUITesting,
              ProcessInfo.processInfo.environment["HARC_UI_TESTING"] != "1",
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil else { return }
        let monitor = HarcHangMonitor { [weak self] in
            guard let self else { return HarcHangContext() }
            let capture: HarcHangContext.Capture = (state.isStopping || bridge.recordingStopInFlight)
                ? .stopping : (state.isPreparing ? .preparing : (state.isRecording ? .recording : .idle))
            return HarcHangContext(
                role: HarcHangContext.Role(rawValue: prefs.activeRuntimeRole.rawValue) ?? .unknown,
                capture: capture,
                recordingElapsedSeconds: state.recordingStartedAt.map {
                    max(0, Int((state.stopRequestedAt ?? Date()).timeIntervalSince($0)))
                },
                dictationActive: dictationState.isActive,
                applicationActive: NSApp.isActive
            )
        }
        hangMonitor = monitor
        prefs.$localHangDiagnosticsEnabled
            .sink { enabled in enabled ? monitor.start() : monitor.stop() }
            .store(in: &cancellables)
        bridge.onRevealHangReports = { [weak self, monitor] in
            monitor.prepareReportsDirectory { [weak self] result in
                switch result {
                case .success(let url): NSWorkspace.shared.open(url)
                case .failure(let error): self?.presentError(error, title: "Couldn’t open diagnostic reports")
                }
            }
        }
        for (name, suspended) in [
            (NSWorkspace.willSleepNotification, true),
            (NSWorkspace.didWakeNotification, false),
        ] {
            hangSleepObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: nil
            ) { [monitor] _ in monitor.setSuspended(suspended) })
        }
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !terminationInFlight else { return .terminateLater }
        quickThoughts.flush()
        terminationInFlight = true
        bridge.transcriptEditingSuspended = true
        Task { [weak sender, weak self] in
            guard let self else {
                sender?.reply(toApplicationShouldTerminate: true)
                return
            }
            do {
                try await self.bridge.transcriptSaves.flushForTermination()
            } catch {
                self.terminationInFlight = false
                self.bridge.transcriptEditingSuspended = false
                sender?.reply(toApplicationShouldTerminate: false)
                let alert = NSAlert()
                alert.messageText = "Harc couldn’t save a transcript"
                alert.informativeText = "Your edit is still in Harc. Resolve the save error and try quitting again.\n\n\(error.localizedDescription)"
                alert.runModal()
                return
            }
#if DEBUG
            if let store = self.projectReviewUITestStore, let lease = self.projectReviewUITestLease {
                try? await store.disableHostMode(lease)
                self.projectReviewUITestStore = nil
                self.projectReviewUITestLease = nil
            }
#endif
            if let runtime = self.hostRuntime {
                self.remoteRelayStatusTask?.cancel()
                await self.hostMCPServer?.shutdown()
                self.hostMCPServer = nil
                await self.hostProcessingWorker?.shutdown()
                await runtime.shutdown()
            }

            // `harc-stt` deliberately has a long idle lifetime for warm
            // dictation, so merely releasing DaemonLauncher leaves an
            // orphaned executable after the app quits. The IPC shutdown also
            // reaches a healthy daemon inherited from an older Harc process;
            // launcher.stop() is the bounded fallback for the process this
            // launch owns when IPC is unavailable.
            self.dictationKeepWarm?.setEnabled(false)
            await self.launcher.shutdownDaemon()

            await MainActor.run {
                self.hostRuntime = nil
                self.hostProcessingWorker = nil
                sender?.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        summaryBackgroundActivity?.invalidate()
        summaryBackgroundActivity = nil
        hangMonitor?.stop()
        for token in hangSleepObservers { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        hangSleepObservers.removeAll()
        if let token = terminateToken {
            SystemWorkspace.shared.removeObserver(token)
            terminateToken = nil
        }
        remoteRelayStatusTask?.cancel()
        remoteRelayStatusTask = nil
        if let token = hostWakeToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            hostWakeToken = nil
        }
        for observer in microphoneDeviceObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        microphoneDeviceObservers.removeAll()
        detector?.stop()
        frontmostPoller?.invalidate()
        frontmostPoller = nil
        for observer in managedWindowCloseObservers.values {
            NotificationCenter.default.removeObserver(observer)
        }
        managedWindowCloseObservers.removeAll()
        activeManagedWindows.removeAll()
        desktopClientRuntime?.shutdown()
        desktopClientRuntime = nil
        clientRecoverSyncTask?.cancel()
        clientRecoverSyncTask = nil
        clientRecoverSyncRetryTask?.cancel()
        clientRecoverSyncRetryTask = nil
        clientRecoverSyncFailureCount = 0
        clientRecoverSyncRequestGate.reset()
        localLibraryReprocessTask?.cancel()
        localLibraryReprocessTask = nil
        restoreUITestPreferencesIfNeeded()
    }

    /// Disabled. Harc is menu-bar-resident — the Library, TranscriptEditor,
    /// and Settings windows all open on demand. Restoration would auto-pop a
    /// stale window (commonly Settings, since it's the most-recently-opened
    /// scene macOS knows about) every time the app launches.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // A Dock click always returns to the Library, even when Settings or
        // another auxiliary window is still visible. Reuse its controller.
        openLibrary()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing the workspace must not stop recording or the resident Host.
        false
    }

    private func trackManagedWindow(_ window: NSWindow?) {
        guard let window else { return }
        let identifier = ObjectIdentifier(window)
        guard activeManagedWindows.insert(identifier).inserted else {
            refreshActivationPolicy()
            return
        }
        refreshActivationPolicy()
        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            // The observer is delivered on the main queue. Remove tracking
            // before returning: a queued Task could otherwise remove a window
            // that has already been reopened in the meantime.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeManagedWindows.remove(identifier)
                if let observer = self.managedWindowCloseObservers.removeValue(
                    forKey: identifier
                ) {
                    NotificationCenter.default.removeObserver(observer)
                }
                self.refreshActivationPolicy()
            }
        }
        managedWindowCloseObservers[identifier] = observer
    }

    /// Register the window and its regular-app policy before it becomes key.
    /// Activation is cooperative: a background presentation may remain inactive
    /// until the user chooses it, but must never deliberately deactivate Harc.
    private func orderManagedWindowFront(_ window: NSWindow) {
        trackManagedWindow(window)
        installMainMenuIfNeeded()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if !NSApp.isActive {
            window.orderFrontRegardless()
        }
        // Policy/menu registration is asynchronous. Finish only for this still
        // open window and only if Harc owns focus, never a later unrelated window
        // or an app the user switched to while the request was pending.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window,
                  self.activeManagedWindows.contains(ObjectIdentifier(window)),
                  window.isVisible, NSApp.isActive else { return }
            self.installMainMenuIfNeeded()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func refreshActivationPolicy() {
        // Dock and Cmd-Tab presence belongs to the running app, not its windows.
        installMainMenuIfNeeded()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// The Settings-only SwiftUI scene can replace the app menu. Restore Harc's
    /// commands even when no Library window is open.
    func applicationWillUpdate(_ notification: Notification) {
        installMainMenuIfNeeded()
    }

    /// SwiftUI can supply a complete Edit menu while still replacing Harc's
    /// File and Settings commands. Select All alone is not our menu identity.
    static func hasManagedWindowCommands(_ menu: NSMenu?) -> Bool {
        guard let menu,
              let edit = menu.item(withTitle: "Edit")?.submenu,
              let file = menu.item(withTitle: "File")?.submenu,
              let app = menu.items.first?.submenu else { return false }
        return edit.items.contains { $0.action == #selector(NSText.selectAll(_:)) }
            && file.items.contains { $0.action == #selector(NSWindow.performClose(_:)) }
            && file.items.contains { $0.action == #selector(presentImportOpenPanel(_:)) }
            && app.items.contains { $0.action == #selector(harcShowSettingsWindow(_:)) }
    }

    private func installMainMenuIfNeeded() {
        guard !Self.hasManagedWindowCommands(NSApp.mainMenu) else { return }

        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Harc",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings…",
                                           action: #selector(harcShowSettingsWindow(_:)),
                                           keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Harc",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)),
                                         keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Harc",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        let appItem = main.addItem(withTitle: "Harc", action: nil, keyEquivalent: "")
        main.setSubmenu(appMenu, for: appItem)

        let fileMenu = NSMenu(title: "File")
        // Always reachable from the keyboard and VoiceOver, including while the
        // non-activating recording island is collapsed or behind another app.
        for (title, selector) in [
            ("Stop and Save", #selector(stopRecordingFromMenu)),
            ("Stop and Change Microphone…", #selector(stopAndChangeInputFromMenu)),
            ("Discard Recording", #selector(discardFromMenu)),
            ("Undo Discard", #selector(undoDiscardFromMenu))
        ] {
            fileMenu.addItem(withTitle: title, action: selector, keyEquivalent: "").target = self
        }
        fileMenu.addItem(.separator())
        // Import moved here from the Library toolbar — a rare action's
        // proper home. The empty state carries the discoverable button.
        let importItem = fileMenu.addItem(withTitle: "Import Audio or Video…",
                                          action: #selector(presentImportOpenPanel(_:)),
                                          keyEquivalent: "i")
        importItem.keyEquivalentModifierMask = [.command, .shift]
        importItem.target = self
        if prefs.activeRuntimeRole == .client {
            let hostLibraryItem = fileMenu.addItem(
                withTitle: "Open Host Library…",
                action: #selector(openDesktopHostLibrary(_:)),
                keyEquivalent: "l"
            )
            hostLibraryItem.keyEquivalentModifierMask = [.command, .option]
            hostLibraryItem.target = self
            let recoverItem = fileMenu.addItem(
                withTitle: "Recover & Sync Client Recordings",
                action: #selector(recoverAndSyncClient(_:)),
                keyEquivalent: "r"
            )
            recoverItem.keyEquivalentModifierMask = [.command, .option]
            recoverItem.target = self
        }
        let pairItem = fileMenu.addItem(
            withTitle: prefs.activeRuntimeRole == .client
                ? "Pair with Host…"
                : "Pair a Device…",
            action: #selector(openRolePairing(_:)),
            keyEquivalent: ""
        )
        pairItem.target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window",
                         action: #selector(NSWindow.performClose(_:)),
                         keyEquivalent: "w")
        let fileItem = main.addItem(withTitle: "File", action: nil, keyEquivalent: "")
        main.setSubmenu(fileMenu, for: fileItem)

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All",
                         action: #selector(NSText.selectAll(_:)),
                         keyEquivalent: "a")
        let editItem = main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "")
        main.setSubmenu(editMenu, for: editItem)

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom",
                           action: #selector(NSWindow.performZoom(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front",
                           action: #selector(NSApplication.arrangeInFront(_:)),
                           keyEquivalent: "")
        let windowItem = main.addItem(withTitle: "Window", action: nil, keyEquivalent: "")
        main.setSubmenu(windowMenu, for: windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(stopRecordingFromMenu), #selector(stopAndChangeInputFromMenu),
             #selector(discardFromMenu):
            return state.isRecording && !state.isStopping && !bridge.recordingStopInFlight
        case #selector(undoDiscardFromMenu):
            return bridge.discardCountdown != nil
        default: return true
        }
    }

    @objc private func stopAndChangeInputFromMenu() { bridge.onStopAndChooseMicrophone() }
    @objc private func discardFromMenu() { bridge.onDiscardRecording() }
    @objc private func undoDiscardFromMenu() { bridge.onUndoDiscard() }

    @objc private func stopRecordingFromMenu() {
        bridge.onStopRecording()
    }

    /// When the last hotkey-triggered start began. Toggle events inside the
    /// debounce window after it are dropped, not treated as stops.
    private var lastStartAttemptAt: Date?

    private func toggleRecording() async {
        guard !bridge.recordingStopInFlight else { return }
        if state.isActiveOrPreparing {
            // Debounce, then "never mind". Carbon global hotkeys deliver key
            // auto-repeats while the app is inactive, and a cold daemon start
            // leaves a ~2s feedback-free window that invites a second press —
            // both used to read as "stop the recording I just asked for":
            // the island appeared and the recording died in the same breath,
            // with Land opening the Library over the two-second corpse. A
            // toggle this soon after a start is the same press echoing, not a
            // change of heart; a deliberate stop comes later than 1.5s.
            if let at = lastStartAttemptAt, Date().timeIntervalSince(at) < 1.5 {
                return
            }
            await stopRecording(autoStopReason: nil)
        } else {
            lastStartAttemptAt = Date()
            await startRecording()
        }
    }

    private func stopAndChooseMicrophone() async {
        if state.isActiveOrPreparing {
            await stopRecording(autoStopReason: nil)
        }
        guard !state.isActiveOrPreparing,
              !bridge.recordingStopInFlight,
              quickCapturePanel?.isVisible != true else {
            return
        }
        toggleQuickCapture()
    }

    // MARK: - Dictation setup

    private func setupDictation() {
        let controller = DictationController(
            state: dictationState,
            recordingState: state,
            prefs: prefs,
            recorderFactory: { [weak self] in
                MicDictationRecorder(
                    mic: MicCapture(
                        selection: self?.prefs.microphoneSelection ?? .systemDefault
                    )
                )
            },
            transcribe: { path in
                try await HarcSTTClient().dictate(audioPath: path)
            },
            transcribePreview: { path in
                try await HarcSTTClient().transcribePreview(
                    audioPath: path, diarize: false, vad: false, wantTimestamps: false
                ).text
            },
            paster: SystemDictationPaster(restoreClipboard: { [weak self] in
                self?.prefs.restoreClipboardAfterInsert ?? true
            }),
            activeMode: { [weak self] in
                self?.dictationModeStore.activeMode ?? DictationMode.builtIns[0]
            },
            transform: { [weak self] text, mode, contextBlock in
                guard let self else { throw DictationTransformError.unavailable }
                return try await self.transformDictation(
                    text: text, mode: mode, contextBlock: contextBlock
                )
            },
            ruleMode: { [weak self] bundleID in
                self?.dictationModeStore.mode(activatedBy: bundleID)
            },
            transformColdModelName: { [weak self] mode in
                await self?.dictationColdModelName(for: mode)
            },
            preloadTransformModel: { [weak self] mode in
                await self?.preloadDictationModel(for: mode)
            },
            hasInputDevice: { [weak self] in
                guard let self else { return false }
                return AudioInputAvailability.hasInputDevice(
                    for: self.prefs.microphoneSelection
                )
            },
            ensureDaemonReady: { [weak self, launcher] onColdStart in
                await self?.preemptAutomaticSummaryForForegroundWork()
                // Cold daemon → let the UI show "Loading speech model…".
                var warm = false
                if FileManager.default.fileExists(atPath: HarcSTTClient.defaultSocketPath) {
                    warm = (try? await HarcSTTClient().status()) != nil
                }
                if !warm { onColdStart() }
                _ = try await launcher.ensureRunning()
            }
        )
        controller.onBlockedByRecording = { [weak self] in
            self?.bridge.reportPaste(.skipped, message: "Stop the recording to dictate")
        }
        controller.onDelivered = { [weak self] entry in
            self?.dictationHistoryStore.record(entry)
            self?.dictationKeepWarm?.noteActivity()
        }
        self.dictationController = controller

        // Settings "Test" button for mode instructions.
        bridge.testDictationTransform = { [weak self] mode, sample in
            guard let self else { throw DictationTransformError.unavailable }
            return try await self.transformDictation(text: sample, mode: mode)
        }

        // Prepare and retain the speech model so the first dictation after a
        // break avoids a cold model load. This only contacts an already-running
        // daemon and releases retained Apple models when the window expires.
        let keepWarm = DictationKeepWarmController(
            activeWindow: prefs.keepDictationWarmWindow.activeWindow,
            isDaemonRunning: {
                guard FileManager.default.fileExists(atPath: HarcSTTClient.defaultSocketPath) else {
                    return false
                }
                return (try? await HarcSTTClient().status()) != nil
            },
            ping: { _ = try? await HarcSTTClient().keepAlive() },
            release: {
                guard FileManager.default.fileExists(
                    atPath: HarcSTTClient.defaultSocketPath
                ) else { return }
                _ = try? await HarcSTTClient().releaseSpeechModels()
            }
        )
        keepWarm.setEnabled(prefs.keepDictationWarm)
        prefs.$keepDictationWarm
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak keepWarm] enabled in keepWarm?.setEnabled(enabled) }
            .store(in: &cancellables)
        prefs.$keepDictationWarmWindow
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak keepWarm] window in keepWarm?.setActiveWindow(window.activeWindow) }
            .store(in: &cancellables)
        self.dictationKeepWarm = keepWarm

        // Per-mode hotkeys: dictate straight into a mode as a one-shot
        // override. Re-synced whenever the mode list changes.
        syncModeHotkeys(for: dictationModeStore.modes)
        dictationModeStore.$modes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] modes in self?.syncModeHotkeys(for: modes) }
            .store(in: &cancellables)

        self.dictationHUD = DictationHUDPanel(
            state: dictationState,
            modeStore: dictationModeStore,
            presentationModel: dictationHUDPresentation,
            onStop: { [weak self] in self?.dictationController?.requestStop() },
            onCancel: { [weak self] in self?.dictationController?.requestCancellation() },
            onDismiss: { [weak self] in self?.dictationController?.dismissAfterglow() },
            onFixAccessibility: { [weak self] in
                self?.dictationController?.dismissAfterglow()
                RecordingPermissionRepair.openSettings(for: .accessibility)
            },
            onStartDictation: { [weak self] in Task { await self?.dictationController?.start() } },
            onHidePill: { [weak self] in
                self?.pillHiddenUntilNextDictation = true
                self?.applyDictationHUDPresentation()
            },
            onConfirmDeepLink: { [weak self] in
                self?.dictationController?.confirmPendingDeepLink()
            },
            onDismissDeepLink: { [weak self] in
                self?.dictationController?.dismissPendingDeepLink()
            }
        )

        // The idle pill follows the pref live, and tints/disables while a
        // meeting recording owns the mic.
        prefs.$persistentDictationHUD
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyDictationHUDPresentation() }
            .store(in: &cancellables)
        state.$isRecording
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyDictationHUDPresentation() }
            .store(in: &cancellables)
        dictationState.$pendingDeepLink
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyDictationHUDPresentation() }
            .store(in: &cancellables)

        // Esc cancels a listening dictation — a consuming tap, so the key
        // never leaks into the frontmost app (which would dismiss dialogs).
        let escMonitor = DictationEscMonitor(onCancel: { [weak self] in
            self?.dictationController?.requestCancellation()
        })
        self.dictationEscMonitor = escMonitor

        dictationState.$phase
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self else { return }
                self.playDictationSound(from: self.lastDictationPhase, to: phase)
                self.lastDictationPhase = phase
                self.updateDictationHUD(for: phase)
                self.updateStatusIcon()
                if case .listening = phase {
                    self.dictationEscMonitor?.setListening(true)
                } else {
                    self.dictationEscMonitor?.setListening(false)
                }
            }
            .store(in: &cancellables)

        bridge.onStartDictation = { [weak self] in
            Task { await self?.dictationController?.start() }
        }

        // KeyboardShortcuts fires handlers on the main thread; assumeIsolated
        // keeps keyDown/keyUp strictly ordered (a Task hop could reorder them
        // and break push-to-talk).
        KeyboardShortcuts.onKeyDown(for: .pushToTalkDictation) { [weak self] in
            MainActor.assumeIsolated {
                self?.dictationController?.handleHotkey(.keyDown)
            }
        }
        KeyboardShortcuts.onKeyUp(for: .pushToTalkDictation) { [weak self] in
            MainActor.assumeIsolated {
                self?.dictationController?.handleHotkey(.keyUp)
            }
        }
    }

    /// Register hotkey handlers for new modes and clear recorded shortcuts
    /// for deleted ones. Handlers resolve the mode at fire time, so edits
    /// apply immediately and stale handlers no-op.
    private func syncModeHotkeys(for modes: [DictationMode]) {
        let currentIDs = Set(modes.map(\.id))
        for id in currentIDs.subtracting(registeredModeHotkeyIDs) {
            registeredModeHotkeyIDs.insert(id)
            let name = KeyboardShortcuts.Name.dictationMode(id)
            KeyboardShortcuts.onKeyDown(for: name) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          let mode = self.dictationModeStore.modes.first(where: { $0.id == id })
                    else { return }
                    self.dictationController?.handleModeHotkey(.keyDown, mode: mode)
                }
            }
            KeyboardShortcuts.onKeyUp(for: name) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          let mode = self.dictationModeStore.modes.first(where: { $0.id == id })
                    else { return }
                    self.dictationController?.handleModeHotkey(.keyUp, mode: mode)
                }
            }
        }
        // A deleted mode's recorded shortcut shouldn't linger in UserDefaults
        // (its handler no-ops, but the key stays globally reserved).
        for id in registeredModeHotkeyIDs.subtracting(currentIDs) {
            KeyboardShortcuts.reset(.dictationMode(id))
        }
    }

    /// Run a dictation-mode LLM transform on the shared summarizer service.
    /// Throws when the service or model isn't available — the controller
    /// falls back to inserting the raw transcript.
    private func transformDictation(
        text: String,
        mode: DictationMode,
        contextBlock: String? = nil
    ) async throws -> String {
        guard let service = summarizerService else {
            throw DictationTransformError.unavailable
        }
        let modelID = mode.modelID ?? prefs.activeSummarizerID
        guard let descriptor = await modelManager.descriptor(for: modelID) else {
            throw DictationTransformError.unknownModel(modelID)
        }
        // Never block dictation on a download — but tell the controller
        // WHY the transform can't run so its fallback notice points the
        // user at Settings → Models instead of a generic "unavailable".
        let directory: URL
        do {
            directory = try await modelManager.requireInstalled(modelID)
        } catch {
            throw DictationTransformFailure.modelNotInstalled(descriptor.tierDisplayName)
        }
        return try await service.transform(
            text: text,
            instruction: mode.instruction,
            systemPrompt: mode.systemPrompt,
            contextBlock: contextBlock,
            modelID: modelID,
            modelDirectory: directory
        )
    }

    private enum DictationTransformError: Error {
        case unavailable
        case unknownModel(String)
    }

    /// The display name of the mode's transform model when it still needs a
    /// load — nil when warm or unresolvable (failures surface at transform).
    private func dictationColdModelName(for mode: DictationMode) async -> String? {
        guard let service = summarizerService else { return nil }
        let modelID = mode.modelID ?? prefs.activeSummarizerID
        guard let descriptor = await modelManager.descriptor(for: modelID),
              (try? await modelManager.requireInstalled(modelID)) != nil
        else { return nil }
        guard await service.loadedModelID != modelID else { return nil }
        return descriptor.displayName
    }

    /// Preload the mode's transform model so the HUD's loading phase covers
    /// the load, not the generation. Errors are deliberately swallowed — the
    /// transform call reports them via the raw-text fallback.
    private func preloadDictationModel(for mode: DictationMode) async {
        guard let service = summarizerService else { return }
        let modelID = mode.modelID ?? prefs.activeSummarizerID
        guard let directory = try? await modelManager.requireInstalled(modelID) else { return }
        try? await service.preload(modelID: modelID, modelDirectory: directory)
    }

    /// Show (or re-show) the dictation history window.
    func openDictationHistoryWindow() {
        if dictationHistoryWindow == nil {
            dictationHistoryWindow = DictationHistoryWindowController(
                historyStore: dictationHistoryStore,
                modeStore: dictationModeStore,
                reprocess: { [weak self] text, mode in
                    guard let self else { throw DictationTransformError.unavailable }
                    return try await self.transformDictation(text: text, mode: mode)
                },
                onClose: { [weak self] in self?.dictationHistoryWindow = nil }
            )
        }
        dictationHistoryWindow?.showWindow(nil)
        dictationHistoryWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: - Deep links and pairing invitations

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme?.lowercased() == "harc-pair"
                || (url.isFileURL
                    && url.pathExtension.lowercased()
                        == PairingInvitationFileV1.filenameExtension)
            {
                openPairingInvitation(url)
                continue
            }
            guard let link = DictationDeepLink.parse(url) else {
                FileHandle.standardError.write(Data(
                    "harc: ignoring unrecognized deep link \(url.absoluteString)\n".utf8
                ))
                continue
            }
            switch link {
            case .dictate(let modeRef):
                // Confirm-first: the mic never opens on a bare URL. The
                // controller surfaces a Start/Cancel prompt on the HUD
                // (unless Harc itself is frontmost), refuses to insert into
                // the requesting app, and treats a second link as cancel.
                let mode = modeRef.flatMap {
                    DictationDeepLink.resolveMode($0, in: dictationModeStore.modes)
                }
                dictationController?.requestDeepLinkDictation(oneShot: mode)
            case .switchMode(let modeRef):
                if let mode = DictationDeepLink.resolveMode(modeRef, in: dictationModeStore.modes) {
                    dictationModeStore.setActiveMode(id: mode.id)
                    // A silent mode swap could reroute future dictations —
                    // make it visible with a brief HUD flash.
                    if !dictationState.isActive {
                        dictationState.setPhase(.done(DictationDeliveryOutcome(
                            kind: .notice,
                            message: "Active mode switched to \(mode.name) via link"
                        )))
                    }
                }
            case .openHistory:
                openDictationHistoryWindow()
            }
        }
    }

    private func openPairingInvitation(_ url: URL) {
        do {
            let pairingURI: String
            if url.isFileURL {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                pairingURI = try HarcPairingInvitationDocument.load(from: url)
            } else {
                pairingURI = url.absoluteString
                _ = try PairingInvitationFileV1.encode(
                    pairingURI: pairingURI,
                    atUnixMilliseconds: UInt64(
                        (Date().timeIntervalSince1970 * 1_000).rounded(.down)
                    )
                )
            }
            presentDesktopPairingInvitation(pairingURI)
        } catch {
            presentPairingUnavailable(error.localizedDescription)
        }
    }

    private func presentDesktopPairingInvitation(_ pairingURI: String) {
        guard prefs.activeRuntimeRole == .client else {
            bridge.onOpenSettingsPane(.hostSync)
            presentPairingUnavailable(
                "Choose Client in Devices & Sync, restart Harc, then open the invitation again."
            )
            return
        }
        guard let runtime = desktopClientRuntime else {
            pendingDesktopPairingInvitationURI = pairingURI
            return
        }
        pendingDesktopPairingInvitationURI = nil
        openDesktopClientPairing(nil)
        runtime.pairingCoordinator.review(pairingURI: pairingURI)
    }

    private func presentPairingUnavailable(_ reason: String) {
        let alert = NSAlert()
        alert.messageText = "Pairing invitation unavailable"
        alert.informativeText = reason
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func updateDictationHUD(for phase: DictationState.Phase) {
        hudDismissTask?.cancel()
        hudDismissTask = nil
        switch phase {
        case .idle:
            break
        case .requestingMic, .loadingModel, .loadingTransformModel, .listening,
             .transcribing, .transforming, .inserting:
            // Real dictation activity un-hides a temporarily hidden pill.
            pillHiddenUntilNextDictation = false
        case .done:
            pillHiddenUntilNextDictation = false
            // Success beat: linger long enough to read the outcome, then fade.
            hudDismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.6))
                guard let self, !Task.isCancelled else { return }
                if case .done = self.dictationState.phase {
                    self.dictationState.setPhase(.idle)
                }
            }
        case .error:
            pillHiddenUntilNextDictation = false
            // Errors stay readable — 6s, or dismissed from the HUD's ✕.
            hudDismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled else { return }
                if case .error = self.dictationState.phase {
                    self.dictationState.setPhase(.idle)
                }
            }
        }
        applyDictationHUDPresentation(for: phase)
    }

    /// Recompute what the dictation panel should render (hidden / idle pill
    /// / live HUD) from the pure policy and hand it to the panel. Called on
    /// phase changes, pref flips, recording start/stop, and pill hide.
    private func applyDictationHUDPresentation(for phase: DictationState.Phase? = nil) {
        let presentation = DictationHUDPresentation.from(
            phase: phase ?? dictationState.phase,
            persistent: prefs.persistentDictationHUD,
            temporarilyHidden: pillHiddenUntilNextDictation,
            isRecording: state.isRecording,
            pendingDeepLink: dictationState.pendingDeepLink != nil
        )
        dictationHUD?.apply(presentation)
    }

    /// Subtle audio cues around dictation (pref-gated): start, stop, and a
    /// success tone when text lands.
    private func playDictationSound(from oldPhase: DictationState.Phase, to newPhase: DictationState.Phase) {
        guard prefs.dictationSoundsEnabled else { return }
        func play(_ name: String, volume: Float = 0.35) {
            guard let sound = NSSound(named: name) else { return }
            sound.volume = volume
            sound.play()
        }
        switch (oldPhase, newPhase) {
        case (_, .listening):
            play("Pop")
        case (.listening, .transcribing), (.listening, .loadingModel):
            play("Tink")
        case (_, .done(let outcome)) where outcome.kind == .inserted:
            play("Glass", volume: 0.25)
        default:
            break
        }
    }

    private func applyAutoStopConfigFromPrefs() {
        autoStop.config = .from(
            silenceEnabled: prefs.autoStopEnabled,
            silenceThresholdMinutes: prefs.silenceThresholdMinutes,
            hardCapEnabled: prefs.hardCapEnabled,
            hardCapMinutes: prefs.hardCapMinutes
        )
        bridge.autoStopWarningSeconds = autoStop.config.warningSeconds
        bridge.autoStopThresholdMinutes = prefs.silenceThresholdMinutes
        updateMenuBarReadiness()
    }

    /// Poll the daemon for real speech-model state — fast (2s) until the
    /// model is confirmed loaded, then a slow heartbeat (60s) to catch idle
    /// exits and failures. Replaces the old hardcoded "Local STT ready".
    private func startSTTReadinessPolling() {
        sttReadinessTask?.cancel()
        sttReadinessTask = Task { [weak self] in
            var verified = UserDefaults.standard.bool(forKey: Self.sttModelVerifiedKey)
            while !Task.isCancelled {
                let socket = FileManager.default.fileExists(atPath: HarcSTTClient.defaultSocketPath)
                var status: DaemonStatus?
                if socket {
                    status = try? await HarcSTTClient().status()
                }
                let readiness = STTReadiness.from(
                    status: status,
                    expectedModelID: HarcVersion.sttEngineVersion,
                    modelVerifiedBefore: verified
                )
                if readiness == .ready, !verified {
                    verified = true
                    UserDefaults.standard.set(true, forKey: Self.sttModelVerifiedKey)
                }
                guard let self, !Task.isCancelled else { return }
                self.bridge.sttReady = readiness.isReady
                self.bridge.sttReadinessText = readiness.displayText
                self.bridge.sttDownloadProgress = readiness.progress
                try? await Task.sleep(for: .seconds(readiness.isReady ? 60 : 2))
            }
        }
    }

    private func updateMenuBarReadiness() {
        bridge.destinationReady = prefs.destinationFolderExists()
        bridge.destinationPath = prefs.destinationPath

        let activeSummarizer = ModelCatalog.descriptor(for: prefs.activeSummarizerID)
        let summarizerName = activeSummarizer?.tierDisplayName ?? activeSummarizer?.displayName ?? "Summarizer"
        let summarizerInstalled = modelStore.state(of: prefs.activeSummarizerID).isInstalled
        bridge.summarizerReady = summarizerInstalled && prefs.autoSummarizeEnabled
        bridge.summarizerInstalled = summarizerInstalled
        if !prefs.autoSummarizeEnabled {
            bridge.summarizerReadinessText = "\(summarizerName) · auto-summary off"
        } else if summarizerInstalled {
            bridge.summarizerReadinessText = "\(summarizerName) · auto-summary on"
        } else {
            bridge.summarizerReadinessText = "\(summarizerName) not installed"
        }

        bridge.speakerIDReady = prefs.speakerReIDEnabled
        bridge.speakerIDReadinessText = prefs.speakerReIDEnabled ? "Speaker ID enabled" : "Speaker ID disabled"

        bridge.notificationsReady = prefs.postStopNotificationEnabled
        bridge.notificationsReadinessText = prefs.postStopNotificationEnabled ? "Post-stop notifications enabled" : "Post-stop notifications off"

        bridge.accessibilityReady = AXIsProcessTrusted()
        bridge.accessibilityReadinessText = bridge.accessibilityReady ? "Paste permission granted" : "Paste needs Accessibility permission"

        updateCaptureReadiness()
    }

    /// Report whether capture can actually happen, not just whether it is
    /// permitted.
    ///
    /// The mic row was a constant — "Mic + system audio", never a warning —
    /// unless a live recording fell back mid-session. On a Mac with no input
    /// device (a Mac mini has no built-in microphone) that read "Capture
    /// ready" right up until recording failed. Permission granted and no
    /// hardware present are different answers and the panel has to tell them
    /// apart. Skipped while recording so this can't stomp the mic-only
    /// fallback notice that path sets.
    private func updateCaptureReadiness() {
        guard !state.isRecording else { return }

        let simulated = shouldUseUITestRecordingLoop
        bridge.captureInputState = CaptureInputState(
            permissionGranted: simulated || RecordingPermissionService.microphone.isGranted,
            micAvailable: simulated || (!bridge.availableMicrophones.isEmpty && bridge.selectedMicrophoneAvailable),
            systemAudioEnabled: prefs.systemAudioEnabled
        )
        guard bridge.captureInputState.permissionGranted else {
            bridge.captureReadinessText = "Microphone permission needed"
            bridge.captureReadinessWarning = true
            return
        }
        guard simulated || !bridge.availableMicrophones.isEmpty else {
            bridge.captureReadinessText = "No microphone connected"
            bridge.captureReadinessWarning = true
            return
        }
        guard bridge.captureInputState.micAvailable else {
            bridge.captureReadinessText = "\(bridge.selectedMicrophoneName) is disconnected"
            bridge.captureReadinessWarning = true
            return
        }
        bridge.captureReadinessText = prefs.systemAudioEnabled
            ? "\(bridge.selectedMicrophoneName) + system audio"
            : "\(bridge.selectedMicrophoneName) · mic only"
        bridge.captureReadinessWarning = false
    }

    private func startMicrophoneDeviceObservation() {
        guard microphoneDeviceObservers.isEmpty else { return }
        for name in [
            AVCaptureDevice.wasConnectedNotification,
            AVCaptureDevice.wasDisconnectedNotification,
        ] {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshMicrophoneDevices()
                }
            }
            microphoneDeviceObservers.append(observer)
        }
    }

    private func refreshMicrophoneDevices() {
        let devices = AudioInputDeviceCatalog.availableDevices()
        let selection = prefs.microphoneSelection
        let resolved = AudioInputDeviceCatalog.resolvedDevice(
            for: selection,
            devices: devices
        )
        bridge.availableMicrophones = devices
        bridge.microphoneSelection = selection
        bridge.systemDefaultMicrophoneName = devices.first(where: \.isSystemDefault)?.name
        bridge.selectedMicrophoneName = resolved?.name
            ?? selection.lastKnownName
            ?? "System Default"
        bridge.selectedMicrophoneAvailable = shouldUseUITestRecordingLoop || resolved != nil
        updateCaptureReadiness()
    }

    private func selectMicrophone(uid: String?) {
        guard !state.isActiveOrPreparing else { return }
        if let uid,
           let device = bridge.availableMicrophones.first(where: { $0.uid == uid }) {
            prefs.microphoneSelection = MicrophoneSelection(device: device)
        } else if uid == nil {
            prefs.microphoneSelection = .systemDefault
        }
    }

    /// Pre-roll contains audio from one declared route. Changing the primary
    /// microphone clears and restarts it instead of quietly mixing identities.
    private func restartPreRollForMicrophoneChange() {
        guard !isUITesting else {
            syncPreRollCapture()
            return
        }
        guard !state.isActiveOrPreparing, let capture = preRollCapture else {
            syncPreRollCapture()
            return
        }
        preRollCapture = nil
        preRollTicker?.invalidate()
        preRollTicker = nil
        bridge.preRollStatus = nil
        Task { [weak self] in
            await capture.stop()
            await MainActor.run { self?.syncPreRollCapture() }
        }
    }

    private func observeAutoStopPrefs() {
        // Republish on any change to the four auto-stop prefs.
        let combined = Publishers.CombineLatest4(
            prefs.$autoStopEnabled,
            prefs.$silenceThresholdMinutes,
            prefs.$hardCapEnabled,
            prefs.$hardCapMinutes
        )
        autoStopConfigObserver = combined
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyAutoStopConfigFromPrefs()
            }
    }

    private func observeAutoStopPhase() {
        autoStopPhaseObserver = autoStop.$phase
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                self?.bridge.autoStopPhase = phase
            }
    }

    /// Polls `NSWorkspace.frontmostApplication` once per second and forwards
    /// the display name to the bridge for the "Paste → [App]" button label.
    private func startFrontmostPolling() {
        frontmostPoller?.invalidate()
        frontmostPoller = Timer.scheduledTimer(
            timeInterval: 1.0,
            target: self,
            selector: #selector(updateFrontmostAppStatus),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func updateFrontmostAppStatus() {
        let app = NSWorkspace.shared.frontmostApplication
        let name = app?.localizedName
        let denied = PasteDenyList.isDenied(app?.bundleIdentifier, in: prefs.pasteDenyListBundleIDs)
        if bridge.frontmostAppName != name {
            bridge.frontmostAppName = name
        }
        if bridge.frontmostPasteDenied != denied {
            bridge.frontmostPasteDenied = denied
        }
    }

    /// Title chosen in Quick Capture before the recording exists. Applied to
    /// the row at ingest; `displayTitle` prefers it over the async suggested
    /// title, so there is no race with the post-stop suggester.
    private var pendingCaptureTitle: String?
    /// True while a Discard's 10-second undo window is open: the stop result
    /// is ingested normally (the audio is held one beat longer than the user
    /// thinks), but paste/tray/summary side effects are suppressed and the
    /// countdown decides whether the row survives.
    private var pendingDiscard = false
    private var discardCountdownTask: Task<Void, Never>?

    private func startRecording(title: String? = nil, includePreRoll: Bool = true) async {
        // `isPreparing` closes the re-entrancy window: this method suspends
        // during capture preparation and engine spin-up before `session` is
        // assigned, and a second trigger (hotkey double-press, meeting
        // detection, deep link) entering during that window used to start a
        // second session that overwrote the first — leaving an orphaned live
        // mic with no owner.
        guard session == nil, !state.isActiveOrPreparing, !bridge.recordingStopInFlight else { return }

        // Mutual exclusion: dictation and meeting capture share the mic and the
        // STT daemon; only one may hold the mic at a time.
        guard !dictationState.isActive else {
            bridge.reportPaste(.skipped, message: "Finish dictation before recording")
            return
        }

        // Resolve the persisted UID before spinning up the daemon or claiming
        // capture state. An explicit disconnected mic must never fall through
        // to whatever macOS currently calls default.
        refreshMicrophoneDevices()
        guard shouldUseUITestRecordingLoop || bridge.selectedMicrophoneAvailable else {
            bridge.captureReadinessWarning = true
            if quickCapturePanel?.isVisible != true {
                toggleQuickCapture()
            }
            return
        }

        // Guard: destination must resolve to an existing directory before
        // spinning up the session. Saves the user from a silent failure
        // when the destination has been deleted, renamed, or sits on an
        // unmounted external drive.
        guard prefs.destinationFolderExists() else {
            presentDestinationMissingAlert()
            return
        }

        state.markPreparing()
        stopRequestedDuringStart = false
        pendingCaptureTitle = title?.harcTrimmedNonEmpty
        pendingDiscard = false

        meetingState.clearAll()
        autoStop.resetPostStop()
        autoStoppedRecordingID = nil
        bridge.autoStopLastDurationText = nil
        stoppedFlashTask?.cancel()
        stoppedFlashTask = nil
        let startedAt = Date()

        if shouldUseUITestRecordingLoop {
            await startUITestRecording(at: startedAt)
            return
        }

        do {
            let warmupBeganAt = Date()
            recordingWarmup.start(operation: { [weak self, launcher] in
                await self?.preemptAutomaticSummaryForForegroundWork()
                _ = try await launcher.ensureRunning()
            }, onReady: {
                // Status responsiveness does not guarantee modelLoaded.
                let elapsed = Int(Date().timeIntervalSince(warmupBeganAt) * 1_000)
                FileHandle.standardError.write(Data(
                    "harc-recording: daemon_responsive_ms=\(elapsed)\n".utf8
                ))
            }, onFailure: { [weak self] error in
                FileHandle.standardError.write(Data(
                    "harc-recording: inference_warmup_failed type=\(String(reflecting: Swift.type(of: error)))\n".utf8
                ))
                self?.bridge.sttReady = false
                self?.bridge.sttReadinessText = "Transcription will retry when speech is available."
            })
            let client = HarcSTTClient()
            self.sttClient = client
            let transcriber = ChunkedTranscriber(
                client: client,
                diarizer: prefs.diarize ? client : nil,
                vadEnabled: prefs.vadEnabled,
                chunkDurationSeconds: prefs.chunkDurationSeconds,
                vocabulary: prefs.vocabulary
            )
            // System audio is a per-install choice now (Quick Capture exposes
            // it): when off, a disabled source declines permission and the
            // session's tested mic-only fallback path takes over — minus the
            // "needs permission" nag, which would be wrong for a choice.
            let systemAudioOn = prefs.systemAudioEnabled
            let systemSource: any SystemAudioCaptureSource = systemAudioOn
                ? SystemAudioCapture()
                : DisabledSystemAudioCapture()
            // Freeze publication at capture start. In particular, a custom
            // destination can disappear or the preference can change during a
            // long meeting; this recording still belongs to the destination
            // whose readiness check allowed it to start.
            let committer: any RecordingCommitter
            if let desktopClientRuntime {
                guard let localStore = store else {
                    throw MissingRecordingCommitter.CommitterMissingError()
                }
                committer = try desktopClientRuntime.makeRecordingCommitter(
                    localStore: localStore,
                    currentModelID: HarcDesktopLocalLibraryReprocessPlanner.currentModelID(
                        diarize: prefs.diarize,
                        vad: prefs.vadEnabled
                    ),
                    retryLocalProcessing: { [weak self, weak desktopClientRuntime] in
                        guard let self, let desktopClientRuntime,
                              self.desktopClientRuntime === desktopClientRuntime else { return }
                        self.scheduleClientRecoverAndSyncRetry(recordFailure: true)
                    }
                )
            } else {
                committer = StandaloneRecordingCommitter(
                    destination: RecordingDestination(
                        baseDirectory: prefs.destinationURL
                    )
                )
            }
            // Capture preparation may span a route change. Re-resolve System Default
            // at the last responsible moment so the displayed and opened route
            // describe the same device after a dock event during preparation.
            refreshMicrophoneDevices()
            let integritySessionID = UUID()
            captureIntegritySessionID = integritySessionID
            bridge.captureIntegrityWarning = nil
            let session = RecordingSession(
                mic: MicCapture(selection: prefs.microphoneSelection),
                systemAudio: systemSource,
                transcriber: transcriber,
                onWriteFailure: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.captureIntegritySessionID == integritySessionID else { return }
                        await self.handleRecordingWriteFailure(message)
                    }
                },
                onCaptureIssue: { [weak self] report in
                    Task { @MainActor in
                        guard let self, self.captureIntegritySessionID == integritySessionID else { return }
                        self.bridge.captureIntegrityWarning = report.warningText
                        if report.issues.contains(where: { $0.source == .microphone && $0.reason == .sourceStopped }),
                           self.state.isRecording || self.state.isPreparing {
                            await self.stopRecording(autoStopReason: nil)
                        }
                    }
                }
            )
            self.session = session
            self.sessionCommitter = committer

            // Pipe transcript updates into the UI.
            self.previewTask?.cancel()
            self.previewTask = Task { [weak self, transcriber] in
                for await update in await transcriber.updates {
                    await MainActor.run {
                        self?.state.appendPreview(update.joinedTextSoFar)
                        self?.bridge.markActiveTranscriptUpdate()
                    }
                }
            }

            // Hand the pre-roll ring over, if it has been listening. This both
            // stops the idle mic tap (the session is about to take the mic) and
            // clears the ring, so the same seconds can never be prepended twice.
            // Quick Capture can decline the banked audio; the ring is cleared
            // either way so those seconds can't resurface on a later start.
            let preRoll: [Int16]
            if includePreRoll {
                preRoll = await preRollCapture?.promote() ?? []
            } else {
                await preRollCapture?.clear()
                preRoll = []
            }
            preRollCapture = nil
            try await session.start(at: startedAt, preRoll: preRoll, prepareCapture: { source in
                try committer.prepareCapture(at: source)
            })
            let captureStartMS = Int(
                Date().timeIntervalSince(startedAt) * 1_000
            )
            FileHandle.standardError.write(Data(
                "harc-recording: request_to_capture_ms=\(captureStartMS) pre_roll_frames=\(preRoll.count)\n".utf8
            ))
            state.markStarted(at: startedAt)
            bridge.activeMicrophoneName = bridge.selectedMicrophoneName
            bridge.activeCaptureTitle = pendingCaptureTitle
            bridge.setActiveCaptureStatus(ActiveCaptureStatus(
                sourceState: systemAudioOn ? .micAndSystemAudio : .micOnly,
                cachePath: RecordingDestination.cacheDirectory().path,
                destinationPath: prefs.destinationPath,
                startedAt: startedAt
            ))
            bridge.captureInputState = CaptureInputState(systemAudioEnabled: systemAudioOn)
            bridge.captureReadinessWarning = false
            bridge.captureReadinessText = "\(bridge.activeMicrophoneName ?? bridge.selectedMicrophoneName) · "
                + (systemAudioOn ? "System audio on" : "Microphone only")
            autoStop.begin(
                session: session,
                startedAt: startedAt
            )
            // If system audio fell back to mic-only, surface a one-time
            // notice so the user knows other meeting participants will be
            // missing from the transcript. Gated to once per app session
            // (no nagging on every recording).
            if systemAudioOn, await session.systemAudioFellBack {
                bridge.captureInputState.systemAudioUnavailable = true
                bridge.captureReadinessText = "Microphone only · System audio unavailable"
                bridge.captureReadinessWarning = true
                bridge.updateActiveCaptureSource(.micOnly)
                if !hasShownMicOnlyNotice {
                    hasShownMicOnlyNotice = true
                    presentMicOnlyFallbackNotification()
                }
            }
            // A Stop that arrived mid-start was queued, not dropped: honor
            // it now that the session is fully up and can stop cleanly.
            if stopRequestedDuringStart {
                stopRequestedDuringStart = false
                await stopRecording(
                    autoStopReason: nil,
                    feedbackAlreadyStarted: bridge.recordingStopInFlight
                )
            }
        } catch {
            // session.start may have brought up mic / system-audio captures
            // BEFORE the throw. Abort (not stop) so a partial start doesn't
            // leave the mic running with no controller — and doesn't move a
            // near-empty junk WAV into the user's destination folder, where
            // launch-time ingest would resurrect it as a phantom row.
            stopRequestedDuringStart = false
            bridge.endRecordingStop()
            recordingWarmup.cancel()
            await self.session?.abort()
            self.session = nil
            self.sessionCommitter = nil
            presentError(error)
            resetUI()
        }
    }

    private func stopRecording(
        autoStopReason: AutoStopController.StopReason?,
        feedbackAlreadyStarted: Bool = false
    ) async {
        if feedbackAlreadyStarted {
            guard bridge.recordingStopInFlight else { return }
        } else {
            guard !bridge.recordingStopInFlight else { return }
        }
        state.markStopRequested()
        // Stop pressed while the start is still in flight: stopping now
        // would interleave with `session.start()` at its suspension points
        // and close the writer under the live session — the UI would show
        // a recording that persists nothing. Queue the intent instead;
        // startRecording honors it the moment the session is fully up.
        if state.isPreparing, !state.isRecording {
            stopRequestedDuringStart = true
            return
        }
        if !feedbackAlreadyStarted {
            bridge.beginRecordingStop()
        }
        defer {
            bridge.endRecordingStop()
            // Every exit path, not just the happy one. stopRecording returns
            // early on a stop timeout, a thrown error, and a nil result; if
            // pre-roll only resumed on success, one failed stop would silently
            // switch off a feature the user had enabled until the next launch.
            syncPreRollCapture()
        }

        // Sample modifier state NOW, before any await — by the time session.stop()
        // resolves (seconds later), the user may have released Shift. Also consume
        // the ⌥-click escape-hatch flag unconditionally so it can't leak into a
        // subsequent stop if session.stop() throws.
        let shiftHeldAtStopTrigger = NSEvent.modifierFlags.contains(.shift)
        let skipFromOptionClick = pendingSkipPaste
        pendingSkipPaste = false
        guard let session else {
            if shouldUseUITestRecordingLoop, state.isRecording {
                await stopUITestRecording(startedAt: uiTestRecordingStartedAt, autoStopReason: autoStopReason)
            }
            return
        }
        let committer: any RecordingCommitter = sessionCommitter ?? MissingRecordingCommitter()
        // Everything below is scoped to this exact recording. The timeout path
        // deliberately frees `self.session` so a new capture can begin while
        // this one finishes late; retaining shared title/discard/destination
        // state would let the two recordings corrupt one another's outcome.
        let captureTitle = pendingCaptureTitle
        let discarding = pendingDiscard
        self.sessionCommitter = nil
        let recoveryProtection = beginCacheRecoveryProtection()
        var protectionTransferredToLateTask = false
        defer {
            if !protectionTransferredToLateTask {
                endCacheRecoveryProtection(recoveryProtection)
            }
        }
        // Dead-man cap on how long stopRecording waits for capture finalization
        // and standalone publication. Publication used to live inside
        // `session.stop()`; keeping the whole stop -> commit pipeline inside
        // the race preserves that bound now that the responsibilities are
        // explicitly separated.
        // Finalize legitimately takes minutes on a long meeting (retry drain
        // is budgeted at 180 s, the full-WAV diarize IPC timeout at 300 s),
        // so the cap must sit above their sum — a 30 s cap used to route
        // perfectly healthy hour-long recordings into "Recovery needed" and
        // discard the finished result. The cap only trips on a genuine hang;
        // IPC-level hangs are already bounded by HarcSTTClient's kernel
        // receive timeouts, and mic + system-audio captures are stopped
        // synchronously at the top of session.stop(), so the macOS mic
        // indicator turns off immediately either way.
        //
        // Structure note: this is a first-resume-wins continuation, NOT a
        // racing throwing task group — a task group awaits all children
        // before returning, so a group can never actually unblock the UI
        // while stop is stuck (and `Task.value` awaits are not
        // cancellation-responsive either). On timeout the stop task keeps
        // running unstructured; if it completes later, its published result is
        // ingested then — never discarded.
        let publicationTask = Task {
            try await committer.stopAndCommit(session)
        }
        enum StopOutcome {
            case finished(RecordingCommitOutcome)
            case failed(Error)
            case timedOut
        }
        let outcome = await withCheckedContinuation { (cont: CheckedContinuation<StopOutcome, Never>) in
            let resumed = ResumeOnceGate()
            Task {
                do {
                    let r = try await publicationTask.value
                    if resumed.claim() { cont.resume(returning: .finished(r)) }
                } catch {
                    if resumed.claim() { cont.resume(returning: .failed(error)) }
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(Self.stopFinalizeCapSeconds))
                if resumed.claim() { cont.resume(returning: .timedOut) }
            }
        }

        let commitOutcome: RecordingCommitOutcome
        switch outcome {
        case .finished(let published):
            commitOutcome = published
        case .timedOut:
            // Finalize/publication didn't return within the cap — a genuine
            // hang, not an ordinary long finalize. Free the UI; the pipeline
            // keeps running in the background and retains exclusive recovery
            // ownership of the cache master. If it eventually finishes,
            // ingest the result then: audio that survived is never discarded.
            FileHandle.standardError.write(Data(
                "harc: stop publication exceeded \(Self.stopFinalizeCapSeconds)s; freeing UI, work continues in background\n".utf8
            ))
            self.session = nil
            state.markIdle()
            bridge.setActiveCaptureStatus(nil)
            // Capture sources stop synchronously at the front of the composed
            // task. Retire this generation's controller before allowing a new
            // recording; its eventual late ingest must never end the newer
            // generation's silence/hard-cap monitoring.
            autoStop.end(autoStopReason: autoStopReason)
            let timeoutRecoveryGeneration = presentStopTimeoutRecovery()
            resetUI()
            let lateShiftHeld = shiftHeldAtStopTrigger || skipFromOptionClick
            protectionTransferredToLateTask = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.endCacheRecoveryProtection(recoveryProtection) }
                do {
                    let outcome = try await publicationTask.value
                    self.clearStopRecovery(ifGeneration: timeoutRecoveryGeneration)
                    await self.handleRecordingCommitOutcome(
                        outcome,
                        captureTitle: captureTitle,
                        discarding: discarding,
                        shiftHeld: lateShiftHeld,
                        autoStopReason: autoStopReason,
                        late: true
                    )
                } catch {
                    self.presentCaptureRecovery(
                        title: "Recording completion failed",
                        message: "Harc could not finish or publish the recording, but its cache master was preserved.",
                        error: error
                    )
                }
            }
            return
        case .failed(let error):
            self.session = nil
            autoStop.end(autoStopReason: autoStopReason)
            presentCaptureRecovery(
                title: "Recording completion failed",
                message: "Harc could not finish or publish the recording, but any completed cache audio was preserved.",
                error: error
            )
            resetUI()
            return
        }
        await handleRecordingCommitOutcome(
            commitOutcome,
            captureTitle: captureTitle,
            discarding: discarding,
            shiftHeld: shiftHeldAtStopTrigger || skipFromOptionClick,
            autoStopReason: autoStopReason,
            late: false
        )
        previewTask?.cancel()
        previewTask = nil
        resetUI()
    }

    /// Mode-neutral handoff after a committer has accepted a capture.
    /// Standalone publication deliberately retains the mature local ingest
    /// pipeline. Deferred publication transfers durable ownership to the
    /// Client outbox, then local-first recovery mirrors the protected master
    /// into this Mac's Library independently of Host delivery.
    private func handleRecordingCommitOutcome(
        _ outcome: RecordingCommitOutcome,
        captureTitle: String?,
        discarding: Bool,
        shiftHeld: Bool,
        autoStopReason: AutoStopController.StopReason?,
        late: Bool
    ) async {
        switch outcome {
        case .standalonePublished(let capture, let result):
            let transcriptionFailed = capture.warnings.contains {
                if case .transcriptionFailed = $0 { return true }
                return false
            } || capture.transcript?.processingCoverage?.failedRanges.isEmpty == false
            await ingestStopResult(
                result,
                transcriptionFailed: transcriptionFailed,
                capturedStartedAt: capture.startedAt,
                capturedEndedAt: capture.endedAt,
                captureTitle: captureTitle,
                discarding: discarding,
                shiftHeld: shiftHeld,
                autoStopReason: autoStopReason,
                late: late
            )
            do {
                if let store, try await store.fetchByWavPath(result.wavURL.path) != nil {
                    finishPublicationCleanupInBackground(source: capture.localMasterURL)
                }
            } catch {
                FileHandle.standardError.write(Data(
                    "harc: publication cleanup remains recoverable: \(error.localizedDescription)\n".utf8
                ))
            }
        case .acceptedForDeferredPublication:
            // The Client committer mirrors this exact capture before returning.
            // Refresh now so a tray stop appears immediately even while an
            // older archive recovery pass continues in the background.
            await recordingsVM?.refresh()
            // This repeat-safe pass also covers a crash between durable
            // ClientState acceptance and local Library reconciliation.
            startClientRecoverAndSync(openActivity: false)
            if !late {
                state.markDeferredStop()
                autoStop.end(autoStopReason: autoStopReason)
            }
        }
    }

    /// The Library row is already durable. Cleanup can safely outlive this
    /// callback: interruption leaves the immutable intent for the next scan.
    private func finishPublicationCleanupInBackground(source: URL) {
        Task.detached(priority: .utility) {
            do { try RecordingPublication.load(for: source)?.finishLibraryCommit() }
            catch {
                FileHandle.standardError.write(Data(
                    "harc: publication cleanup remains recoverable: \(error.localizedDescription)\n".utf8
                ))
            }
        }
    }

    /// How long stopRecording waits before declaring finalize/publication
    /// hung. Must
    /// exceed the worst *healthy* finalize: tail-chunk transcribe (≤60 s) +
    /// finalize retry drain (≤180 s) + full-WAV diarize (≤300 s IPC timeout).
    private static let stopFinalizeCapSeconds = 600

    /// Everything that happens to a successfully stopped recording: state,
    /// library row, title/tags, embeddings, auto-paste, tray, auto-summary.
    /// `late: true` means the result arrived after the stop cap already
    /// reset the UI — persist and surface it, but don't touch live recording
    /// state and never synthesize a paste into whatever app is now frontmost.
    private func ingestStopResult(
        _ result: RecordingResult,
        transcriptionFailed: Bool,
        capturedStartedAt: Date,
        capturedEndedAt: Date,
        captureTitle: String?,
        discarding: Bool,
        shiftHeld: Bool,
        autoStopReason: AutoStopController.StopReason?,
        late: Bool
    ) async {
        if !late {
            state.markStopped(wavURL: result.wavURL, txtURL: result.txtURL, jsonURL: result.jsonURL)
        }
            let transcriptText = result.txtURL.flatMap { Self.transcriptBody(ofSidecarAt: $0) }
            let rec = Recording(
                wavPath: result.wavURL.path,
                txtPath: result.txtURL?.path,
                jsonPath: result.jsonURL?.path,
                startedAt: capturedStartedAt,
                endedAt: capturedEndedAt,
                title: captureTitle,
                transcriptText: transcriptText
            )
            var savedID: Int64? = nil
            savedID = await persistStoppedRecording(rec)
            if let transcriptText, let store = self.store {
                Task.detached { [store] in
                    let entities = TitleSuggester.extractEntities(from: transcriptText)
                    let suggestion = TitleSuggester.suggest(from: transcriptText)
                    guard suggestion != nil || !entities.isEmpty else { return }
                    guard let persisted = try? await store.fetchByWavPath(result.wavURL.path),
                          let id = persisted.id else { return }
                    if let suggestion { try? await store.updateSuggestedTitle(id: id, title: suggestion) }
                    if !entities.isEmpty { try? await store.updateTags(id: id, tags: entities) }
                }
            }

            // Persist speaker embeddings produced by the post-stop diarize pass
            // (already completed inside RecordingSession.stop / ChunkedTranscriber.finalize).
            // We defer begin() until after persistStoppedRecording so we have the
            // recording row ID. The status indicator appears a beat after stop — fine
            // for the post-stop UX window.
            if let id = savedID, let store = self.store {
                postProcessingState.begin(recordingID: id)
                let embeddings = result.speakerEmbeddings
                let diarizeErr = result.diarizationError
                Task { @MainActor [weak self, store, postProcessingState = self.postProcessingState] in
                    guard let self else { return }
                    if !embeddings.isEmpty {
                        do {
                            try await self.publishStandaloneSpeakerGeneration(recordingID: id, embeddings: embeddings, store: store)
                            await postProcessingState.succeed(recordingID: id, speakerCount: embeddings.count)
                            // Best-effort, non-blocking: surface speaker match suggestions.
                            Task.detached { [store] in
                                let engine = SpeakerSuggestionEngine(store: store, embedderKind: EmbedderKind.wespeakerV2)
                                try? await engine.suggestForRecording(recordingID: id)
                            }
                        } catch {
                            await postProcessingState.fail(recordingID: id, message: error.localizedDescription)
                        }
                    } else if let err = diarizeErr {
                        await postProcessingState.fail(recordingID: id, message: err)
                    } else {
                        // Diarize returned no speakers (e.g. diarize was disabled or
                        // the recording had no speech). Collapse immediately.
                        await postProcessingState.succeed(recordingID: id, speakerCount: 0)
                    }
                }
            }
            // A pending Discard still ingests (the audio is held for the undo
            // window), but none of the outward side effects fire — no paste
            // into the frontmost app, no tray, no summary spend.
            if discarding {
                if late {
                    scheduleLateDiscard(recordingID: savedID, wavPath: rec.wavPath)
                } else {
                    let duration = rec.endedAt.map {
                        formatAutoStopDuration($0.timeIntervalSince(rec.startedAt))
                    } ?? "recording"
                    startDiscardCountdown(
                        recordingID: savedID,
                        wavPath: rec.wavPath,
                        durationText: duration
                    )
                    autoStop.end(autoStopReason: autoStopReason)
                }
                return
            }
            if !late {
                runAutoPaste(for: rec, shiftHeld: shiftHeld)
            }
            // Show the post-stop outcome for every durable save. Copy/Paste
            // actions remain available only when transcript text exists.
            do {
                let trayBlob = ExportService.promptString(
                    for: rec,
                    includeSummary: prefs.includeSummaryInPrompt
                )
                bridge.trayState.show(
                    title: rec.displayTitle,
                    transcript: (transcriptText?.isEmpty == false) ? trayBlob : "",
                    recordingID: savedID,
                    wavPath: rec.wavPath,
                    outcome: transcriptionFailed
                        ? .init(kind: .savedWithWarnings, title: "Audio saved, transcript incomplete",
                                detail: "Re-transcribe in Settings → Transcription.")
                        : .savedSafely(title: rec.displayTitle, wavPath: rec.wavPath)
                )
            }
            // Step 3 · Land: the library comes forward with the new
            // recording. Only for user-triggered stops of a real recording —
            // auto-stop fires when the user walked away, and yanking a window
            // over whatever they're doing then would be hostile.
            if !late, autoStopReason == nil {
                openSavedRecording(savedID)
            }
            await enqueueAutoSummaryAfterStop(recordingID: savedID)
            if !late {
                autoStoppedRecordingID = savedID
                bridge.autoStopLastDurationText = rec.endedAt.map { formatAutoStopDuration($0.timeIntervalSince(rec.startedAt)) }
                autoStop.end(autoStopReason: autoStopReason)
                if let autoStopReason, prefs.postStopNotificationEnabled {
                    AutoStopNotification.post(
                        reason: autoStopReason,
                        duration: rec.endedAt.map { $0.timeIntervalSince(rec.startedAt) },
                        thresholdMinutes: prefs.silenceThresholdMinutes,
                        recordingID: savedID
                    )
                }
            }
    }

    private func resetUI() {
        recordingWarmup.cancel()
        session = nil
        sessionCommitter = nil
        pendingCaptureTitle = nil
        pendingDiscard = false
        state.markIdle()
        bridge.setActiveCaptureStatus(nil)
        bridge.activeCaptureTitle = nil
        resumeDeferredBootstrapRecoveryScanIfPossible()
    }

    // MARK: - Recording island

    /// The island exists exactly while a recording (or its save/discard
    /// tail) does. Visibility follows three published signals; size follows
    /// the pill's hover state.
    private func setupRecordingIsland() {
        guard !isUITesting || shouldShowCaptureSurfacesForUITest else { return }
        let island = RecordingIslandPanel(
            rootView: RecordingIslandView(
                bridge: bridge,
                recordingState: state,
                model: recordingIslandModel
            ),
            isLibraryFrontmost: { [weak self] in
                self?.harcWindow?.window?.isKeyWindow ?? false
            }
        )
        recordingIsland = island

        state.$isRecording
            .removeDuplicates()
            .sink { [weak self] _ in self?.syncIslandVisibility() }
            .store(in: &islandObservers)
        state.$isPreparing
            .removeDuplicates()
            .sink { [weak self] _ in self?.syncIslandVisibility() }
            .store(in: &islandObservers)
        bridge.$recordingStopInFlight
            .removeDuplicates()
            .sink { [weak self] _ in self?.syncIslandVisibility() }
            .store(in: &islandObservers)
        bridge.$discardCountdown
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] _ in self?.syncIslandVisibility() }
            .store(in: &islandObservers)
        recordingIslandModel.$expanded
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.recordingIsland?.refit() }
            .store(in: &islandObservers)
    }

    private func syncIslandVisibility() {
        // Deferred AND re-read: the Combine sinks fire on willSet, when the
        // published properties still hold their old values — a verdict
        // computed in the sink is one transition stale (the island hid on
        // start and showed on stop). Deciding inside the deferred Task reads
        // settled state, and also lets SwiftUI swap the pill content before
        // the panel measures its fitting size.
        Task { @MainActor [weak self] in
            guard let self, let island = self.recordingIsland else { return }
            let shouldShow = self.state.isRecording
                || self.state.isPreparing
                || self.bridge.recordingStopInFlight
                || self.bridge.discardCountdown != nil
            FileHandle.standardError.write(Data(
                "harc-island: sync shouldShow=\(shouldShow) rec=\(self.state.isRecording) prep=\(self.state.isPreparing) stop=\(self.bridge.recordingStopInFlight)\n".utf8
            ))
            if shouldShow {
                island.show()
                island.refit()
            } else {
                self.recordingIslandModel.expanded = false
                island.hide()
            }
        }
    }

    // MARK: - Quick Capture

    private func registerQuickCaptureHotkey() {
        KeyboardShortcuts.onKeyDown(for: .quickCapture) { [weak self] in
            Task { @MainActor in self?.toggleQuickCapture() }
        }
    }

    private func toggleQuickCapture() {
        // Quick Capture is about starting; while a recording runs the island
        // owns the screen. The instant path (⌃⌥R) still stops as always.
        guard !state.isActiveOrPreparing else { return }
        if quickCapturePanel?.isVisible == true {
            dismissQuickCapture()
            return
        }
        let banked = bridge.preRollStatus.flatMap { status -> String? in
            guard case .listening(let seconds) = status, seconds >= 1 else { return nil }
            return MenuBarPanelView.formatBanked(seconds)
        }
        let panel = QuickCapturePanel(
            rootView: QuickCaptureView(
                prefs: prefs,
                bridge: bridge,
                bankedText: banked,
                onStart: { [weak self] title, includePreRoll in
                    guard let self else { return }
                    self.dismissQuickCapture()
                    Task { await self.startRecording(title: title, includePreRoll: includePreRoll) }
                },
                onCancel: { [weak self] in self?.dismissQuickCapture() }
            )
            .environmentObject(prefs),
            onDismiss: { [weak self] in self?.dismissQuickCapture() }
        )
        quickCapturePanel = panel
        panel.show()
    }

    private func dismissQuickCapture() {
        quickCapturePanel?.hide()
        quickCapturePanel = nil
    }

    // MARK: - Discard with undo

    /// Discard the running recording. Not an abort: the stop path runs and
    /// the audio is ingested (held one beat longer than the user thinks),
    /// but outward side effects are suppressed and a 10-second undo window
    /// on the island decides whether the row survives. Undo costs nothing;
    /// expiry routes through the tested deletion service.
    private func discardRecording() async {
        guard state.isActiveOrPreparing, !pendingDiscard else { return }
        pendingDiscard = true
        await stopRecording(autoStopReason: nil)
    }

    private func startDiscardCountdown(recordingID: Int64?, wavPath: String, durationText: String) {
        discardCountdownTask?.cancel()
        bridge.discardCountdown = DiscardCountdown(durationText: durationText, secondsRemaining: 10)
        discardCountdownTask = Task { [weak self] in
            for remaining in stride(from: 9, through: 0, by: -1) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if remaining > 0 {
                    self.bridge.discardCountdown?.secondsRemaining = remaining
                } else {
                    self.bridge.discardCountdown = nil
                    await self.finalizeDiscard(recordingID: recordingID, wavPath: wavPath)
                }
            }
        }
    }

    /// A result that arrives after the stop timeout belongs to an older capture
    /// generation. Honor its pending discard without replacing the visible
    /// undo countdown (or cancellation task) of a newer recording.
    private func scheduleLateDiscard(recordingID: Int64?, wavPath: String) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self else { return }
            await self.finalizeDiscard(recordingID: recordingID, wavPath: wavPath)
        }
    }

    private func undoDiscard() {
        discardCountdownTask?.cancel()
        discardCountdownTask = nil
        guard bridge.discardCountdown != nil else { return }
        bridge.discardCountdown = nil
        // The row already exists with side effects suppressed — surviving is
        // just not deleting. Summaries catch up via the launch scan.
    }

    private func finalizeDiscard(recordingID: Int64?, wavPath: String) async {
        guard let store else { return }
        let rec: Recording?
        if let recordingID {
            rec = try? await store.fetch(id: recordingID)
        } else {
            rec = try? await store.fetchByWavPath(wavPath)
        }
        guard let rec else { return }
        try? await RecordingDeletionService(store: store).delete(recording: rec)
    }

    /// First live-audio write failure (disk full, cache volume vanished).
    /// Stop immediately — every further minute would be silently dropped —
    /// then say what happened over the stop tray's "Saved safely", because
    /// only the audio captured *before* the failure was saved.
    private func handleRecordingWriteFailure(_ message: String) async {
        guard state.isActiveOrPreparing else { return }
        FileHandle.standardError.write(Data(
            "harc: stopping recording after write failure: \(message)\n".utf8
        ))
        let recoveryGenerationBeforeStop = stopRecoveryPresentationGeneration
        await stopRecording(autoStopReason: nil)
        // A finalize/publication failure already surfaced the truthful
        // Recovery-needed outcome. Do not overwrite it with "saved" merely
        // because this stop originated from a live write failure.
        guard recoveryGenerationBeforeStop == stopRecoveryPresentationGeneration else { return }
        bridge.trayState.showOutcome(
            title: "Recording stopped early",
            outcome: StopOutcome(
                kind: .savedWithWarnings,
                title: "Recording stopped early",
                detail: "Harc couldn't keep writing audio (\(message)). Audio captured before the failure was saved. Check free disk space."
            )
        )
    }

    @discardableResult
    private func beginCacheRecoveryProtection() -> UUID {
        let token = UUID()
        cacheRecoveryProtectionTokens.insert(token)
        return token
    }

    private func endCacheRecoveryProtection(_ token: UUID) {
        cacheRecoveryProtectionTokens.remove(token)
        resumeDeferredBootstrapRecoveryScanIfPossible()
    }

    private var isCacheRecoveryProtected: Bool {
        state.isActiveOrPreparing || !cacheRecoveryProtectionTokens.isEmpty
    }

    @discardableResult
    private func showStopRecovery(_ info: StopRecoveryInfo) -> UInt64 {
        stopRecoveryPresentationGeneration &+= 1
        bridge.showStopRecovery(info)
        return stopRecoveryPresentationGeneration
    }

    private func clearStopRecovery(ifGeneration expectedGeneration: UInt64? = nil) {
        if let expectedGeneration,
           expectedGeneration != stopRecoveryPresentationGeneration {
            return
        }
        // Clearing is itself a new generation so a second late task retaining
        // the old value cannot clear a card presented afterward.
        stopRecoveryPresentationGeneration &+= 1
        bridge.clearStopRecovery()
    }

    private func presentRecoveryBusy() {
        // A timeout already owns a more useful recovery card and generation.
        // Replacing it merely because the user pressed Retry would prevent the
        // eventual late success from clearing its own card.
        guard cacheRecoveryProtectionTokens.isEmpty else { return }
        let captureIsLive = state.isActiveOrPreparing
        showStopRecovery(StopRecoveryInfo(
            title: captureIsLive ? "Recording in progress" : "Finalization still running",
            message: captureIsLive
                ? "Recovery scans the cache folder, and the current recording lives there until it finishes. Stop the recording, then try again."
                : "Harc is still finalizing or publishing a recording from the cache. Wait for it to finish before starting recovery.",
            cacheDirectoryPath: RecordingDestination.cacheDirectory().path
        ))
    }

    private func presentCaptureRecovery(title: String, message: String, error: Error) {
        let detail = "\(message) \(error.localizedDescription)"
        FileHandle.standardError.write(Data(
            "harc: \(title.lowercased()): \(error.localizedDescription)\n".utf8
        ))
        bridge.trayState.showOutcome(
            title: "Recovery needed",
            outcome: .recoveryNeeded(detail: detail)
        )
        showStopRecovery(StopRecoveryInfo(
            title: title,
            message: detail,
            cacheDirectoryPath: RecordingDestination.cacheDirectory().path
        ))
    }

    private func resumeDeferredBootstrapRecoveryScanIfPossible() {
        guard bootstrapRecoveryScanDeferred,
              !isCacheRecoveryProtected,
              let recoveryQueue else { return }
        bootstrapRecoveryScanDeferred = false
        Task { @MainActor [weak self, recoveryQueue] in
            guard let self else { return }
            // Capture may have restarted between scheduling and execution.
            guard !self.isCacheRecoveryProtected else {
                self.bootstrapRecoveryScanDeferred = true
                return
            }
            try? await recoveryQueue.scanCache(
                cacheDirectory: RecordingDestination.cacheDirectory(),
                destinationDirectory: self.prefs.destinationURL
            )
            await self.refreshRecoveryArtifacts()
        }
    }

    @discardableResult
    private func presentStopTimeoutRecovery() -> UInt64 {
        let cacheDirectory = RecordingDestination.cacheDirectory()
        bridge.trayState.showOutcome(
            title: "Recovery needed",
            outcome: .recoveryNeeded(detail: "Audio capture stopped, but finishing or publishing timed out. The cache master remains protected while Harc keeps trying.")
        )
        return showStopRecovery(StopRecoveryInfo(
            title: "Recording completion is still running",
            message: "Audio capture stopped, but Harc timed out while finishing or publishing it. The cache master remains protected until that work exits.",
            cacheDirectoryPath: cacheDirectory.path
        ))
    }

    private func retryStopRecovery() async {
        guard let store else {
            openSettings()
            return
        }

        // Never scan the cache while a recording is live or starting: the
        // in-progress rolling WAV has no DB row yet, so the scan would
        // classify it as an interrupted recording — and recovery *deletes
        // the source WAV* after copying, killing the live session's file
        // out from under the writer.
        guard !isCacheRecoveryProtected else {
            presentRecoveryBusy()
            return
        }

        let cacheDirectory = RecordingDestination.cacheDirectory()
        showStopRecovery(StopRecoveryInfo(
            title: "Retrying recovery",
            message: "Checking cached recording files and importing anything complete enough to recover.",
            cacheDirectoryPath: cacheDirectory.path,
            isRecovering: true
        ))

        do {
            let queue = recoveryQueue ?? RecoveryQueue(fileURL: RecoveryQueue.defaultURL(), store: store)
            recoveryQueue = queue
            try await queue.scanCache(cacheDirectory: cacheDirectory, destinationDirectory: prefs.destinationURL)
            // A recording may have entered stop/finalize while the scan actor
            // was suspended. Scanning only queues metadata; never cross into
            // the destructive recover step once a cache owner is protected.
            guard !isCacheRecoveryProtected else {
                presentRecoveryBusy()
                await refreshRecoveryArtifacts()
                return
            }
            let pending = try await queue.fetchAll().filter { artifact in
                artifact.status == .pending || artifact.status == .failed || artifact.status == .skipped
            }
            var recoveredCount = 0
            for artifact in pending {
                let recovered = try await queue.recover(id: artifact.id)
                if recovered.status == .recovered {
                    recoveredCount += 1
                }
            }
            await refreshRecoveryArtifacts()
            let ingestor = RecordingIngestor(baseDirectory: prefs.destinationURL, store: store)
            _ = try? await ingestor.ingestAll()
            if recoveredCount > 0 {
                showStopRecovery(StopRecoveryInfo(
                    title: "Recovered \(recoveredCount) recording\(recoveredCount == 1 ? "" : "s")",
                    message: "Recovered audio was moved into your recordings folder and added to the Library.",
                    cacheDirectoryPath: cacheDirectory.path
                ))
                openLibrary()
            } else {
                showStopRecovery(StopRecoveryInfo(
                    title: "No recoverable files yet",
                    message: "Finalization may still be running. You can try again, reveal the cache, or restart Harc to retry recovery automatically.",
                    cacheDirectoryPath: cacheDirectory.path
                ))
            }
        } catch {
            showStopRecovery(StopRecoveryInfo(
                title: "Recovery failed",
                message: error.localizedDescription,
                cacheDirectoryPath: cacheDirectory.path
            ))
        }
    }

    private func recoverRecoveryArtifact(id: String) async {
        guard !isCacheRecoveryProtected else {
            presentRecoveryBusy()
            return
        }
        guard let queue = recoveryQueue else { return }
        _ = try? await queue.recover(id: id)
        await refreshRecoveryArtifacts()
        openLibrary()
    }

    private func discardRecoveryArtifact(id: String) async {
        guard let queue = recoveryQueue else { return }
        _ = try? await queue.discard(id: id)
        await refreshRecoveryArtifacts()
    }

    private func revealRecoveryArtifact(id: String) {
        guard let artifact = bridge.recoveryArtifacts.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([artifact.sourceURL])
    }

    private func refreshRecoveryArtifacts() async {
        guard let recoveryQueue else { return }
        do {
            bridge.setRecoveryArtifacts(try await recoveryQueue.fetchAll())
        } catch {
            // Keep the last known inbox rather than making a metadata failure
            // look like all recordings were recovered or discarded.
            showStopRecovery(StopRecoveryInfo(
                title: "Recovery information unavailable",
                message: "Harc could not read recovery information. Your cached audio has not been deleted. Retry recovery after resolving the storage problem. \(error.localizedDescription)",
                cacheDirectoryPath: RecordingDestination.cacheDirectory().path
            ))
        }
    }

    // MARK: - Meeting detection

    private func setupMeetingDetector() {
        guard prefs.meetingDetectionEnabled else { return }
        guard detector == nil else { return }
        let d = MeetingDetector(
            workspace: SystemWorkspace.shared,
            isGloballyEnabled: { [weak self] in self?.prefs.meetingDetectionEnabled ?? false },
            isAppEnabled: { [weak self] app in self?.prefs.meetingAppEnabled[app.id] ?? true },
            isRecordingInProgress: { [weak self] in self?.state.isActiveOrPreparing ?? false }
        )
        d.delegate = self
        d.start()
        detector = d
    }

    private func tearDownMeetingDetector() {
        detector?.stop()
        detector = nil
        meetingState.clearAll()
        for app in MeetingCatalog.builtIn {
            notificationPresenter.withdraw(bundleID: app.bundleID)
            for alias in app.aliasBundleIDs { notificationPresenter.withdraw(bundleID: alias) }
        }
    }

    private func registerTerminateWatchdog() {
        terminateToken = SystemWorkspace.shared.addDidTerminateObserver { [weak self] bundleID in
            Task { @MainActor in
                self?.meetingState.clear(bundleID: bundleID)
                self?.notificationPresenter.withdraw(bundleID: bundleID)
            }
        }
    }

    private func observeMeetingDetectionPref() {
        prefs.$meetingDetectionEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled { self.setupMeetingDetector() } else { self.tearDownMeetingDetector() }
            }
            .store(in: &cancellables)
    }

    private func observeMeetingStateForPulse() {
        meetingState.$pendingBundleIDs
            .receive(on: DispatchQueue.main)
            .sink { _ in
                // Pulse state is reflected by the SwiftUI MenuBarExtra label.
            }
            .store(in: &cancellables)
    }

    /// Observes post-processing state for side-effects (future: could drive
    /// a badge or notification). The SwiftUI MenuBarExtra label drives the
    /// visual indicator now.
    private func observePostProcessingState() {
        postProcessingState.$current
            .receive(on: DispatchQueue.main)
            .sink { _ in
                // Post-processing state is reflected by the SwiftUI MenuBarExtra label.
            }
            .store(in: &cancellables)
    }

    /// Builds a `SuggestionsProvider` closure scoped to this recording —
    /// returns the top matches for a given speaker index, or an empty array
    /// when the re-ID feature is off or no embedding was stored.
    private func reIDSuggestionsProvider(
        for recording: Recording
    ) -> SpeakerNameEditor.SuggestionsProvider? {
        guard prefs.speakerReIDEnabled,
              let service = speakerReIDService,
              let store = store,
              let recordingID = recording.id else {
            return nil
        }
        return { speakerIndex in
            // Read embeddingDim inside the async closure so the actor hop is valid.
            let embeddingDim = await service.embeddingDim
            guard let row = try? await store.speakerEmbedding(
                recordingID: recordingID,
                speakerIndex: speakerIndex
            ) else { return [] }
            guard let query = EmbeddingBlob.decode(row.embedding, expectedDim: embeddingDim) else {
                return []
            }
            return (try? await service.suggestions(
                for: query,
                excludingRecording: recordingID
            )) ?? []
        }
    }

    private func openSavedRecording(_ id: Int64?) {
        bridge.requestedLibraryRecordingID = id
        openLibrary()
    }

    private func openDetail(for recording: Recording) {
        openSavedRecording(recording.id)
    }

    private func openLastRecordingFromTray() async {
        guard let store else {
            openLibrary()
            return
        }

        if let id = trayState.lastRecordingID,
           let recording = try? await store.fetch(id: id) {
            openDetail(for: recording)
            return
        }

        if let wavPath = trayState.lastWavPath,
           let recording = try? await store.fetchByWavPath(wavPath) {
            openDetail(for: recording)
            return
        }

        openLibrary()
    }


    /// Audio is already durable. A preparation/identity/publication failure remains
    /// a visible processing failure and must never undo the recording commit.
    private func publishStandaloneSpeakerGeneration(recordingID: Int64,
        embeddings: [HarcCore.SpeakerEmbeddingRow], store: RecordingStore,
        diarization: DiarizeResult? = nil, expectedRevision: EntityRevision? = nil,
        expectedArtifactSHA256: Data? = nil, transcriptOverride: SessionTranscript? = nil,
        transcriptionModelID: String? = nil, expectedAudio: HarcStandaloneAudioIdentity? = nil) async throws {
        guard let recording = try await store.fetch(id: recordingID),
              recording.jsonPath != nil || transcriptOverride != nil else {
            throw StoreError.invalidData("The recording has no structured speaker transcript")
        }
        if let expectedRevision, recording.revision != expectedRevision {
            throw StoreError.invalidData("The recording changed while identifying speakers")
        }
        let hasEvidence = try await store.hasLocalSpeakerEvidence()
        let manager = InstallationIdentityManager(keyStore: KeychainSoftwareInstallationKeyStore(
            service: "com.harc.Harc.local-speaker.installation-identity", account: "device-p256-signing-v1", domain: .legacyMacOS))
        let resolution = try await manager.resolve(evidence: InstallationIdentityEvidence(
            hasPriorIdentityState: hasEvidence, hasIdentityBoundCaptures: hasEvidence))
        guard case .available(let identity, _) = resolution else {
            throw StoreError.invalidData("The local speaker identity is unavailable; existing voice evidence was preserved")
        }
        let prepared = try await Task.detached(priority: .utility) {
            let original = try recording.jsonPath.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            let originalDigest = original.map { Data(SHA256.hash(data: $0)) }
            if let expectedArtifactSHA256, originalDigest != expectedArtifactSHA256 {
                throw StoreError.invalidData("The transcript changed while identifying speakers")
            }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
            let storedTranscript = try original.map { try decoder.decode(SessionTranscript.self, from: $0) }
            guard var transcript = transcriptOverride ?? storedTranscript else {
                throw StoreError.invalidData("The recording has no structured speaker transcript")
            }
            if let diarization { transcript = HarcStandaloneSpeakerGeneration.applying(diarization, to: transcript) }
            transcript.audioPath = recording.wavPath
            let generation = try HarcStandaloneSpeakerGeneration.prepare(transcript: transcript,
                embeddings: embeddings, canonicalID: recording.canonicalID, producerDeviceID: identity.deviceID,
                expectedAudio: expectedAudio)
            return (generation, originalDigest)
        }.value
        try Task.checkCancellation()
        try await store.publishLocalSpeakerGeneration(recordingID: recordingID, expectedRevision: recording.revision,
            expectedArtifactSHA256: prepared.1, canonicalPCMHash: prepared.0.canonicalPCMHash,
            canonicalFrames: prepared.0.canonicalFrames, structuredTranscriptData: prepared.0.structuredTranscriptData,
            snapshots: prepared.0.snapshots, transcriptText: transcriptionModelID == nil ? nil : transcriptOverride?.joinedText,
            transcriptionModelID: transcriptionModelID)
    }

    /// Called by the "Identify speakers" / "Retry" buttons in the inspector panel
    /// and the panel post-stop tray. Runs a fresh full-WAV diarize pass against
    /// the recording's on-disk WAV, persists embeddings, and updates postProcessingState.
    func runIdentifySpeakers(recordingID: Int64) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let store = self.store else {
                postProcessingState.fail(recordingID: recordingID, message: "Recording database is not available")
                return
            }
            guard let recording = try? await store.fetch(id: recordingID) else {
                postProcessingState.fail(recordingID: recordingID, message: "Recording not found")
                return
            }
            postProcessingState.begin(recordingID: recordingID)
            do {
                guard let path = recording.jsonPath else { throw StoreError.invalidData("The recording has no structured transcript") }
                let originalDigest = try await Task.detached(priority: .utility) {
                    Data(SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))))
                }.value
                let audioIdentity = try await Task.detached(priority: .utility) {
                    try HarcStandaloneAudioIdentity.capture(URL(fileURLWithPath: recording.wavPath))
                }.value
                let socketPath = try await launcher.ensureRunning()
                let client = HarcSTTClient(socketPath: socketPath)
                self.sttClient = client
                let result = try await client.diarize(audioPath: recording.wavPath)
                try Task.checkCancellation()
                try await publishStandaloneSpeakerGeneration(recordingID: recordingID,
                    embeddings: result.speakers, store: store, diarization: result,
                    expectedRevision: recording.revision, expectedArtifactSHA256: originalDigest, expectedAudio: audioIdentity)
                postProcessingState.succeed(recordingID: recordingID, speakerCount: result.speakers.count)
                // Best-effort, non-blocking: surface speaker match suggestions.
                Task.detached { [store] in
                    let engine = SpeakerSuggestionEngine(store: store, embedderKind: EmbedderKind.wespeakerV2)
                    try? await engine.suggestForRecording(recordingID: recordingID)
                }
            } catch {
                postProcessingState.fail(recordingID: recordingID, message: error.localizedDescription)
            }
        }
    }

    private func deleteRecording(recording: Recording) {
        guard let vm = recordingsVM else { return }
        Task { @MainActor [weak self] in
            do {
                try await vm.delete(recording: recording)
            } catch {
                self?.presentDeleteFailure(recording: recording, error: error)
            }
        }
    }

    private func presentError(_ error: Error, title: String = "Couldn’t start recording") {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func presentDeleteFailure(recording: Recording, error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not delete recording"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Reveal File")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: recording.wavPath)])
        }
    }

    private func presentLibraryUnavailable(_ reason: String) {
        let alert = NSAlert()
        alert.messageText = "Library is not ready"
        alert.informativeText = reason
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Media import

    /// Import audio/video files: convert → transcribe (diarized) → library.
    /// Files process sequentially; a live recording or dictation blocks the
    /// whole batch (they'd compete for the STT daemon and confuse readiness).
    /// The transcript body from a sidecar, without the OKF wrapper.
    ///
    /// The sidecar used to be a plain `.txt` of the transcript, so both ingest
    /// paths read it whole and stored it. Since `.md` became the canonical
    /// artifact that same read stores an entire OKF document — YAML
    /// frontmatter, `## Summary`, `## Action Items` and all — into
    /// `transcript_text`. The detail pane then rendered `type: Meeting
    /// Transcript` and `resource: ./…wav` as if they were speech, search
    /// indexed the frontmatter, and the row stopped being the source the
    /// document is projected from and became a copy of it.
    ///
    /// Falls back to the raw contents so a pre-OKF `.txt` still ingests.
    static func transcriptBody(ofSidecarAt url: URL) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return OKFMarkdown.extractTranscript(from: raw) ?? raw
    }

    /// File › Import…: the app-level entry to media import, replacing the
    /// Library toolbar button. Opens the Library first so progress and the
    /// resulting row have somewhere to land.
    @objc private func presentImportOpenPanel(_ sender: Any?) {
        openLibrary()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaImportService.supportedExtensions
            .compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.message = "Choose audio or video files to transcribe"
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            self?.importMediaFiles(panel.urls)
        }
    }

    func importMediaFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !state.isActiveOrPreparing, !dictationState.isActive else {
            for url in urls {
                importState.skip(source: url, message: "Finish recording or dictation before importing files.")
            }
            return
        }
        guard prefs.destinationFolderExists() else {
            for url in urls {
                importState.skip(source: url, message: "Choose a recording folder before importing.")
            }
            presentDestinationMissingAlert()
            return
        }

        // New files join the queue; a running batch picks them up.
        pendingImports.append(contentsOf: urls)
        guard importTask == nil else { return }

        importTask = Task { [weak self] in
            defer { self?.importTask = nil }
            while let next = self?.dequeueImport() {
                await self?.importOneMediaFile(next.url, queuedAfter: next.remaining)
            }
            self?.importState.allDone()
        }
    }

    private func dequeueImport() -> (url: URL, remaining: Int)? {
        guard !pendingImports.isEmpty else { return nil }
        let url = pendingImports.removeFirst()
        return (url, pendingImports.count)
    }

    /// Cancel the in-flight import batch: the current file stops at its next
    /// cancellation point (partial artifacts cleaned up), queued files drop.
    func cancelImport() {
        for url in pendingImports { importState.skip(source: url, message: "Batch cancelled.") }
        pendingImports.removeAll()
        importTask?.cancel()
        importState.cancelAll()
    }

    private func importOneMediaFile(_ source: URL, queuedAfter: Int) async {
        importState.begin(source: source, queued: queuedAfter)
        do {
            _ = try await launcher.ensureRunning()
            let client = HarcSTTClient()
            let service = MediaImportService(
                client: client,
                diarizer: prefs.diarize ? client : nil,
                destination: RecordingDestination(baseDirectory: prefs.destinationURL)
            )
            let importState = self.importState
            let result = try await service.importFile(
                source: source,
                options: MediaImportService.Options(
                    diarize: prefs.diarize,
                    vadEnabled: prefs.vadEnabled,
                    chunkDurationSeconds: prefs.chunkDurationSeconds,
                    vocabulary: prefs.vocabulary
                ),
                progress: { progress in
                    Task { @MainActor in
                        importState.update(
                            phaseText: progress.phase.rawValue,
                            fraction: progress.fraction
                        )
                    }
                }
            )

            // Same ingest shape as stopRecording: library row keyed by the
            // final WAV path; title = the original filename.
            let rec = result.recording
            let transcriptText = rec.txtURL.flatMap { Self.transcriptBody(ofSidecarAt: $0) }
            let startedAt = rec.wavURL.startedAtFromHarcPath() ?? Date()
            var row = Recording(
                wavPath: rec.wavURL.path,
                txtPath: rec.txtURL?.path,
                jsonPath: rec.jsonURL?.path,
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(result.durationSeconds),
                transcriptText: transcriptText
            )
            row.title = result.originalTitle
            let savedID = await persistStoppedRecording(row)
            guard savedID != nil else {
                importState.fail(message: "Audio was saved but couldn’t be added to the Library. Open Recovery in Activity.", canRetry: false)
                return
            }
            if let source = result.publicationSourceURL {
                finishPublicationCleanupInBackground(source: source)
            }

            // Same post-ingest extras a live recording gets.
            if let id = savedID, let store = self.store, !rec.speakerEmbeddings.isEmpty {
                let embeddings = rec.speakerEmbeddings
                postProcessingState.begin(recordingID: id)
                Task { @MainActor [weak self, store] in
                    guard let self else { return }
                    do {
                        try await self.publishStandaloneSpeakerGeneration(recordingID: id, embeddings: embeddings, store: store)
                        self.postProcessingState.succeed(recordingID: id, speakerCount: embeddings.count)
                        let engine = SpeakerSuggestionEngine(store: store, embedderKind: EmbedderKind.wespeakerV2)
                        try? await engine.suggestForRecording(recordingID: id)
                    } catch {
                        self.postProcessingState.fail(recordingID: id, message: error.localizedDescription)
                    }
                }
            }
            await enqueueAutoSummaryAfterStop(recordingID: savedID)
            importState.finish()
        } catch is CancellationError {
            // User-cancelled — cancelImport() already reset the banner.
        } catch {
            importState.fail(
                message: "\(source.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }

    /// Post-save bookkeeping for a freshly captured recording: stamp which
    /// engine transcribed it, and index it for search.
    ///
    /// The provenance stamp matters as much as the index — without it every new
    /// recording would immediately look stale to the archive reprocessor and a
    /// re-transcribe run would redo work that was already current.
    private func finishNewRecording(id: Int64, recording: Recording) async {
        guard let store else { return }
        let modelID = DaemonArchiveTranscriber(
            engineVersion: HarcVersion.sttEngineVersion,
            diarize: prefs.diarize,
            vad: prefs.vadEnabled
        ).modelID
        try? await store.setTranscriptionProvenance(recordingID: id, modelID: modelID)

        if let text = recording.transcriptText, !text.isEmpty {
            let durationMs = recording.endedAt.map {
                Int($0.timeIntervalSince(recording.startedAt) * 1000)
            }
            ensureMaintenanceStore().indexNewRecording(
                id: id,
                text: text,
                durationMs: durationMs
            )
        }
        // Reflect the committed recording before showing the saved state.
        // The menu's periodic refresh otherwise leaves Today stale for 30 seconds.
        await bridge.refreshTodayRecordings()
    }

    private func startPreRollTicker() {
        preRollTicker?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refreshPreRollBanked() }
        }
        RunLoop.main.add(timer, forMode: .common)
        preRollTicker = timer
    }

    /// Wipe the banked window without stopping capture — the privacy escape
    /// hatch for "I just said something I don't want kept".
    private func clearPreRollBuffer() {
        guard let capture = preRollCapture else { return }
        Task { [weak self] in
            await capture.clear()
            await self?.refreshPreRollBanked()
        }
    }

    /// Publish how much is banked so the menu bar can show it. Polled rather
    /// than streamed: the ring updates ~24×/sec and the panel only needs a
    /// number that looks alive.
    private func refreshPreRollBanked() async {
        guard let capture = preRollCapture else {
            bridge.preRollStatus = nil
            return
        }
        // Report the ring's actual state, not just its fill level. A capture
        // that failed to open the mic banks 0s forever, which is
        // indistinguishable from a healthy ring that just started unless the
        // failure travels with the number.
        switch await capture.state {
        case .listening:
            bridge.preRollStatus = .listening(banked: await capture.bankedSeconds)
        case .failed(let reason):
            bridge.preRollStatus = .failed(reason: reason)
        case .stopped:
            bridge.preRollStatus = nil
        }
    }

    /// Apply capture eligibility and cleanup without reading or changing saved
    /// preferences. The app-hosted regression supplies only a fake microphone.
    static func preparePreRollSynchronization(
        isUITesting: Bool,
        isPreparing: Bool,
        shouldRun: Bool,
        capture: inout PreRollCapture?,
        ticker: inout Timer?,
        status: inout PreRollStatus?
    ) -> Bool {
        // Freeze during the start window: the in-flight start owns the ring
        // and will consume it via `promote()`. Tearing it down here would
        // discard the banked retroactive audio; starting a fresh one here
        // (e.g. a dictation afterglow resetting to idle mid-start) used to
        // leave a ring running through the whole meeting, which then
        // prepended that meeting to the *next* recording.
        // Synthetic UI runs must still tear down any ring, including during
        // preparation, rather than inheriting the user's saved enabled state.
        if !isUITesting, isPreparing { return false }

        guard !isUITesting, shouldRun else {
            ticker?.invalidate()
            ticker = nil
            status = nil
            if let stoppingCapture = capture {
                capture = nil
                Task { await stoppingCapture.stop() }
            }
            return false
        }
        return true
    }

    /// Start or stop the idle pre-roll ring to match preferences.
    ///
    /// Never runs while recording: the session owns the mic then, and the ring
    /// has already handed its contents over. Called on launch, when the
    /// preference changes, and after a recording ends.
    func syncPreRollCapture() {
        // Dictation is the third consumer of a single-user resource. The mic
        // can't be held by an idle pre-roll tap while dictation wants it, and
        // banking dictation audio into the retroactive ring would be a quiet
        // privacy surprise on top of the conflict.
        let shouldRun = prefs.preRollEnabled
            && !state.isRecording
            && !dictationState.isActive
        guard Self.preparePreRollSynchronization(
            isUITesting: isUITesting,
            isPreparing: state.isPreparing,
            shouldRun: shouldRun,
            capture: &preRollCapture,
            ticker: &preRollTicker,
            status: &bridge.preRollStatus
        ) else { return }

        // Window changes need a fresh ring — capacity is fixed at construction.
        let desiredSeconds = TimeInterval(prefs.preRollMinutes * 60)
        if let existing = preRollCapture {
            Task { [weak self] in
                let current = await existing.windowSeconds
                guard current != desiredSeconds else { return }
                await existing.stop()
                await MainActor.run { self?.preRollCapture = nil; self?.syncPreRollCapture() }
            }
            return
        }

        let capture = PreRollCapture(
            mic: MicCapture(selection: prefs.microphoneSelection),
            windowSeconds: desiredSeconds
        )
        preRollCapture = capture
        Task { [weak self] in
            await capture.start()
            await self?.refreshPreRollBanked()
        }
        startPreRollTicker()
    }

    private func persistStoppedRecording(_ recording: Recording) async -> Int64? {
        guard let store = self.store else {
            presentRecordingPersistenceFailure(
                recording: recording,
                errorDescription: "The recording database is not available."
            )
            return nil
        }

        do {
            let id = try await store.upsert(recording).id
            if let id { await finishNewRecording(id: id, recording: recording) }
            return id
        } catch {
            FileHandle.standardError.write(Data(
                "harc: failed to persist recording \(recording.wavPath): \(error.localizedDescription)\n".utf8
            ))

            if let recoveredID = await recoverFinalizedRecording(recording, store: store) {
                FileHandle.standardError.write(Data(
                    "harc: recovered recording row after persistence failure: \(recording.wavPath)\n".utf8
                ))
                await finishNewRecording(id: recoveredID, recording: recording)
                return recoveredID
            }

            presentRecordingPersistenceFailure(
                recording: recording,
                errorDescription: error.localizedDescription
            )
            return nil
        }
    }

    private func recoverFinalizedRecording(_ recording: Recording, store: RecordingStore) async -> Int64? {
        if let existing = try? await store.fetchByWavPath(recording.wavPath),
           let id = existing.id {
            return id
        }

        let ingestor = RecordingIngestor(baseDirectory: prefs.destinationURL, store: store)
        _ = try? await ingestor.ingestAll()
        return (try? await store.fetchByWavPath(recording.wavPath))?.id
    }

    private func presentRecordingPersistenceFailure(recording: Recording, errorDescription: String) {
        let alert = NSAlert()
        alert.messageText = "Recording saved, but not added to Library"
        alert.informativeText = """
        Harc saved the audio file, but could not create the Library entry.

        \(errorDescription)

        File:
        \(recording.wavPath)

        Restarting Harc will retry importing completed recordings from your destination folder.
        """
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Reveal File")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: recording.wavPath)])
        }
    }

    @MainActor
    private func runAutoPaste(for rec: Recording, shiftHeld: Bool) {
        let blob = ExportService.promptString(for: rec, includeSummary: prefs.includeSummaryInPrompt)
        pastePromptString(blob, shiftHeld: shiftHeld)
    }

    @MainActor
    private func pastePromptString(_ blob: String, shiftHeld: Bool) {
        // Per spec §3: clipboard always holds the prompt blob, regardless
        // of decision. copyAndPaste (below, on the .paste branch) re-writes
        // the same bytes — harmless duplication.
        FrontmostAppPaster.copyOnly(blob)

        let frontmostBundleID = FrontmostAppPaster.frontmostBundleID()
        let decision = AutoPasteGuard.decide(
            enabled: prefs.autoPasteEnabled,
            shiftHeld: shiftHeld,
            frontmostBundleID: frontmostBundleID,
            deniedBundleIDs: prefs.pasteDenyListBundleIDs
        )

        switch decision {
        case .skipDisabled:
            bridge.reportPaste(.skipped, message: "Copied. Auto-paste is off.")
            return
        case .skipModifierHeld:
            bridge.reportPaste(.skipped, message: "Copied. Paste skipped.")
            return
        case .skipUnsafeTarget:
            let target = bridge.frontmostAppName ?? "this app"
            bridge.reportPaste(.skipped, message: "Copied. Paste blocked for \(target).")
            return
        case .paste:
            guard AXIsProcessTrusted() else {
                bridge.reportPaste(.skipped, message: "Copied. Enable Accessibility in Settings to auto-paste.")
                return
            }
            // Meeting transcripts deliberately never restore the clipboard —
            // "prompt blob on the clipboard" is the product behaviour.
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await FrontmostAppPaster.copyAndPaste(blob)
                    self.bridge.reportPaste(.success, message: "Pasted into \(self.bridge.frontmostAppName ?? "frontmost app").")
                } catch FrontmostAppPaster.PasteError.accessibilityDenied {
                    self.bridge.reportPaste(.skipped, message: "Copied. Enable Accessibility in Settings to auto-paste.")
                } catch {
                    self.bridge.reportPaste(.failure, message: "Copied. Paste failed.")
                }
            }
        }
    }

    @MainActor
    private func presentDestinationMissingAlert() {
        let alert = NSAlert()
        alert.messageText = "Can't start recording"
        alert.informativeText = "The destination folder isn't available:\n\n\(prefs.destinationPath)\n\nChoose a new location in Settings, or restore the missing folder, then try again."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openSettings()
        }
    }

    @MainActor
    private func presentMicOnlyFallbackNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Recording mic only"
        content.body = "System audio is unavailable. Other participants may be missing. Open to review permissions."
        content.sound = nil
        let request = UNNotificationRequest(
            identifier: RecordingNotificationAction.micOnlyIdentifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func appDisplayName(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        else { return bundleID }
        return FileManager.default.displayName(atPath: url.path)
    }

    private func formatAutoStopDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total / 60) % 60
        let remainingSeconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds) }
        return String(format: "%d:%02d", minutes, remainingSeconds)
    }

    /// Lazily build the library-maintenance store once the DB is open.
    ///
    /// The transcriber is supplied as a closure rather than captured, because
    /// the engine's identity depends on live preferences (diarization, VAD):
    /// changing either genuinely changes the transcript, so it has to change
    /// what counts as "already current" too.
    func ensureMaintenanceStore() -> LibraryMaintenanceStore {
        if let maintenanceStore { return maintenanceStore }
        let created = LibraryMaintenanceStore(
            store: store,
            transcriberProvider: { [weak self] in
                guard let self else { return nil }
                let diarize = self.prefs.diarize
                let vad = self.prefs.vadEnabled
                let modelID = HarcDesktopLocalLibraryReprocessPlanner.currentModelID(diarize: diarize, vad: vad)
                return PublishingArchiveTranscriber(modelID: modelID) { [weak self] recording, store in
                    guard let self else { throw CancellationError() }
                    _ = try await self.localReprocessPayload(for: recording, store: store,
                        configuration: (diarize, vad), force: true)
                }
            }
        )
        maintenanceStore = created
        return created
    }

    @objc private func openSettings() {
        if let controller = settingsWindow, let window = controller.window {
            orderManagedWindowFront(window)
            return
        }

        let root = HarcSettingsForm()
            .harcSettingsEnvironment(
                prefs: prefs,
                modelStore: modelStore,
                bridge: bridge,
                dictationModes: dictationModeStore,
                maintenance: ensureMaintenanceStore()
            )
            .preferredColorScheme(prefs.appearance.colorScheme)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.title = "Harc Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 820, height: 720))
        window.minSize = NSSize(width: 820, height: 560)
        window.isReleasedWhenClosed = false
        positionSettingsWindow(window)

        let controller = NSWindowController(window: window)
        settingsWindow = controller
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.settingsWindow = nil
            }
        }

        orderManagedWindowFront(window)
    }

    /// A brand-new NSWindow lands wherever AppKit's cascade left it — for a
    /// menu-bar app that reads as a random corner. Settings belongs with the
    /// window the user is working in: centered over the library when it's
    /// open, centered on screen otherwise. Only runs at creation; re-showing
    /// an open Settings window must not teleport a window the user placed.
    private func positionSettingsWindow(_ window: NSWindow) {
        guard let library = harcWindow?.window, library.isVisible else {
            window.center()
            return
        }
        let size = window.frame.size
        var origin = NSPoint(
            x: library.frame.midX - size.width / 2,
            y: library.frame.midY - size.height / 2
        )
        // Keep it fully on the library's screen — a library dragged half
        // off-screen must not take Settings with it.
        if let visible = (library.screen ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX), max(visible.maxX - size.width, visible.minX))
            origin.y = min(max(origin.y, visible.minY), max(visible.maxY - size.height, visible.minY))
        }
        window.setFrameOrigin(origin)
    }

    @objc private func showWelcomeWindow(_ sender: Any?) {
        showWelcome(markAsFirstRun: false)
    }

    /// Nil-targeted actions from HarcUI (summary card, panel Settings row) and
    /// the main-menu item land here via the responder chain. Deliberately NOT
    /// named `showSettingsWindow:` — the SwiftUI Settings scene claims that
    /// selector on NSApp and swallows programmatic sends without opening
    /// anything (macOS 14+ insists on SettingsLink).
    @objc func harcShowSettingsWindow(_ sender: Any?) {
        openSettings()
    }

    private func showWelcomeIfNeeded() {
        guard !isUITesting else { return }
        guard prefs.welcomeFlowCompleted else {
            showWelcome(markAsFirstRun: true)
            return
        }
        let snapshot = PermissionSnapshot.current()
        guard !snapshot.coreGrantsIntact else {
            CoreGrantHistory.record(snapshot)
            return
        }

        // A reset deliberately revokes everything, so the repair path must
        // appear no matter what the grant history says — right after the
        // user asked us to wipe their grants is the one flow that reliably
        // needs guidance.
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: RecordingPermissionRepair.pendingRepairKey) {
            defaults.removeObject(forKey: RecordingPermissionRepair.pendingRepairKey)
            showWelcome(markAsFirstRun: false)
            return
        }

        // Otherwise: re-offer only when a grant this install has actually
        // seen granted has gone missing — the delete-and-reinstall or
        // re-signed-build case, where prefs survive but the TCC identity
        // changed underneath them. "Never granted" is a standing choice, not
        // breakage: the old once-per-build gate re-nagged deliberate
        // decliners on every Sparkle update, because each update mints a
        // fresh build number.
        guard CoreGrantHistory.revocationDetected(current: snapshot) else {
            CoreGrantHistory.record(snapshot)
            return
        }
        // Deliberately NOT recording here — the welcome window's close
        // observer records the baseline, so a flow the user never actually
        // saw (crash, quit) doesn't consume the revocation evidence.
        showWelcome(markAsFirstRun: false)
    }

    private func showWelcome(markAsFirstRun: Bool) {
        if let controller = welcomeWindow, let window = controller.window {
            orderManagedWindowFront(window)
            return
        }

        // Live models/permissions state for the "Set up" step. The bridge's
        // honest STT readiness (poller-owned) is mirrored in so the step
        // shows the real download/ready state.
        let setup = WelcomeSetupModel(prefs: prefs, modelStore: modelStore)
        welcomeSetupModel = setup
        setup.sttReady = bridge.sttReady
        setup.sttText = bridge.sttReadinessText
        setup.sttProgress = bridge.sttDownloadProgress
        // Weak sinks in a per-window bag — `assign(to:on:)` retains its
        // target, and storing those in the app-lifetime `cancellables` made
        // every welcome model immortal: each reopen added three more
        // permanent subscriptions writing readiness into dead models.
        welcomeCancellables.removeAll()
        bridge.$sttReady
            .receive(on: DispatchQueue.main)
            .sink { [weak setup] in setup?.sttReady = $0 }
            .store(in: &welcomeCancellables)
        bridge.$sttReadinessText
            .receive(on: DispatchQueue.main)
            .sink { [weak setup] in setup?.sttText = $0 }
            .store(in: &welcomeCancellables)
        bridge.$sttDownloadProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak setup] in setup?.sttProgress = $0 }
            .store(in: &welcomeCancellables)

        let root = WelcomeFlowView(
            onFinish: { [weak self] in
                self?.bridge.showsFirstCaptureGuide = true
                self?.completeWelcomeFlow(openLibraryAfterClose: true)
            },
            onSkip: { [weak self] in
                self?.completeWelcomeFlow(openLibraryAfterClose: false)
            },
            onOpenSettings: { [weak self] in
                self?.openSettings()
            },
            onEnableAccessibility: {
                RecordingPermissionRepair.openSettings(for: .accessibility)
            },
            setup: setup
        )
        .preferredColorScheme(prefs.appearance.colorScheme)

        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.title = markAsFirstRun ? "Welcome to Harc" : "Harc Welcome"
        // Resizable on purpose: step content varies in height, and a fixed
        // window with no way to scroll or resize is how the setup step became
        // impossible to advance past. The ScrollView in WelcomeFlowView is the
        // real guard; this is the second one.
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 860, height: 620))
        window.minSize = NSSize(width: 780, height: 480)
        window.isReleasedWhenClosed = false

        let controller = NSWindowController(window: window)
        welcomeWindow = controller
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.welcomeWindow = nil
                self?.welcomeSetupModel = nil
                self?.welcomeCancellables.removeAll()
                // Closing the window counts as answering the re-offer. The
                // baseline is written here rather than at show time so a
                // flow the user never actually saw through doesn't consume
                // the revocation evidence that summoned it.
                CoreGrantHistory.record(PermissionSnapshot.current())
            }
        }

        orderManagedWindowFront(window)
    }

    private func completeWelcomeFlow(openLibraryAfterClose: Bool) {
        prefs.completeWelcomeFlow()
        // The window's willClose observer records the new grant baseline.
        welcomeWindow?.close()
        welcomeWindow = nil
        welcomeSetupModel = nil
        welcomeCancellables.removeAll()
        if openLibraryAfterClose {
            openLibrary()
        }
    }

    @objc private func openLibrary() {
        if let existing = harcWindow {
            guard let window = existing.window else { return }
            // Harc retains the Library controller after close. Re-register
            // the reopened window so pending focus work and its application
            // menu (including Settings) are restored.
            orderManagedWindowFront(window)
            return
        }
        guard let store else {
            presentLibraryUnavailable(
                bridge.runtimeStartupError.map {
                    "Harc could not open the recording database:\n\n\($0)"
                } ?? "The recording database has not finished opening yet. Try again in a moment."
            )
            return
        }
        guard let reIDService = speakerReIDService else {
            presentLibraryUnavailable("Speaker identity services have not finished starting yet. Try again in a moment.")
            return
        }
        guard let queueStore = summarizationQueueStore else {
            presentLibraryUnavailable("Summarization services have not finished starting yet. Try again in a moment.")
            return
        }
        guard let summarizerService else {
            presentLibraryUnavailable("The local model service has not finished starting yet. Try again in a moment.")
            return
        }
        let libraryVM = LibraryViewModel(store: store)
        // Use only an identity already owned by the running capture runtime.
        // Rendering the Library must never create or recover credentials.
        libraryVM.localOriginDeviceID = desktopClientRuntime?.identity.deviceID
        libraryVM.loadOriginDeviceLabels = { [weak self] in
#if DEBUG
            if self?.isUITesting == true,
               ProcessInfo.processInfo.environment["HARC_UI_TEST_LIBRARY_STATE"] == "origins" {
                return [try DeviceID(Data(repeating: 42, count: 32)): "James’s iPhone"]
            }
#endif
            guard let runtime = self?.hostRuntime else { return [:] }
            let devices = try await runtime.pairedDevices()
            return Dictionary(uniqueKeysWithValues: devices.map { ($0.deviceID, $0.label) })
        }
        // Hybrid retrieval when the user wants it; nil keeps search lexical.
        libraryVM.searchEmbedder = prefs.semanticSearchEnabled
            ? ensureMaintenanceStore().searchEmbedder
            : nil
        let controller = HarcWindowController(
            libraryVM: libraryVM,
            recordingState: state,
            bridge: bridge,
            store: store,
            reIDService: reIDService,
            summarizerService: summarizerService,
            prefs: prefs,
            postProcessingState: postProcessingState,
            queueStore: queueStore,
            modelStore: modelStore,
            importState: importState,
            quickThoughts: quickThoughts,
            quickThoughtDictation: dictationController,
            onDelete: { [weak self] rec in self?.deleteRecording(recording: rec) },
            onImportFiles: { [weak self] urls in self?.importMediaFiles(urls) },
            onCancelImport: { [weak self] in self?.cancelImport() },
            onSummarizeSession: { [weak self] id in self?.enqueueSessionSummary(sessionID: id) },
            reprocessState: localLibraryReprocessState,
            onReprocessRecording: desktopClientRuntime == nil ? nil : { [weak self] recording in
                self?.reprocessLocalLibrary([recording])
            },
            onReprocessAll: desktopClientRuntime == nil ? nil : { [weak self] in
                self?.reprocessEntireLocalLibrary()
            },
            canReviewProjects: { [weak self, weak store] in
#if DEBUG
                if let self, let store, self.isUITesting,
                   self.projectReviewUITestStore === store,
                   self.projectReviewUITestLease != nil { return true }
#endif
                guard let self, let store, self.prefs.activeRuntimeRole == .host,
                      self.bridge.hostRuntimeReady, let runtime = self.hostRuntime else { return false }
                return runtime.storageRuntime.recordingStore === store
            }
        )
        harcWindow = controller
        if desktopClientRuntime != nil {
            controller.window?.title = "Harc — On This Mac"
        }
        guard let window = controller.window else { return }
        orderManagedWindowFront(window)
    }

    /// Rebuilds any missing/stale local transcript data, then stages a durable
    /// copy for the adopted Host. The On This Mac source is never consumed.
    private func reprocessLocalLibrary(_ recordings: [Recording]) {
        guard localLibraryReprocessTask == nil,
              let runtime = desktopClientRuntime,
              let store else { return }
        let work = recordings.filter { $0.deletedAt == nil }
        guard !work.isEmpty else { return }

        localLibraryReprocessState.begin(total: work.count)
        localLibraryReprocessTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var queued = 0
            var alreadyQueued = 0
            var failed = 0
            var firstFailure: String?

            for (index, recording) in work.enumerated() {
                guard !Task.isCancelled else { break }
                localLibraryReprocessState.advance(
                    completed: index,
                    total: work.count,
                    currentTitle: recording.displayTitle
                )
                do {
                    if try runtime.localLibraryRecordingIsQueued(recording) {
                        alreadyQueued += 1
                        continue
                    }
                    guard FileManager.default.fileExists(atPath: recording.wavPath) else {
                        throw HarcDesktopLocalLibraryReprocessError.missingAudio
                    }
                    let payload = try await localReprocessPayload(
                        for: recording,
                        store: store
                    )
                    switch try await runtime.enqueueLocalLibraryRecording(
                        recording,
                        transcript: payload.transcript,
                        speakerEmbeddings: payload.speakerEmbeddings
                    ) {
                    case .queued: queued += 1
                    case .alreadyQueued: alreadyQueued += 1
                    }
                } catch {
                    failed += 1
                    if firstFailure == nil {
                        firstFailure = "\(recording.displayTitle): \(error.localizedDescription)"
                    }
                }
            }

            runtime.transferCoordinator.retryPending()
            runtime.refreshStatus()
            localLibraryReprocessState.finish(
                .init(
                    readyForHost: queued,
                    alreadyQueued: alreadyQueued,
                    failed: failed
                ),
                firstFailure: firstFailure
            )
            localLibraryReprocessTask = nil
        }
    }

    private func reprocessEntireLocalLibrary() {
        guard localLibraryReprocessTask == nil, let store else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                reprocessLocalLibrary(try await store.fetchAll())
            } catch {
                localLibraryReprocessState.begin(total: 0)
                localLibraryReprocessState.finish(
                    .init(readyForHost: 0, alreadyQueued: 0, failed: 1),
                    firstFailure: error.localizedDescription
                )
            }
        }
    }

    private func localReprocessPayload(
        for recording: Recording,
        store: RecordingStore, configuration: (diarize: Bool, vad: Bool)? = nil, force: Bool = false
    ) async throws -> (
        transcript: SessionTranscript,
        speakerEmbeddings: [SpeakerEmbeddingRow]
    ) {
        let diarize = configuration?.diarize ?? prefs.diarize
        let vad = configuration?.vad ?? prefs.vadEnabled
        let currentModelID = HarcDesktopLocalLibraryReprocessPlanner.currentModelID(
            diarize: diarize,
            vad: vad
        )
        let input = try await Task.detached(priority: .utility) {
            guard let path = recording.jsonPath, FileManager.default.fileExists(atPath: path) else {
                return (nil as SessionTranscript?, nil as Data?)
            }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
            return (try decoder.decode(SessionTranscript.self, from: bytes), Data(SHA256.hash(data: bytes)))
        }.value
        let existing = input.0

        if force || HarcDesktopLocalLibraryReprocessPlanner.shouldTranscribe(
            recording: recording,
            structuredTranscript: existing,
            currentModelID: currentModelID
        ) {
            let audioIdentity = try await Task.detached(priority: .utility) {
                try HarcStandaloneAudioIdentity.capture(URL(fileURLWithPath: recording.wavPath))
            }.value
            let socketPath = try await launcher.ensureRunning()
            let client = HarcSTTClient(socketPath: socketPath)
            let result: TranscribeResult
            if diarize {
                result = try await client.transcribeRequiringDiarization(audioPath: recording.wavPath, vad: vad, diarizer: client)
            } else {
                result = try await client.transcribe(audioPath: recording.wavPath, diarize: false, vad: vad)
            }
            try Task.checkCancellation()
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ArchiveTranscriptionError.emptyResult(recording.wavPath)
            }
            let endedAt = recording.endedAt ?? recording.startedAt
            var transcript = SessionTranscript(
                startedAt: recording.startedAt,
                endedAt: max(endedAt, recording.startedAt),
                audioPath: recording.wavPath,
                result: result,
                processingCoverage: .complete
            )
            if let existing, existing.manualEditAt != nil {
                transcript.joinedText = existing.joinedText
                transcript.manualEditAt = existing.manualEditAt
            }
            if let id = recording.id {
                try await publishStandaloneSpeakerGeneration(recordingID: id, embeddings: result.speakerEmbeddings,
                    store: store, expectedRevision: recording.revision, expectedArtifactSHA256: input.1,
                    transcriptOverride: transcript, transcriptionModelID: currentModelID, expectedAudio: audioIdentity)
            }
            return (transcript, result.speakerEmbeddings)
        }

        guard let existing else {
            throw HarcDesktopLocalLibraryReprocessError.stagingConflict
        }
        let embeddings: [SpeakerEmbeddingRow]
        if let id = recording.id {
            embeddings = try await store.fetchSpeakerEmbeddings(recordingID: id).compactMap { row in
                // Unbound legacy vectors cannot safely be assigned a model by inference.
                // Preserve them in storage, but do not submit them for voice recognition.
                guard let modelID = row.embedderKind,
                      !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return SpeakerEmbeddingRow(
                    speakerIndex: row.speakerIndex,
                    vector: HarcStore.EmbeddingBlob.unpack(row.embedding),
                    totalMs: row.totalMs,
                    segmentCount: row.segmentCount,
                    modelID: modelID
                )
            }
        } else {
            embeddings = []
        }
        return (existing, embeddings)
    }

    @objc private func openRolePairing(_ sender: Any?) {
        if prefs.activeRuntimeRole == .host {
            openHostPairing(sender)
        } else if prefs.activeRuntimeRole == .client {
            openDesktopClientPairing(sender)
        } else {
            presentLibraryUnavailable(
                "Choose Host or Client in Settings, restart Harc, then pair this Mac."
            )
        }
    }

    @objc private func openDesktopHostLibrary(_ sender: Any?) {
        guard let runtime = desktopClientRuntime else {
            presentLibraryUnavailable(
                "The Host Library is available only while this Mac is running in Client mode."
            )
            return
        }
        if let existing = desktopHostLibraryWindow,
           let window = existing.window {
            runtime.libraryCoordinator.refresh()
            orderManagedWindowFront(window)
            return
        }
        let controller = HarcDesktopHostLibraryWindowController(
            coordinator: runtime.libraryCoordinator
        )
        desktopHostLibraryWindow = controller
        guard let window = controller.window else { return }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.desktopHostLibraryWindow = nil
            }
        }
        orderManagedWindowFront(window)
        runtime.libraryCoordinator.refresh()
    }

    @objc private func openDesktopClientPairing(_ sender: Any?) {
        guard let runtime = desktopClientRuntime else {
            presentLibraryUnavailable(
                bridge.runtimeStartupError
                    ?? "Client storage is still starting. Wait a moment and try again."
            )
            return
        }
        if let existing = desktopClientPairingWindow,
           let window = existing.window {
            orderManagedWindowFront(window)
            return
        }
        let controller = HarcDesktopClientPairingWindowController(
            model: runtime.pairingCoordinator
        )
        desktopClientPairingWindow = controller
        guard let window = controller.window else { return }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.desktopClientPairingWindow = nil
            }
        }
        orderManagedWindowFront(window)
    }

    @objc private func recoverAndSyncClient(_ sender: Any?) {
        startClientRecoverAndSync(openActivity: true)
    }

    private func startClientRecoverAndSync(openActivity: Bool) {
        guard let runtime = desktopClientRuntime, let store else {
            presentLibraryUnavailable(
                bridge.runtimeStartupError
                    ?? "Recover & Sync is available while this Mac is running in Client mode."
            )
            return
        }
        clientRecoverSyncRetryTask?.cancel()
        clientRecoverSyncRetryTask = nil
        guard clientRecoverSyncRequestGate.request() else {
            if openActivity {
                bridge.onOpenActivity()
            }
            return
        }
        bridge.clientRecoverSyncState = .running
        if openActivity {
            bridge.onOpenActivity()
        }
        let diarize = prefs.diarize
        let vad = prefs.vadEnabled
        let currentModelID = HarcDesktopLocalLibraryReprocessPlanner.currentModelID(
            diarize: diarize,
            vad: vad
        )
        clientRecoverSyncTask = Task { @MainActor [weak self, weak runtime] in
            guard let self else { return }
            defer {
                clientRecoverSyncTask = nil
                if clientRecoverSyncRequestGate.finish() {
                    startClientRecoverAndSync(openActivity: false)
                }
            }
            guard let runtime else { return }
            await preemptAutomaticSummaryForForegroundWork()
            do {
                let report = try await runtime.recoverAndSync(
                    localStore: store,
                    currentModelID: currentModelID,
                    onLocalLibraryChange: { [weak self] in
                        await self?.recordingsVM?.refresh()
                    }
                ) { [launcher] candidate in
                    _ = try await launcher.ensureRunning()
                    let capture = candidate.sidecar.capture
                    let client = HarcSTTClient()
                    let result: TranscribeResult
                    let preferences = candidate.sidecar.pendingFinalization
                    if preferences?.diarize == true || candidate.sidecar.speakerProcessingNeedsRetry {
                        result = try await client.transcribeRequiringDiarization(
                            audioPath: candidate.masterURL.path, vad: preferences?.vad ?? vad, diarizer: client
                        )
                    } else {
                        result = try await client.transcribe(audioPath: candidate.masterURL.path,
                            diarize: preferences?.diarize ?? diarize, vad: preferences?.vad ?? vad)
                    }
                    var transcript = SessionTranscript(
                        startedAt: capture.captureStartedAt,
                        endedAt: max(
                            capture.captureEndedAt,
                            capture.captureStartedAt
                        ),
                        audioPath: candidate.masterURL.path,
                        result: result,
                        processingCoverage: .complete
                    )
                    if let preferences {
                        transcript.joinedText = VocabularyReplacer.apply(transcript.joinedText, using: preferences.vocabulary)
                    }
                    return HarcDesktopClientLocalTranscription(transcript: transcript, speakerEmbeddings: result.speakerEmbeddings)
                }
                bridge.clientRecoverSyncState = .completed(report)
                bridge.clientTransferStatusText = runtime.statusMessage
                await recordingsVM?.refresh()
                if report.localRecoveryFailed > 0 {
                    scheduleClientRecoverAndSyncRetry()
                } else {
                    clientRecoverSyncFailureCount = 0
                }
            } catch is CancellationError {
                bridge.clientRecoverSyncState = .ready
            } catch {
                bridge.clientRecoverSyncState = .failed(error.localizedDescription)
                scheduleClientRecoverAndSyncRetry()
            }
        }
    }

    /// Local masters and sidecars are the durable queue. This timer merely
    /// wakes repeat-safe reconciliation after transient daemon, model, or disk
    /// failures; it never discards or rewrites a failed artifact in place.
    private func scheduleClientRecoverAndSyncRetry(
        recordFailure: Bool = true
    ) {
        clientRecoverSyncRetryTask?.cancel()
        if recordFailure {
            clientRecoverSyncFailureCount = min(
                clientRecoverSyncFailureCount + 1,
                5
            )
        }
        let delays: [TimeInterval] = [30, 60, 120, 300, 900]
        let delay = recordFailure
            ? delays[max(0, clientRecoverSyncFailureCount - 1)]
            : 30
        clientRecoverSyncRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self else { return }
            clientRecoverSyncRetryTask = nil
            if state.isActiveOrPreparing {
                // Capture smoothness wins over archive repair. Keep the same
                // durable work and try again after the recording settles.
                scheduleClientRecoverAndSyncRetry(recordFailure: false)
                return
            }
            startClientRecoverAndSync(openActivity: false)
        }
    }

    @objc private func openHostPairing(_ sender: Any?) {
        presentHostDevices(managing: false)
    }

    private func presentHostDevices(managing: Bool) {
        guard let runtime = hostRuntime else {
            presentLibraryUnavailable(
                "Pairing is available only while this Mac is running in Host mode."
            )
            return
        }
        if let existing = hostPairingWindow, let window = existing.window {
            existing.showDevices(managing)
            orderManagedWindowFront(window)
            return
        }
        let controller = HostPairingWindowController(runtime: runtime)
        controller.showDevices(managing)
        hostPairingWindow = controller
        guard let window = controller.window else { return }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hostPairingWindow = nil
            }
        }
        orderManagedWindowFront(window)
    }

    private func bootstrapStore() async {
        bridge.runtimeStartupError = nil
        remoteRelayStartupIssue = nil
        bridge.remoteRelayStatusDetail = nil
        bridge.hostRuntimeReady = false
        bridge.hostDevices = []
        bridge.hostDevicesLoaded = false
        bridge.hostDevicesError = nil
        bridge.refreshHostDevices = {}
        bridge.todayRecordingIntervals = nil
        bridge.refreshTodayRecordings = {}
        bridge.clientRuntimeReady = false
        bridge.clientRecoverSyncState = nil
        clientRecoverSyncRetryTask?.cancel()
        clientRecoverSyncRetryTask = nil
        clientRecoverSyncFailureCount = 0
        clientRecoverSyncRequestGate.reset()
        bridge.clientTransferStatusText = nil
        bridge.clientHostConnectionState = nil
        bridge.clientHostHealthSnapshot = nil
        bridge.clientDiagnosticLogEntries = []
        do {
            let store = try await makeApplicationStore()
            try await finishStoreBootstrap(store)
            bridge.refreshTodayRecordings = { [weak self] in
                guard let self, let store = self.store else { return }
                do {
                    let recordings = try await store.recordings(onDay: .now)
                    self.bridge.todayRecordingIntervals = recordings.map {
                        DateInterval(start: $0.startedAt, end: max($0.startedAt, $0.endedAt ?? $0.startedAt))
                    }
                } catch {
                    self.bridge.todayRecordingIntervals = nil
                }
            }
            bridge.hostRuntimeReady = prefs.activeRuntimeRole == .host
            bridge.refreshHostDevices = { [weak self] in
                guard let self, let runtime = self.hostRuntime else { return }
                do {
                    let devices = try await runtime.pairedDevices()
                    self.bridge.hostDevices = devices.map {
                        HarcHostDevicePresentation(
                            id: $0.deviceID.description, name: $0.label,
                            isPhone: $0.clientKind == .mobile,
                            isRevoked: $0.status != .active,
                            lastConnectedAt: $0.lastConnectedAt
                        )
                    }
                    self.bridge.hostDevicesLoaded = true
                    self.bridge.hostDevicesError = nil
                } catch {
                    self.bridge.hostDevicesError = "Device status could not be refreshed."
                }
            }
            bridge.clientRuntimeReady = prefs.activeRuntimeRole == .client
            startRemoteRelayStatusUpdates()
            if let pairingURI = pendingDesktopPairingInvitationURI {
                presentDesktopPairingInvitation(pairingURI)
            }
        } catch {
            // A failure after Host startup must not strand its writer lease,
            // listeners, or local socket behind a UI graph that never opened.
            await hostMCPServer?.shutdown()
            hostMCPServer = nil
            await hostProcessingWorker?.shutdown()
            if let hostRuntime {
                await hostRuntime.shutdown()
            }
            hostRuntime = nil
            hostProcessingWorker = nil
            desktopClientRuntime?.shutdown()
            desktopClientRuntime = nil
            clientRecoverSyncTask?.cancel()
            clientRecoverSyncTask = nil
            clientRecoverSyncRetryTask?.cancel()
            clientRecoverSyncRetryTask = nil
            clientRecoverSyncFailureCount = 0
            clientRecoverSyncRequestGate.reset()
            bridge.hostRuntimeReady = false
            bridge.clientRuntimeReady = false
            remoteRelayStatusTask?.cancel()
            remoteRelayStatusTask = nil
            bridge.runtimeStartupError = error.localizedDescription
            FileHandle.standardError.write(Data(
                "harc: store init failed: \(error.localizedDescription)\n".utf8
            ))
        }
    }

    private func startRemoteRelayStatusUpdates() {
        remoteRelayStatusTask?.cancel()
        if prefs.activeRuntimeRole == .host,
           let remoteRelayStartupIssue {
            bridge.remoteRelayStatusText = "Needs Keychain authorization"
            bridge.remoteRelayStatusDetail = remoteRelayStartupIssue
            return
        }
        bridge.remoteRelayStatusDetail = nil
        guard prefs.remoteRelayEnabled, bridge.remoteRelayAvailable else {
            bridge.remoteRelayStatusText = bridge.remoteRelayAvailable
                ? "Off"
                : "Not configured"
            return
        }
        guard let hostRuntime else {
            bridge.remoteRelayStatusText = prefs.activeRuntimeRole == .client
                ? "Enabled — connects when direct LAN is unavailable"
                : "Starts after restart"
            return
        }
        remoteRelayStatusTask = Task { [weak self, weak hostRuntime] in
            while !Task.isCancelled, let hostRuntime {
                let state = await hostRuntime.remoteRelayState()
                let text: String
                switch state {
                case .connected?: text = "Connected"
                case .connecting?: text = "Connecting…"
                case .reconnecting(let attempt)?:
                    text = "Reconnecting (attempt \(attempt))"
                case .stopped?: text = "Stopped"
                case nil: text = "Unavailable"
                }
                await MainActor.run {
                    self?.bridge.remoteRelayStatusText = text
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func authorizeRemoteRelayIdentity() {
        guard prefs.activeRuntimeRole == .host,
              !bridge.remoteRelayAuthorizationInProgress else { return }
        bridge.remoteRelayAuthorizationInProgress = true
        bridge.remoteRelayStatusDetail =
            "Choose Always Allow in each Harc Keychain prompt to keep this Host identity and existing route state available after updates."
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { bridge.remoteRelayAuthorizationInProgress = false }
            do {
                try await HarcHostRuntimeConfigurationFactory
                    .authorizeExistingRemoteRelayIdentity()
                remoteRelayStartupIssue = nil
                bridge.remoteRelayStatusText = "Authorized — restart Harc"
                bridge.remoteRelayStatusDetail =
                    "Quit and reopen Harc to reconnect this Host to Harc Remote."
            } catch {
                bridge.remoteRelayStatusText = "Needs Keychain authorization"
                bridge.remoteRelayStatusDetail = error.localizedDescription
            }
        }
    }

    private static var remoteRelayOrigin: String? {
        ProcessInfo.processInfo.environment["HARC_REMOTE_RELAY_ORIGIN"]
            ?? Bundle.main.object(
                forInfoDictionaryKey: "HarcRemoteRelayOrigin"
            ) as? String
    }

    private func makeApplicationStore() async throws -> RecordingStore {
        let databaseURL = uiTestDatabaseURL ?? RecordingStore.defaultURL()
        guard !isUITesting else {
            return try await RecordingStore.onDisk(url: databaseURL)
        }

        switch prefs.activeRuntimeRole {
        case .standalone:
            return try await RecordingStore.onDisk(url: databaseURL)
        case .client:
            let runtime = try await HarcDesktopClientRuntime.start(
                audioPolicy: HarcLibraryAudioPolicy(
                    allowsDownload: prefs.clientHostAudioDownloadEnabled,
                    retainsAfterPlayback:
                        prefs.clientHostAudioRetentionEnabled
                )
            )
            desktopClientRuntime = runtime
            bridge.clientRecoverSyncState = runtime.lastRecoverSyncReport.map {
                .completed($0)
            } ?? .ready
            bridge.clientTransferStatusText = runtime.statusMessage
            bridge.clientHostConnectionState = runtime.hostConnectionState
            bridge.clientHostHealthSnapshot = runtime.hostHealthSnapshot
            bridge.clientDiagnosticLogEntries = runtime.diagnosticLog.entries
            runtime.diagnosticLog.$entries
                .sink { [weak bridge] entries in
                    bridge?.clientDiagnosticLogEntries = entries
                }
                .store(in: &cancellables)
            runtime.$statusMessage
                .sink { [weak bridge] status in
                    bridge?.clientTransferStatusText = status
                }
                .store(in: &cancellables)
            runtime.$hostConnectionState
                .sink { [weak bridge] state in
                    bridge?.clientHostConnectionState = state
                }
                .store(in: &cancellables)
            runtime.$hostHealthSnapshot
                .sink { [weak bridge] snapshot in
                    bridge?.clientHostHealthSnapshot = snapshot
                }
                .store(in: &cancellables)
            prefs.$clientHostAudioDownloadEnabled
                .combineLatest(prefs.$clientHostAudioRetentionEnabled)
                .sink { [weak runtime] allowsDownload, retainsAfterPlayback in
                    runtime?.applyAudioPolicy(HarcLibraryAudioPolicy(
                        allowsDownload: allowsDownload,
                        retainsAfterPlayback: retainsAfterPlayback
                    ))
                }
                .store(in: &cancellables)
            // The pre-existing local Library remains a distinct, fully local
            // On This Mac source. Verified Client captures are reconciled into
            // it locally; Host delivery remains a separate state.
            return try await RecordingStore.onDisk(url: databaseURL)
        case .host:
            let configurationResult = try await
                HarcHostRuntimeConfigurationFactory.make(
                    canonicalDatabaseURL: databaseURL,
                    canonicalAudioRoot: prefs.destinationURL
                )
            remoteRelayStartupIssue =
                configurationResult.remoteRelayStartupIssue
            let configuration = configurationResult.configuration
            let workerBox = HarcHostProcessingWorkerBox()
            let mcpServerBox = HarcHostMCPServerBox()
            // Host mode deliberately fails closed in ad-hoc/unsigned builds.
            // The production boundary derives the Team ID from this live app
            // and never accepts an environment or command-line bypass.
            let mcpAuthorizer = try HarcMCPCodeSigningPeerAuthorizer(
                expectedOwnIdentifier: "com.harc.Harc"
            )
            let launcher = launcher
            let diarize = prefs.diarize
            let vad = prefs.vadEnabled
            let runtime: HarcResidentHostRuntimeV1
            do {
                runtime = try await HarcResidentHostRuntimeV1.start(
                    configuration: configuration,
                    makeProcessingScheduler: { storage in
                        let mcpServer = try HarcLocalMCPIPCServer.start(
                            service: HarcMCPToolService(
                                store: storage.recordingStore
                            ),
                            authorizer: mcpAuthorizer
                        )
                        do {
                            try await mcpServerBox.install(mcpServer)
                        } catch {
                            await mcpServer.shutdown()
                            throw error
                        }
                        do {
                            let worker = HarcHostProcessingWorker(
                                store: storage.recordingStore,
                                launcher: launcher,
                                producerDeviceID: storage.authorityPublicKey.deviceID,
                                diarize: diarize,
                                vad: vad,
                                admissionSnapshot: { [weak self] in
                                    let captureActive = await MainActor.run {
                                        self?.state.isActiveOrPreparing ?? false
                                    }
                                    return HarcHostWorkAdmissionSnapshot.current(
                                        harcCaptureActive: captureActive
                                    )
                                }
                            )
                            try await workerBox.install(worker)
                            return HarcCanonicalLibraryProcessingScheduler(
                                store: storage.recordingStore,
                                wakeHandler: { request in
                                    await worker.signal(request)
                                }
                            )
                        } catch {
                            await mcpServer.shutdown()
                            throw error
                        }
                    }
                )
            } catch {
                // The runtime starts transport listeners after creating its
                // processing scheduler. If that later phase fails, unwind the
                // already-installed local boundary as part of the same start.
                if let server = await mcpServerBox.installedServer() {
                    await server.shutdown()
                }
                throw error
            }
            let worker: HarcHostProcessingWorker
            let mcpServer: HarcLocalMCPIPCServer
            do {
                worker = try await workerBox.requireWorker()
                mcpServer = try await mcpServerBox.requireServer()
            } catch {
                if let server = await mcpServerBox.installedServer() {
                    await server.shutdown()
                }
                await runtime.shutdown()
                throw error
            }

            await worker.installRequestValidator { canonicalID in
                try await runtime.validatedProcessingRequest(canonicalRecordingID: canonicalID, backgroundOnly: true)
            }

            // `processing` journal rows are already durably handed off and do
            // not replay the scheduler during publication recovery. Rebuild
            // metadata-only expectations without opening or hydrating audio.
            // The admitted worker performs complete validation just before use.
            let backlog: [Recording]
            do {
                backlog = try await runtime.storageRuntime.recordingStore
                    .hostProcessingBacklog()
            } catch {
                await worker.shutdown()
                await mcpServer.shutdown()
                await runtime.shutdown()
                throw error
            }
            for recording in backlog {
                do {
                    let request = try await runtime.processingRequestExpectation(
                        canonicalRecordingID: recording.canonicalID
                    )
                    await worker.signal(request, isRecovery: true)
                } catch {
                    FileHandle.standardError.write(Data(
                        "harc-host: processing recovery failed for \(recording.canonicalID): \(error.localizedDescription)\n".utf8
                    ))
                }
            }
            hostRuntime = runtime
            hostProcessingWorker = worker
            hostMCPServer = mcpServer
            return runtime.storageRuntime.recordingStore
        }
    }

    private func finishStoreBootstrap(_ store: RecordingStore) async throws {
            self.store = store
            let recoveryQueue = RecoveryQueue(fileURL: uiTestRecoveryQueueURL ?? RecoveryQueue.defaultURL(), store: store)
            self.recoveryQueue = recoveryQueue

            // Keep interrupted cache artifacts visible until the user chooses
            // Recover or Discard from the recovery inbox. A user can begin a
            // capture before store bootstrap finishes; never classify that
            // live (or late-finalizing) cache master as interrupted.
            if isCacheRecoveryProtected {
                bootstrapRecoveryScanDeferred = true
            } else {
                try? await recoveryQueue.scanCache(
                    cacheDirectory: RecordingDestination.cacheDirectory(),
                    destinationDirectory: prefs.destinationURL
                )
            }
            await refreshRecoveryArtifacts()

            // Ingest existing filesystem recordings.
            let ingestor = RecordingIngestor(baseDirectory: prefs.destinationURL, store: store)
            _ = try? await ingestor.ingestAll()
            if isUITesting {
                try? await seedUITestLibraryIfNeeded(store: store)
#if DEBUG
                try await configureProjectReviewUITest(store: store)
#endif
            }

            let vm = RecordingsViewModel(store: store)
            vm.start()
            self.recordingsVM = vm

            // Cross-recording speaker re-ID service. Cheap to construct; the
            // expensive linear scan runs only when the editor asks.
            // embeddingDim defaults to 256 (WeSpeaker v2 centroid dimension).
            let nameResolver = StoreSpeakerNameResolver(store: store)
            self.speakerReIDService = SpeakerReIDService(
                store: store,
                nameResolver: nameResolver
            )

            // Stage 3 summarization graph. Owned by AppDelegate for app
            // lifetime; queue survives panel re-renders.
            let coordinator = BackgroundWorkCoordinator()
            let service = SummarizerService(loader: SummarizerService.defaultLoader)
            await service.setIdleUnloadDelay(prefs.modelPerformanceMode.summarizerIdleUnloadDelay)
            self.memoryObservation = service.startObservingMemoryPressure()
            let queue = SummarizationQueue(coordinator: coordinator, perform: { [weak self] id in
                guard let self else { return }
                try await self.performSummarization(id: id)
            })
            self.summarizerService = service
            self.summarizationQueue = queue
            self.summarizationQueueStore = await SummarizationQueueStore(queue: queue)
            self.sessionSummarizationQueue = SummarizationQueue(
                coordinator: coordinator,
                perform: { [weak self] id in
                    guard let self else { return }
                    try await self.performSessionSummarization(id: id)
                }
            )
            observeModelPerformanceMode()

            // Failure surfaces now live on `summarizationQueueStore.lastFailures`
            // (Stage 4) — consumed by `SummaryCardView.failed` state.

            // Summary work is durable and system-admitted. A launch never
            // turns every missing summary into an immediate in-memory queue.
            // Interrupted exact jobs return to pending, and the historical
            // backlog is seeded once so macOS can admit it one recording at a
            // time over future background windows.
            await modelManager.bootstrap()
            try? await store.recoverInterruptedSummaryJobs()
            if prefs.autoSummarizeEnabled {
                _ = try? await store.seedLegacySummaryBacklogOnce(
                    modelID: prefs.activeSummarizerID
                )
            }
            startSummaryBackgroundScheduling()

            observeDestinationChanges()
            if shouldOpenLibraryForUITest {
                openLibrary()
            }
            if shouldOpenMenuForUITest {
                toggleStatusPopover(nil)
            }
            if shouldShowCaptureSurfacesForUITest {
                toggleQuickCapture()
            }
            if desktopClientRuntime != nil, !isUITesting {
                // Startup recovery is silent but complete: verified masters
                // become locally visible/transcribed even with no Host route.
                startClientRecoverAndSync(openActivity: false)
            }
    }

    private func observeDestinationChanges() {
        prefsObserver = prefs.$destinationPath
            .removeDuplicates()
            .dropFirst()  // skip initial value
            .sink { [weak self] _ in
                Task { await self?.reingestForNewDestination() }
            }
    }

    private func reingestForNewDestination() async {
        guard let store = store else { return }
        let ingestor = RecordingIngestor(baseDirectory: prefs.destinationURL, store: store)
        _ = try? await ingestor.ingestAll()
    }

    private func observeModelPerformanceMode() {
        modelPerformanceObserver = prefs.$modelPerformanceMode
            .removeDuplicates()
            .sink { [weak self] mode in
                guard let self else { return }
                Task {
                    await self.summarizerService?.setIdleUnloadDelay(mode.summarizerIdleUnloadDelay)
                }
            }
    }

    // MARK: - Summarization

    private func startSummaryBackgroundScheduling() {
        summaryBackgroundActivity?.invalidate()
        summaryBackgroundActivity = nil
        guard !isUITesting else { return }

        let activity = NSBackgroundActivityScheduler(
            identifier: "com.harc.Harc.automatic-summaries"
        )
        activity.repeats = true
        activity.interval = 10 * 60
        activity.tolerance = 5 * 60
        activity.qualityOfService = .background
        activity.schedule { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self,
                      let activity = self.summaryBackgroundActivity else {
                    completion(.finished)
                    return
                }
                guard !activity.shouldDefer else {
                    completion(.deferred)
                    return
                }
                _ = await self.runOneBackgroundSummary()
                completion(.finished)
            }
        }
        summaryBackgroundActivity = activity
    }

    /// Automatic summaries are discretionary. Recording, dictation, Client
    /// repair/STT, archive reprocessing, elevated thermals, battery policy, or
    /// an already-resident speech helper all win without prompting the user.
    private func automaticSummaryAdmissionAllowsWork() async -> Bool {
        guard prefs.autoSummarizeEnabled,
              shouldSummarizeGivenPower(),
              ProcessInfo.processInfo.thermalState == .nominal,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              !state.isActiveOrPreparing,
              !dictationState.isActive,
              clientRecoverSyncTask == nil,
              localLibraryReprocessTask == nil,
              modelStore.state(of: prefs.activeSummarizerID).isInstalled,
              let queue = summarizationQueue,
              await queue.current == nil,
              await queue.pending.isEmpty else {
            return false
        }
        // A healthy socket means the multi-GB ASR/diarizer stack may still be
        // resident during its bounded idle lifetime. Wait rather than recreate
        // the observed 12 GB + 5 GB overlap.
        return !(await launcher.isRunningAndResponsive())
    }

    /// Recording, dictation, and Client recovery take priority after an idle
    /// summary was admitted. Wait for an automatic job's cancellation path to
    /// unload its model before those flows launch `harc-stt`. Manual summary
    /// requests remain user-directed and are not silently cancelled here.
    private func preemptAutomaticSummaryForForegroundWork() async {
        guard let recordingID = automaticSummaryClaimedRecordingID,
              let store,
              let queue = summarizationQueue else { return }

        automaticSummaryClaimedRecordingID = nil
        let events = await queue.events()
        let wasRunning = await queue.current == recordingID
        await queue.cancel(recordingID)
        try? await store.deferSummaryJob(
            recordingID: recordingID,
            until: Date().addingTimeInterval(15 * 60)
        )
        guard wasRunning else { return }
        for await event in events {
            switch event {
            case .finished(let id, _) where id == recordingID:
                return
            case .queueDrained:
                return
            default:
                continue
            }
        }
    }

    /// Claims and completes exactly one durable job in this macOS admission
    /// window. Long recordings may perform several internal LongSummary passes,
    /// so one recording is the meaningful atomic micro-batch.
    private func runOneBackgroundSummary() async -> Bool {
        guard await automaticSummaryAdmissionAllowsWork(),
              let store,
              let queue = summarizationQueue else { return false }
        let job: RecordingSummaryJob
        do {
            guard let claimed = try await store.claimNextAutomaticSummaryJob() else {
                return false
            }
            job = claimed
        } catch {
            return false
        }
        automaticSummaryClaimedRecordingID = job.recordingID

        // Foreground work can begin while the database claim suspends. Recheck
        // every admission signal before putting the claimed ID in memory.
        guard await automaticSummaryAdmissionAllowsWork(),
              automaticSummaryClaimedRecordingID == job.recordingID else {
            try? await store.deferSummaryJob(
                recordingID: job.recordingID,
                until: Date().addingTimeInterval(15 * 60)
            )
            if automaticSummaryClaimedRecordingID == job.recordingID {
                automaticSummaryClaimedRecordingID = nil
            }
            return false
        }
        do {
            try await store.clearSummaryStatus(id: job.recordingID)
        } catch {
            try? await store.deferSummaryJob(
                recordingID: job.recordingID,
                until: Date().addingTimeInterval(15 * 60)
            )
            automaticSummaryClaimedRecordingID = nil
            return false
        }

        let events = await queue.events()
        guard automaticSummaryClaimedRecordingID == job.recordingID else {
            return false
        }
        await queue.enqueue(job.recordingID)
        for await event in events {
            if case .finished(let id, _) = event, id == job.recordingID {
                if automaticSummaryClaimedRecordingID == job.recordingID {
                    automaticSummaryClaimedRecordingID = nil
                }
                return true
            }
        }
        if automaticSummaryClaimedRecordingID == job.recordingID {
            automaticSummaryClaimedRecordingID = nil
        }
        return false
    }

    private func enqueueAutoSummaryAfterStop(recordingID: Int64?) async {
        guard let id = recordingID else { return }
        guard let store else { return }

        func skip(_ message: String) async {
            try? await store.updateSummaryStatus(id: id, kind: .skipped, message: message)
        }

        guard prefs.autoSummarizeEnabled else {
            await skip("Auto-summarize is turned off in Settings.")
            return
        }
        do {
            try await store.requestSummaryJob(
                recordingID: id,
                modelID: prefs.activeSummarizerID,
                reason: .automatic
            )
            try await store.clearSummaryStatus(id: id)
        } catch {
            try? await store.updateSummaryStatus(
                id: id,
                kind: .failed,
                message: "Automatic summarization could not be scheduled: \(error.localizedDescription)"
            )
            return
        }

        // The exact durable job remains pending for a macOS-managed background
        // window; no stop path or user decision starts a large model directly.
    }

    /// The `SummarizationQueue` perform closure. Pulls the recording and
    /// its JSON sidecar, builds the prompt transcript, resolves the active
    /// summarizer's directory + context window, runs the summary, and
    /// persists the result. Errors propagate — the queue's `.finished`
    /// event carries them up to whatever's listening.
    private func performSummarization(id: Int64) async throws {
        guard let store = self.store else { return }
        guard let service = self.summarizerService else {
            try? await store.updateSummaryStatus(
                id: id,
                kind: .failed,
                message: "The summarization service is not available."
            )
            try? await store.failSummaryJob(
                recordingID: id,
                message: "The summarization service is not available."
            )
            return
        }
        let durableJob = try await store.claimSummaryJob(recordingID: id)
        let releaseAfterWork = durableJob.map { $0.reason != .manual } ?? false
        do {
            try await performSummarizationBody(
                id: id,
                store: store,
                service: service,
                modelID: durableJob?.modelID ?? prefs.activeSummarizerID
            )
            try? await store.completeSummaryJob(recordingID: id)
        } catch {
            if error is CancellationError {
                // An explicit UI cancellation deletes the job before
                // cancelling the task, so this update becomes a no-op. Other
                // cancellation sources retain the exact job for a later pass.
                try? await store.deferSummaryJob(
                    recordingID: id,
                    until: Date().addingTimeInterval(15 * 60)
                )
            } else {
                try? await store.updateSummaryStatus(
                    id: id,
                    kind: .failed,
                    message: error.localizedDescription
                )
                try? await store.failSummaryJob(
                    recordingID: id,
                    message: error.localizedDescription
                )
            }
            if releaseAfterWork {
                await service.unload(reason: "automatic-summary-window")
            }
            throw error
        }
        if releaseAfterWork {
            await service.unload(reason: "automatic-summary-window")
        }
    }

    @concurrent private static func prepareSummary(
        jsonPath: String, minimum: Int, names: [Int: String], text: String?
    ) async throws -> (Int, Int, PromptTranscript?) {
        let data = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let session = try decoder.decode(SessionTranscript.self, from: data)
        let count = session.joinedText.split(whereSeparator: { $0.isWhitespace }).count
        guard count >= minimum else { return (count, 0, nil) }
        try Task.checkCancellation()
        // Match isStale's Library text count, which includes speaker labels.
        let sourceCount = text?.split(whereSeparator: { $0.isWhitespace }).count ?? count
        let prompt = PromptTranscriptAdapter.make(
            joinedText: session.joinedText,
            words: session.words,
            speakers: session.speakers,
            speakerNameOverrides: names,
            overlapRanges: session.overlapRanges, attributedUtterances: session.attributedUtterances,
            manualEditAt: session.manualEditAt
        )
        return (count, sourceCount, prompt)
    }

    private func performSummarizationBody(
        id: Int64,
        store: RecordingStore,
        service: SummarizerService,
        modelID: String
    ) async throws {
        guard let rec = try await store.fetch(id: id),
              let jsonPath = rec.jsonPath else {
            // No sidecar = nothing structured to summarize. Losing speaker
            // segments would silently degrade the summary, so we skip
            // rather than fall back to plain transcriptText. The queue
            // advances as success.
            try? await store.updateSummaryStatus(
                id: id,
                kind: .skipped,
                message: "No transcript sidecar was found for this recording."
            )
            return
        }

        let minimum = Self.minWordsToSummarize
        let (transcriptWordCount, wordCount, prompt) = try await Self.prepareSummary(
            jsonPath: jsonPath, minimum: minimum, names: rec.speakerNames, text: rec.transcriptText)
        try Task.checkCancellation()
        guard let promptTranscript = prompt else {
            try? await store.updateSummaryStatus(
                id: id,
                kind: .skipped,
                message: transcriptWordCount == 0
                    ? "Recording contained no transcribable speech."
                    : "Recording is too short to summarize (\(transcriptWordCount) words)."
            )
            return
        }

        guard let descriptor = await modelManager.descriptor(for: modelID) else {
            try? await store.updateSummaryStatus(
                id: id,
                kind: .skipped,
                message: "The active summarizer model is unknown."
            )
            return
        }
        let directory = try await modelManager.requireInstalled(modelID)
        let budgetWords = SummaryPrompt.budgetWords(contextTokens: descriptor.contextTokens)

        let queueStore = summarizationQueueStore
        let result = try await service.summarize(
            transcript: promptTranscript,
            modelID: modelID,
            modelDirectory: directory,
            budgetWords: budgetWords,
            onStats: { stats in
                queueStore?.updateLiveStats(stats)
                if stats.isFinal {
                    MeasuredModelSpeed.record(
                        modelID: modelID,
                        tokensPerSecond: stats.tokensPerSecond
                    )
                }
            }
        )

        try await store.updateSummary(
            id: id,
            markdown: result.markdownForStorage,
            actionItemsMarkdown: ActionItemsMarkdown.render(result.actionItems),
            modelID: modelID,
            generatedAt: Date(),
            sourceWordCount: wordCount
        )

        // Title the recording from the summary's first clause. Writes only
        // suggested_title — a user's rename always wins via displayTitle's
        // tiering — and upgrades the entity-based suggestion made at stop
        // time, because "The team reviewed the onboarding drop-off" beats
        // "Michelle, Acme" as a row identity. Best-effort: a failed title
        // write must not fail the summarization it rides on.
        if !result.parseWarning, let derived = TitleSuggester.fromSummary(result.summary) {
            try? await store.updateSuggestedTitle(id: id, title: derived)
        }
    }

    // MARK: - Session summarization

    /// Public entry for the session detail pane's Summarize button and the
    /// create-session auto-trigger. Clears stale status, then enqueues.
    func enqueueSessionSummary(sessionID: Int64) {
        Task {
            guard let queue = sessionSummarizationQueue else {
                try? await store?.updateSessionSummaryStatus(
                    id: sessionID,
                    kind: .failed,
                    message: "The summarization queue is not available yet."
                )
                return
            }
            await queue.enqueue(sessionID)
        }
    }

    /// The session queue's perform closure. Mirrors `performSummarization`
    /// but assembles one combined prompt from every member recording's JSON
    /// sidecar, with speaker labels resolved through People so the same
    /// person reads as one speaker across sittings.
    private func performSessionSummarization(id: Int64) async throws {
        guard let store = self.store else { return }
        guard let service = self.summarizerService else {
            try? await store.updateSessionSummaryStatus(
                id: id,
                kind: .failed,
                message: "The summarization service is not available."
            )
            return
        }
        do {
            try await performSessionSummarizationBody(id: id, store: store, service: service)
        } catch {
            if !(error is CancellationError) {
                try? await store.updateSessionSummaryStatus(
                    id: id,
                    kind: .failed,
                    message: error.localizedDescription
                )
            }
            throw error
        }
    }

    @concurrent private static func prepareSessionSummary(
        _ parts: [SessionPromptAssembler.Part]
    ) async -> (PromptTranscript, Int) {
        let count = parts.reduce(0) { $0 + $1.joinedText.split(whereSeparator: { $0.isWhitespace }).count }
        return (SessionPromptAssembler.make(parts: parts), count)
    }

    private func performSessionSummarizationBody(
        id: Int64,
        store: RecordingStore,
        service: SummarizerService
    ) async throws {
        guard try await store.session(id: id) != nil else { return }
        let members = try await store.recordings(inSession: id)

        var parts: [SessionPromptAssembler.Part] = []
        for member in members {
            guard let memberID = member.id, let jsonPath = member.jsonPath else { continue }
            guard let transcript: SessionTranscript = try? await Task.detached(priority: .utility, operation: {
                let data = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .secondsSince1970
                return try decoder.decode(SessionTranscript.self, from: data)
            }).value else { continue }

            // Resolve each diarization index through People > overrides >
            // default. This is what unifies "Speaker 1 at 10am" and
            // "Speaker 2 at 2pm" into one label when both link to a Person.
            var names: [Int: String] = [:]
            let attributedIndices = (transcript.attributedUtterances ?? []).flatMap { utterance in
                [utterance.speakerAttribution?.speakerIndex].compactMap { $0 } +
                    utterance.words.compactMap { $0.speakerAttribution?.speakerIndex }
            }
            for index in Set(transcript.speakers.map(\.speaker) + attributedIndices) {
                names[index] = try? await store.resolvedSpeakerName(
                    recordingID: memberID,
                    speakerIndex: index
                )
            }

            var part = SessionPromptAssembler.Part(
                joinedText: transcript.joinedText,
                words: transcript.words,
                speakers: transcript.speakers,
                speakerNames: names.compactMapValues { $0 },
                startedAt: member.startedAt
            )
            part.attributedUtterances = transcript.attributedUtterances
            part.manualEditAt = transcript.manualEditAt
            part.overlapRanges = transcript.overlapRanges
            parts.append(part)
        }

        guard !parts.isEmpty else {
            try? await store.updateSessionSummaryStatus(
                id: id,
                kind: .skipped,
                message: "No transcript sidecars were found for this session's recordings."
            )
            return
        }

        let (promptTranscript, sourceWordCount) = await Self.prepareSessionSummary(parts)
        try Task.checkCancellation()
        guard sourceWordCount >= Self.minWordsToSummarize else {
            try? await store.updateSessionSummaryStatus(
                id: id,
                kind: .skipped,
                message: sourceWordCount == 0
                    ? "The session's recordings contained no transcribable speech."
                    : "The session is too short to summarize (\(sourceWordCount) words)."
            )
            return
        }

        let modelID = prefs.activeSummarizerID
        guard let descriptor = await modelManager.descriptor(for: modelID) else {
            try? await store.updateSessionSummaryStatus(
                id: id,
                kind: .skipped,
                message: "The active summarizer model is unknown."
            )
            return
        }
        let directory = try await modelManager.requireInstalled(modelID)
        let budgetWords = SummaryPrompt.budgetWords(contextTokens: descriptor.contextTokens)

        let result = try await service.summarize(
            transcript: promptTranscript,
            modelID: modelID,
            modelDirectory: directory,
            budgetWords: budgetWords
        )

        try await store.updateSessionSummary(
            id: id,
            markdown: result.markdownForStorage,
            actionItemsMarkdown: ActionItemsMarkdown.render(result.actionItems),
            modelID: modelID,
            generatedAt: Date(),
            sourceWordCount: sourceWordCount
        )
    }

    /// Private helper — returns true when auto-summarize should fire. The
    /// only skip condition is "on battery AND the user didn't opt into
    /// battery-time summarization". Desktop Macs with no battery report
    /// AC-or-unknown and always summarize.
    private func shouldSummarizeGivenPower() -> Bool {
        if prefs.autoSummarizeOnBatteryEnabled { return true }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return true
        }
        let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        return type != kIOPSBatteryPowerValue
    }

    // MARK: - MeetingDetector.Delegate / UNUserNotificationCenterDelegate

    nonisolated func meetingDetector(_ detector: MeetingDetector, didDetect app: MeetingApp) {
        Task { @MainActor in
            self.meetingState.add(bundleID: app.bundleID, displayName: app.displayName)
            await self.notificationPresenter.present(app: app)
            // 2-minute pulse/banner timeout — if the user never reacts, clean up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                self?.meetingState.clear(bundleID: app.bundleID)
                self?.notificationPresenter.withdraw(bundleID: app.bundleID)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let bundleID = info[MeetingNotification.bundleIDUserInfoKey] as? String
        let actionID = response.actionIdentifier
        let category = response.notification.request.content.categoryIdentifier
        let route = RecordingNotificationAction.resolve(
            category: category, identifier: response.notification.request.identifier,
            action: actionID, recordingID: (info[AutoStopNotification.recordingKey] as? NSNumber)?.int64Value
        )
        Task { @MainActor in
            if let bundleID {
                self.meetingState.clear(bundleID: bundleID)
                self.detector?.markHandled(bundleID: bundleID)
            }

            switch route {
            case .start:
                self.bridge.onStartRecording()
            case .open(let id):
                if self.autoStoppedRecordingID == id { self.autoStop.resetPostStop() }
                self.openSavedRecording(id)
            case .systemAudioSettings:
                RecordingPermissionRepair.openSettings(for: .screenCapture)
            case .reviewMeeting:
                self.openLibrary()
            case .muteMeeting:
                if let bundleID, let app = MeetingCatalog.builtIn.first(where: { $0.matches(bundleID: bundleID) }) {
                    self.prefs.meetingAppEnabled[app.id] = false
                    self.notificationPresenter.withdraw(bundleID: bundleID)
                }
            case .ignore: break
            }
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show the banner even when the app is frontmost.
        completionHandler([.banner, .list])
    }
}

#if DEBUG
private extension AppDelegate {
    var isUITesting: Bool {
        ProcessInfo.processInfo.environment["HARC_UI_TESTING"] == "1"
    }

    var shouldOpenLibraryForUITest: Bool {
        ProcessInfo.processInfo.environment["HARC_UI_TEST_OPEN_LIBRARY"] == "1"
    }

    var shouldOpenMenuForUITest: Bool {
        isUITesting && ProcessInfo.processInfo.environment["HARC_UI_TEST_OPEN_MENU"] == "1"
    }

    var shouldShowCaptureSurfacesForUITest: Bool {
        isUITesting && ProcessInfo.processInfo.environment["HARC_UI_TEST_CAPTURE_SURFACES"] == "1"
    }

    var shouldUseUITestRecordingLoop: Bool {
        isUITesting && ProcessInfo.processInfo.environment["HARC_UI_TEST_FAKE_RECORDING"] == "1"
    }

    /// Where a UI-test run keeps its library, recordings and recovery queue.
    ///
    /// Never nil while UI testing. It used to return nil when the harness
    /// didn't pass `HARC_UI_TEST_ROOT`, and every caller fell back to the real
    /// path — so a run without that variable opened the user's actual library
    /// and left recordings in it (empty titles, one-character transcripts)
    /// plus permanently-unrecoverable entries in their recovery inbox
    /// pointing at a deleted xctrunner container. A test harness must not be
    /// one missing environment variable away from writing to real user data.
    var uiTestRootURL: URL? {
        guard isUITesting else { return nil }
        if let raw = ProcessInfo.processInfo.environment["HARC_UI_TEST_ROOT"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        let fallback = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("harc-ui-test-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    var uiTestDatabaseURL: URL? {
        uiTestRootURL?.appendingPathComponent("HarcUITest.db")
    }

    var uiTestRecoveryQueueURL: URL? {
        uiTestRootURL?.appendingPathComponent("recovery.json")
    }

    func applyUITestConfigurationIfNeeded() {
        guard isUITesting, let root = uiTestRootURL else { return }
        // These assignments land in the user's real UserDefaults domain — the
        // app shares one suite. Record what was there so a test run doesn't
        // silently leave auto-summarize and meeting detection switched off.
        UITestPreferenceRestore.capture(prefs)
        let recordingsURL = root.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsURL, withIntermediateDirectories: true)

        prefs.destinationPath = recordingsURL.path
        prefs.autoSummarizeEnabled = false
        prefs.meetingDetectionEnabled = false
        prefs.postStopNotificationEnabled = false
    }

    func restoreUITestPreferencesIfNeeded() {
        guard isUITesting else { return }
        UITestPreferenceRestore.restore(prefs)
    }

    func startUITestRecording(at startedAt: Date) async {
        uiTestRecordingStartedAt = startedAt
        state.markStarted(at: startedAt)
        bridge.setActiveCaptureStatus(ActiveCaptureStatus(
            sourceState: .micAndSystemAudio,
            cachePath: RecordingDestination.cacheDirectory().path,
            destinationPath: prefs.destinationPath,
            startedAt: startedAt
        ))
        state.appendPreview(uiTestRecordingTranscript)
        bridge.markActiveTranscriptUpdate(at: startedAt.addingTimeInterval(1))
    }

    func stopUITestRecording(
        startedAt: Date?,
        autoStopReason: AutoStopController.StopReason?
    ) async {
        let startedAt = startedAt ?? Date()
        let endedAt = Date()

        do {
            let destination = RecordingDestination(baseDirectory: prefs.destinationURL)
            let wavURL = try destination.publicPath(for: startedAt)
            try FileManager.default.createDirectory(
                at: wavURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(repeating: 42, count: 4096).write(to: wavURL, options: .atomic)

            let transcript = uiTestRecordingTranscript
            let sessionTranscript = SessionTranscript(
                startedAt: startedAt,
                endedAt: endedAt,
                audioPath: wavURL.path,
                joinedText: transcript,
                words: uiTestWords(for: transcript),
                speakers: [
                    SpeakerSegment(speaker: 0, startMs: 0, endMs: 4_000),
                    SpeakerSegment(speaker: 1, startMs: 4_000, endMs: 9_000),
                ],
                chunks: [
                    ChunkResult(
                        startMs: 0,
                        endMs: 9_000,
                        text: transcript,
                        words: uiTestWords(for: transcript),
                        speakers: [
                            SpeakerSegment(speaker: 0, startMs: 0, endMs: 4_000),
                            SpeakerSegment(speaker: 1, startMs: 4_000, endMs: 9_000),
                        ],
                        processingMs: 12
                    ),
                ]
            )
            try TranscriptWriter.writeSiblings(transcript: sessionTranscript, nextTo: wavURL)
            let txtURL = wavURL.deletingPathExtension().appendingPathExtension("md")
            let jsonURL = wavURL.deletingPathExtension().appendingPathExtension("json")

            state.markStopped(wavURL: wavURL, txtURL: txtURL, jsonURL: jsonURL)
            let recording = Recording(
                wavPath: wavURL.path,
                txtPath: txtURL.path,
                jsonPath: jsonURL.path,
                startedAt: startedAt,
                endedAt: endedAt,
                title: uiTestRecordingTitle,
                transcriptText: transcript,
                tags: ["ui-test", "live-loop"],
                speakerNames: [0: "Alyssa", 1: "Marco"]
            )
            let savedID = await persistStoppedRecording(recording)
            if let savedID, let store {
                postProcessingState.begin(recordingID: savedID)
                postProcessingState.succeed(recordingID: savedID, speakerCount: 0)
                if let persisted = try? await store.fetch(id: savedID) {
                    bridge.trayState.show(
                        title: persisted.displayTitle,
                        transcript: persisted.transcriptText ?? "",
                        recordingID: savedID,
                        wavPath: persisted.wavPath,
                        outcome: .savedSafely(title: persisted.displayTitle, wavPath: persisted.wavPath)
                    )
                } else {
                    bridge.trayState.show(
                        title: uiTestRecordingTitle,
                        transcript: transcript,
                        recordingID: savedID,
                        wavPath: wavURL.path,
                        outcome: .savedSafely(title: uiTestRecordingTitle, wavPath: wavURL.path)
                    )
                }
            }
            autoStoppedRecordingID = savedID
            autoStop.end(autoStopReason: autoStopReason)
            // The session has released the mic; resume banking if enabled.
            syncPreRollCapture()
        } catch {
            presentError(error, title: "Couldn’t save the test recording")
        }

        uiTestRecordingStartedAt = nil
        previewTask?.cancel()
        previewTask = nil
        resetUI()
    }

    func configureProjectReviewUITest(store: RecordingStore) async throws {
        guard isUITesting,
              ProcessInfo.processInfo.environment["HARC_UI_TEST_PROJECT_REVIEW"] == "host",
              let root = uiTestRootURL,
              HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(
                root.path
              ) else { return }
        let metadata = try await store.libraryMetadata()
        guard metadata.writerMode == .standalone else { return }
        let project = try await store.createKnowledgeProject(name: "Customer renewal")
        for recording in try await store.fetchAll() {
            guard let id = recording.id, let text = recording.transcriptText,
                  !text.isEmpty else { continue }
            _ = try await store.proposeProjectMatch(recordingID: id, projectID: project.id,
                quote: text, generatorID: "isolated-ui-fixture")
        }
        let lease = try await store.enableHostMode(expectedLibraryID: metadata.libraryID,
            hostAuthorityID: try HostAuthorityID(Data(repeating: 0x71, count: 32)), hostStateID: .random())
        projectReviewUITestStore = store
        projectReviewUITestLease = lease
        bridge.projectReviewFixtureReady = true
    }

    func seedUITestLibraryIfNeeded(store: RecordingStore) async throws {
        guard ProcessInfo.processInfo.environment["HARC_UI_TEST_SEED_LIBRARY"] == "1",
              let root = uiTestRootURL else {
            return
        }
        if let state = ProcessInfo.processInfo.environment["HARC_UI_TEST_LIBRARY_STATE"] {
            try await seedTideFidelityLibrary(state: state, root: root, store: store)
            return
        }
        if !(try await store.fetchAll(includeDeleted: true)).isEmpty {
            return
        }

        let recordingsURL = root.appendingPathComponent("Recordings", isDirectory: true)
        let startedAt = Date(timeIntervalSince1970: 1_779_032_400)
        let dayURL = recordingsURL
            .appendingPathComponent("2026", isDirectory: true)
            .appendingPathComponent("2026-05-18", isDirectory: true)
        try FileManager.default.createDirectory(at: dayURL, withIntermediateDirectories: true)

        let wavURL = dayURL.appendingPathComponent("09-00-00.wav")
        let txtURL = dayURL.appendingPathComponent("09-00-00.md")
        let jsonURL = dayURL.appendingPathComponent("09-00-00.json")
        let transcript = "Amy: The customer renewal is healthy, but pricing risk is still open. Jason: Send the renewal plan by Friday."
        try writeUITestWaveform(to: wavURL)
        try OKFMarkdown.render(OKFMarkdown.Fields(
            title: "UI Test Customer Renewal",
            startedAt: startedAt,
            wavFileName: wavURL.lastPathComponent,
            transcript: transcript
        )).write(to: txtURL, atomically: true, encoding: .utf8)
        try uiTestTranscriptJSON(
            audioPath: wavURL.path,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(90),
            text: transcript
        )
        .write(to: jsonURL, atomically: true, encoding: .utf8)

        if ProcessInfo.processInfo.environment["HARC_UI_TEST_CAPTURE_ISSUE"] == "1" {
            var integrity = CaptureIntegrityReport()
            integrity.record(source: .systemAudio, reason: .bufferOverrun, frameOffset: 100)
            try integrity.save(nextTo: wavURL)
        }

        let recording = try await store.upsert(Recording(
            wavPath: wavURL.path,
            txtPath: txtURL.path,
            jsonPath: jsonURL.path,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(90),
            title: "UI Test Customer Renewal",
            transcriptText: transcript,
            tags: ["customer", "renewal"],
            speakerNames: [0: "Amy", 1: "Jason"],
            summaryMarkdown: "The customer renewal is healthy, but pricing risk remains open.",
            actionItemsMarkdown: "- [ ] Jason: send the renewal plan by Friday",
            summaryModelID: "ui-test-model",
            summaryGeneratedAt: startedAt.addingTimeInterval(120),
            summarySourceWordCount: 19
        ))
        if ProcessInfo.processInfo.environment["HARC_UI_TEST_BOUND_SPEAKERS"] == "1", let id = recording.id {
            // Synthetic UI state only: this fixture does not qualify capture or voice accuracy.
            let pcmHash = try CanonicalPCMHash(Data(repeating: 7, count: 32))
            try await store.setCanonicalPCM(id: id, hash: pcmHash, totalFrames: 1_440_000)
            let data = try Data(contentsOf: jsonURL)
            try await store.updateProcessing(id: id, descriptor: .pending)
            _ = try await store.stageHostProcessedTranscriptIfNotReady(recordingID: id,
                text: transcript, modelID: "ui-test", structuredTranscriptData: data)
            var evidenceByIndex: [Int: Data] = [:]
            for index in 0..<2 {
                let evidence = try SpeakerEvidenceSnapshot(canonicalRecordingID: recording.canonicalID,
                    canonicalPCMHash: pcmHash, producerDeviceID: DeviceID(Data(repeating: 8, count: 32)),
                    processingArtifactSHA256: Data(SHA256.hash(data: data)), localClusterID: "host-speaker-\(index)",
                    embedding: QuantizedSpeakerEmbedding(dimensions: 3,
                        values: Data(index == 0 ? [127, 0, 0] : [0, 127, 0]), scale: 0.5),
                    modelID: "wespeaker_v2", speechDurationMs: 45000, segmentCount: 1)
                evidenceByIndex[index] = try await store.retainSpeakerEvidence(evidence)
            }
            _ = try await store.publishHostProcessedProjectionIfNotReady(recordingID: id, speakerEvidence: evidenceByIndex)
        }
    }

    /// Presentation fixtures only, always below the isolated DEBUG test root.
    /// Zero/short captures are retained as distinct rows, including the same minute.
    private func seedTideFidelityLibrary(state: String, root: URL, store: RecordingStore) async throws {
        guard (try await store.fetchAll(includeDeleted: true)).isEmpty, state != "empty" else { return }
        if state == "selection-latency" {
            try await seedSelectionLatencyLibrary(root: root, store: store)
            return
        }
        let directory = root.appendingPathComponent("Recordings/Fidelity", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let today = Calendar.current.startOfDay(for: .now)
        let start = today.addingTimeInterval(9 * 3600)
        let count = state == "short-day" ? 18 : state == "origins" ? 2 : 1
        for index in 0..<count {
            let long = state == "complete" || state == "integrity" || state == "origins" || state == "live"
            let duration: Double = long ? 42 * 60 : state == "zero" ? 0 : state == "short" ? 0.4 : state == "short-day" ? [0, 0.4, 1][index % 3] : 90
            let began = start.addingTimeInterval(Double(index * 2))
            let ended = began.addingTimeInterval(duration)
            let wav = directory.appendingPathComponent("fixture-\(index).wav")
            let markdown = wav.deletingPathExtension().appendingPathExtension("md")
            let json = wav.deletingPathExtension().appendingPathExtension("json")
            let title = long ? "Customer renewal planning" : nil
            let sentences = ["The customer renewal is healthy, but pricing risk is still open.",
                             "Send the renewal plan by Friday.",
                             "I will confirm the decision with the account team."]
            let text = sentences.joined(separator: " ")
            try writeUITestWaveform(to: wav, duration: duration)
            // Untitled intentionally has an OKF file with no transcript: file existence
            // alone must not make the summary's Generate action available.
            try OKFMarkdown.render(OKFMarkdown.Fields(title: title ?? "", startedAt: began,
                wavFileName: wav.lastPathComponent, transcript: long ? text : ""))
                .write(to: markdown, atomically: true, encoding: .utf8)
            if long {
                var object = try JSONSerialization.jsonObject(with: Data(uiTestTranscriptJSON(
                    audioPath: wav.path, startedAt: began, endedAt: ended, text: text).utf8)) as! [String: Any]
                object["speakers"] = [
                    ["startMs": 0, "endMs": 840000, "speaker": 0],
                    ["startMs": 840000, "endMs": 1680000, "speaker": 1],
                    ["startMs": 1680000, "endMs": 2520000, "speaker": 2]]
                object["words"] = sentences.enumerated().flatMap { speaker, sentence in
                    sentence.split(separator: " ").enumerated().map { offset, word in
                        ["text": String(word), "startMs": speaker * 840000 + offset * 600,
                         "endMs": speaker * 840000 + (offset + 1) * 600] as [String: Any]
                    }
                }
                try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: json)
            }
            if state == "integrity" {
                var report = CaptureIntegrityReport()
                report.record(source: .systemAudio, reason: .bufferOverrun, frameOffset: 100)
                try report.save(nextTo: wav)
            }
            let device = try DeviceID(Data(repeating: 42, count: 32))
            _ = try await store.upsert(Recording(wavPath: wav.path, txtPath: markdown.path,
                jsonPath: long ? json.path : nil, startedAt: began, endedAt: ended,
                title: title, transcriptText: long ? text : nil,
                speakerNames: long ? [0: "Amy", 1: "Jason", 2: "Priya"] : [:],
                summaryMarkdown: long ? "The customer renewal is healthy. Pricing risk remains open; the team agreed to confirm the plan by Friday." : nil,
                actionItemsMarkdown: long ? "- [ ] Jason: send the renewal plan by Friday\n- [ ] Priya: confirm the decision with the account team" : nil,
                notesMarkdown: long ? "Ask the account team about the revised pricing before the next customer call." : nil,
                summaryModelID: long ? "ui-test-model" : nil,
                summaryGeneratedAt: long ? ended : nil,
                originID: nil))
            if state == "origins", index == 0 {
                // Generic upsert correctly discards caller-supplied provenance.
                // Seed only this fresh, isolated DEBUG database, before observers
                // start; production origin admission and storage APIs stay intact.
                guard let writer = store.dbReader as? any DatabaseWriter else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let bytes = device.rawBytes
                let recordingUUID = UUID().uuidString.lowercased()
                let path = wav.path
                try await writer.write { database in
                    try database.execute(sql: "UPDATE recordings SET origin_device_id = ?, origin_recording_uuid = ? WHERE wav_path = ?",
                                         arguments: [bytes, recordingUUID, path])
                }
            }
        }
    }

    /// Large sidecar plus a small neighbor exercises selection without real data.
    private func seedSelectionLatencyLibrary(root: URL, store: RecordingStore) async throws {
        let directory = root.appendingPathComponent("Recordings/Selection", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(9 * 3600)
        for isLong in [true, false] {
            let name = isLong ? "large" : "quick"
            let wav = directory.appendingPathComponent(name + ".wav")
            let md = directory.appendingPathComponent(name + ".md")
            let json = directory.appendingPathComponent(name + ".json")
            let duration: Double = isLong ? 2520 : 2
            let title = isLong ? "Large selection fixture" : "Quick selection fixture"
            let count = isLong ? 32000 : 4
            let words = (0..<count).map { index in
                Word(text: "word\(index % 100)", startMs: index * 75, endMs: index * 75 + 60)
            }
            let speakers = stride(from: 0, to: count, by: 8).map { index in
                SpeakerSegment(speaker: (index / 8) % 3, startMs: index * 75,
                               endMs: min(count, index + 8) * 75)
            }
            let text = words.map(\.text).joined(separator: " ")
            let began = start.addingTimeInterval(isLong ? 60 : 0)
            let ended = began.addingTimeInterval(duration)
            let session = SessionTranscript(startedAt: began, endedAt: ended,
                audioPath: wav.path, joinedText: text, words: words, speakers: speakers, chunks: [])
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(session).write(to: json)
            try OKFMarkdown.render(OKFMarkdown.Fields(title: title, startedAt: began,
                wavFileName: wav.lastPathComponent, transcript: text))
                .write(to: md, atomically: true, encoding: .utf8)
            try writeUITestWaveform(to: wav, duration: duration)
            _ = try await store.upsert(Recording(wavPath: wav.path, txtPath: md.path,
                jsonPath: json.path, startedAt: began, endedAt: ended, title: title,
                transcriptText: text, speakerNames: [0: "Amy", 1: "Jason", 2: "Priya"]))
        }
    }

    /// A valid synthetic 16 kHz mono master lets visual tests exercise the
    /// actual waveform and player without touching a real recording.
    private func writeUITestWaveform(to url: URL, duration: Double = 90) throws {
        let frameCount = Int(16_000 * duration)
        let dataBytes = UInt32(frameCount * 2)
        var wav = Data()
        wav.reserveCapacity(16_044)
        func bytes(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        func bytes(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        bytes(36 + dataBytes)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        bytes(UInt32(16))
        bytes(UInt16(1))
        bytes(UInt16(1))
        bytes(UInt32(16_000))
        bytes(UInt32(32_000))
        bytes(UInt16(2))
        bytes(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        bytes(dataBytes)
        FileManager.default.createFile(atPath: url.path, contents: wav)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // Precompute a small palette, then stream half-second PCM blocks.
        // Long fixtures remain quick enough for the launch deadline.
        let amplitudes = [80] + (0..<29).map { 2_500 + $0 * 290 }
        let blocks = amplitudes.map { amplitude -> Data in
            var block = Data(capacity: 16_000)
            for frame in 0..<8_000 {
                let cycle = frame % 160
                let triangle = (cycle < 80 ? cycle : 160 - cycle) - 40
                let sample = Int16(triangle * amplitude / 40)
                block.append(UInt8(truncatingIfNeeded: sample))
                block.append(UInt8(truncatingIfNeeded: sample >> 8))
            }
            return block
        }
        var remaining = frameCount
        var halfSecond = 0
        while remaining > 0 {
            let pause = halfSecond < 8 || (halfSecond % 31) < 3
            let block = blocks[pause ? 0 : 1 + (halfSecond * 37 + 11) % 29]
            try handle.write(contentsOf: block.prefix(min(8_000, remaining) * 2))
            remaining -= min(8_000, remaining)
            halfSecond += 1
        }
    }

    func uiTestTranscriptJSON(audioPath: String, startedAt: Date, endedAt: Date, text: String) -> String {
        let escapedAudioPath = audioPath.replacingOccurrences(of: #"""#, with: #"\""#)
        let escapedText = text.replacingOccurrences(of: #"""#, with: #"\""#)
        return """
        {
          "audioPath": "\(escapedAudioPath)",
          "chunks": [],
          "endedAt": \(Int(endedAt.timeIntervalSince1970)),
          "joinedText": "\(escapedText)",
          "speakers": [
            {"endMs": 45000, "speaker": 0, "startMs": 0},
            {"endMs": 90000, "speaker": 1, "startMs": 45000}
          ],
          "startedAt": \(Int(startedAt.timeIntervalSince1970)),
          "words": [
            {"endMs": 500, "startMs": 0, "text": "Amy"},
            {"endMs": 1000, "startMs": 500, "text": "customer"},
            {"endMs": 1500, "startMs": 1000, "text": "renewal"},
            {"endMs": 45500, "startMs": 45000, "text": "Jason"},
            {"endMs": 46000, "startMs": 45500, "text": "Friday"}
          ]
        }
        """
    }

    var uiTestRecordingTitle: String {
        ProcessInfo.processInfo.environment["HARC_UI_TEST_RECORDING_TITLE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            ?? "UI Test Live Pipeline Review"
    }

    var uiTestRecordingTranscript: String {
        ProcessInfo.processInfo.environment["HARC_UI_TEST_RECORDING_TRANSCRIPT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            ?? "Alyssa: Budget owner confirmed the launch checklist is complete. Marco: Send the customer recap by Friday and keep the renewal risk visible."
    }

    func uiTestWords(for transcript: String) -> [Word] {
        transcript
            .split(separator: " ")
            .enumerated()
            .map { index, word in
                Word(
                    text: String(word).trimmingCharacters(in: .punctuationCharacters),
                    startMs: index * 400,
                    endMs: (index + 1) * 400
                )
            }
    }
}
#else
private extension AppDelegate {
    var isUITesting: Bool { false }
    var shouldOpenLibraryForUITest: Bool { false }
    var shouldOpenMenuForUITest: Bool { false }
    var shouldShowCaptureSurfacesForUITest: Bool { false }
    var shouldUseUITestRecordingLoop: Bool { false }
    var uiTestDatabaseURL: URL? { nil }
    var uiTestRecoveryQueueURL: URL? { nil }
    func applyUITestConfigurationIfNeeded() {}
    func restoreUITestPreferencesIfNeeded() {}
    func startUITestRecording(at startedAt: Date) async {}
    func stopUITestRecording(startedAt: Date?, autoStopReason: AutoStopController.StopReason?) async {}
    func seedUITestLibraryIfNeeded(store: RecordingStore) async throws {}
}
#endif

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private struct StatusPopoverRoot: View {
    @ObservedObject var bridge: HarcAppBridge
    @ObservedObject var dictationState: DictationState
    @ObservedObject var dictationModeStore: DictationModeStore
    @ObservedObject var dictationHistoryStore: DictationHistoryStore
    let onStopDictation: () -> Void
    let onCancelDictation: () -> Void
    let onOpenDictationHistory: () -> Void
    @EnvironmentObject private var prefs: HarcPreferences

    private var dictationStatusText: String? {
        switch dictationState.phase {
        case .idle: return nil
        case .requestingMic: return "Waiting for microphone access…"
        case .loadingModel: return "Loading speech model…"
        case .loadingTransformModel(let name): return "Loading \(name)…"
        case .listening: return "Listening…"
        case .transcribing: return "Transcribing…"
        case .transforming:
            return "\((dictationState.sessionModeOverride ?? dictationModeStore.activeMode).name)…"
        case .inserting: return "Inserting…"
        case .done(let outcome): return outcome.message
        case .error(let message): return message
        }
    }

    var body: some View {
        MenuBarPanelView(
            bridge: bridge,
            isClient: prefs.activeRuntimeRole == .client,
            dictationActive: dictationState.isActive,
            dictationStatusText: dictationStatusText,
            onStartDictation: bridge.onStartDictation,
            onStopDictation: onStopDictation,
            onCancelDictation: onCancelDictation,
            dictationModes: dictationModeStore.modes,
            activeDictationModeID: dictationModeStore.activeMode.id,
            onSelectDictationMode: { dictationModeStore.setActiveMode(id: $0) },
            dictationHistory: dictationHistoryStore.entries,
            onCopyDictationHistoryEntry: { FrontmostAppPaster.copyOnly($0.text) },
            onClearDictationHistory: { dictationHistoryStore.clear() },
            onOpenDictationHistory: onOpenDictationHistory,
            availableUpdate: bridge.availableUpdate,
            onInstallUpdate: bridge.onInstallUpdate
        )
        .task {
            while !Task.isCancelled {
                await bridge.refreshTodayRecordings()
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
        .preferredColorScheme(prefs.appearance.colorScheme)
    }
}

/// Hosting controller for the menu-bar panel.
///
/// SwiftUI content inside an `NSPopover` never sees Escape: `.transient` only
/// covers clicks outside, so the panel could be dismissed by clicking its
/// menu-bar icon again and by essentially nothing else. `cancelOperation` is
/// the AppKit hook for the Escape key, and it reaches here through the
/// responder chain.
final class PanelHostingController<Content: View>: NSHostingController<Content> {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
