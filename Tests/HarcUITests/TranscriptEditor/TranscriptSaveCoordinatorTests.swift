import Foundation
import HarcClient
import HarcCore
import HarcStore
import Testing
@testable import HarcUI

@MainActor
struct TranscriptSaveCoordinatorTests {
    private typealias Queue = TranscriptSaveCoordinator

    private func makeEdit(_ document: TranscriptDocument, text: String) -> Queue.Edit {
        Queue.Edit(
            key: Queue.Key(recordingID: document.recordingID, wavPath: document.wavURL!.path),
            generation: UUID(), revision: UUID(), document: document,
            previous: document.initialText, text: text
        )
    }

    private func makeDocument(root: URL, name: String, store: RecordingStore) async throws -> TranscriptDocument {
        let wav = root.appendingPathComponent(name + ".wav")
        try Data().write(to: wav)
        let json = root.appendingPathComponent(name + ".json")
        let transcript = SessionTranscript(
            startedAt: Date(), endedAt: Date(), audioPath: wav.path, joinedText: name,
            words: [Word(text: name, startMs: 10, endMs: 100)], speakers: [], chunks: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(transcript).write(to: json)
        let row = try await store.upsert(Recording(
            wavPath: wav.path, jsonPath: json.path, startedAt: Date(), transcriptText: name
        ))
        return TranscriptDocument.load(recording: row)
    }

    @Test("Blocked A leaves the main actor and B free, and quit flushes only the latest queued revision")
    func blockedWriter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("library.sqlite")
        let store = try await RecordingStore.onDisk(url: dbURL)
        let a = try await makeDocument(root: root, name: "alpha", store: store)
        let b = try await makeDocument(root: root, name: "beta", store: store)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        let queue = Queue { doc, text in
            #expect(!Thread.isMainThread)
            if text == "first" {
                signal.yield()
                signal.finish()
                guard gate.wait(timeout: .now() + 15) == .success else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            _ = try doc.save(editedText: text)
        }
        let commit: Queue.Commit = { id, text in try await store.updateTranscriptText(id: id, text: text) }
        let first = makeEdit(a, text: "first")
        queue.stage(first, commit: commit) { _, _ in Issue.record("A stale completion escaped") }
        queue.flush(first.key)
        for await _ in entered { break }
        let other = makeEdit(b, text: "B: beta")
        var completed = [String]()
        queue.stage(other, commit: commit) { edit, _ in completed.append(edit.text) }
        #expect(await queue.settle(other.key) == nil)
        #expect(completed == ["B: beta"])
        queue.stage(makeEdit(a, text: "obsolete"), commit: commit) { _, _ in
            Issue.record("An unstarted revision was not coalesced")
        }
        let latest = makeEdit(a, text: "A: alpha")
        queue.stage(latest, commit: commit) { edit, result in
            completed.append(edit.text)
            if case .success(let receipt) = result {
                #expect(receipt.boundaries == [0])
                #expect(receipt.document.wordIndex.wordAt(charOffset: 3)?.word.text == "alpha")
            }
        }
        let quit = Task { try await queue.flushForTermination() }
        var heartbeat = 0
        let start = ContinuousClock.now
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(100))
            heartbeat += 1
        }
        print("Synthetic transcript writer stall, main-actor ticks", heartbeat, "elapsed", start.duration(to: .now))
        #expect(completed == ["B: beta"])
        gate.signal()
        try await quit.value
        #expect(completed == ["B: beta", "A: alpha"])
        let reopened = try await RecordingStore.onDisk(url: dbURL)
        for change in [latest, other] {
            let id = try #require(change.key.recordingID)
            let saved = try await reopened.fetch(id: id)
            let row = try #require(saved)
            #expect(row.transcriptText == change.text)
            let loaded = TranscriptDocument.load(recording: row)
            #expect(loaded.initialText == change.text)
            #expect(loaded.structuredTranscript?.manualEditAt != nil)
        }
    }

    @Test("A newly corrupt or missing mutable sidecar vetoes quit without destroying either document",
          arguments: [true, false])
    func sidecarRecovery(corrupt: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await RecordingStore.inMemory()
        let doc = try await makeDocument(root: root, name: "before", store: store)
        let json = try #require(doc.jsonURL)
        let original = try Data(contentsOf: json)
        // Upserting a local row alone does not create a Markdown sibling.
        let markdown = Data(OKFMarkdown.render(.init(title: "Fixture", transcript: "before")).utf8)
        try markdown.write(to: doc.txtURL)
        let bad = Data("corrupt sidecar".utf8)
        if corrupt {
            try bad.write(to: json)
        } else {
            try FileManager.default.removeItem(at: json)
        }
        let queue = Queue()
        let draft = makeEdit(doc, text: "unsaved draft")
        var saved: [Bool] = []
        queue.stage(draft, commit: { id, text in
            try await store.updateTranscriptText(id: id, text: text)
        }) { _, result in saved.append((try? result.get()) != nil) }
        do {
            try await queue.flushForTermination()
            Issue.record("A missing stamp was reported as a save")
        } catch {}
        let id = try #require(draft.key.recordingID)
        #expect(saved == [false])
        #expect(try Data(contentsOf: doc.txtURL) == markdown)
        #expect(try await store.fetch(id: id)?.transcriptText == "before")
        #expect(await queue.settle(draft.key)?.edit.text == draft.text)
        if corrupt {
            #expect(try Data(contentsOf: json) == bad)
        } else {
            #expect(!FileManager.default.fileExists(atPath: json.path))
        }
        try original.write(to: json)
        try await queue.flushForTermination()
        #expect(saved == [false, true])
        #expect(try await store.fetch(id: id)?.transcriptText == draft.text)
        let row = try await store.fetch(id: id)
        let loaded = TranscriptDocument.load(recording: try #require(row))
        #expect(loaded.structuredTranscript?.manualEditAt != nil)
    }

    @Test("A suspended database commit cannot be overtaken by the next file write")
    func delayedDatabase() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await RecordingStore.inMemory()
        let doc = try await makeDocument(root: root, name: "before", store: store)
        let queue = Queue()
        let first = makeEdit(doc, text: "first")
        let last = makeEdit(doc, text: "last")
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (gate, resume) = AsyncStream<Void>.makeStream()
        queue.stage(first, commit: { id, text in
            entered.finish()
            for await _ in gate {}
            try await store.updateTranscriptText(id: id, text: text)
        }) { _, _ in Issue.record("An old commit updated the editor") }
        queue.flush(first.key)
        for await _ in started {}
        var delivered: [UUID] = []
        queue.stage(last, commit: { id, text in
            try await store.updateTranscriptText(id: id, text: text)
        }) { saved, _ in delivered.append(saved.revision) }
        queue.flush(last.key)
        let read = try String(contentsOf: doc.txtURL, encoding: .utf8)
        #expect(OKFMarkdown.extractTranscript(from: read) == "first")
        #expect(delivered.isEmpty)
        resume.finish()
        let failure = await queue.settle(last.key)
        #expect(failure == nil)
        #expect(delivered == [last.revision])
        let id = try #require(last.key.recordingID)
        #expect(try await store.fetch(id: id)?.transcriptText == "last")
        let markdown = try String(contentsOf: doc.txtURL, encoding: .utf8)
        #expect(OKFMarkdown.extractTranscript(from: markdown) == "last")
    }

    @Test("A failed file or database save belongs to its own document and prevents premature quit",
          arguments: [true, false])
    func failureAndRetry(fileFails: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await RecordingStore.inMemory()
        let edit = makeEdit(try await makeDocument(root: root, name: "failure", store: store), text: "draft")
        let blocked = root.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let queue = Queue { document, text in
            if fileFails && FileManager.default.fileExists(atPath: blocked.path) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            _ = try document.save(editedText: text)
        }
        var completion = [Bool]()
        queue.stage(edit, commit: { id, text in
            if FileManager.default.fileExists(atPath: blocked.path) {
                #expect(!fileFails, "File failure must stop before commit")
                throw StoreError.writeFailed("injected failure")
            }
            try await store.updateTranscriptText(id: id, text: text)
        }) { _, result in completion.append((try? result.get()) != nil) }
        do {
            try await queue.flushForTermination()
            Issue.record("Quit succeeded despite a failure")
        } catch {}
        let failure = await queue.settle(edit.key)
        #expect(failure?.edit.text == edit.text)
        #expect(await queue.settle(.init(recordingID: 999, wavPath: "other")) == nil)
        try FileManager.default.removeItem(at: blocked)
        try await queue.flushForTermination()
        #expect(await queue.settle(edit.key) == nil)
        #expect(completion == [false, true])
        let id = try #require(edit.key.recordingID)
        #expect(try await store.fetch(id: id)?.transcriptText == edit.text)
    }
}
