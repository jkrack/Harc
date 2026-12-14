import Foundation
import HarcClient
import HarcCore
import HarcStore

/// Immutable snapshot of a recording's text + metadata for the editor.
/// Loading is tolerant of partial data: text may come from .txt or fall back
/// to SessionTranscript.joinedText; missing .wav is indicated via flag.
public struct TranscriptDocument: Sendable {
    public let recordingID: Int64?
    public let initialText: String
    public let words: [Word]
    public let speakers: [SpeakerSegment]
    public let wavURL: URL?
    public let txtURL: URL
    public let jsonURL: URL?
    public let wordIndex: WordIndex
    public let audioAvailable: Bool
    public let jsonAvailable: Bool
    /// The exact decoded sidecar used to load this snapshot. Retain it so
    /// presentation code can build turns without reading/decoding it again.
    public var structuredTranscript: SessionTranscript? = nil
    public var overlapRanges: [SpeechOverlapRange]? = nil
    public var overlapWarning: String? {
        overlapRanges?.isEmpty == false
            ? "Overlapping voices detected. Speaker attribution may be incomplete." : nil
    }

    public init(
        recordingID: Int64?,
        initialText: String,
        words: [Word],
        speakers: [SpeakerSegment],
        wavURL: URL?,
        txtURL: URL,
        jsonURL: URL?,
        audioAvailable: Bool,
        jsonAvailable: Bool
    ) {
        self.recordingID = recordingID
        self.initialText = initialText
        self.words = words
        self.speakers = speakers
        self.wavURL = wavURL
        self.txtURL = txtURL
        self.jsonURL = jsonURL
        self.audioAvailable = audioAvailable
        self.jsonAvailable = jsonAvailable
        self.wordIndex = WordIndex(words: words, text: initialText)
    }

    public static func load(recording: Recording) -> TranscriptDocument {
        let fm = FileManager.default
        let wavURL = URL(fileURLWithPath: recording.wavPath)
        let audioAvailable = fm.fileExists(atPath: wavURL.path)

        // Canonical text artifact is the OKF `.md` next to the WAV; a `.txt`
        // txtPath is a pre-OKF legacy row and is still honored for reads.
        let mdURL = wavURL.deletingPathExtension().appendingPathExtension("md")
        let txtURL: URL
        if fm.fileExists(atPath: mdURL.path) {
            txtURL = mdURL
        } else if let path = recording.txtPath {
            txtURL = URL(fileURLWithPath: path)
        } else {
            txtURL = mdURL
        }

        let jsonURL = recording.jsonPath.map { URL(fileURLWithPath: $0) }
        let jsonAvailable = jsonURL.map { fm.fileExists(atPath: $0.path) } ?? false

        var words: [Word] = []
        var speakers: [SpeakerSegment] = []
        var jsonJoinedText: String?
        var structuredTranscript: SessionTranscript?

        if let jsonURL, jsonAvailable,
           let data = try? Data(contentsOf: jsonURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            if let transcript = try? decoder.decode(SessionTranscript.self, from: data) {
                structuredTranscript = transcript
                words = transcript.words
                speakers = transcript.speakers
                jsonJoinedText = transcript.joinedText
            }
        }

        let artifactText: String
        if let data = try? Data(contentsOf: txtURL),
           let s = String(data: data, encoding: .utf8) {
            // OKF documents carry frontmatter + summary; the editor operates
            // on the transcript section only.
            artifactText = OKFMarkdown.extractTranscript(from: s) ?? s
        } else if let joined = jsonJoinedText {
            artifactText = joined
        } else if let stored = recording.transcriptText {
            artifactText = stored
        } else {
            artifactText = ""
        }

        // Only regenerate text that exactly matches a known generated form.
        // A missing edit stamp alone cannot prove that externally edited text
        // is safe to replace. Legacy generated labels may predate overlap data.
        let text: String
        if let transcript = structuredTranscript, transcript.manualEditAt == nil,
           Self.matchesGeneratedText(artifactText, transcript: transcript, recording: recording) {
            text = TranscriptPlainTextRenderer.render(transcript) {
                recording.speakerNames[$0] ?? "Speaker \($0 + 1)"
            }
        } else {
            text = artifactText
        }

        var document = TranscriptDocument(
            recordingID: recording.id,
            initialText: text,
            words: words,
            speakers: speakers,
            wavURL: audioAvailable ? wavURL : nil,
            txtURL: txtURL,
            jsonURL: jsonURL,
            audioAvailable: audioAvailable,
            jsonAvailable: jsonAvailable
        )
        document.structuredTranscript = structuredTranscript
        document.overlapRanges = structuredTranscript?.overlapRanges
        return document
    }

