import Foundation
import Combine
import Synchronization
import Testing
import HarcStore
import HarcClient
import HarcCore
@testable import HarcUI

@Suite("Library refresh publication")
@MainActor
struct LibraryRefreshPublicationTests {
    @Test("whitespace restores the current scoped rows after a search", .timeLimit(.minutes(1)))
    func whitespaceRestoresUpdatedInventory() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.library
        defer { library.stop(); try? FileManager.default.removeItem(at: fixture.directory) }
        await fixture.gate.release()
        library.filter = .day(fixture.today.startedAt)
        library.searchText = "pricing"
        library.refreshAfterExternalChange()
        await library.searchTask?.value
        #expect(library.hits.first?.recording.id == fixture.today.id)

        try await fixture.store.rename(id: #require(fixture.today.id), title: "Current title")
        library.searchText = " \n\t"
        library.refreshAfterExternalChange()
        await library.searchTask?.value
        #expect(library.hits.isEmpty)
        #expect(library.recordings.count == 1)
        #expect(library.recordings.first?.title == "Current title")
        library.publishObservedRecordings([fixture.older])
        #expect(library.recordings.isEmpty)
    }

    @Test("refresh and restart recheck a replaced WAV without a row change", .timeLimit(.minutes(1)))
    func recheckUnchangedRows() async throws {
        let fixture = try await Fixture.make()
        let library = fixture.library
        let wav = URL(fileURLWithPath: fixture.today.wavPath)
        let (stream, updates) = AsyncStream<Int64>.makeStream()
        let subscription = library.$totalBytes.dropFirst().sink { updates.yield($0) }
        var totals = stream.makeAsyncIterator()
        defer {
            subscription.cancel()
            updates.finish()
            library.stop()
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        await fixture.gate.release()
        try Data(repeating: 0, count: 73).write(to: wav, options: .atomic)
        library.start()
        #expect(await totals.next() == 73)
        try Data(repeating: 1, count: 99).write(to: wav, options: .atomic)
        library.refreshAfterExternalChange()
        #expect(await totals.next() == 99)
        library.searchText = "pricing"
        try Data(repeating: 2, count: 125).write(to: wav, options: .atomic)
        library.refreshAfterExternalChange()
        #expect(await totals.next() == 125)
        library.stop()
        try FileManager.default.removeItem(at: wav)
        library.start()
        #expect(await totals.next() == 0)
    }

    @Test("blocked size lookup cannot delay rows or overwrite a newer total", .timeLimit(.minutes(1)))
    func sizesFollowLatestInventory() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.library.stop(); try? FileManager.default.removeItem(at: fixture.directory) }
        let release = DispatchSemaphore(value: 0)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let calls = Mutex(0)
        let library = LibraryViewModel(store: fixture.store, fileSize: { path in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 {
                signal.yield(())
                signal.finish()
                #expect(release.wait(timeout: .now() + 5) == .success)
            }
            return path.hasSuffix("today.wav") ? 111 : 222
        }, fetchAllRecordings: { [] })
        defer { release.signal(); library.stop() }
        library.publishObservedRecordings([fixture.today])
        for await _ in entered { break }
        #expect(library.recordings == [fixture.today])
        for _ in 0..<100 { library.publishObservedRecordings([fixture.today, fixture.older]) }
        library.publishObservedRecordings([fixture.older])
        #expect(library.recordings == [fixture.older])
        #expect(library.totalBytes == 0)
        release.signal()
        for await size in library.$totalBytes.values where size != 0 {
            #expect(size == 222)
            break
        }
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("late empty refresh keeps the current filter and a newer observed rename", .timeLimit(.minutes(1)))
    func lateEmptyRefreshCannotOverwriteObservation() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.library.stop(); try? FileManager.default.removeItem(at: fixture.directory) }
        defer { Task { await fixture.gate.release() } }
        fixture.library.filter = .day(fixture.older.startedAt)
        fixture.library.refreshAfterExternalChange()
        let stale = fixture.library.searchTask
        await fixture.gate.waitForCapture()
        try await fixture.store.rename(id: #require(fixture.today.id), title: "Renamed Customer Call")
        fixture.library.publishObservedRecordings(try await fixture.store.fetchAll(), totalBytes: 0)
        fixture.library.filter = .all
        #expect(fixture.library.recordings.first { $0.id == fixture.today.id }?.title == "Renamed Customer Call")
        await fixture.gate.release()
        await stale?.value
        #expect(fixture.library.filter == .all)
        #expect(fixture.library.recordings.count == 2)
        #expect(fixture.library.recordings.first { $0.id == fixture.today.id }?.title == "Renamed Customer Call")
    }

    @Test("cancelled empty refresh cannot clear the current query results", .timeLimit(.minutes(1)))
    func cancelledEmptyRefreshCannotClearSearchResults() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.library.stop(); try? FileManager.default.removeItem(at: fixture.directory) }
        defer { Task { await fixture.gate.release() } }
        fixture.library.refreshAfterExternalChange()
        let stale = fixture.library.searchTask
        await fixture.gate.waitForCapture()
        fixture.library.searchText = "pricing"
        fixture.library.refreshAfterExternalChange()
        await fixture.library.searchTask?.value
        #expect(fixture.library.hits.first?.recording.id == fixture.today.id)
        await fixture.gate.release()
        await stale?.value
        #expect(fixture.library.searchText == "pricing")
        #expect(fixture.library.hits.first?.recording.id == fixture.today.id)
    }

    @Test("active search selection receives same-path speaker replacement", .timeLimit(.minutes(1)))
    func activeSearchReplacementRefreshesMetadata() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.library.stop(); try? FileManager.default.removeItem(at: fixture.directory) }
        let json = fixture.directory.appendingPathComponent("today.json")
        var transcript = SessionTranscript(startedAt: .now, endedAt: .now,
            audioPath: fixture.today.wavPath, joinedText: "pricing renewal",
            words: [.init(text: "pricing", startMs: 0, endMs: 500)],
            speakers: [.init(speaker: 1, startMs: 0, endMs: 500)], chunks: [])
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(transcript).write(to: json)
        var row = fixture.today
        row.jsonPath = json.path
        row = try await fixture.store.upsert(row)
        fixture.library.publishObservedRecordings(try await fixture.store.fetchAll(), totalBytes: 0)
        fixture.library.filter = .day(fixture.older.startedAt)
        let scopedRows = fixture.library.recordings
        fixture.library.searchText = "pricing"
        fixture.library.refreshAfterExternalChange()
        await fixture.library.searchTask?.value
        let originalHit = try #require(fixture.library.hits.first)
        let oldMetadata = await RecordingSpeakerMetadata.load(recording: originalHit.recording)
        #expect(oldMetadata.indices == [1])

        transcript.speakers = [.init(speaker: 7, startMs: 0, endMs: 500)]
        try encoder.encode(transcript).write(to: json)
        row.transcribedAt = .now
        let replacement = try await fixture.store.upsert(row)
        _ = try await fixture.store.upsert(Recording(
            wavPath: fixture.directory.appendingPathComponent("unrelated.wav").path,
            startedAt: fixture.older.startedAt))
        fixture.library.publishObservedRecordings(try await fixture.store.fetchAll(), totalBytes: 0)
        let selectedHit = try #require(fixture.library.hits.first)
        #expect(fixture.library.searchText == "pricing")
        // Preserve scoped navigation inventory while the selected search hit
        // lies outside that scope; hit reconciliation must not jump selection.
        #expect(fixture.library.recordings == scopedRows)
        #expect(selectedHit.id == originalHit.id)
        #expect(selectedHit.snippet == originalHit.snippet)
        #expect(selectedHit.score == originalHit.score)
        #expect(selectedHit.recording == replacement)
        #expect(selectedHit.recording != oldMetadata.recording)
        #expect(await RecordingSpeakerMetadata.load(recording: selectedHit.recording).indices == [7])
        // A search begun before the observation must not restore its stale row.
        #expect(LibraryViewModel.reconcileSearchHits([originalHit], with: [replacement]).first?.recording == replacement)
    }

    private struct Fixture {
        let store: RecordingStore
        let library: LibraryViewModel
        let today: Recording
        let older: Recording
        let gate: PausedLibraryFetch
        let directory: URL

        @MainActor static func make() async throws -> Self {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HarcLibraryRefresh-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = try await RecordingStore.inMemory()
            var today = Recording(wavPath: directory.appendingPathComponent("today.wav").path, startedAt: Date())
            today.title = "Today Customer Call"
            today.transcriptText = "pricing renewal"
            let savedToday = try await store.upsert(today)
            var older = Recording(wavPath: directory.appendingPathComponent("older.wav").path, startedAt: Date().addingTimeInterval(-864_000))
            older.title = "Last Week Call"
            let savedOlder = try await store.upsert(older)
            let gate = PausedLibraryFetch()
            let library = LibraryViewModel(store: store, fetchAllRecordings: {
                let snapshot = try await store.fetchAll()
                await gate.holdFirstSnapshot()
                return snapshot
            })
            library.publishObservedRecordings(try await store.fetchAll(), totalBytes: 0)
            return Self(store: store, library: library, today: savedToday, older: savedOlder, gate: gate, directory: directory)
        }
    }
}

private actor PausedLibraryFetch {
    private var captured = false
    private var released = false
    private var captureWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func holdFirstSnapshot() async {
        guard !captured else { return }
        captured = true
        captureWaiters.forEach { $0.resume() }
        captureWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }
    func waitForCapture() async {
        guard !captured else { return }
        await withCheckedContinuation { captureWaiters.append($0) }
    }
    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
