import Testing
import Foundation
import GRDB
@testable import HarcStore

@Suite("RecordingStore summary persistence")
struct RecordingStoreSummaryTests {

    private func seed(_ store: RecordingStore, wav: String) async throws -> Int64 {
        let rec = Recording(
            wavPath: wav,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            transcriptText: "body"
        )
        let saved = try await store.upsert(rec)
        return saved.id!
    }

    @Test("summary migrations add summary and status columns without dropping existing data")
    func summaryMigrationsAddColumnsAndPreserveData() throws {
        let dbq = try DatabaseQueue()

        // Stand up migrations up through v6 only, seed a row, then run v7.
        try DatabaseMigrator.harcMigrator().migrate(dbq)

        try dbq.write { db in
            try db.execute(sql: """
                INSERT INTO recordings
                  (wav_path, started_at, transcript_text, pinned, created_at,
                   updated_at, canonical_uuid)
                VALUES (?, ?, ?, 0, ?, ?, ?)
                """, arguments: [
                    "/tmp/seed.wav", Date(), "seed body", Date(), Date(),
                    UUID().uuidString.lowercased(),
                ])
        }

        try dbq.read { db in
            let cols = try Row.fetchAll(db, sql: "PRAGMA table_info(recordings)")
                .map { ($0["name"] as String?) ?? "" }
            #expect(cols.contains("summary_markdown"))
            #expect(cols.contains("action_items_markdown"))
            #expect(cols.contains("summary_model_id"))
            #expect(cols.contains("summary_generated_at"))
            #expect(cols.contains("summary_source_word_count"))
            #expect(cols.contains("summary_status_kind"))
            #expect(cols.contains("summary_status_message"))
            #expect(cols.contains("summary_status_updated_at"))

            // Seed row still there and queryable.
            let transcript = try String.fetchOne(
                db,
                sql: "SELECT transcript_text FROM recordings WHERE wav_path = ?",
                arguments: ["/tmp/seed.wav"]
            )
            #expect(transcript == "seed body")
        }
    }

    @Test("updateSummary writes all five columns and clearSummary nulls them")
    func updateAndClearSummaryRoundTrip() async throws {
        let store = try await RecordingStore.inMemory()
        let id = try await seed(store, wav: "/tmp/s.wav")

        let generatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.updateSummary(
            id: id,
            markdown: "summary body",
            actionItemsMarkdown: "- [ ] someone: do the thing",
            modelID: "gemma-4-e2b-it-4bit",
            generatedAt: generatedAt,
            sourceWordCount: 1234
        )

        let saved = try await store.fetch(id: id)
        #expect(saved?.summaryMarkdown == "summary body")
        #expect(saved?.actionItemsMarkdown == "- [ ] someone: do the thing")
        #expect(saved?.summaryModelID == "gemma-4-e2b-it-4bit")
        #expect(saved?.summarySourceWordCount == 1234)
        // Date round-trips via Unix ms — expect equality to millisecond precision.
        #expect(
            Int(saved!.summaryGeneratedAt!.timeIntervalSince1970 * 1000)
            == Int(generatedAt.timeIntervalSince1970 * 1000)
        )

