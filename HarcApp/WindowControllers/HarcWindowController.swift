import AppKit
import SwiftUI
import HarcModels
import HarcSummarize
import HarcUI
import HarcStore
import HarcPresenceUI

@MainActor
final class HarcWindowController: NSWindowController {
    convenience init(
        libraryVM: LibraryViewModel,
        recordingState: RecordingState,
        bridge: HarcAppBridge,
        store: RecordingStore,
        reIDService: SpeakerReIDService,
        summarizerService: SummarizerService,
        prefs: HarcPreferences,
        postProcessingState: RecordingPostProcessingState,
        queueStore: SummarizationQueueStore,
        modelStore: ModelManagerStore,
        importState: MediaImportState,
        quickThoughts: QuickThoughtStore,
        quickThoughtDictation: DictationController?,
        onDelete: @escaping (Recording) -> Void,
        onImportFiles: @escaping ([URL]) -> Void,
        onCancelImport: @escaping () -> Void,
        onSummarizeSession: ((Int64) -> Void)? = nil,
        reprocessState: LocalLibraryReprocessState = LocalLibraryReprocessState(),
        onReprocessRecording: ((Recording) -> Void)? = nil,
        onReprocessAll: (() -> Void)? = nil,
        canReviewProjects: @escaping @MainActor () -> Bool = { false }
    ) {
        let peopleVM = PeopleViewModel(store: store)
        let root = HarcWindowRootView(
            libraryVM: libraryVM,
            recordingState: recordingState,
            bridge: bridge,
            peopleVM: peopleVM,
            store: store,
            reIDService: reIDService,
            summarizerService: summarizerService,
            onDelete: onDelete,
            onImportFiles: onImportFiles,
            onCancelImport: onCancelImport,
            importState: importState,
            quickThoughts: quickThoughts,
            quickThoughtDictation: quickThoughtDictation,
            onSummarizeSession: onSummarizeSession,
            reprocessState: reprocessState,
            onReprocessRecording: onReprocessRecording,
            onReprocessAll: onReprocessAll,
            canReviewProjects: canReviewProjects
        )
        .environmentObject(prefs)
        .environmentObject(postProcessingState)
        .environmentObject(queueStore)
        .environmentObject(modelStore)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.title = "Harc"
        // The title bar shares the Library's neutral content surface.
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = true
        window.backgroundColor = NSColor(name: "HarcLibraryWindowSurface") { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.windowBackgroundColor : NSColor.white
        }
        window.setContentSize(NSSize(width: 1200, height: 720))
        window.center()
        self.init(window: window)
    }
}