    private static func matchesGeneratedText(
        _ text: String, transcript: SessionTranscript, recording: Recording
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Legacy recognition is an exact match against any of these forms.
        // Avoid building whole renderings that cannot change the decision.
        if transcript.joinedText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            return true
        }
        var legacy = transcript
        legacy.overlapRanges = nil
        let defaultRendering = TranscriptPlainTextRenderer.render(legacy)
        if defaultRendering.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            return true
        }
        guard !recording.speakerNames.isEmpty else { return false }
        return TranscriptPlainTextRenderer.render(legacy) {
            recording.speakerNames[$0] ?? "Speaker \($0 + 1)"
        }.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
    }

    /// Return the same document metadata with a different presentation text
    /// and a word index rebuilt for that text. Speaker identity changes the
    /// visible turn headers, so offsets must be refreshed at the same time.
    public func replacingInitialText(_ text: String) -> TranscriptDocument {
        var document = TranscriptDocument(
            recordingID: recordingID,
            initialText: text,
            words: words,
            speakers: speakers,
            wavURL: wavURL,
            txtURL: txtURL,
            jsonURL: jsonURL,
            audioAvailable: audioAvailable,
            jsonAvailable: jsonAvailable
        )
        document.structuredTranscript = structuredTranscript
        document.overlapRanges = overlapRanges
        return document
    }

    /// Replace each file atomically. An expected mutable sidecar must
    /// receive its manual edit stamp before a save may report success.
    /// Missing legacy and immutable published sidecars require no stamp.
    ///
    /// When the target is an OKF `.md`, only the transcript section is
    /// replaced — frontmatter and summary on disk are preserved. (The store
    /// also reprojects the whole file from the DB after
    /// `updateTranscriptText`, so this is belt-and-braces for the window
    /// between file write and DB commit.)
    public func save(editedText: String) throws -> URL {
        try OKFMarkdown.coordinateRecordingWrite(at: txtURL) {
            try saveCoordinated(editedText: editedText)
        }
    }

    private func saveCoordinated(editedText: String) throws -> URL {
        // Validate before writing Markdown. A corrupt legacy sidecar must
        // remain byte-for-byte recoverable and must not imply success.
        let stamp = try preparedManualEditStamp()
        let payload: String
        if txtURL.pathExtension.lowercased() == "md" {
            if let existing = try? String(contentsOf: txtURL, encoding: .utf8),
               let replaced = OKFMarkdown.replacingTranscript(in: existing, with: editedText) {
                payload = replaced
            } else {
                payload = OKFMarkdown.render(OKFMarkdown.Fields(
                    title: txtURL.deletingPathExtension().lastPathComponent,
                    transcript: editedText
                ))
            }
        } else {
            payload = editedText
        }
        let data = Data(payload.utf8)
        let tmp = txtURL.appendingPathExtension(UUID().uuidString + ".tmp")
        try data.write(to: tmp, options: .atomic)
        do {
            if FileManager.default.fileExists(atPath: txtURL.path) {
                _ = try FileManager.default.replaceItemAt(txtURL, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: txtURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }

        if let stamp { try stamp.data.write(to: stamp.url, options: .atomic) }
        return txtURL
    }

    private func preparedManualEditStamp() throws -> (url: URL, data: Data)? {
        // Host and standalone publications can point at immutable,
        // content-addressed speaker evidence. Edits belong in Markdown and
        // the Library only for those artifacts.
        guard jsonAvailable else { return nil }
        guard let jsonURL else { throw CocoaError(.fileNoSuchFile) }
        guard jsonURL.deletingLastPathComponent().lastPathComponent != ".harc-derived" else { return nil }
        let data = try Data(contentsOf: jsonURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var transcript = try decoder.decode(SessionTranscript.self, from: data)
        transcript.manualEditAt = Date()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (jsonURL, try encoder.encode(transcript))
    }
}

extension TranscriptDocument {
    /// Speaker turns in flat text: line starts that look like "Name: ".
    /// Computed at load; jumping moves the highlight (and the scroll) to the
    /// start of the neighboring turn relative to the current highlight.
    static func speakerTurnOffsets(in text: String) -> [Int] {
        let ns = text as NSString
        var offsets: [Int] = []
        var lineStart = 0
        while lineStart < ns.length {
            var lineEnd = 0
            var contentsEnd = 0
            ns.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd,
                            for: NSRange(location: lineStart, length: 0))
            let line = ns.substring(with: NSRange(location: lineStart, length: contentsEnd - lineStart))
            if let colon = line.firstIndex(of: ":"),
               line.distance(from: line.startIndex, to: colon) <= 40,
               !line[..<colon].trimmingCharacters(in: .whitespaces).isEmpty {
                offsets.append(lineStart)
            }
            lineStart = lineEnd
        }
        return offsets
    }
}
