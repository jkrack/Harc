import SwiftUI
import Foundation
import KeyboardShortcuts
import HarcStore
import HarcExport
import HarcClient
import HarcCore
import HarcModels
import HarcSummarize
import HarcAudio
import HarcPresenceUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Notifications

public extension NSNotification.Name {
    /// Posted by AppDelegate when the user invokes "open library + focus search".
    /// `HarcWindowRootView` observes this to activate its search field.
    static let harcLibraryFocusSearch = NSNotification.Name("HarcLibraryFocusSearch")
}


// MARK: - HarcWindowRootView

/// Main window root view. Hosts a `NavigationSplitView` with a recording-list
/// sidebar (grouped by date / pinned), a transcript detail pane, and an
/// inspector panel showing speaker and file metadata.
///
/// Toolbar actions (Edit, Export, Delete, recording pill) are wired in.
/// This view is hosted by `HarcWindowController`.
public struct HarcWindowRootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @ObservedObject var libraryVM: LibraryViewModel
    @ObservedObject var recordingState: RecordingState
    @ObservedObject var bridge: HarcAppBridge
    @ObservedObject var peopleVM: PeopleViewModel

    let store: RecordingStore
    let canReviewProjects: @MainActor () -> Bool
    @State private var showProjectReview = false
    private enum QuickThoughtPresentation: Hashable, Identifiable {
        case regular
        case dictationPractice

        var id: Self { self }
    }
    // Carry the mode in the presentation itself. Separate Boolean state can
    // open the sheet with the previous mode on its first presentation.
    @State private var quickThoughtPresentation: QuickThoughtPresentation?
    @State private var pendingFirstCaptureChoice: FirstCaptureChoice?
    let quickThoughts: QuickThoughtStore?
    let quickThoughtDictation: DictationController?
    @State private var projectReviewNavigation = UUID()
    let reIDService: SpeakerReIDService
    let summarizerService: SummarizerService
    let onDelete: (Recording) -> Void
    /// Import audio/video files into the library. Nil hides the import
    /// button and disables drag-and-drop (e.g. in previews/tests).
    let onImportFiles: (([URL]) -> Void)?
    /// Cancel the in-flight import batch. Nil hides the banner's Cancel.
    let onCancelImport: (() -> Void)?
    /// Enqueue a combined summary for a session. Nil (previews/tests) hides
    /// the Summarize affordances in the session detail pane.
    let onSummarizeSession: ((Int64) -> Void)?
    @ObservedObject var importState: MediaImportState
    @ObservedObject var reprocessState: LocalLibraryReprocessState
    /// Present only for the distinct On This Mac library in Client mode.
    let onReprocessRecording: ((Recording) -> Void)?
    let onReprocessAll: (() -> Void)?

    // MARK: View state

    /// Primary selection — `.recording(wavPath:)` for recordings, `.person(id:)` for People.
    @State var selection: LibrarySelection?
    @State var mutationFailure: LibraryMutationFailure?
    @State var inspectorOpen: Bool = false
    @State var hasPresentedInspector = false
    @State var showingAddPerson = false

    @State var libraryNotice: String?
    @State private var noticeExpiry: Task<Void, Never>?
    @State var copyRequest = UUID()
    @State var voiceRequest: (recordingID: Int64, speaker: Int, time: Int?)?
    @State var voiceSeekTime: (path: String, milliseconds: Int)?
    @FocusState var titleFocused: Bool
    /// Set when the user picks Delete from a sidebar context menu — drives
    /// the destructive confirmation alert.
    @State var pendingDeleteRecording: Recording? = nil
    /// Set when the user picks "Combine Into Session…" — drives the sheet
    /// listing that day's recordings.
    @State var combineSessionContext: CombineSessionContext? = nil
    /// Set when the user asks to dissolve a session — drives the confirm
    /// alert (recordings are untouched; the wording says so).
    @State var pendingDissolveSession: Session? = nil
    /// When the .json sidecar is available, we render structured turns
    /// (timestamp + speaker + text) instead of the flat .txt blob.
    @State var transcriptSegments: [TranscriptDisplaySegment] = []
    @State var transcriptTurnSpeakerIndices: [Int] = []
    @State var speakerMetadata: RecordingSpeakerMetadata?
    @State var transcriptLoadError: String? = nil
    @State var transcriptLoadTask: Task<Void, Never>?
    @State var transcriptLoadGeneration = UUID()
    @State var transcriptLoadingRecording: Recording?
    @State var transcriptIsLoading = false
    @State var transcriptFindVisible = false
    @State var transcriptSearchText = ""
    @State var transcriptSearchIndex = 0
    @State var transcriptSearchMatches: [TranscriptSearchMatch] = []
    @State var transcriptSearchTask: Task<Void, Never>?
    @State var speakerRewriteTask: Task<Void, Never>?
    @FocusState var transcriptSearchFocused: Bool
    @State var detailEnvelope: [Float] = []
    /// Loader/saver for the recording open in the detail pane — the OKF-aware
    /// engine the retired editor window used, now serving the single surface.
    @State var detailDocument: TranscriptDocument? = nil
    /// The editable transcript the pane binds to. Autosaved on pause.
    @State var editorText: String = ""
    @State var editorHighlight: NSRange? = nil
    @State var editorDirty = false
    @State var editorSaveError: String? = nil
    @State var lastAutosaveAt: Date? = nil
    @State var editorRevision = UUID()
    @State var editorKey: TranscriptSaveCoordinator.Key?
    /// Vocabulary suggestions from the latest transcript edit (#101) —
    /// offered, never auto-added. Session-scoped dismissals so a refused
    /// pair doesn't reappear on every subsequent save.
    @State var vocabCandidates: [VocabularyCorrectionDetector.Candidate] = []
    @State var dismissedVocabPairs: Set<VocabularyCorrectionDetector.Candidate> = []
    @State var lastSavedEditorText: String? = nil
    /// Character offsets where a speaker turn begins ("Name: …" lines),
    /// computed at load for the boundary-jump commands.
    @State var speakerBoundaries: [Int] = []
    @State var titleOwner: Int64?
    @StateObject var titleEdits = RecordingTitleEdits()
    @State var librarySearchFocusToken = 0
    @State var recordingDetailSection: RecordingDetailSection = .notes
    @State var showsRecordingSummary = true
    @State var notesDraft = RecordingNotesDraft()
    /// The one playback transport for the pane — the transcript's
    /// ⌘-click-to-seek and word highlight drive the same clock the waveform
    /// shows, instead of the second player the editor window used to own.
    @StateObject var playerModel = WaveformPlayerModel()
    /// The Activity sheet — readiness, recovery and running jobs, told once.
    @State var showActivity = false
    /// Resolved speaker labels for the current selection, keyed by speaker
    /// index. Populated asynchronously on selection change via
    /// `loadResolvedLabels()` so Person-linked names show up in transcript
    /// turns. Falls back to the raw `recordings.speaker_names` JSON or
    /// "Speaker N+1" when no Person link exists (same resolution order as
    /// `RecordingStore.resolvedSpeakerName`).
    @State var resolvedSpeakerLabels: [Int: String] = [:]
    @State var resolvedSpeakerLabelRecordingID: Int64?
    /// Labels currently materialized in `editorText`. Kept separately from
    /// the resolved store snapshot so repeated renames can replace the prior
    /// visible head without touching transcript bodies.
    @State var renderedSpeakerLabels: [Int: String] = [:]

    // Task 8.1: pending suggestions for the inspector chip system
    @State var inspectorPendingSuggestions: [PendingSuggestion] = []
    @State var inspectorConfirmationBySpeaker: [Int: Bool] = [:]
    @State var inspectorConfirmationRecordingID: Int64?
    @State var inspectorSuggestionReviews = SpeakerSuggestionReviewBatch.empty
    @State var inspectorSlotReviews = SpeakerSlotReviewBatch.empty
    @State var inspectorSuggestionLoads = SpeakerReviewLoadGeneration()
    /// Stats for Nerds for the current selection, assembled async from the
    /// JSON sidecar + store. Nil hides the section.
    @State var nerdStats: RecordingNerdStats? = nil
    // Task 8.1/8.2: Person name lookup and full list for the picker
    @State var allPeopleByID: [Int64: String] = [:]
    @State var allPeople: [Person] = []
    @State var restoredSelection: LibrarySelection?
    @State var exportSelection: RecordingExportSelection?
    @State var exportRequest = UUID()
    @State var exportDraft = RecordingExportDraft(includeSummary: true)
    /// True while a drag with file URLs hovers over the window.
    @State var importDropTargeted = false
    @State var confirmingReprocessAll = false

    // MARK: Environment

    @EnvironmentObject var prefs: HarcPreferences
    @EnvironmentObject var postProcessing: RecordingPostProcessingState
    @EnvironmentObject var modelStore: ModelManagerStore
    @EnvironmentObject var queueStore: SummarizationQueueStore

    // MARK: Init

    public init(
        libraryVM: LibraryViewModel,
        recordingState: RecordingState,
        bridge: HarcAppBridge,
        peopleVM: PeopleViewModel,
        store: RecordingStore,
        reIDService: SpeakerReIDService,
        summarizerService: SummarizerService,
        onDelete: @escaping (Recording) -> Void,
        onImportFiles: (([URL]) -> Void)? = nil,
        onCancelImport: (() -> Void)? = nil,
        importState: MediaImportState = MediaImportState(),
        quickThoughts: QuickThoughtStore? = nil,
        quickThoughtDictation: DictationController? = nil,
        onSummarizeSession: ((Int64) -> Void)? = nil,
        reprocessState: LocalLibraryReprocessState = LocalLibraryReprocessState(),
        onReprocessRecording: ((Recording) -> Void)? = nil,
        onReprocessAll: (() -> Void)? = nil,
        canReviewProjects: @escaping @MainActor () -> Bool = { false }
    ) {
        self.libraryVM = libraryVM
        self.recordingState = recordingState
        self.bridge = bridge
        self.peopleVM = peopleVM
        self.store = store
        self.quickThoughts = quickThoughts
        self.quickThoughtDictation = quickThoughtDictation
        self.canReviewProjects = canReviewProjects
        self.reIDService = reIDService
        self.summarizerService = summarizerService
        self.onDelete = onDelete
        self.onImportFiles = onImportFiles
        self.onCancelImport = onCancelImport
        self.importState = importState
        self.onSummarizeSession = onSummarizeSession
        self.reprocessState = reprocessState
        self.onReprocessRecording = onReprocessRecording
        self.onReprocessAll = onReprocessAll
    }

    // MARK: Body

    var pendingDeleteRecordingBinding: Binding<Bool> {
        Binding(
            get: { pendingDeleteRecording != nil },
            set: { isPresented in
                if !isPresented { pendingDeleteRecording = nil }
            }
        )
    }

    var recordingPathsForNavigation: [String] {
        libraryVM.recordings.map(\.wavPath)
    }

    var personIDsForNavigation: [Int64] {
        peopleVM.people.map { $0.person.id }
    }

    var sessionIDsForNavigation: [Int64] {
        libraryVM.sessions.map(\.id)
    }

    var navigationValidationToken: String {
        [
            recordingPathsForNavigation.joined(separator: "\u{1f}"),
            personIDsForNavigation.map(String.init).joined(separator: "\u{1f}"),
            sessionIDsForNavigation.map(String.init).joined(separator: "\u{1f}"),
        ].joined(separator: "\u{1e}")
    }

    public var body: some View {
        return VStack(spacing: 0) {
            split
            Divider()
            libraryFooter
        }
        .frame(minWidth: 900, minHeight: 600)
        .background(HarcLibraryStyle.window)
        .tint(HarcLibraryStyle.accent)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .accessibilityIdentifier("harc.library.root")
        .onDrop(of: [.fileURL], isTargeted: $importDropTargeted) { providers in
            handleImportDrop(providers)
        }
        .overlay {
            // Drop-highlight while a file drag hovers — import affordance.
            if importDropTargeted, onImportFiles != nil {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showActivity) {
            ActivityView(
                bridge: bridge,
                importState: importState,
                onCancelImport: onCancelImport,
                onImportFiles: onImportFiles,
                onDismiss: { showActivity = false }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .harcLibraryShowActivity)) { _ in
            showActivity = true
        }
        .onAppear(perform: handleAppear)
        .onDisappear(perform: handleDisappear)
        .task(id: bridge.requestedLibraryRecordingID) {
            guard let id = bridge.requestedLibraryRecordingID else { return }
            await openRequestedRecording(id)
        }
        .onChange(of: selection) { old, _ in
            flushPendingDetailEdits(previousSelection: old)
            let recordingID = selectedRecording?.id
            recordingDetailSection = .initial(
                isSearchHit: !libraryVM.searchText.isEmpty && libraryVM.hits.contains { $0.recording.id == recordingID },
                isSpeakerJump: voiceRequest != nil && voiceRequest?.recordingID == recordingID
            )
            showsRecordingSummary = true
            transcriptFindVisible = false
            transcriptSearchText = ""
            if voiceRequest?.recordingID != selectedRecording?.id { voiceRequest = nil }
            voiceSeekTime = nil
            persistNavigationSnapshot()
            resolvedSpeakerLabels = [:]
            resolvedSpeakerLabelRecordingID = nil
            loadTranscript()
            Task { await loadResolvedLabels() }
        }
        .onChange(of: navigationValidationToken) { _, _ in restoreOrValidateSelection() }
        .alert(
            "Move recording to Trash?",
            isPresented: pendingDeleteRecordingBinding,
            presenting: pendingDeleteRecording
        ) { rec in
            Button("Move to Trash", role: .destructive) {
                let target = rec
                pendingDeleteRecording = nil
                Task {
                    do {
                        try await libraryVM.delete(recording: target)
                        if selection == .recording(wavPath: target.wavPath) { selection = nil }
                        mutationFailure = nil
                    } catch {
                        reportMutationFailure(.deleteRecording(target.displayTitle), error: error)
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingDeleteRecording = nil }
        } message: { rec in
            Text("\u{201C}\(rec.displayTitle)\u{201D} will leave the Library. Harc will move its audio and transcript files to Trash.")
        }
        .sheet(isPresented: $bridge.showsFirstCaptureGuide, onDismiss: finishFirstCaptureChoice) {
            FirstCaptureGuideView(
                blocker: FirstCaptureGuideView.blocker(bridge: bridge),
                offersThoughts: quickThoughts != nil && quickThoughtDictation != nil,
                choose: { choice in
                    pendingFirstCaptureChoice = choice
                    bridge.showsFirstCaptureGuide = false
                },
                openSetup: {
                    pendingFirstCaptureChoice = .setup
                    bridge.showsFirstCaptureGuide = false
                },
                dismiss: { bridge.showsFirstCaptureGuide = false }
            )
        }
        .sheet(item: $quickThoughtPresentation) { presentation in
            if let quickThoughts, let quickThoughtDictation {
                QuickThoughtsView(
                    store: quickThoughts,
                    dictation: quickThoughtDictation,
                    dictationState: quickThoughtDictation.state,
                    recordingState: recordingState,
                    isDictationPractice: presentation == .dictationPractice
                )
            }
        }
        .sheet(isPresented: $showProjectReview) {
            HostProjectRefinementSheet(store: store, bridge: bridge, canWrite: canReviewProjects, source: selectedRecording) { canonicalID in
                let navigation = UUID()
                projectReviewNavigation = navigation
                Task { @MainActor in
                    guard canReviewProjects(),
                          let recording = try? await store.fetch(canonicalID: canonicalID),
                          recording.deletedAt == nil, canReviewProjects(), showProjectReview,
                          projectReviewNavigation == navigation else { return }
                    showProjectReview = false
                    libraryVM.searchText = ""
                    libraryVM.filter = .all
                    selection = .recording(wavPath: recording.wavPath)
                }
            }
            .onDisappear { projectReviewNavigation = UUID() }
        }
        .sheet(isPresented: $showingAddPerson) {
            AddPersonSheet { name in
                Task {
                    do {
                        _ = try await store.createPerson(displayName: name)
                        showingAddPerson = false
                        mutationFailure = nil
                    } catch {
                        reportMutationFailure(.addPerson(name), error: error)
                    }
                }
            }
        }
        .sheet(item: $exportSelection) { snapshot in
            RecordingExportSheet(
                recording: snapshot.recording,
                visibleTranscript: snapshot.transcript,
                draft: $exportDraft,
                onCancel: { exportSelection = nil },
                onExported: { exportSelection = nil }
            )
        }
        .sheet(item: $combineSessionContext) { context in
            CombineSessionSheet(
                context: context,
                store: store,
                onCancel: { combineSessionContext = nil },
                onCreated: { sessionID in
                    combineSessionContext = nil
                    selection = .session(id: sessionID)
                    // Auto-summarize follows the same preference the
                    // recording flow honors.
                    if prefs.autoSummarizeEnabled {
                        onSummarizeSession?(sessionID)
                    }
                }
            )
        }
        .alert(
            "Dissolve session?",
            isPresented: Binding(
                get: { pendingDissolveSession != nil },
                set: { if !$0 { pendingDissolveSession = nil } }
            ),
            presenting: pendingDissolveSession
        ) { session in
            Button("Dissolve", role: .destructive) {
                pendingDissolveSession = nil
                guard let id = session.id else { return }
                Task {
                    do {
                        try await libraryVM.deleteSession(id: id)
                        if selection == .session(id: id) { selection = nil }
                        mutationFailure = nil
                    } catch {
                        reportMutationFailure(.dissolveSession(session.displayTitle), error: error)
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingDissolveSession = nil }
        } message: { session in
            Text("\u{201C}\(session.displayTitle)\u{201D} will be removed. The recordings it groups stay in the library, untouched.")
        }
        .confirmationDialog(
            "Reprocess every recording on this Mac?",
            isPresented: $confirmingReprocessAll,
            titleVisibility: .visible
        ) {
            Button("Reprocess All") { onReprocessAll?() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Harc will process each recording locally, then send a protected copy to your adopted Host when it is available. Originals stay in On This Mac.")
        }
        .alert(
            "Some recordings need attention",
            isPresented: Binding(
                get: { reprocessState.failureMessage != nil },
                set: { if !$0 { reprocessState.clearFailure() } }
            )
        ) {
            Button("OK") { reprocessState.clearFailure() }
        } message: {
            Text(reprocessState.failureMessage ?? "Reprocessing did not finish.")
        }
    }

    func handleAppear() {
        restoreNavigationSnapshot()
        libraryVM.start()
        peopleVM.start()
        if detailDocument == nil {
            loadTranscript()
        } else {
            updateTranscriptSearch()
        }
    }

    func handleDisappear() {
        copyRequest = UUID()
        exportRequest = UUID()
        flushPendingDetailEdits(previousSelection: selection)
        speakerRewriteTask?.cancel()
        transcriptSearchTask?.cancel()
        transcriptLoadTask?.cancel()
        transcriptLoadTask = nil
        transcriptLoadingRecording = nil
        if detailDocument == nil { transcriptLoadGeneration = UUID() }
        transcriptIsLoading = false
        libraryVM.stop()
        peopleVM.stop()
    }

    private func finishFirstCaptureChoice() {
        let choice = pendingFirstCaptureChoice
        pendingFirstCaptureChoice = nil
        switch choice {
        case .recording:
            // A shortcut can start capture while the sheet is dismissing.
            // Never let a queued start become a toggle that stops that capture.
            guard FirstCaptureGuideView.blocker(bridge: bridge) == nil else { return }
            bridge.onStartRecording()
        case .quickThought, .dictation:
            quickThoughtPresentation = choice == .dictation ? .dictationPractice : .regular
        case .setup:
            FirstCaptureGuideView.openRepair(bridge: bridge)
        case nil:
            break
        }
    }

    @ViewBuilder
    var split: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .title)
        .onReceive(NotificationCenter.default.publisher(for: .harcLibraryFocusSearch)) { _ in
            librarySearchFocusToken += 1
        }
        .toolbar {
            // Record left the toolbar for the sidebar's top (design 3e): a
            // permanent card can hold state — the live timer, envelope, and
            // banked pre-roll — where a toolbar button could only mutate.
            // The card is above the fold by construction now that the
            // calendar is a popover.

            // Trailing group, cut to the three things people actually do
            // here. Six undifferentiated icon buttons put Delete beside
            // Export; Delete now lives in the row context menu and on the
            // delete key, and Import lives in File › Import and the empty
            // state, where a rare action belongs.
            ToolbarItemGroup {
                if quickThoughts != nil, quickThoughtDictation != nil {
                    Button("Quick Thoughts", systemImage: "text.bubble") {
                        quickThoughtPresentation = .regular
                    }
                    .help("Open Quick Thoughts")
                    .accessibilityIdentifier("libraryQuickThoughts")
                }
                if canReviewProjects() {
                    Button("Connections", systemImage: "point.3.connected.trianglepath.dotted") {
                        showProjectReview = true
                    }
                    .help("Review source-backed project connections on this Host")
                    .accessibilityIdentifier("libraryProjectConnections")
                }
                Button {
                    if let rec = currentRecording { copyForPrompt(rec) }
                } label: {
                    // The actual job, labeled: this is what feeds an LLM.
                    Label("Copy for Prompt", systemImage: "doc.on.doc")
                        .labelStyle(.titleOnly)
                        .font(.harcLabel.weight(.semibold))
                        .padding(.horizontal, HarcSpacing.md)
                        .padding(.vertical, HarcSpacing.sm)
                        .foregroundStyle(HarcTideStyle.onAccent)
                        .background(HarcTideStyle.cyan, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(currentRecording == nil)
                .opacity(currentRecording == nil ? 0.45 : 1)
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help("Copy notes and transcript for pasting into an LLM")

                Menu {
                    Button("Copy Transcript Only") {
                        if let rec = currentRecording { copyTranscript(rec) }
                    }
                    .disabled(currentRecording == nil)
                    Divider()
                    Button("Export…") {
                        if let rec = currentRecording { presentExport(rec) }
                    }
                    .disabled(currentRecording == nil)
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(currentRecording == nil)

                if let onReprocessRecording {
                    Menu("Processing", systemImage: "waveform.badge.arrow.up") {
                        Button("Reprocess for Host") {
                            if let rec = currentRecording {
                                onReprocessRecording(rec)
                            }
                        }
                        .disabled(currentRecording == nil || reprocessState.isRunning)
                        if onReprocessAll != nil {
                            Button("Reprocess All for Host…") {
                                confirmingReprocessAll = true
                            }
                            .disabled(reprocessState.isRunning)
                        }
                    }
                    .disabled(currentRecording == nil && onReprocessAll == nil)
                }

                Button {
                    inspectorOpen.toggle()
                } label: {
                    Label(inspectorToolbarTitle, systemImage: "sidebar.right")
                }
                .disabled(currentRecording == nil)
                .accessibilityIdentifier("harc.library.recordingDetails")
                .help("Show or hide Recording Details")
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    var inspectorToolbarTitle: String {
        let count = inspectorAttentionCount
        return count > 0 ? "Recording Details (\(count) to review)" : "Recording Details"
    }

    var inspectorAttentionCount: Int {
        inspectorConfirmationRecordingID == currentRecording?.id ? inspectorPendingSuggestions.count : 0
    }

    // MARK: - Library footer (status bar)

    var libraryFooter: some View {
        HStack(spacing: 0) {
            Text(footerCountAndStorage)
                .font(.harcMono)
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 16)
            if let countdown = bridge.discardCountdown {
                Button("Undo discard (\(countdown.secondsRemaining)s)") { bridge.onUndoDiscard() }
                    .accessibilityIdentifier("harc.library.undoDiscard")
                    .controlSize(.small)
            } else if let libraryNotice {
                Text(libraryNotice)
                    .font(.harcCaption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("harc.library.copyStatus")
            }
            Spacer(minLength: 16)
            footerStatus
        }
        .padding(.horizontal, HarcSpacing.lg)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Media import

    /// Compact status bar above the footer while an import runs (or just
    /// finished / failed). Hidden entirely when there is nothing to show.

    /// NSOpenPanel for File-style import. Multi-select; filtered to the
    /// audio/video types MediaImportService can convert.
    func presentImportPanel() {
        guard let onImportFiles else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Audio or Video"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = MediaImportService.supportedExtensions
            .compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls.filter(MediaImportService.isSupported)
            if !urls.isEmpty { onImportFiles(urls) }
        }
    }

    /// Drag-and-drop entry: collect file URLs off the providers, filter to
    /// supported media types, and hand them to the import pipeline.
    func handleImportDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let onImportFiles else { return false }
        let candidates = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !candidates.isEmpty else { return false }

        let collector = DropURLCollector(expected: candidates.count) { urls in
            for url in urls where !MediaImportService.isSupported(url) {
                importState.skip(source: url, message: "Unsupported file type.", canRetry: false)
            }
            let supported = urls.filter(MediaImportService.isSupported)
            if !supported.isEmpty { onImportFiles(supported) }
        }
        for provider in candidates {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                collector.add(url)
            }
        }
        return true
    }

    /// The right side of the footer is the live status line — what is
    /// running right now — plus the LOCAL badge, which is the product's
    /// whole claim and earns permanence. The hardware and model string that
    /// used to sit here never changed for the lifetime of an install; it
    /// lives in Settings › About now. Tapping the status opens Activity.
    var footerStatus: some View {
        HStack(spacing: HarcSpacing.sm) {
            if let live = footerLiveStatusText {
                if footerStatusOpensActivity {
                    Button {
                        showActivity = true
                    } label: {
                        footerStatusLabel(live)
                    }
                    .buttonStyle(.plain)
                    .help("Open Activity")
                } else {
                    footerStatusLabel(live)
                }
                Text("·").foregroundStyle(Color(nsColor: .quaternaryLabelColor))
            }
            Text("LOCAL")
                .font(.harcMono.weight(.semibold))
                .tracking(1.0)
                .foregroundStyle(Color.harc(.ready))
                .help("All transcription and summarization runs on this Mac")
        }
    }

    @ViewBuilder
    func footerStatusLabel(_ text: String) -> some View {
        HStack(spacing: HarcSpacing.sm) {
            if footerStatusIsRunning {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(text)
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    var footerLiveStatusText: String? {
        if reprocessState.isRunning,
           let status = reprocessState.statusText { return status }
        if let job = importState.current {
            let queued = importState.queuedCount > 0 ? " (+\(importState.queuedCount))" : ""
            return "\(job.phaseText.isEmpty ? "Importing" : job.phaseText) \(job.filename)\(queued)"
        }
        if case .identifying = postProcessing.current?.phase {
            return "Identifying speakers…"
        }
        if !importState.outcomes.isEmpty {
            let count = importState.outcomes.filter { !$0.imported }.count
            if count > 0 { return "\(count) not imported · Review" }
            return "\(importState.outcomes.count) imported · Review"
        }
        return reprocessState.statusText
    }

    var footerStatusIsRunning: Bool {
        if reprocessState.isRunning || importState.current != nil { return true }
        if case .identifying = postProcessing.current?.phase { return true }
        return false
    }

    var footerStatusOpensActivity: Bool {
        !reprocessState.isRunning && (
            importState.current != nil || !importState.outcomes.isEmpty
                || postProcessingIsIdentifying
        )
    }

    var postProcessingIsIdentifying: Bool {
        if case .identifying = postProcessing.current?.phase { return true }
        return false
    }

    var footerCountAndStorage: String {
        let isSearching = !libraryVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let count = isSearching ? libraryVM.hits.count : libraryVM.recordings.count
        let label = count == 1 ? "recording" : "recordings"
        return "\(count) \(label) · \(footerStorageString)"
    }

    var footerStorageString: String {
        let fmt = ByteCountFormatter()
        // KB included deliberately. Restricting to MB/GB rendered any library
        // under half a megabyte as "0 MB", which reads as a library that
        // failed to load rather than one that is simply small.
        fmt.allowedUnits = [.useKB, .useMB, .useGB]
        fmt.countStyle = .file
        return fmt.string(fromByteCount: libraryVM.totalBytes)
    }

    // MARK: - Sidebar

    @ViewBuilder
    var sidebar: some View {
        VStack(spacing: 0) {
            // Design 3e: the permanent record panel. Idle it's the Record
            // affordance; recording it's the live card (timer + envelope +
            // Stop); finishing it narrates the save.
            RecordCardView(
                bridge: bridge,
                recordingState: recordingState,
                postProcessing: postProcessing,
                showsTimer: selection != .live
            )
            if libraryVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dateScopeBar
            } else {
                Text("Searching all dates")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, HarcSpacing.md)
                    .padding(.vertical, HarcSpacing.sm)
            }
            Group {
                if libraryVM.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    groupedList
                } else {
                    searchResultsList
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectHidden()
            .clipped()
            Divider()
            Menu {
                ForEach(peopleVM.people) { item in
                    Button(item.person.displayName) {
                        libraryVM.searchText = ""
                        selection = .person(id: item.person.id)
                    }
                }
                Divider()
                Button("Add Person…") { showingAddPerson = true }
            } label: {
                Label("People", systemImage: "person.2")
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HarcSpacing.md)
            .padding(.vertical, HarcSpacing.sm)
            .help("Go to a person or add someone")
        }
        .background(HarcLibraryStyle.sidebar)
        .navigationTitle("Library")
        .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 340)
        // Attached to the sidebar container, NOT to groupedList: the grouped
        // list leaves the hierarchy while a search is active, and a modifier
        // on a removed view never fires. Stopping a recording mid-search
        // used to strand `selection == .live` on the "Recording Finished"
        // placeholder, and the eventual DB-observation fallback landed on
        // the pinned-first head of the list instead of the new recording.
        .onChange(of: recordingState.isRecording) { _, isRecording in
            if isRecording {
                // Starting a capture is the strongest possible statement of
                // intent — show it.
                selection = .live
            } else if selection == .live {
                // Hand off to the finished file once it exists; the library
                // observer will deliver the row moments after stop.
                if let finished = recordingState.lastResult?.wavURL.path {
                    libraryVM.searchText = ""
                    libraryVM.filter = .all
                    selection = .recording(wavPath: finished)
                } else {
                    selection = nil
                }
            }
        }
        // Delete left the toolbar (it sat beside Export, icon-only); the
        // keyboard path is the delete key, routed through the same
        // confirmation alert as the context menu.
        .onDeleteCommand {
            if let rec = currentRecording { pendingDeleteRecording = rec }
        }
    }

    // MARK: - Date scope

    /// The month grid used to sit permanently expanded at the top of the
    /// sidebar — 200pt of its best space spent on a rare filter, with a
    /// filled accent "selected day" competing against the filled accent
    /// selected row a few pixels below it. It is now a scope control: one
    /// compact line under the search field, and the grid (day-dots and all)
    /// lives in a popover that exists only while it is being used.
    @State private var dateScopePopoverOpen = false

    var dateScopeBar: some View {
        HStack(spacing: HarcSpacing.sm) {
            Text("RECORDINGS")
                .font(.harcCaption.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Recordings")
                .accessibilityIdentifier("harc.library.recordingsHeading")

            Spacer(minLength: HarcSpacing.sm)

            Button {
                // Surface the month that actually has recordings the moment
                // the grid appears, not whatever month it last showed.
                libraryVM.alignCalendarForPresentation()
                dateScopePopoverOpen = true
            } label: {
                HStack(spacing: HarcSpacing.xs) {
                    Image(systemName: "calendar")
                    Text(selectedFilterDay.map(formatFilterDay) ?? "All dates")
                        .font(.harcCaption)
                    Image(systemName: "chevron.down")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(selectedFilterDay == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
            .popover(isPresented: $dateScopePopoverOpen, arrowEdge: .bottom) {
                MonthCalendarView(
                    month: libraryVM.calendarMonth,
                    selectedDay: selectedFilterDay,
                    daysWithRecordings: libraryVM.daysWithRecordings,
                    counts: libraryVM.recordingCountsByDay,
                    onPrevMonth: { libraryVM.advanceMonth(by: -1) },
                    onNextMonth: { libraryVM.advanceMonth(by: 1) },
                    onSelectDay: { day in
                        // Toggle: picking the already-selected day clears.
                        if let current = selectedFilterDay,
                           Calendar.current.isDate(current, inSameDayAs: day) {
                            libraryVM.filter = .all
                        } else {
                            libraryVM.filter = .day(day)
                        }
                        dateScopePopoverOpen = false
                    }
                )
                .padding(HarcSpacing.md)
                .frame(width: 260)
            }

            if selectedFilterDay != nil {
                Button {
                    libraryVM.filter = .all
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Show all dates")
            }
        }
        .padding(.horizontal, HarcSpacing.md)
        .padding(.vertical, HarcSpacing.sm)
    }

    var selectedFilterDay: Date? {
        if case .day(let d) = libraryVM.filter { return d }
        return nil
    }

    func formatFilterDay(_ day: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        return fmt.string(from: day)
    }

    // Grouped library list: capture work stays first; organization surfaces
    // remain available without competing with the common record-review loop.
    var groupedList: some View {
        List(selection: $selection) {
            // The in-progress recording is the most interesting thing the
            // app can show, so it is the first row whenever it exists —
            // selectable like any other, not a mode you reach by deselecting.
            if recordingState.isRecording {
                Section {
                    liveRecordingRow
                }
            }

            recordingsSections

            Section {
                peopleSidebarList
            } header: {
                Label("People", systemImage: "person.2")
            }
        }
        .tint(HarcTideStyle.cyan)
    }

    /// The live detail and the capture card already show elapsed time.
    var liveRecordingRow: some View {
        HStack(spacing: HarcSpacing.sm) {
            Circle()
                .fill(HarcBrand.live)
                .frame(width: 8, height: 8)
            Text(recordingState.isStopping ? "Finishing…" : "Recording")
                .font(.harcBody.weight(.semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            RecordingMeterWaveform(
                meters: bridge.recordingMeters,
                size: .pill,
                isActive: !recordingState.isStopping,
                tint: HarcBrand.live
            )
            .frame(width: 44, height: 14)
        }
        .padding(.vertical, HarcSpacing.sm)
        .padding(.horizontal, HarcSpacing.sm)
        .background(HarcBrand.live.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .background(TideSidebarSelectionStyle().allowsHitTesting(false))
        .tag(LibrarySelection.live)
        .accessibilityIdentifier("harc.library.liveRow")
        .accessibilityLabel("Recording in progress")
        .onTapGesture { selection = .live }
    }


    /// Sections, not disclosure groups. Recordings render as one flat
    /// day-grouped run of top-level sections — sticky headers, no nesting to
    /// open before the content is visible — and People is a peer root, not a
    /// second drawer. The old expansion state stays persisted but unused
    /// until the reorder mechanism is retired with it.

    @ViewBuilder
    var recordingsSections: some View {
        if libraryVM.recordings.isEmpty {
            Section {
                recordingsEmptyState
            } header: {
                Label("Recordings", systemImage: "waveform")
            }
        } else {
            let pinned = libraryVM.recordings.filter(\.pinned)
            if !pinned.isEmpty {
                Section {
                    ForEach(pinned) { rec in
                        recordingLabel(rec)
                    }
                } header: {
                    Text("Pinned")
                }
            }

            let unpinned = libraryVM.recordings.filter { !$0.pinned }
            ForEach(
                Self.dateBuckets(from: unpinned, sessions: libraryVM.filteredSessions),
                id: \.label
            ) { bucket in
                Section {
                    // Sessions lead their day: the grouping is the day's
                    // headline, but every member stays individually listed
                    // below it — no disclosure nesting to open first.
                    ForEach(bucket.sessions) { overview in
                        sessionLabel(overview)
                    }
                    ForEach(bucket.recordings) { rec in
                        recordingLabel(rec)
                    }
                } header: {
                    // The fixed overview already labels today's recordings.
                    if bucket.label != "Today" {
                        Text(bucket.label)
                    }
                }
            }
        }
    }

    /// Session row for use inside a `List(selection:)`. Peer of
    /// `recordingLabel`; the stacked glyph + member count carry the "this is
    /// a grouping" signal without disclosure chrome.
    func sessionLabel(_ overview: SessionOverview) -> some View {
        let isSelected = selection == .session(id: overview.id)
        return HStack(alignment: .top, spacing: HarcSpacing.sm) {
            Image(systemName: "square.stack.3d.up")
                .foregroundStyle(HarcTideStyle.cyan)
                .frame(width: 18, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(overview.session.displayTitle)
                    .font(isSelected ? .harcBody.weight(.semibold) : .harcBody)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.sessionSecondaryLine(for: overview))
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, HarcSpacing.xs)
        .frame(minHeight: 44, alignment: .topLeading)
        .listRowBackground(
            RoundedRectangle(cornerRadius: HarcTideStyle.selectionRadius, style: .continuous)
                .fill(isSelected ? HarcTideStyle.selection : Color.clear)
                .padding(.horizontal, HarcSpacing.xs)
        )
        .background(TideSidebarSelectionStyle().allowsHitTesting(false))
        .tag(LibrarySelection.session(id: overview.id))
        .accessibilityIdentifier("harc.library.session.\(overview.id)")
        .contentShape(Rectangle())
        .onTapGesture {
            selection = .session(id: overview.id)
        }
        .contextMenu {
            if let onSummarizeSession {
                Button("Summarize Session") { onSummarizeSession(overview.id) }
            }
            Divider()
            Button("Dissolve Session…") {
                pendingDissolveSession = overview.session
            }
        }
    }





    /// Names the actual hotkey when one is bound — the empty state is where
    /// a new user learns the keyboard path, now that the sidebar no longer
    /// carries permanent onboarding copy.
    var emptyStateSubtitle: String {
        if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecording) {
            return "Start a capture with the Record button, \(shortcut), or the menu bar icon."
        }
        return "Start a capture with the Record button or the menu bar icon."
    }

    @ViewBuilder
    var recordingsEmptyState: some View {
        if let day = selectedFilterDay {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Text("No recordings on \(formatFilterDay(day))")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                Button("Show all dates") { libraryVM.filter = .all }
                    .buttonStyle(.link)
            }
        } else if !recordingState.isActiveOrPreparing && !bridge.recordingStopInFlight {
            VStack(alignment: .leading, spacing: HarcSpacing.md) {
                Text("Your recordings will appear here.")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                if onImportFiles != nil {
                    Button("Import audio or video…") { presentImportPanel() }
                        .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    var peopleSidebarList: some View {
        ForEach(peopleVM.people) { item in
            HStack(spacing: HarcSpacing.sm) {
                PersonAvatar(displayName: item.person.displayName, size: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.person.displayName)
                        .font(.harcBody)
                        .lineLimit(1)
                    if let lastSeen = item.lastSeen {
                        Text(Self.relativeDate(lastSeen))
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if item.suggestionCount > 0 {
                    Text("\(item.suggestionCount)")
                        .font(.harcCaption.weight(.semibold))
                        .padding(.horizontal, HarcSpacing.sm)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.harc(.attention).opacity(0.25)))
                        .foregroundStyle(.primary)
                }
            }
            .background(TideSidebarSelectionStyle().allowsHitTesting(false))
            .tag(LibrarySelection.person(id: item.person.id))
            .onTapGesture { selection = .person(id: item.person.id) }
        }
        Button {
            showingAddPerson = true
        } label: {
            Label("Add person\u{2026}", systemImage: "person.crop.circle.badge.plus")
                .font(.harcLabel)
        }
        .buttonStyle(.plain)
    }




    func restoreNavigationSnapshot() {
        let snapshot = LibraryNavigationStateStore.load()
        restoredSelection = snapshot.selection?.librarySelection
        if let restoredSelection {
            selection = restoredSelection
        }
    }

    func persistNavigationSnapshot() {
        LibraryNavigationStateStore.save(LibraryNavigationSnapshot(
            // flatMap: the persisted form is failable — `.live` encodes as
            // no selection at all.
            selection: selection.flatMap(PersistedLibrarySelection.init)
        ))
    }

    func restoreOrValidateSelection() {
        // A live selection is owned by the recording lifecycle, not by list
        // contents — imports or deletes mid-recording must not yank the user
        // off the in-progress view. The stop handoff re-routes it.
        if selection == .live, recordingState.isRecording { return }
        if let path = selectedRecording?.wavPath,
           !libraryVM.searchText.isEmpty,
           libraryVM.hits.contains(where: { $0.recording.wavPath == path }) { return }
        let candidate = restoredSelection ?? selection
        let resolved = LibraryNavigationResolver.resolvedSelection(
            restored: candidate,
            recordingPaths: Set(libraryVM.recordings.map(\.wavPath)),
            personIDs: Set(peopleVM.people.map { $0.person.id }),
            sessionIDs: Set(sessionIDsForNavigation),
            fallbackRecordingPath: libraryVM.recordings.first?.wavPath
        )
        restoredSelection = nil
        if selection != resolved {
            selection = resolved
        } else {
            persistNavigationSnapshot()
        }
    }

    // Search-results list: uses TranscriptHitRow for snippet highlighting.
    @ViewBuilder
    var searchResultsList: some View {
        if libraryVM.isSearching {
            ProgressView("Searching…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let searchError = libraryVM.searchError {
            List {
                EmptyStateView(
                    icon: "exclamationmark.magnifyingglass",
                    title: "Search index unavailable",
                    subtitle: searchError
                )
            }
        } else if libraryVM.hits.isEmpty {
            List {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "No results",
                    subtitle: "No titles or transcripts matched \u{201C}\(libraryVM.searchText)\u{201D}."
                )
            }
        } else {
            List(selection: $selection) {
                Section("Recordings") {
                    ForEach(libraryVM.hits) { hit in
                        TranscriptHitRow(hit: hit, onEdit: {
                            revealSearchHit(hit)
                        })
                        .tag(LibrarySelection.recording(wavPath: hit.recording.wavPath))
                        .onTapGesture {
                            revealSearchHit(hit)
                        }
                        .contextMenu { contextMenu(for: hit.recording) }
                    }
                }
            }
            .tint(HarcTideStyle.cyan)
        }
    }

    /// Recording row for use inside a `List(selection:)`. The tag is `wavPath`
    /// to match `selection`.
    func recordingLabel(_ rec: Recording) -> some View {
        let isSelected = selection == .recording(wavPath: rec.wavPath)
        return RecordingRowContent(
            recording: rec,
            isSelected: isSelected,
            deviceLabel: rec.originID.map { libraryVM.originDeviceLabel(for: $0.deviceID) },
            originHelp: libraryVM.originLabel(for: rec),
            locale: locale,
            timeZone: timeZone
        )
        .equatable()
        // Quiet selection. The system's emphasized accent fill made the
        // selected row the loudest element in a window whose real content is
        // a paragraph of text — the eye landed in the sidebar and had to be
        // dragged out. A low-opacity wash plus the semibold title above is
        // the treatment Finder-class sidebars use; the saturated fill is
        // reserved for the live recording row, where urgency is real.
        .listRowBackground(
            RoundedRectangle(cornerRadius: HarcTideStyle.selectionRadius, style: .continuous)
                .fill(isSelected ? HarcLibraryStyle.selection : Color.clear)
                .padding(.horizontal, HarcSpacing.xs)
        )
        .background(TideSidebarSelectionStyle().allowsHitTesting(false))
        .tag(LibrarySelection.recording(wavPath: rec.wavPath))
        .accessibilityIdentifier("harc.library.recording.\(rec.id.map(String.init) ?? rec.wavPath)")
        .contentShape(Rectangle())
        .onTapGesture {
            selection = .recording(wavPath: rec.wavPath)
        }
        // Double-click used to open the second window; the detail pane IS
        // the editor now, so a second click has nothing extra to add.
        .contextMenu { contextMenu(for: rec) }
    }

    private struct RecordingRowContent: View, Equatable {
        let recording: Recording
        let isSelected: Bool
        let deviceLabel: String?
        let originHelp: String
        let locale: Locale
        let timeZone: TimeZone

        var body: some View {
            HStack(alignment: .top, spacing: HarcSpacing.sm) {
                Image(systemName: recording.pinned ? "pin.fill" : "waveform")
                    .foregroundStyle(HarcTideStyle.cyan) // pinned is decoration, not status — the glyph shape carries it
                    .frame(width: 18, alignment: .center)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(LibraryRecordingPresentation.title(for: recording, locale: locale, timeZone: timeZone))
                        .font(isSelected ? .harcBody.weight(.semibold) : .harcBody)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: HarcSpacing.xs) {
                        Text(HarcWindowRootView.rowSecondaryLine(for: recording, locale: locale, timeZone: timeZone))
                        if let deviceLabel {
                            Text("·")
                            Text(deviceLabel)
                        }
                    }
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(originHelp)
                    // Untitled recordings need this context most of all.
                    if !recording.preview.isEmpty {
                        Text(recording.preview)
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, HarcSpacing.xs)
            .frame(minHeight: 44, alignment: .topLeading)
        }
    }

    @ViewBuilder
    func contextMenu(for rec: Recording) -> some View {
        Button("Copy transcript") { copyTranscript(rec) }
        if let onReprocessRecording {
            Button("Reprocess for Host") { onReprocessRecording(rec) }
                .disabled(reprocessState.isRunning)
        }
        Divider()
        Button(rec.pinned ? "Unpin" : "Pin") {
            guard let id = rec.id else { return }
            Task {
                do {
                    try await libraryVM.togglePin(id: id, currentlyPinned: rec.pinned)
                    mutationFailure = nil
                } catch {
                    reportMutationFailure(.pinRecording(rec.displayTitle), error: error)
                }
            }
        }
        Button("Export…") { presentExport(rec) }
        Button("Combine Into Session…") {
            combineSessionContext = CombineSessionContext(
                day: rec.startedAt,
                preselectedRecordingID: rec.id
            )
        }
        Divider()
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rec.wavPath)])
        }
        Button("Move to Trash", role: .destructive) {
            pendingDeleteRecording = rec
        }
    }

    func presentExport(_ recording: Recording) {
        let request = UUID()
        exportRequest = request
        let editor = visibleTranscript(for: recording)
        Task {
            guard let snapshot = await RecordingExportSelection.resolve(recording, store: store, editor: editor) else {
                if exportRequest == request { showNotice("This recording is no longer available.") }
                return
            }
            guard exportRequest == request else { return }
            exportDraft = RecordingExportDraft(includeSummary: prefs.includeSummaryInPrompt)
            exportSelection = snapshot
        }
    }

    // MARK: - Inspector

    func inspectorContent(recording: Recording) -> some View {
        let labels = resolvedSpeakerLabels.isEmpty ? recording.speakerNames : resolvedSpeakerLabels
        return Form {
            if inspectorAttentionCount > 0 {
                Label(Pluralize.count(inspectorAttentionCount, "speaker suggestion") + " to review",
                      systemImage: "person.crop.circle.badge.questionmark")
                    .font(.harcLabel)
            }
            SpeakerInspectorSection(
                speakerIndices: speakerIndices(for: recording),
                // Use resolvedSpeakerLabels so Person-linked display names
                // appear in the inspector menu labels. Falls back to
                // recording.speakerNames (via the resolver) for recordings
                // without People links.
                initialNames: labels,
                onCommit: { newNames in
                    guard let id = recording.id else { return }
                    Task {
                        do {
                            // Project only the edited label. Resolved People names
                            // must never become an unrelated recording override.
                            let links = try await store.fetchPersonSpeakerLinks(recordingID: id)
                            guard let latest = try await store.fetch(id: id), latest.deletedAt == nil,
                                  latest.canonicalID == recording.canonicalID else { throw StoreError.notFound }
                            var saved = latest.speakerNames
                            for (index, label) in newNames where labels[index] != label {
                                guard !links.contains(where: { $0.speakerIndex == index }),
                                      latest.speakerNames[index] == recording.speakerNames[index] else {
                                    throw StoreError.invalidData("The speaker changed. Review the recording and try again.")
                                }
                                saved[index] = label
                            }
                            try await store.updateSpeakerNames(id: id, names: saved)
                            await loadResolvedLabels()
                            mutationFailure = nil
                        } catch {
                            reportMutationFailure(.renameSpeaker, error: error)
                        }
                    }
                },
                suggestionsProvider: nil,
                confirmationBySpeaker: inspectorConfirmationRecordingID == recording.id ? inspectorConfirmationBySpeaker : [:],
                pendingSuggestions: inspectorConfirmationRecordingID == recording.id ? inspectorPendingSuggestions : [],
                personNamesByID: allPeopleByID,
                onConfirmSuggestion: { s in
                    let reviews = inspectorSuggestionReviews
                    Task {
                        do {
                            let mutation = try await reviews.confirm(s, store: store)
                            if mutation.needsLegacyLabel {
                                try await mirrorResolvedSpeakerName(
                                    recordingID: s.recordingID, speakerIndex: s.speakerIndex)
                            }
                            await loadInspectorSummaryData(for: recording)
                            await loadResolvedLabels()
                            mutationFailure = mutation.refreshFailure
                        } catch {
                            reportMutationFailure(.confirmSpeakerSuggestion, error: error)
                        }
                    }
                },
                onDismissSuggestion: { s in
                    Task {
                        do {
                            try await store.dismissSuggestion(
                                personID: s.personID,
                                recordingID: s.recordingID,
                                speakerIndex: s.speakerIndex
                            )
                            await loadInspectorSummaryData(for: recording)
                            await loadResolvedLabels()
                            mutationFailure = nil
                        } catch {
                            reportMutationFailure(.dismissSpeakerSuggestion, error: error)
                        }
                    }
                },
                recordingID: recording.id,
                allPeople: allPeople,
                onLinkPerson: { personID, speakerIndex in
                    guard let rid = recording.id else { return }
                    let reviews = inspectorSlotReviews
                    Task {
                        do {
                            let mutation = try await reviews.link(personID: personID,
                                recordingID: rid, speakerIndex: speakerIndex, store: store)
                            if mutation.needsLegacyLabel {
                                try await mirrorResolvedSpeakerName(recordingID: rid, speakerIndex: speakerIndex)
                            }
                            await loadInspectorSummaryData(for: recording)
                            await loadResolvedLabels()
                            mutationFailure = mutation.refreshFailure
                        } catch {
                            reportMutationFailure(.linkSpeaker, error: error)
                        }
                    }
                },
                onCreatePerson: { name, speakerIndex in
                    guard let rid = recording.id else { return }
                    let reviews = inspectorSlotReviews
                    Task {
                        do {
                            let created = try await reviews.createPerson(displayName: name,
                                recordingID: rid, speakerIndex: speakerIndex, store: store)
                            if created.needsLegacyLabel {
                                try await mirrorResolvedSpeakerName(recordingID: rid, speakerIndex: speakerIndex)
                            }
                            await loadInspectorSummaryData(for: recording)
                            await loadResolvedLabels()
                            mutationFailure = created.refreshFailure
                        } catch {
                            reportMutationFailure(.createAndLinkPerson(name), error: error)
                        }
                    }
                },
                onUnlinkPerson: { speakerIndex in
                    guard let rid = recording.id else { return }
                    let reviews = inspectorSlotReviews
                    Task {
                        do {
                            let mutation = try await reviews.unlink(recordingID: rid,
                                speakerIndex: speakerIndex, store: store)
                            if mutation.needsLegacyLabel {
                                try await clearMirroredSpeakerName(recordingID: rid, speakerIndex: speakerIndex)
                            }
                            await loadInspectorSummaryData(for: recording)
                            await loadResolvedLabels()
                            mutationFailure = mutation.refreshFailure
                        } catch {
                            reportMutationFailure(.unlinkSpeaker, error: error)
                        }
                    }
                }
            )
            .id(recording.id)

            if let speakers = detailDocument?.speakers, !speakers.isEmpty {
                inspectorTalkTimeSection(speakers)
            }

            if let deviceID = recording.originID?.deviceID {
                Section("Recording origin") {
                    LabeledContent("Device", value: libraryVM.originDeviceLabel(for: deviceID))
                    if bridge.hostRuntimeReady {
                        Button("Inspect Receipt…") {
                            bridge.hostReceiptInspectionUsesUploadID = false
                            bridge.hostReceiptInspectionInput = recording.canonicalID.description
                            bridge.requestsReceiptInspection = true
                            bridge.onOpenSettingsPane(.hostSync)
                        }
                        .disabled(bridge.hostReceiptInspectionInProgress)
                    }
                }
            }
            FileInspectorSection(recording: recording)
            if let nerdStats {
                NerdStatsSection(stats: nerdStats, speakerLabels: resolvedSpeakerLabels)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(HarcLibraryStyle.sidebar)
        .navigationTitle("Recording Details")
        .task(id: recording.id) {
            async let summaryData: Void = loadInspectorSummaryData(for: recording)
            async let stats: Void = loadNerdStats(for: recording)
            _ = await (summaryData, stats)
        }
    }

    func inspectorTalkTimeSection(_ segments: [SpeakerSegment]) -> some View {
        let durations = Dictionary(grouping: segments, by: \.speaker)
            .mapValues { values in
                values.reduce(0) { $0 + max(0, $1.endMs - $1.startMs) }
            }
        let total = max(1, durations.values.reduce(0, +))
        return Section("Talk time") {
            ForEach(durations.keys.sorted(), id: \.self) { index in
                let name = resolvedSpeakerLabels[index] ?? "Speaker \(index + 1)"
                let duration = durations[index, default: 0]
                let percentage = Int((Double(duration) / Double(total) * 100).rounded())
                LabeledContent(
                    name,
                    value: "\(formatTimestamp(seconds: duration / 1_000)) · \(percentage)%"
                )
            }
        }
    }

    /// Assemble Stats for Nerds off the main thread: sidecar decode, store
    /// reads, and the WAV's file size. Best-effort — a recording without a
    /// JSON sidecar still gets audio/model/index rows.
    func loadNerdStats(for recording: Recording) async {
        let transcript: SessionTranscript? = await Task.detached(priority: .utility) { [jsonPath = recording.jsonPath] in
            guard let jsonPath,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: jsonPath)) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            return try? decoder.decode(SessionTranscript.self, from: data)
        }.value

        var voiceprints: [RecordingStore.SpeakerEmbeddingRow] = []
        var chunkStats: (count: Int, embedderID: String?) = (0, nil)
        if let id = recording.id {
            let indices = await loadSpeakerIndices(for: recording)
            for index in indices {
                if let row = try? await store.speakerEmbedding(recordingID: id, speakerIndex: index) {
                    voiceprints.append(row)
                }
            }
            chunkStats = (try? await store.semanticChunkStats(recordingID: id)) ?? (0, nil)
        }
        let wavBytes = (try? URL(fileURLWithPath: recording.wavPath)
            .resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)

        nerdStats = RecordingNerdStats.build(
            recording: recording,
            transcript: transcript,
            voiceprintRows: voiceprints,
            semanticChunkCount: chunkStats.count,
            semanticEmbedderID: chunkStats.embedderID,
            wavBytes: wavBytes
        )
    }

    func loadInspectorSummaryData(for recording: Recording) async {
        guard let loadID = inspectorSuggestionLoads.begin(recording: recording,
            selectedRecording: selectedRecording, isCancelled: Task.isCancelled) else { return }
        let people = (try? await store.fetchPeople()) ?? []
        let suggestions: [PendingSuggestion]
        let links: [PersonSpeakerLink]
        if let id = recording.id {
            links = (try? await store.fetchPersonSpeakerLinks(recordingID: id)) ?? []
            suggestions = (try? await store.fetchPendingSuggestionsForRecording(id)) ?? []
        } else {
            suggestions = []
            links = []
        }
        let reviews = await SpeakerSuggestionReviewBatch.load(suggestions, store: store)
        let slots: SpeakerSlotReviewBatch
        if let id = recording.id {
            let indices = await loadSpeakerIndices(for: recording)
            slots = await SpeakerSlotReviewBatch.load(recordingID: id, indices: indices, store: store)
        } else { slots = .empty }
        guard inspectorSuggestionLoads.isCurrent(loadID, recording: recording,
            selectedRecording: selectedRecording, isCancelled: Task.isCancelled) else { return }
        allPeople = people
        allPeopleByID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.displayName) })
        inspectorSlotReviews = slots
        inspectorSuggestionReviews = reviews
        inspectorPendingSuggestions = suggestions
        inspectorConfirmationBySpeaker = Dictionary(links.map { ($0.speakerIndex, $0.isUserConfirmed) }, uniquingKeysWith: { _, latest in latest })
        inspectorConfirmationRecordingID = recording.id
    }

    /// Keep the recording's portable speaker-name metadata in step with its
    /// local Person link. Export, OKF projection, remote clients, and search
    /// consume `speakerNames` without access to the host's People table.
    func mirrorResolvedSpeakerName(recordingID: Int64, speakerIndex: Int) async throws {
        guard let latest = try await store.fetch(id: recordingID) else { return }
        let name = try await store.resolvedSpeakerName(
            recordingID: recordingID,
            speakerIndex: speakerIndex
        )
        var names = latest.speakerNames
        names[speakerIndex] = name
        try await store.updateSpeakerNames(id: recordingID, names: names)
    }

    func clearMirroredSpeakerName(recordingID: Int64, speakerIndex: Int) async throws {
        guard let latest = try await store.fetch(id: recordingID) else { return }
        var names = latest.speakerNames
        names.removeValue(forKey: speakerIndex)
        try await store.updateSpeakerNames(id: recordingID, names: names)
    }

    // MARK: - Helpers

    func openSettings() {
        bridge.onOpenSettings()
    }


    func reportMutationFailure(_ action: LibraryMutationAction, error: Error) {
        mutationFailure = LibraryMutationFailure(action: action, error: error)
    }

    /// Resolved recording for the current selection, or nil when a Person is selected.
    var selectedRecording: Recording? {
        guard case .recording(let wavPath) = selection else { return nil }
        // Check search hits first (they carry the same Recording), then the
        // main recordings list.
        if !libraryVM.searchText.isEmpty,
           let hit = libraryVM.hits.first(where: { $0.recording.wavPath == wavPath }) {
            return hit.recording
        }
        return libraryVM.recordings.first { $0.wavPath == wavPath }
    }

    /// Alias used by the toolbar buttons; identical to `selectedRecording`.
    var currentRecording: Recording? { selectedRecording }

    func openRequestedRecording(_ id: Int64) async {
        do {
            let filter = libraryVM.filter
            let wasSearching = !libraryVM.searchText.isEmpty
            let recording = try await libraryVM.revealRecording(id: id)
            guard !Task.isCancelled, bridge.requestedLibraryRecordingID == id else { return }
            restoredSelection = nil
            selection = .recording(wavPath: recording.wavPath)
            recordingDetailSection = .initial(isSearchHit: false, isSpeakerJump: voiceRequest?.recordingID == id)
            if filter != libraryVM.filter {
                showNotice(wasSearching ? "Cleared search and switched to all dates." : "Switched to all dates to show this recording.")
            } else if wasSearching {
                showNotice("Cleared search to show this recording.")
            }
        } catch {
            guard !Task.isCancelled, bridge.requestedLibraryRecordingID == id else { return }
            voiceRequest = nil
            showNotice("That recording couldn’t be opened. Check the Library and try again.")
        }
        bridge.requestedLibraryRecordingID = nil
    }

    func revealSearchHit(_ hit: TranscriptHit) {
        selection = .recording(wavPath: hit.recording.wavPath)
        recordingDetailSection = .transcript
        if detailDocument?.recordingID == hit.recording.id {
            highlightSearchMatch(for: hit.recording)
        }
    }

    func highlightSearchMatch(for recording: Recording) {
        guard !libraryVM.searchText.isEmpty,
              let hit = libraryVM.hits.first(where: { $0.recording.id == recording.id }) else { return }
        let query = libraryVM.searchText
        let generation = transcriptLoadGeneration
        let revision = editorRevision
        transcriptSearchTask?.cancel()
        transcriptSearchTask = Task { [text = editorText, snippet = hit.snippet] in
            let term = await TranscriptFind.resolveSearchTerm(in: text, query: query, snippet: snippet)
            guard let term, !Task.isCancelled, generation == transcriptLoadGeneration,
                  revision == editorRevision, query == libraryVM.searchText else { return }
            transcriptFindVisible = true
            if transcriptSearchText == term {
                updateTranscriptSearch()
            } else {
                transcriptSearchText = term
            }
        }
    }

    func showNotice(_ message: String) {
        noticeExpiry?.cancel()
        libraryNotice = message
        noticeExpiry = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { libraryNotice = nil }
        }
    }

    func visibleTranscript(for recording: Recording) -> RecordingExportSelection.Editor? {
        guard let id = recording.id, detailDocument?.recordingID == id,
              selectedRecording?.id == id else { return nil }
        return .init(recordingID: id, text: editorText)
    }

    func copyForPrompt(_ recording: Recording) {
        copyTranscript(recording, asPrompt: true)
    }

    func copyTranscript(_ recording: Recording, asPrompt: Bool = false) {
        let request = UUID()
        copyRequest = request
        let visible = visibleTranscript(for: recording)
        let notes = asPrompt ? notesDraft.pending : nil
        let clipboardRevision = NSPasteboard.general.changeCount
        let includeSummary = prefs.includeSummaryInPrompt
        Task {
            guard let snapshot = await RecordingExportSelection.resolve(recording, store: store, editor: visible) else {
                if copyRequest == request { showNotice("This recording is no longer available.") }
                return
            }
            guard copyRequest == request else { return }
            let current = snapshot.recording
            let text = await Task.detached(priority: .userInitiated) {
                snapshot.clipboardText(asPrompt: asPrompt, includeSummary: includeSummary, notesDraft: notes)
            }.value
            guard copyRequest == request else { return }
            guard let text else {
                let missing = asPrompt ? "notes or transcript" : "transcript"
                showNotice("No \(missing) to copy for \(current.displayTitle).")
                return
            }
            let board = NSPasteboard.general
            guard board.changeCount == clipboardRevision else {
                showNotice("The clipboard changed. Copy again to replace it.")
                return
            }
            board.clearContents()
            if board.setString(text, forType: .string) {
                showNotice("Copied \(asPrompt ? "prompt" : "transcript") for \(current.displayTitle)")
            } else {
                showNotice("Couldn’t copy \(current.displayTitle). Please try again.")
            }
        }
    }

    /// True when there is any transcript source available for this recording.
    func hasTranscriptSource(_ rec: Recording) -> Bool {
        if let text = rec.transcriptText,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        guard let path = rec.txtPath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    /// Rendering reads a revision-bound snapshot, never recording files.
    func speakerIndices(for recording: Recording) -> [Int] {
        guard speakerMetadata?.recording == recording else { return [] }
        return speakerMetadata?.indices ?? []
    }

    /// Refresh metadata independently of the editor, including while it has
    /// unsaved text. SwiftUI cancels this task when any source row changes.
    func loadSpeakerMetadata(for recording: Recording) async {
        let metadata = await RecordingSpeakerMetadata.load(recording: recording)
        guard !Task.isCancelled, selectedRecording == recording else { return }
        speakerMetadata = metadata
        await loadInspectorSummaryData(for: recording)
    }

    func loadSpeakerIndices(for recording: Recording) async -> [Int] {
        if speakerMetadata?.recording == recording { return speakerMetadata?.indices ?? [] }
        return await RecordingSpeakerMetadata.load(recording: recording).indices
    }

    func loadEnvelope(for recording: Recording) async {
        guard !Task.isCancelled, currentRecording?.wavPath == recording.wavPath else { return }
        detailEnvelope = []
        do {
            let envelope = try await AmplitudeEnvelopeLoader.load(
                url: URL(fileURLWithPath: recording.wavPath), samples: 1024
            )
            guard !Task.isCancelled, currentRecording?.wavPath == recording.wavPath else { return }
            detailEnvelope = envelope
        } catch {
            // A cancelled predecessor must not clear its successor's waveform.
            guard !Task.isCancelled, currentRecording?.wavPath == recording.wavPath else { return }
            detailEnvelope = []
        }
    }

    /// Pre-resolves speaker labels for the current selection via
    /// `RecordingStore.resolvedSpeakerName`. Covers up to 12 speaker indices —
    /// enough for any realistic meeting; the bound keeps store calls
    /// predictable. Results are cached in `resolvedSpeakerLabels` and used by
    /// `buildDisplaySegments` so Person-linked display names appear in the
    /// transcript turns.
    func loadResolvedLabels() async {
        guard let rec = currentRecording, let id = rec.id else {
            await MainActor.run {
                resolvedSpeakerLabels = [:]
                resolvedSpeakerLabelRecordingID = nil
                renderedSpeakerLabels = [:]
            }
            return
        }
        var out: [Int: String] = [:]
        for i in 0..<12 {
            if let name = try? await store.resolvedSpeakerName(recordingID: id, speakerIndex: i) {
                out[i] = name
            }
        }
        await MainActor.run {
            guard currentRecording?.id == id else { return }
            let previousLabels = renderedSpeakerLabels
            resolvedSpeakerLabels = out
            resolvedSpeakerLabelRecordingID = id
            // Rebuild transcript segments with the freshly-resolved labels so
            // Person-linked names appear in the transcript turns. This handles
            // the case where loadTranscript() ran before this async read
            // completed and built segments with an empty dict.
            rebuildTranscriptSegments()
            applyResolvedSpeakerLabels(from: previousLabels)
        }
    }

    /// Read and index an immutable transcript snapshot off the main actor.
    /// A newer selection or observed revision invalidates the pending result.
    func loadTranscript(recording observedRecording: Recording? = nil) {
        let recording = observedRecording ?? selectedRecording
        // Selection, appearance and the initial database observation can all
        // request the same snapshot before its disk read finishes.
        if transcriptIsLoading, transcriptLoadingRecording == recording { return }
        speakerRewriteTask?.cancel()
        transcriptSearchTask?.cancel()
        transcriptLoadTask?.cancel()
        transcriptLoadingRecording = nil
        let generation = UUID()
        transcriptLoadGeneration = generation
        transcriptSearchMatches = []
        transcriptIsLoading = false
        transcriptLoadError = nil
        transcriptSegments = []
        transcriptTurnSpeakerIndices = []
        detailDocument = nil
        editorKey = nil
        editorRevision = UUID()
        lastSavedEditorText = nil
        editorText = ""
        editorHighlight = nil
        editorDirty = false
        editorSaveError = nil
        lastAutosaveAt = nil
        speakerBoundaries = []
        renderedSpeakerLabels = [:]
        vocabCandidates = []
        guard let recording else {
            titleOwner = nil
            return
        }
        titleOwner = recording.id
        transcriptIsLoading = true
        transcriptLoadingRecording = recording
        let labels = resolvedSpeakerLabels
        let key = TranscriptSaveCoordinator.Key(recordingID: recording.id, wavPath: recording.wavPath)
        transcriptLoadTask = Task { @MainActor in
            let failure = await bridge.transcriptSaves.settle(key)
            guard !Task.isCancelled, transcriptLoadGeneration == generation else { return }
            let draft = failure?.edit
            let work = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                // Preserve the original sidecar expectation across a failed
                // save. A temporarily missing JSON must not become optional.
                let document = draft.map { $0.document.replacingInitialText($0.text) }
                    ?? TranscriptDocument.load(recording: recording)
                try Task.checkCancellation()
                let segments = document.structuredTranscript.map {
                    Self.buildDisplaySegments(session: $0, speakerNames: labels)
                } ?? []
                try Task.checkCancellation()
                let boundaries = TranscriptDocument.speakerTurnOffsets(in: document.initialText)
                let turnSpeakers = ExportInputBuilder.build(
                    from: recording, transcript: document.structuredTranscript
                ).segments.compactMap(\.speaker)
                try Task.checkCancellation()
                return (document, segments, boundaries, turnSpeakers)
            }
            let result = await withTaskCancellationHandler {
                try? await work.value
            } onCancel: {
                work.cancel()
            }
            guard let (document, segments, boundaries, turnSpeakers) = result,
                  !Task.isCancelled,
                  transcriptLoadGeneration == generation,
                  selection == .recording(wavPath: recording.wavPath),
                  !editorDirty else { return }
            transcriptIsLoading = false
            transcriptLoadTask = nil
            transcriptLoadingRecording = nil
            detailDocument = document
            editorKey = key
            editorText = failure?.edit.text ?? document.initialText
            updateTranscriptSearch()
            speakerBoundaries = failure == nil ? boundaries : []
            lastSavedEditorText = failure?.edit.previous ?? document.initialText
            if let failure {
                editorDirty = true
                editorSaveError = "Couldn't save: \(failure.error.localizedDescription)"
            }
            renderedSpeakerLabels = recording.speakerNames
            transcriptSegments = segments
            transcriptTurnSpeakerIndices = turnSpeakers
            if document.initialText.isEmpty, failure == nil {
                transcriptLoadError = "This recording has no readable transcript yet."
            }
            // Labels can finish while the file read is suspended. Reuse the
            // decoded snapshot rather than reading the sidecar a second time.
            if labels != resolvedSpeakerLabels {
                rebuildTranscriptSegments()
            }
            if let id = recording.id, resolvedSpeakerLabelRecordingID == id {
                applyResolvedSpeakerLabels(from: recording.speakerNames)
            }
            highlightSearchMatch(for: recording)
            if let request = voiceRequest, request.recordingID == recording.id {
                voiceRequest = nil
                let start = request.time ?? document.speakers.first { $0.speaker == request.speaker }?.startMs
                if let start {
                    voiceSeekTime = (recording.wavPath, start)
                    editorHighlight = document.wordIndex.wordAt(timeMs: start)?.range
                    seekToVoiceIfReady()
                } else {
                    showNotice("No timestamp for this speaker. Review the recording before confirming.")
                }
            }
        }
    }

    @MainActor
    func rebuildTranscriptSegments() {
        // Grouping words into turns is independent of their displayed names.
        // Preserve the cached segments and identities when labels arrive.
        transcriptSegments = transcriptSegments.map { segment in
            var relabeled = segment
            relabeled.speakerName = resolvedSpeakerLabels[segment.speaker]
                ?? "Speaker \(segment.speaker + 1)"
            return relabeled
        }
    }

    /// Project store-backed identity into the editable transcript's turn
    /// headers while preserving every body edit. Turn order comes from the
    /// JSON diarization, so several clusters may safely share one Person name.
    @MainActor
    func applyResolvedSpeakerLabels(from previousLabels: [Int: String]) {
        guard let document = detailDocument,
              previousLabels != resolvedSpeakerLabels else { return }
        speakerRewriteTask?.cancel()
        let labels = resolvedSpeakerLabels
        let generation = transcriptLoadGeneration
        let revision = editorRevision
        let source = editorText
        let turns = transcriptTurnSpeakerIndices
        speakerRewriteTask = Task {
            let prepared = await Self.prepareSpeakerLabels(
                document: document, text: source, turns: turns,
                previous: previousLabels, resolved: labels
            )
            guard !Task.isCancelled, generation == transcriptLoadGeneration,
                  labels == resolvedSpeakerLabels else { return }
            guard revision == editorRevision else {
                // The user typed while reindexing. Preserve their latest text.
                applyResolvedSpeakerLabels(from: previousLabels)
                return
            }
            renderedSpeakerLabels = labels
            guard let (updated, boundaries) = prepared else { return }
            detailDocument = updated
            editorText = updated.initialText
            speakerBoundaries = boundaries
            if editorDirty {
                editorTextDidChange()
            } else {
                lastSavedEditorText = updated.initialText
                updateTranscriptSearch()
            }
        }
    }

    @concurrent
    private static func prepareSpeakerLabels(
        document: TranscriptDocument, text: String, turns: [Int],
        previous: [Int: String], resolved: [Int: String]
    ) async -> (TranscriptDocument, [Int])? {
        let rewritten = TranscriptSpeakerLabelRewriter.rewrite(
            text, turnSpeakerIndices: turns, previousLabels: previous, resolvedLabels: resolved
        )
        guard !Task.isCancelled, rewritten != text else { return nil }
        return (
            document.replacingInitialText(rewritten),
            TranscriptDocument.speakerTurnOffsets(in: rewritten)
        )
    }

    nonisolated static func buildDisplaySegments(
        session: SessionTranscript,
        speakerNames: [Int: String]
    ) -> [TranscriptDisplaySegment] {
        guard !session.speakers.isEmpty, !session.words.isEmpty else { return [] }

        // First pass: assign each word to a speaker (mirrors
        // TranscriptPlainTextRenderer's algorithm so we get the same
        // SentencePiece-aware concat: "That's" tokenized as ["That", "'s"]
        // joins back to "That's" inside a single turn).
        struct AssignedWord {
            let text: String
            let startMs: Int
            let endMs: Int
            let speaker: Int
        }

        let sentencePieceStyle = session.words.contains { $0.text.first?.isWhitespace == true }
        var assigned: [AssignedWord] = []
        var lastSpeaker: Int? = nil
        for w in session.words {
            let mid = (w.startMs + w.endMs) / 2
            let s: Int
            if let containing = session.speakers.first(where: { mid >= $0.startMs && mid < $0.endMs }) {
                s = containing.speaker
            } else if let last = lastSpeaker {
                s = last
            } else {
                s = session.speakers.min { a, b in
                    distanceFromSegment(mid, segment: a) < distanceFromSegment(mid, segment: b)
                }?.speaker ?? 0
            }
            assigned.append(AssignedWord(text: w.text, startMs: w.startMs, endMs: w.endMs, speaker: s))
            lastSpeaker = s
        }

        // Smoothing pass: collapse sub-300ms speaker excursions that are
        // surrounded by the same other speaker. Catches diarizer artifacts
        // where a single token (often punctuation like "'") flips speaker
        // mid-word.
        let minRunMs = 300
        var i = 0
        while i < assigned.count {
            // Find run [i, j) of same speaker.
            var j = i + 1
            while j < assigned.count && assigned[j].speaker == assigned[i].speaker { j += 1 }
            let runDuration = assigned[j - 1].endMs - assigned[i].startMs
            let prevSpeaker = i > 0 ? assigned[i - 1].speaker : nil
            let nextSpeaker = j < assigned.count ? assigned[j].speaker : nil
            let surroundedBySame = prevSpeaker != nil && prevSpeaker == nextSpeaker && prevSpeaker != assigned[i].speaker
            if runDuration < minRunMs && surroundedBySame, let host = prevSpeaker {
                for k in i..<j {
                    assigned[k] = AssignedWord(
                        text: assigned[k].text,
                        startMs: assigned[k].startMs,
                        endMs: assigned[k].endMs,
                        speaker: host
                    )
                }
            }
            i = j
        }

        // Second pass: group consecutive same-speaker words into turns,
        // concatenating with the right strategy for the tokenizer style.
        var segments: [TranscriptDisplaySegment] = []
        var currentSpeaker: Int? = nil
        var currentStartMs: Int = 0
        var bucket = ""

        func flush() {
            let trimmed = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let speaker = currentSpeaker {
                let name = speakerNames[speaker] ?? "Speaker \(speaker + 1)"
                segments.append(TranscriptDisplaySegment(
                    speaker: speaker,
                    speakerName: name,
                    startSec: currentStartMs / 1000,
                    text: trimmed
                ))
            }
            bucket = ""
        }

        for w in assigned {
            if w.speaker != currentSpeaker {
                flush()
                currentSpeaker = w.speaker
                currentStartMs = w.startMs
            }
            if sentencePieceStyle {
                bucket += w.text
            } else if bucket.isEmpty {
                bucket = w.text
            } else {
                bucket += " " + w.text
            }
        }
        flush()
        return segments
    }

    nonisolated static func distanceFromSegment(_ point: Int, segment: SpeakerSegment) -> Int {
        if point < segment.startMs { return segment.startMs - point }
        if point >= segment.endMs  { return point - segment.endMs + 1 }
        return 0
    }

    /// Observe DB changes to the selected recording so the detail pane updates
    /// when the recording is renamed or its transcript is edited.
    func observeRecording(recording: Recording) async {
        guard let id = recording.id else { return }
        for await latest in store.observe(id: id) {
            guard !Task.isCancelled,
                  selection == .recording(wavPath: recording.wavPath) else { return }
            guard let latest else { continue }
            // Stop can select the destination before the Library observation
            // delivers its row. Initialize from this observation's value,
            // rather than waiting for another selection change. Never replace
            // an editor containing user edits with a later processing result.
            if !editorDirty, lastAutosaveAt == nil, editorText.isEmpty,
               detailDocument == nil || detailDocument?.initialText.isEmpty == true,
               hasTranscriptSource(latest) {
                loadTranscript(recording: latest)
            }
            // libraryVM.recordings is driven by ValueObservation, so the list
            // updates automatically; selectedRecording re-derives from it.
        }
    }
}


/// Accumulates URLs delivered by NSItemProvider completion handlers (which
/// run on arbitrary queues) and fires `completion` on the main queue once
/// every provider has reported. Lock-guarded; @unchecked Sendable is safe
/// because all mutable state is touched only under the lock.
private final class DropURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private var remaining: Int
    private let completion: @MainActor ([URL]) -> Void

    init(expected: Int, completion: @escaping @MainActor ([URL]) -> Void) {
        self.remaining = expected
        self.completion = completion
    }

    func add(_ url: URL?) {
        let finished: [URL]?
        lock.lock()
        if let url { urls.append(url) }
        remaining -= 1
        finished = remaining == 0 ? urls : nil
        lock.unlock()
        if let finished {
            let completion = completion
            Task { @MainActor in completion(finished) }
        }
    }
}
