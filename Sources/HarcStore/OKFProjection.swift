import Foundation
import HarcCore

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
        guard let url = writeDocument(recording: recording) else { return nil }
        OKFMarkdown.regenerateDayIndex(in: url.deletingLastPathComponent())
        return url
    }

    static func writeDocument(recording: Recording) -> URL? {
        do {
            return try OKFMarkdown.coordinateRecordingWrite(at: markdownURL(for: recording)) {
                try writeCoordinated(recording: recording)
            }
        } catch {
            FileHandle.standardError.write(Data("harc-store: OKF projection write failed: \(error.localizedDescription)\n".utf8))
            return nil
        }
    }

    private static func writeCoordinated(recording: Recording) throws -> URL {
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
