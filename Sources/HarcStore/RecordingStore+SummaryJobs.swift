import Foundation
import GRDB

public enum RecordingSummaryJobReason: String, Sendable, Codable {
    case automatic
    case manual
    case legacyBackfill = "legacy-backfill"
}

public enum RecordingSummaryJobState: String, Sendable, Codable {
    case pending
    case running
    case failed
}

public struct RecordingSummaryJob: Equatable, Sendable {
    public let recordingID: Int64
    public let modelID: String
    public let reason: RecordingSummaryJobReason
    public let state: RecordingSummaryJobState
    public let requestedAt: Date
    public let startedAt: Date?
    public let attemptCount: Int
    public let nextEligibleAt: Date
    public let lastError: String?
}

extension RecordingStore {
    /// Records exact summary intent. Re-requesting a job (the manual Retry and
    /// Regenerate paths) resets its retry budget and makes it immediately due.
    public func requestSummaryJob(
        recordingID: Int64,
        modelID: String,
        reason: RecordingSummaryJobReason,
        now: Date = Date()
    ) async throws {
        try await db.write { database in
            guard try Recording
                .filter(Recording.Columns.id == recordingID)
                .filter(Recording.Columns.deletedAt == nil)
                .fetchCount(database) == 1 else {
                throw StoreError.notFound
            }
            try database.execute(
                sql: """
                    INSERT INTO recording_summary_jobs
                        (recording_id, model_id, reason, state, requested_at,
                         started_at, attempt_count, next_eligible_at, last_error)
                    VALUES (?, ?, ?, 'pending', ?, NULL, 0, ?, NULL)
                    ON CONFLICT(recording_id) DO UPDATE SET
                        model_id = excluded.model_id,
                        reason = excluded.reason,
                        state = 'pending',
                        requested_at = excluded.requested_at,
                        started_at = NULL,
                        attempt_count = 0,
                        next_eligible_at = excluded.next_eligible_at,
                        last_error = NULL
                    """,
                arguments: [recordingID, modelID, reason.rawValue,
                            now.timeIntervalSince1970, now.timeIntervalSince1970]
            )
        }
    }

    /// Seeds the pre-existing unsummarized library exactly once. This turns
    /// legacy catch-up into durable, slowly admitted work without recreating a
    /// job the user later cancelled.
    @discardableResult
    public func seedLegacySummaryBacklogOnce(
        modelID: String,
        now: Date = Date()
    ) async throws -> Int {
        try await db.write { database in
            let seeded = try Bool.fetchOne(
                database,
                sql: """
                    SELECT legacy_backfill_seeded
                    FROM recording_summary_scheduler_metadata
                    WHERE singleton = 1
                    """
            ) ?? false
            guard !seeded else { return 0 }
            try database.execute(
                sql: """
                    INSERT OR IGNORE INTO recording_summary_jobs
                        (recording_id, model_id, reason, state, requested_at,
                         started_at, attempt_count, next_eligible_at, last_error)
                    SELECT id, ?, 'legacy-backfill', 'pending', ?, NULL, 0, ?, NULL
                    FROM recordings
                    WHERE deleted_at IS NULL
                      AND summary_markdown IS NULL
                      AND (summary_status_kind IS NULL OR summary_status_kind <> 'skipped')
                    """,
                arguments: [modelID, now.timeIntervalSince1970, now.timeIntervalSince1970]
            )
            let inserted = database.changesCount
            try database.execute(sql: """
                UPDATE recording_summary_scheduler_metadata
                SET legacy_backfill_seeded = 1
                WHERE singleton = 1
                """)
            return inserted
        }
    }

    /// A process death can leave a claimed job running. The recording result
    /// is committed only after generation completes, so these claims are safe
    /// to return to pending on the next launch.
    public func recoverInterruptedSummaryJobs(now: Date = Date()) async throws {
        try await db.write { database in
            try database.execute(
                sql: """
                    UPDATE recording_summary_jobs
                    SET state = 'pending', started_at = NULL,
                        next_eligible_at = MIN(next_eligible_at, ?)
                    WHERE state = 'running'
                    """,
                arguments: [now.timeIntervalSince1970]
            )
        }
    }

    /// Atomically claims one due automatic job. Manual jobs start only from an
    /// explicit UI action; persistent failed automatic work observes backoff.
    public func claimNextAutomaticSummaryJob(
        now: Date = Date(),
        maximumAttempts: Int = 5
    ) async throws -> RecordingSummaryJob? {
        try await db.write { database in
            guard let row = try Row.fetchOne(
                database,
                sql: """
                    SELECT j.* FROM recording_summary_jobs j
                    JOIN recordings r ON r.id = j.recording_id
                    WHERE r.deleted_at IS NULL
                      AND r.summary_markdown IS NULL
                      AND j.reason IN ('automatic', 'legacy-backfill')
                      AND j.state IN ('pending', 'failed')
                      AND j.attempt_count < ?
                      AND j.next_eligible_at <= ?
                    ORDER BY
                      CASE j.reason WHEN 'automatic' THEN 0 ELSE 1 END,
                      j.requested_at, j.recording_id
                    LIMIT 1
                    """,
                arguments: [maximumAttempts, now.timeIntervalSince1970]
            ) else { return nil }
            let id: Int64 = row["recording_id"]
            try Self.markSummaryJobRunning(id: id, now: now, in: database)
            return try Self.fetchSummaryJob(id: id, in: database)
        }
    }

