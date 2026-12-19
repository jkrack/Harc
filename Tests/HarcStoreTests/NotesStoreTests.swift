import Testing
import Foundation
import HarcCore
import HarcDomain
@testable import HarcStore

/// Notes semantics for recordings and sessions: replace vs append, and the
/// OKF `## Notes` projection.
@Suite("RecordingStore notes")
struct NotesStoreTests {
    private let fixtureCalendar = Calendar.current

    private func makeDayDir() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("harc-notes-tests-\(UUID().uuidString)")
        let day = root.appendingPathComponent("2026/2026-07-31")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        return day
    }

    @discardableResult
    private func seed(
        store: RecordingStore, dayDir: URL, time: String, dayOffset: Int = 0
    ) async throws -> Recording {
        // Match the explicit fixture day and filename, never the wall clock.
        // Separate Date() calls can straddle midnight between async upserts.
        let parts = time.split(separator: "-").compactMap { Int($0) }
        let startedAt = try #require(fixtureCalendar.date(from: DateComponents(
            year: 2026, month: 7, day: 31 + dayOffset,
            hour: parts[0], minute: parts[1], second: parts[2]
        )))
        let wav = dayDir.appendingPathComponent("\(time).wav")
        return try await store.upsert(Recording(
            wavPath: wav.path,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(600),
            title: "T \(time)",
            transcriptText: "words"
        ))
    }

    @Test("updateNotes replaces, clears on empty, and projects ## Notes")
    func updateNotesRoundTrip() async throws {
        let store = try await RecordingStore.inMemory()
        let day = try makeDayDir()
        let rec = try await seed(store: store, dayDir: day, time: "10-00-00")

        try await store.updateNotes(id: rec.id!, markdown: "context from the user")
        #expect(try await store.fetch(id: rec.id!)?.notesMarkdown == "context from the user")

        let mdURL = day.appendingPathComponent("10-00-00.md")
        let md = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(md.contains("## Notes\n\ncontext from the user"))
        // Notes render before the transcript, after summary/actions.
        let notesPos = md.range(of: "## Notes")!.lowerBound
        let transcriptPos = md.range(of: "## Transcript")!.lowerBound
        #expect(notesPos < transcriptPos)

        try await store.updateNotes(id: rec.id!, markdown: "   ")
        #expect(try await store.fetch(id: rec.id!)?.notesMarkdown == nil)
        let cleared = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(!cleared.contains("## Notes"))
    }

    @Test("Regenerating and clearing a summary preserve formatted notes and copied tasks")
    func independentSummaryAndNotes() async throws {
        let store = try await RecordingStore.inMemory()
        let day = try makeDayDir()
        let recording = try await seed(store: store, dayDir: day, time: "10-00-00")
        let id = try #require(recording.id)
        func generate(_ action: String) async throws {
            try await store.updateSummary(id: id, markdown: "Release plan", actionItemsMarkdown: action,
                                          modelID: "fixture", generatedAt: Date(), sourceWordCount: 1)
        }
        try await generate("- [ ] Maya: Send the link")
        let draft = "### Launch\n**Thursday** with *instant sync*.\n- [x] Maya: Send the link"
        try await store.updateNotes(id: id, markdown: draft)
        #expect(try await store.fetch(id: id)?.actionItemsMarkdown == "- [ ] Maya: Send the link")
        try await generate("- [ ] Check the status page")
        #expect(try await store.fetch(id: id)?.notesMarkdown == draft)
        try await store.clearSummary(id: id)
        let saved = try #require(try await store.fetch(id: id))
        #expect(saved.notesMarkdown == draft)
        #expect(saved.actionItemsMarkdown == nil)
        let document = try String(contentsOf: day.appendingPathComponent("10-00-00.md"), encoding: .utf8)
        #expect(document.contains("## Notes\n\n\(draft)\n\n## Transcript"))
        #expect(OKFMarkdown.extractTranscript(from: document) == recording.transcriptText)
    }

    @Test("recording B can be fetched while a notes save waits for recording A's Markdown")
    func fetchWhileAnotherDocumentIsLocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("library.sqlite")
        let store = try await RecordingStore.onDisk(url: database)
        let observer = try await RecordingStore.onDisk(url: database)
        let a = try await seed(store: store, dayDir: root, time: "10-00-00")
        let b = try await seed(store: store, dayDir: root, time: "11-00-00")
        let aID = try #require(a.id)
        let bID = try #require(b.id)
        let url = OKFProjection.markdownURL(for: a)
        try await store.updateNotes(id: aID, markdown: "initial")

        let (entered, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let holder = Task {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Bool, Error>) in
                // Model an independent file owner without occupying a Swift worker.
                DispatchQueue(label: "HarcStoreTests.markdown-holder").async {
                    defer { signal.finish() }
                    done.resume(with: Result {
                        try OKFMarkdown.coordinateRecordingWrite(at: url) {
                            signal.yield(())
                            return release.wait(timeout: .now() + 5) == .success
                        }
                    })
                }
            }
        }
        var events = entered.makeAsyncIterator()
        guard await events.next() != nil else {
            _ = try await holder.value
            Issue.record("Could not lock recording A")
            return
        }
        let save = Task { try await store.updateNotes(id: aID, markdown: "while locked") }
        let deadline = ContinuousClock.now + .seconds(4)
        while try await observer.fetch(id: aID)?.notesMarkdown != "while locked" {
            try #require(ContinuousClock.now < deadline, "The notes transaction must commit before projection")
            try await Task.sleep(for: .milliseconds(10))
        }
        // Exercise the original Store throughout the coordinated wait. The
        // observer is used only to establish that the notes commit happened.
        let until = ContinuousClock.now + .milliseconds(120)
        repeat {
            #expect(try await store.fetch(id: bID)?.id == bID)
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < until
        // A speaker retry may adopt new text after the notes commit but before
        // the waiting projection runs. It must render the new row on release.
        let latest = "Speaker 1: recovered while A was locked"
        _ = try await observer.reconcileClientCapture(
            originID: OriginRecordingID(deviceID: try DeviceID(Data(repeating: 1, count: 32)), recordingUUID: UUID()),
            canonicalPCMHash: try CanonicalPCMHash(Data(repeating: 2, count: 32)), canonicalPCMFrames: 16_000,
            masterURL: URL(fileURLWithPath: a.wavPath), startedAt: a.startedAt, endedAt: a.endedAt!,
            transcriptText: latest, transcriptJSONURL: nil, transcriptMarkdownURL: url,
            sttModelID: "fixture", transcribedAt: a.endedAt, replacingGeneratedText: a.transcriptText
        )
        release.signal()
        #expect(try await holder.value, "B must finish before A's lock is released by the watchdog")
        try await save.value
        let document = try String(contentsOf: url, encoding: .utf8)
        #expect(document.contains("## Notes\n\nwhile locked"))
        #expect(OKFMarkdown.extractTranscript(from: document) == latest)
    }

    @Test("appendNote stacks blocks without touching prior content")
    func appendNoteStacks() async throws {
        let store = try await RecordingStore.inMemory()
        let day = try makeDayDir()
        let rec = try await seed(store: store, dayDir: day, time: "10-00-00")

        try await store.updateNotes(id: rec.id!, markdown: "user wrote this first")
        try await store.appendNote(id: rec.id!, block: "agent added this\n\n*— agent, Aug 1, 2026*")

        let notes = try await store.fetch(id: rec.id!)?.notesMarkdown
        #expect(notes == "user wrote this first\n\nagent added this\n\n*— agent, Aug 1, 2026*")

        // Appending to empty notes needs no leading separator.
        let rec2 = try await seed(store: store, dayDir: day, time: "11-00-00")
        try await store.appendNote(id: rec2.id!, block: "solo note")
        #expect(try await store.fetch(id: rec2.id!)?.notesMarkdown == "solo note")

        // Blank blocks are ignored; missing rows throw.
        try await store.appendNote(id: rec2.id!, block: "  \n ")
        #expect(try await store.fetch(id: rec2.id!)?.notesMarkdown == "solo note")
        await #expect(throws: StoreError.notFound) {
            try await store.appendNote(id: 999, block: "x")
        }
    }

    @Test("session notes round-trip and project into session-*.md")
    func sessionNotes() async throws {
        let store = try await RecordingStore.inMemory()
        let day = try makeDayDir()
        let a = try await seed(store: store, dayDir: day, time: "10-00-00")
        let b = try await seed(store: store, dayDir: day, time: "11-00-00")
        let sid = try await store.createSession(recordingIDs: [a.id!, b.id!], title: "Day")

        try await store.updateSessionNotes(id: sid, markdown: "session-level context")
        try await store.appendSessionNote(id: sid, block: "and an agent follow-up")

        let session = try await store.session(id: sid)
        #expect(session?.day == "2026-07-31")
        #expect(session?.notesMarkdown == "session-level context\n\nand an agent follow-up")

        let md = try String(
            contentsOf: day.appendingPathComponent("session-10-00-00.md"), encoding: .utf8
        )
        #expect(md.contains("## Notes\n\nsession-level context\n\nand an agent follow-up"))
    }

    @Test("session notes fixture preserves rejection across the midnight boundary")
    func sessionNotesRejectsCrossMidnightMembers() async throws {
        let store = try await RecordingStore.inMemory()
        let day = try makeDayDir()
        let before = try await seed(store: store, dayDir: day, time: "23-59-59")
        let after = try await seed(store: store, dayDir: day, time: "00-00-01", dayOffset: 1)
        #expect(SessionDay.key(for: before.startedAt) == "2026-07-31")
        #expect(SessionDay.key(for: after.startedAt) == "2026-08-01")
        await #expect(throws: StoreError.invalidData("Session recordings must all be on the same day.")) {
            try await store.createSession(recordingIDs: [before.id!, after.id!], title: "Day")
        }
        #expect(try await store.sessionID(forRecording: before.id!) == nil)
        #expect(try await store.sessionID(forRecording: after.id!) == nil)
    }
}
