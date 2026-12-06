import Foundation
import HarcCore
import GRDB

/// Regenerates a recording's canonical `.md` artifact from its database row.
/// The DB is authoritative; the file is a projection rewritten wholesale
/// after every mutation (summary landing, speaker rename, transcript edit,
/// title/tag changes). Best-effort by design — file-system failure must
/// never fail the DB write, so callers use `write(recording:)` fire-and-forget.
public enum OKFProjection {

    /// Derived `.md` path for a recording (next to its WAV).
    public static func markdownURL(for recording: Recording) -> URL {
        URL(fileURLWithPath: recording.wavPath)
            .deletingPathExtension()
            .appendingPathExtension("md")
    }

    @discardableResult
    public static func write(recording: Recording) -> URL? {
        do {
            let url = try OKFMarkdown.coordinateRecordingWrite(at: markdownURL(for: recording)) {
                try writeCoordinated(recording: recording)
            }
            OKFMarkdown.regenerateDayIndex(in: url.deletingLastPathComponent())
            return url
        } catch {
            FileHandle.standardError.write(Data("harc-store: OKF projection write failed: \(error.localizedDescription)\n".utf8))
            return nil
        }
    }

    @discardableResult
    fileprivate static func writeCoordinated(recording: Recording) throws -> URL {
        let mdURL = markdownURL(for: recording)

        // Transcript body: the DB mirror is the source of truth; if it's
        // missing (legacy row), preserve whatever the file already carries.
        let existing = try? String(contentsOf: mdURL, encoding: .utf8)
        let transcript = recording.transcriptText
            ?? existing.flatMap { OKFMarkdown.extractTranscript(from: $0) }
            ?? ""
        try Data(markdown(for: recording, transcript: transcript).utf8).write(to: mdURL, options: .atomic)
        return mdURL
    }

    public static func markdown(for recording: Recording, transcript: String) -> String {
        let speakerTags = recording.speakerNames
            .sorted { $0.key < $1.key }
            .map(\.value)
        var tags = recording.tags
        for name in speakerTags where !tags.contains(name) { tags.append(name) }

        let title = recording.title
            ?? recording.suggestedTitle
            ?? defaultTitle(startedAt: recording.startedAt)

        return OKFMarkdown.render(OKFMarkdown.Fields(
            title: title,
            startedAt: recording.startedAt,
            wavFileName: URL(fileURLWithPath: recording.wavPath).lastPathComponent,
            tags: tags,
            summaryMarkdown: recording.summaryMarkdown,
            actionItemsMarkdown: recording.actionItemsMarkdown,
            notesMarkdown: recording.notesMarkdown,
            transcript: transcript
        ))

    }

    private static func defaultTitle(startedAt: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return "Meeting · \(f.string(from: startedAt))"
    }
}

extension RecordingStore {
    private static let projectionQueue = OperationQueue()

    /// Wait off the Store actor and outside SQLite. All Store paths that both
    /// coordinate a recording document and access the DB take the document first.
    private func withProjectionAccess<T: Sendable>(
        for recording: Recording,
        _ body: @escaping @Sendable (StoreDatabaseAccess) throws -> T
    ) async throws -> T {
        let url = OKFProjection.markdownURL(for: recording)
        let access = db
        return try await withCheckedThrowingContinuation { continuation in
            let intent = NSFileAccessIntent.writingIntent(with: url, options: [])
            NSFileCoordinator().coordinate(with: [intent], queue: Self.projectionQueue) { error in
                if let error {
                    continuation.resume(throwing: StoreError.writeFailed(error.localizedDescription))
                    return
                }
                guard intent.url.standardizedFileURL == url.standardizedFileURL else {
                    continuation.resume(throwing: StoreError.canonicalRecordingPathConflict)
                    return
                }
                continuation.resume(with: Result { try body(access) })
            }
        }
    }

    private static func currentProjectionRow(_ original: Recording, in db: Database) throws -> Recording {
        guard let id = original.id, let current = try Recording.fetchOne(db, key: id) else {
            throw StoreError.notFound
        }
        guard current.wavPath == original.wavPath else { throw StoreError.canonicalRecordingPathConflict }
        return current
    }

    func projectCurrentDocument(id: Int64) async {
        do {
            guard let original = try await fetch(id: id) else { return }
            let url = try await withProjectionAccess(for: original) { access in
                let current = try access.readSynchronously { try Self.currentProjectionRow(original, in: $0) }
                return try OKFProjection.writeCoordinated(recording: current)
            }
            OKFMarkdown.regenerateDayIndex(in: url.deletingLastPathComponent())
        } catch {
            FileHandle.standardError.write(Data("harc-store: OKF projection failed: \(error.localizedDescription)\n".utf8))
        }
    }

    /// Host/edge publication requires the Markdown write to succeed in the
    /// same transaction as readiness. Acquire the file before that transaction.
    @discardableResult
    func publishProjectedChange(
        for original: Recording, _ update: @escaping @Sendable (Database, Recording) throws -> Bool
    ) async throws -> Bool {
        let published = try await withProjectionAccess(for: original) { access in
            try access.writeSynchronously { database in
                let current = try Self.currentProjectionRow(original, in: database)
                guard try update(database, current) else { return false }
                let updated = try Self.currentProjectionRow(current, in: database)
                do {
                    try OKFProjection.writeCoordinated(recording: updated)
                } catch {
                    throw StoreError.writeFailed(error.localizedDescription)
                }
                return true
            }
        }
        if published {
            OKFMarkdown.regenerateDayIndex(in: OKFProjection.markdownURL(for: original).deletingLastPathComponent())
        }
        return published
    }
}
