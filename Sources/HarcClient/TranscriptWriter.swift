import Foundation
import HarcCore

public enum TranscriptWriter {
    /// Writes a `<wav-stem>.md` (OKF markdown: frontmatter + transcript) and
    /// `<wav-stem>.json` (full structured) alongside the given WAV URL, then
    /// regenerates the day directory's `index.md`. Uses atomic writes.
    ///
    /// The `.md` here carries no Summary section — summaries land minutes
    /// later via the background queue, and `RecordingStore` regenerates the
    /// projection from the DB row on every mutation.
    public static func writeSiblings(
        transcript: SessionTranscript, nextTo wavURL: URL, preservingExisting: Bool = false
    ) throws {
        let stem = wavURL.deletingPathExtension().lastPathComponent
        let parent = wavURL.deletingLastPathComponent()

        let mdURL = parent.appendingPathComponent("\(stem).md")
        let jsonURL = parent.appendingPathComponent("\(stem).json")

        let plain = TranscriptPlainTextRenderer.render(transcript)
        let startedAt = Self.startedAt(day: parent.lastPathComponent, stem: stem)
        let markdown = OKFMarkdown.render(OKFMarkdown.Fields(
            title: Self.defaultTitle(day: parent.lastPathComponent, stem: stem),
            startedAt: startedAt,
            wavFileName: wavURL.lastPathComponent,
            transcript: plain
        ))
        try publish(Data(markdown.utf8), at: mdURL, preservingExisting: preservingExisting)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let jsonData = try encoder.encode(transcript)
        try publish(jsonData, at: jsonURL, preservingExisting: preservingExisting)

        OKFMarkdown.regenerateDayIndex(in: parent)
    }

    /// The audio-only row can already be open in an editor. Publish a complete
    /// sibling exclusively so an edit racing finalization always survives.
    private static func publish(_ data: Data, at url: URL, preservingExisting: Bool) throws {
        guard preservingExisting else {
            try data.write(to: url, options: .atomic)
            return
        }
        if try existingRegularFile(at: url) { return }
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        try data.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if link(temporary.path, url.path) != 0 {
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard try existingRegularFile(at: url) else { throw POSIXError(.ENOENT) }
        }
    }

    private static func existingRegularFile(at url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
            return true
        }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }

    /// "Meeting · 2026-07-24 09:00" from the storage layout's
    /// `YYYY-MM-DD/HH-mm-ss` convention; falls back to the raw stem for
    /// paths outside the convention.
    static func defaultTitle(day: String, stem: String) -> String {
        let timeParts = stem.split(separator: "-")
        guard day.count == 10, timeParts.count == 3 else { return "Meeting · \(stem)" }
        return "Meeting · \(day) \(timeParts[0]):\(timeParts[1])"
    }

    static func startedAt(day: String, stem: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return f.date(from: "\(day) \(stem)")
    }
}