    /// Claims a specific in-memory request, or returns its already-running
    /// durable record when a background scheduler claimed it before enqueue.
    public func claimSummaryJob(
        recordingID: Int64,
        now: Date = Date()
    ) async throws -> RecordingSummaryJob? {
        try await db.write { database in
            guard let existing = try Self.fetchSummaryJob(id: recordingID, in: database) else {
                return nil
            }
            if existing.state != .running {
                try Self.markSummaryJobRunning(id: recordingID, now: now, in: database)
            }
            return try Self.fetchSummaryJob(id: recordingID, in: database)
        }
    }

    public func completeSummaryJob(recordingID: Int64) async throws {
        try await db.write { database in
            try database.execute(
                sql: "DELETE FROM recording_summary_jobs WHERE recording_id = ?",
                arguments: [recordingID]
            )
        }
    }

    public func cancelSummaryJob(recordingID: Int64) async throws {
        try await completeSummaryJob(recordingID: recordingID)
    }

    public func deferSummaryJob(
        recordingID: Int64,
        until: Date
    ) async throws {
        try await db.write { database in
            try database.execute(
                sql: """
                    UPDATE recording_summary_jobs
                    SET state = 'pending', started_at = NULL,
                        next_eligible_at = ?, last_error = NULL
                    WHERE recording_id = ?
                    """,
                arguments: [until.timeIntervalSince1970, recordingID]
            )
        }
    }

    /// Automatic failures retry later with bounded exponential backoff.
    /// Manual failures remain durable for diagnosis but do not run again until
    /// the user explicitly presses Retry.
    public func failSummaryJob(
        recordingID: Int64,
        message: String,
        now: Date = Date()
    ) async throws {
        try await db.write { database in
            guard let job = try Self.fetchSummaryJob(id: recordingID, in: database) else {
                return
            }
            let delay: TimeInterval
            switch job.reason {
            case .manual:
                delay = 365 * 24 * 60 * 60
            case .automatic, .legacyBackfill:
                let delays: [TimeInterval] = [15 * 60, 60 * 60, 6 * 60 * 60, 24 * 60 * 60]
                delay = delays[min(max(1, job.attemptCount) - 1, delays.count - 1)]
            }
            try database.execute(
                sql: """
                    UPDATE recording_summary_jobs
                    SET state = 'failed', started_at = NULL,
                        next_eligible_at = ?, last_error = ?
                    WHERE recording_id = ?
                    """,
                arguments: [now.addingTimeInterval(delay).timeIntervalSince1970,
                            String(message.prefix(1_024)), recordingID]
            )
        }
    }

    public func summaryJob(recordingID: Int64) async throws -> RecordingSummaryJob? {
        try await db.read { database in
            try Self.fetchSummaryJob(id: recordingID, in: database)
        }
    }

    nonisolated private static func markSummaryJobRunning(
        id: Int64,
        now: Date,
        in database: Database
    ) throws {
        try database.execute(
            sql: """
                UPDATE recording_summary_jobs
                SET state = 'running', started_at = ?,
                    attempt_count = MIN(attempt_count + 1, 8), last_error = NULL
                WHERE recording_id = ?
                """,
            arguments: [now.timeIntervalSince1970, id]
        )
    }

    nonisolated private static func fetchSummaryJob(
        id: Int64,
        in database: Database
    ) throws -> RecordingSummaryJob? {
        guard let row = try Row.fetchOne(
            database,
            sql: "SELECT * FROM recording_summary_jobs WHERE recording_id = ?",
            arguments: [id]
        ) else { return nil }
        guard let reason = RecordingSummaryJobReason(rawValue: row["reason"]),
              let state = RecordingSummaryJobState(rawValue: row["state"]) else {
            throw StoreError.invalidData("Invalid recording summary job state")
        }
        let requested: Double = row["requested_at"]
        let started: Double? = row["started_at"]
        let eligible: Double = row["next_eligible_at"]
        return RecordingSummaryJob(
            recordingID: row["recording_id"],
            modelID: row["model_id"],
            reason: reason,
            state: state,
            requestedAt: Date(timeIntervalSince1970: requested),
            startedAt: started.map(Date.init(timeIntervalSince1970:)),
            attemptCount: row["attempt_count"],
            nextEligibleAt: Date(timeIntervalSince1970: eligible),
            lastError: row["last_error"]
        )
    }
}
