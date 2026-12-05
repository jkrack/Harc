import Foundation
import CryptoKit
import HarcCore

public enum TranscriptWriter {
    /// Persisted with a successful speaker retry so an interrupted projection
    /// can still recognize the exact generation it is allowed to replace.
    public struct GeneratedRevision: Codable, Sendable {
        fileprivate let jsonSHA256: Data
        fileprivate let textSHA256: Data

        public init(_ transcript: SessionTranscript) throws {
            jsonSHA256 = Data(SHA256.hash(data: try encodedTranscript(transcript)))
            textSHA256 = Data(SHA256.hash(data: Data(TranscriptPlainTextRenderer.render(transcript).utf8)))
        }

        public func matches(text: String) -> Bool {
            Data(SHA256.hash(data: Data(text.utf8))) == textSHA256
        }
    }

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
        let markdown = initialMarkdown(plain, for: wavURL)
        try publish(Data(markdown.utf8), at: mdURL, preservingExisting: preservingExisting)

        let jsonData = try encodedTranscript(transcript)
        try publish(jsonData, at: jsonURL, preservingExisting: preservingExisting)

        OKFMarkdown.regenerateDayIndex(in: parent)
    }

    /// Return false when an editor owns either artifact. Compare both before
    /// updating either; already-updated bytes are valid on a partial retry.
    public static func reconcileClientSiblings(
        transcript: SessionTranscript, nextTo wavURL: URL, replacing previous: GeneratedRevision?,
        fillingAudioOnlyRow: Bool = false, missingMarkdown: (String) -> String? = { _ in nil }
    ) throws -> Bool {
        let stem = wavURL.deletingPathExtension()
        let mdURL = stem.appendingPathExtension("md")
        let jsonURL = stem.appendingPathExtension("json")
        let json = try encodedTranscript(transcript)
        let text = TranscriptPlainTextRenderer.render(transcript)
        return try OKFMarkdown.coordinateRecordingWrite(at: mdURL) {
            let oldJSON = try existingRegularFile(at: jsonURL) ? Data(contentsOf: jsonURL) : nil
            if let oldJSON, oldJSON != json,
               previous?.jsonSHA256 != Data(SHA256.hash(data: oldJSON)) { return false }

            let oldMarkdown = try existingRegularFile(at: mdURL) ? String(contentsOf: mdURL, encoding: .utf8) : nil
            let markdown: String
            if let oldMarkdown {
                guard let body = OKFMarkdown.extractTranscript(from: oldMarkdown) else { return false }
                if body == text {
                    markdown = oldMarkdown
                } else {
                    let notesBeforeFinalization = fillingAudioOnlyRow && previous == nil && body.isEmpty
                        && oldMarkdown.hasPrefix("---\ntype: \(OKFMarkdown.documentType)\n")
                        && oldMarkdown.components(separatedBy: "\n").contains("resource: ./\(wavURL.lastPathComponent)")
                    guard notesBeforeFinalization || previous?.matches(text: body) == true,
                          OKFMarkdown.replacingTranscript(in: oldMarkdown, with: body) == oldMarkdown,
                          let updated = OKFMarkdown.replacingTranscript(in: oldMarkdown, with: text) else { return false }
                    markdown = updated
                }
            } else {
                markdown = missingMarkdown(text) ?? initialMarkdown(text, for: wavURL)
            }
            if oldJSON != json, try !publish(json, at: jsonURL, preservingExisting: oldJSON == nil) {
                throw POSIXError(.EAGAIN)
            }
            if oldMarkdown != markdown {
                guard try publish(Data(markdown.utf8), at: mdURL, preservingExisting: oldMarkdown == nil) else {
                    throw POSIXError(.EAGAIN)
                }
                if oldMarkdown == nil { OKFMarkdown.regenerateDayIndex(in: mdURL.deletingLastPathComponent()) }
            }
            return true
        }
    }

    private static func encodedTranscript(_ transcript: SessionTranscript) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(transcript)
    }

    private static func initialMarkdown(_ text: String, for wavURL: URL) -> String {
        let stem = wavURL.deletingPathExtension().lastPathComponent
        let day = wavURL.deletingLastPathComponent().lastPathComponent
        return OKFMarkdown.render(.init(title: defaultTitle(day: day, stem: stem),
            startedAt: startedAt(day: day, stem: stem), wavFileName: wavURL.lastPathComponent, transcript: text))
    }

    /// The audio-only row can already be open in an editor. Publish a complete
    /// sibling exclusively so an edit racing finalization always survives.
    @discardableResult
    private static func publish(_ data: Data, at url: URL, preservingExisting: Bool) throws -> Bool {
        guard preservingExisting else {
            try data.write(to: url, options: .atomic)
            return true
        }
        if try existingRegularFile(at: url) { return false }
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        try data.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if link(temporary.path, url.path) != 0 {
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard try existingRegularFile(at: url) else { throw POSIXError(.ENOENT) }
            return false
        }
        return true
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
