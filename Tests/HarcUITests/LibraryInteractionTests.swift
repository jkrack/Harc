import Foundation
import Testing
import HarcStore
@testable import HarcUI

@MainActor
@Suite("Library interaction boundaries")
struct LibraryInteractionTests {
    @Test("A title-only edit survives selection changes, retries and out-of-order intent")
    func titleEdits() async {
        let titles = RecordingTitleEdits()
        let a = Recording(id: 1, wavPath: "/synthetic/a.wav", startedAt: .now, title: "A")
        let b = Recording(id: 2, wavPath: "/synthetic/b.wav", startedAt: .now, title: "B")
        titles.edit("New title", for: a)
        await titles.commit(id: 1) { _, _ in throw StoreError.writeFailed("Fixture failure") }?.value
        #expect(titles.title(for: a) == "New title")
        #expect(titles.title(for: b) == "B")
        #expect(titles.failure(for: 1) != nil)
        #expect(titles.failure(for: 2) == nil)
        var saved: [String] = []
        titles.commit(id: 1) { _, name in saved.append(name ?? "") }
        titles.edit("Next title", for: a)
        titles.commit(id: 1) { _, name in saved.append(name ?? "") }
        titles.edit("New title", for: a)
        await titles.commit(id: 1) { _, name in saved.append(name ?? "") }?.value
        #expect(saved == ["New title", "Next title", "New title"])
        #expect(titles.failure(for: 1) == nil)
    }

