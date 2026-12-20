import AppKit
import HarcModels
import HarcStore
import HarcSummarize
import SwiftUI
import Testing
@testable import HarcUI

@MainActor
struct RecordingNotesWorkspaceTests {
    @MainActor @Observable
    fileprivate final class Fixture {
        var section = RecordingDetailSection.notes
        var showsSummary = true
        var saves: [String] = []
        let promptDraft = RecordingNotesDraft()
        let notes = """
        ### Q2 Launch Sync

        Ship **v2.4** on Thursday. Lead the demo with *instant sync*.

        - Start with the two-device demo
        - [x] Reserve the test devices
        - [ ] Ask Mike for the final link
        """
    }

    private struct Workspace: View {
        @Bindable var fixture: Fixture
        let recording: Recording

        var body: some View {
            let active = fixture.section == .notes
            VStack(spacing: HarcSpacing.md) {
                RecordingDetailHeader(section: $fixture.section, showsSummary: $fixture.showsSummary,
                                      hasRecordingID: true, canEditTranscript: true)
                NotesCardView(
                    itemID: 1, notes: fixture.notes, expandsEditor: true, isActive: active,
                    summary: active && fixture.showsSummary ? SummaryCardView(
                        recording: recording, activeSummarizerID: "fixture",
                        onOpenModels: {}, onClearSummary: { _ in }
                    ) : nil,
                    promptDraft: fixture.promptDraft,
                    onSave: { fixture.saves.append($0 ?? "") }
                )
                .disabled(!active)
                .opacity(active ? 1 : 0)
            }
            .padding(HarcSpacing.lg)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    @Test("The same recording editor survives resizing and summary changes, then flushes on leaving Notes")
    func retainedEditor() async throws {
        _ = NSApplication.shared
        let fixture = Fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recording = Recording(
            id: 1, wavPath: root.appendingPathComponent("fixture.wav").path,
            startedAt: Date(), transcriptText: "The launch is Thursday.",
            summaryMarkdown: "The team agreed to release v2.4 on Thursday at 10 a.m. PT. Mike will finalize the release notes once the walkthrough is ready.",
            actionItemsMarkdown: """
            - [ ] Finish the onboarding walkthrough
            - [ ] Freeze release notes by Wednesday noon
            - [ ] Check the status page banner before launch
            """,
            notesMarkdown: fixture.notes
        )
        let manager = ModelManager(storage: ModelStorage(baseDirectory: root), catalog: [])
        let queue = SummarizationQueue(coordinator: BackgroundWorkCoordinator(), perform: { _ in })
        let queueStore = await SummarizationQueueStore(queue: queue)
        let host = NSHostingView(rootView: Workspace(fixture: fixture, recording: recording)
            .environmentObject(ModelManagerStore(manager: manager, catalog: []))
            .environmentObject(queueStore))
        host.sizingOptions = []
        // Attach for AppKit layout and undo only. Never order the window on screen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.close() }

        func findEditor(_ view: NSView) -> RecordingNotesTextView? {
            if let text = view as? RecordingNotesTextView { return text }
            for child in view.subviews {
                if let text = findEditor(child) { return text }
            }
            return nil
        }
        func settle(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            return false
        }

        try #require(try await settle { findEditor(host)?.string == fixture.notes })
        let text = try #require(findEditor(host))
        let viewport = try #require(text.enclosingScrollView)
        let editor = try #require(text.delegate as? RecordingNotesEditor)
        let history = try #require(text.undoManager)
        #expect(viewport.accessibilityIdentifier() == "harc.notes.viewport")
        #expect(text.accessibilityIdentifier() == "harc.notes.editor")
        #expect(viewport.frame.width > 300 && viewport.frame.width < 500)
        let wideHeight = viewport.frame.height
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 480, height: 640))
        try #require(try await settle { viewport.frame.height < wideHeight && viewport.frame.width > 400 })
        window.setContentSize(NSSize(width: 364, height: 320))
        try #require(try await settle { viewport.frame.width < 350 && viewport.frame.height > 40 })

        text.setSelectedRange((fixture.notes as NSString).range(of: "Thursday"))
        editor.apply(.bold)
        let expected = fixture.notes.replacingOccurrences(of: "Thursday", with: "**Thursday**")
        #expect(text.string == expected)
        #expect(fixture.saves.isEmpty)
        #expect(fixture.promptDraft.pending?.text == expected)
        #expect(fixture.promptDraft.pending?.recordingID == 1)
        let selection = text.selectedRange()
        window.setContentSize(NSSize(width: 800, height: 520))
        try #require(try await settle { viewport.frame.height == wideHeight })
        fixture.showsSummary = false
        try #require(try await settle { viewport.frame.width > 700 })
        #expect(findEditor(host) === text)
        #expect(text.selectedRange() == selection)
        fixture.showsSummary = true
        try #require(try await settle { viewport.frame.width < 500 })
        #expect(text.selectedRange() == selection)
        #expect(history.canUndo)

        fixture.section = .transcript
        try #require(try await settle { !text.isEditable && fixture.saves.last == expected })
        #expect(!text.isSelectable)
        #expect(fixture.promptDraft.pending == nil)
        fixture.section = .notes
        try #require(try await settle { text.isEditable && text.isSelectable })
        #expect(findEditor(host) === text)
        #expect(text.undoManager === history)
        history.undo()
        #expect(text.string == fixture.notes)
        #expect(fixture.promptDraft.pending?.text == fixture.notes)
        // Undo must reach the save path even when the observed value
        // hasn't caught up with the previous save yet.
        fixture.section = .transcript
        try #require(try await settle { fixture.saves.last == fixture.notes })
    }

    @Test("Copying an action preserves its literal Markdown, owner, deadline and completion state")
    func completedAction() throws {
        let source = """
        - [x] Maya: Confirm the release (Thursday)
        - [ ] Meet at 10:30
        - [ ] Read [plan](https://example.com/plan)
        - [ ] See https://example.com
        """
        let actions = RecordingNoteAction.parse(source)
        var draft = ""
        for action in actions {
            let edit = try #require(RecordingNotesMarkdown.addingTask(action.noteTask, done: action.done, to: draft))
            draft += edit.replacement
            #expect(RecordingNotesMarkdown.addingTask(action.noteTask, to: source) == nil)
        }
        #expect(draft == source)
        let mixed = RecordingNoteAction.parse("Review this\n- [Maya]: Call at 10:30 (Friday)")
        #expect(mixed.map(\.canAdd) == [false, true])
        #expect(mixed.map(\.noteTask) == ["Review this", "Maya: Call at 10:30 (Friday)"])
    }
}