        try await store.clearSummary(id: id)
        let cleared = try await store.fetch(id: id)
        #expect(cleared?.summaryMarkdown == nil)
        #expect(cleared?.actionItemsMarkdown == nil)
        #expect(cleared?.summaryModelID == nil)
        #expect(cleared?.summaryGeneratedAt == nil)
        #expect(cleared?.summarySourceWordCount == nil)
        #expect(cleared?.summaryStatusKind == nil)
        #expect(cleared?.summaryStatusMessage == nil)
        #expect(cleared?.summaryStatusUpdatedAt == nil)
    }

    @Test("updateSummaryStatus persists skipped and failed reasons")
    func updateSummaryStatusRoundTrip() async throws {
        let store = try await RecordingStore.inMemory()
        let id = try await seed(store, wav: "/tmp/status.wav")
        let skippedAt = Date(timeIntervalSince1970: 1_800_000_123)

        try await store.updateSummaryStatus(
            id: id,
            kind: .skipped,
            message: "On battery",
            updatedAt: skippedAt
        )

        let skipped = try await store.fetch(id: id)
        #expect(skipped?.summaryStatusKind == .skipped)
        #expect(skipped?.summaryStatusMessage == "On battery")
        #expect(
            Int(skipped!.summaryStatusUpdatedAt!.timeIntervalSince1970 * 1000)
            == Int(skippedAt.timeIntervalSince1970 * 1000)
        )

        try await store.updateSummaryStatus(
            id: id,
            kind: .failed,
            message: "Model failed",
            updatedAt: skippedAt.addingTimeInterval(60)
        )

        let failed = try await store.fetch(id: id)
        #expect(failed?.summaryStatusKind == .failed)
        #expect(failed?.summaryStatusMessage == "Model failed")

        try await store.clearSummaryStatus(id: id)
        let cleared = try await store.fetch(id: id)
        #expect(cleared?.summaryStatusKind == nil)
        #expect(cleared?.summaryStatusMessage == nil)
        #expect(cleared?.summaryStatusUpdatedAt == nil)
    }

    @Test("updateSummary clears prior skipped or failed status")
    func updateSummaryClearsPriorStatus() async throws {
        let store = try await RecordingStore.inMemory()
        let id = try await seed(store, wav: "/tmp/status-clear.wav")

        try await store.updateSummaryStatus(
            id: id,
            kind: .failed,
            message: "previous failure"
        )
        try await store.updateSummary(
            id: id,
            markdown: "summary",
            actionItemsMarkdown: "_None identified._",
            modelID: "gemma-4-e2b-it-4bit",
            generatedAt: Date(),
            sourceWordCount: 10
        )

        let saved = try await store.fetch(id: id)
        #expect(saved?.summaryMarkdown == "summary")
        #expect(saved?.summaryStatusKind == nil)
        #expect(saved?.summaryStatusMessage == nil)
        #expect(saved?.summaryStatusUpdatedAt == nil)
    }

    @Test("updateSummary throws notFound on an unknown id")
    func updateSummaryNotFound() async throws {
        let store = try await RecordingStore.inMemory()
        await #expect(throws: StoreError.self) {
            try await store.updateSummary(
                id: 999_999,
                markdown: "x",
                actionItemsMarkdown: "y",
                modelID: "z",
                generatedAt: Date(),
                sourceWordCount: 0
            )
        }
    }

    @Test("clearSummary throws notFound on an unknown id")
    func clearSummaryNotFound() async throws {
        let store = try await RecordingStore.inMemory()
        await #expect(throws: StoreError.self) {
            try await store.clearSummary(id: 999_999)
        }
    }

    @Test("unsummarizedRecordings returns un-summarized, non-deleted rows ordered by startedAt DESC, bounded by limit")
    func unsummarizedRecordingsFilterOrderLimit() async throws {
        let store = try await RecordingStore.inMemory()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Oldest, summarized — excluded.
        let summarized = Recording(
            wavPath: "/tmp/a.wav",
            startedAt: t0,
            transcriptText: "a"
        )
        let aSaved = try await store.upsert(summarized)
        try await store.updateSummary(
            id: aSaved.id!,
            markdown: "s", actionItemsMarkdown: "i",
            modelID: "m", generatedAt: Date(), sourceWordCount: 0
        )

        // Middle, soft-deleted — excluded.
        let deleted = Recording(
            wavPath: "/tmp/b.wav",
            startedAt: t0.addingTimeInterval(60),
            transcriptText: "b"
        )
        let bSaved = try await store.upsert(deleted)
        try await store.softDelete(id: bSaved.id!)

        // Newest two — included, newest first.
        let c = Recording(
            wavPath: "/tmp/c.wav",
            startedAt: t0.addingTimeInterval(120),
            transcriptText: "c"
        )
        let d = Recording(
            wavPath: "/tmp/d.wav",
            startedAt: t0.addingTimeInterval(180),
            transcriptText: "d"
        )
        _ = try await store.upsert(c)
        _ = try await store.upsert(d)

        let rows = try await store.unsummarizedRecordings(limit: 10)
        #expect(rows.map { $0.wavPath } == ["/tmp/d.wav", "/tmp/c.wav"])
    }

    @Test("unsummarizedRecordings honors the limit parameter")
    func unsummarizedRecordingsRespectsLimit() async throws {
        let store = try await RecordingStore.inMemory()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<5 {
            let rec = Recording(
                wavPath: "/tmp/\(i).wav",
                startedAt: t0.addingTimeInterval(Double(i) * 60),
                transcriptText: "row \(i)"
            )
            _ = try await store.upsert(rec)
        }
        let rows = try await store.unsummarizedRecordings(limit: 2)
        #expect(rows.count == 2)
        // Newest two.
        #expect(rows.map { $0.wavPath } == ["/tmp/4.wav", "/tmp/3.wav"])
    }

    @Test("durable automatic summary jobs claim once and retry only after backoff")
    func durableSummaryJobBackoff() async throws {
        let store = try await RecordingStore.inMemory()
        let recording = try await store.upsert(Recording(
            wavPath: "/tmp/durable-summary.wav",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            transcriptText: "a transcript ready for summary generation"
        ))
        let id = try #require(recording.id)
        let requestedAt = Date(timeIntervalSince1970: 1_800_000_100)
        try await store.requestSummaryJob(
            recordingID: id,
            modelID: "summary-model",
            reason: .automatic,
            now: requestedAt
        )

        let claimed = try #require(try await store.claimNextAutomaticSummaryJob(
            now: requestedAt
        ))
        #expect(claimed.recordingID == id)
        #expect(claimed.state == .running)
        #expect(claimed.attemptCount == 1)

        try await store.failSummaryJob(
            recordingID: id,
            message: "temporary failure",
            now: requestedAt
        )
        #expect(try await store.claimNextAutomaticSummaryJob(
            now: requestedAt.addingTimeInterval(14 * 60)
        ) == nil)

        let retried = try #require(try await store.claimNextAutomaticSummaryJob(
            now: requestedAt.addingTimeInterval(16 * 60)
        ))
        #expect(retried.attemptCount == 2)
        try await store.completeSummaryJob(recordingID: id)
        #expect(try await store.summaryJob(recordingID: id) == nil)
    }

    @Test("interrupted summary claim returns to pending after reopen recovery")
    func interruptedSummaryJobRecovery() async throws {
        let store = try await RecordingStore.inMemory()
        let recording = try await store.upsert(Recording(
            wavPath: "/tmp/interrupted-summary.wav",
            startedAt: Date(timeIntervalSince1970: 1_800_001_000),
            transcriptText: "another transcript ready for summary generation"
        ))
        let id = try #require(recording.id)
        let now = Date(timeIntervalSince1970: 1_800_001_100)
        try await store.requestSummaryJob(
            recordingID: id,
            modelID: "summary-model",
            reason: .automatic,
            now: now
        )
        _ = try #require(try await store.claimNextAutomaticSummaryJob(now: now))

        try await store.recoverInterruptedSummaryJobs(now: now.addingTimeInterval(30))
        let recovered = try #require(try await store.summaryJob(recordingID: id))
        #expect(recovered.state == .pending)
        #expect(recovered.attemptCount == 1)
        #expect(try await store.claimNextAutomaticSummaryJob(
            now: now.addingTimeInterval(30)
        )?.recordingID == id)
    }

    @Test("legacy summary backlog is seeded once and cancelled work stays cancelled")
    func legacyBacklogSeedsOnce() async throws {
        let store = try await RecordingStore.inMemory()
        let first = try await store.upsert(Recording(
            wavPath: "/tmp/legacy-summary-a.wav",
            startedAt: Date(timeIntervalSince1970: 1_800_002_000),
            transcriptText: "first legacy transcript"
        ))
        _ = try await store.upsert(Recording(
            wavPath: "/tmp/legacy-summary-b.wav",
            startedAt: Date(timeIntervalSince1970: 1_800_002_100),
            transcriptText: "second legacy transcript"
        ))
        let firstID = try #require(first.id)
        let now = Date(timeIntervalSince1970: 1_800_002_200)

        #expect(try await store.seedLegacySummaryBacklogOnce(
            modelID: "summary-model",
            now: now
        ) == 2)
        try await store.cancelSummaryJob(recordingID: firstID)
        #expect(try await store.seedLegacySummaryBacklogOnce(
            modelID: "summary-model",
            now: now.addingTimeInterval(60)
        ) == 0)
        #expect(try await store.summaryJob(recordingID: firstID) == nil)
    }
}