    @Test("An open editor cannot replace another row's text in Copy or Export")
    func recordingScopedText() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await RecordingStore.inMemory()
        let a = try await store.upsert(Recording(wavPath: directory.appendingPathComponent("a.wav").path,
                                                 startedAt: .now, transcriptText: "A"))
        let b = try await store.upsert(Recording(wavPath: directory.appendingPathComponent("b.wav").path,
                                                 startedAt: .now, transcriptText: "B"))
        let editor = RecordingExportSelection.Editor(recordingID: try #require(a.id), text: "Edited A")
        let same = await RecordingExportSelection.resolve(a, store: store, editor: editor)
        let other = await RecordingExportSelection.resolve(b, store: store, editor: editor)
        #expect(same?.transcript == "Edited A")
        #expect(other?.transcript == "B")
        try await store.softDelete(id: #require(b.id))
        let deleted = await RecordingExportSelection.resolve(b, store: store, editor: editor)
        #expect(deleted == nil)
    }

    @Test("Copy for Prompt includes the matching notes draft independently of summary and transcript")
    func copyNotes() throws {
        let saved = "Saved notes"
        let draft = "## Plan\n- [ ] **Review** [proposal](https://example.org)"
        let recording = Recording(id: 1, wavPath: "/synthetic/a.wav", startedAt: .now,
                                  summaryMarkdown: "Summary text", actionItemsMarkdown: "- Confirm",
                                  notesMarkdown: saved, summaryModelID: "fixture", summaryGeneratedAt: .now)
        let selection = RecordingExportSelection(recording: recording, transcript: "Edited transcript")
        let editor = RecordingExportSelection.Editor(recordingID: 1, text: draft)
        let prompt = try #require(selection.clipboardText(asPrompt: true, includeSummary: false, notesDraft: editor))
        #expect(prompt.contains("## Notes\n" + draft + "\n\n## Transcript\nEdited transcript"))
        #expect(!prompt.contains("Summary text"))
        #expect(!prompt.contains(saved))
        #expect(selection.clipboardText(asPrompt: false, includeSummary: true, notesDraft: editor) == "Edited transcript")
        let other = RecordingExportSelection.Editor(recordingID: 2, text: "Other notes")
        let withSummary = try #require(selection.clipboardText(asPrompt: true, includeSummary: true, notesDraft: other))
        #expect(withSummary.contains("## Summary\nSummary text"))
        #expect(withSummary.contains("## Notes\nSaved notes"))
        #expect(!withSummary.contains("Other notes"))
        let cleared = RecordingExportSelection.Editor(recordingID: 1, text: "")
        let withoutNotes = try #require(selection.clipboardText(asPrompt: true, includeSummary: false, notesDraft: cleared))
        #expect(!withoutNotes.contains("## Notes"))
        #expect(!withoutNotes.contains(saved))

        let empty = RecordingExportSelection(recording: recording, transcript: "  \n")
        let notesOnly = try #require(empty.clipboardText(asPrompt: true, includeSummary: false, notesDraft: nil))
        #expect(notesOnly.hasSuffix("## Notes\nSaved notes"))
        #expect(!notesOnly.contains("## Transcript"))
        #expect(empty.clipboardText(asPrompt: false, includeSummary: true, notesDraft: editor) == nil)
        #expect(empty.clipboardText(asPrompt: true, includeSummary: false, notesDraft: cleared) == nil)
    }

    @Test("Only the chosen eligible row is preselected, even on a busy day")
    func explicitSessionMembership() {
        let source = CombineSessionContext(day: .now, preselectedRecordingID: 1)
        #expect(source.initialSelection(eligible: [1, 2, 3]) == [1])
        #expect(source.initialSelection(eligible: [2, 3]).isEmpty)
        let missing = CombineSessionContext(day: .now, preselectedRecordingID: nil)
        #expect(missing.initialSelection(eligible: [2, 3]).isEmpty)
    }

    @Test("Import results survive the next file and retry only the selected source")
    func perFileOutcome() throws {
        let state = MediaImportState()
        let source = URL(fileURLWithPath: "/synthetic/first/meeting.wav")
        let other = URL(fileURLWithPath: "/synthetic/second/meeting.wav")
        state.skip(source: URL(fileURLWithPath: "/synthetic/document.pdf"),
                   message: "Unsupported", canRetry: false)
        state.begin(source: source, queued: 1)
        state.fail(message: "Damaged audio")
        state.begin(source: other, queued: 0)
        state.finish()
        state.allDone()
        #expect(!state.isActive)
        #expect(state.outcomes.map(\.imported) == [false, false, true])
        #expect(state.outcomes.compactMap(\.retrySource) == [source])
        let failure = try #require(state.outcomes.first { $0.retrySource != nil })
        state.clearOutcome(id: failure.id)
        state.begin(source: source, queued: 0)
        state.cancelAll()
        #expect(state.outcomes.last?.retrySource == source)
        #expect(state.outcomes.count == 3)
        state.dismissOutcomes()
        #expect(state.outcomes.isEmpty)
        state.begin(source: source, queued: 0)
        state.fail(message: "Saved outside the Library", canRetry: false)
        #expect(state.outcomes.first?.retrySource == nil)
    }

    @Test("Opening a tray recording or voice review reveals the correct day across a query")
    func revealDespiteFilter() async throws {
        let store = try await RecordingStore.inMemory()
        let library = LibraryViewModel(store: store)
        let day = Date(timeIntervalSince1970: 1_740_000_000)
        let first = Recording(id: 41, wavPath: "/synthetic/a.wav", startedAt: day)
        let second = Recording(id: 42, wavPath: "/synthetic/b.wav", startedAt: day)
        library.publishObservedRecordings([first, second], totalBytes: 0)
        #expect(library.recordingCountsByDay[Calendar.current.startOfDay(for: day)] == 2)
        library.filter = .day(day.addingTimeInterval(172_800))
        #expect(library.recordings.isEmpty)
        library.searchText = "pricing"
        #expect(library.isSearching)
        let selected = try await library.revealRecording(id: 42)
        #expect(selected.wavPath == second.wavPath)
        #expect(library.filter == .all)
        #expect(library.searchText.isEmpty)
        #expect(!library.isSearching)
        #expect(library.recordings == [first, second])
        library.filter = .day(day)
        _ = try await library.revealRecording(id: 41)
        #expect(library.filter == .day(day))
        library.searchText = "keep me"
        await #expect(throws: StoreError.self) { try await library.revealRecording(id: 999) }
        #expect(library.searchText == "keep me")
    }
}
