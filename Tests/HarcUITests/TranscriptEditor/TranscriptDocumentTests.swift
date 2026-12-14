import Testing
import Foundation
import HarcClient
import HarcCore
import HarcStore
@testable import HarcUI

@Suite("TranscriptDocument")
struct TranscriptDocumentTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("harc-doc-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJSON(_ transcript: SessionTranscript, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(transcript).write(to: url)
    }

    @Test("refresh generated overlap labels but preserve manual and external edits")
    func overlapRefreshProtectsEdits() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("overlap.wav")
        let txt = dir.appendingPathComponent("overlap.txt")
        let json = dir.appendingPathComponent("overlap.json")
        let overlap = [try SpeechOverlapRange(startMs: 0, endMs: 500)]
        var transcript = SessionTranscript(startedAt: Date(), endedAt: Date(), audioPath: wav.path,
            joinedText: "mixed speech", words: [.init(text: "mixed speech", startMs: 0, endMs: 500)],
            speakers: [.init(speaker: 0, startMs: 0, endMs: 500)], chunks: [])
        transcript.overlapRanges = overlap
        var rec = Recording(wavPath: wav.path, startedAt: Date())
        rec.txtPath = txt.path; rec.jsonPath = json.path; rec.speakerNames = [0: "Alice"]
        for (text, edited, shouldRefresh) in [
            ("mixed speech", false, true), ("Speaker 1: mixed speech", false, true),
            ("Alice: mixed speech", false, true), ("Alice: mixed speech", true, false),
            ("My corrected wording", false, false), ("Alice: My corrected wording", false, false)
        ] {
            transcript.manualEditAt = edited ? Date() : nil
            try writeJSON(transcript, to: json)
            try text.write(to: txt, atomically: true, encoding: .utf8)
            let document = TranscriptDocument.load(recording: rec)
            if shouldRefresh {
                #expect(document.initialText.contains("Overlapping voices: mixed speech"))
                #expect(!document.initialText.contains("Alice:"))
            } else {
                #expect(document.initialText == text)
            }
            #expect(document.overlapWarning != nil)
            #expect(document.overlapRanges == overlap)
            #expect(document.replacingInitialText("edited presentation").overlapRanges == overlap)
            #expect(try String(contentsOf: txt, encoding: .utf8) == text)
        }
    }

    @Test("retains the decoded sidecar when replacing presentation text")
    func retainsStructuredTranscript() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("retained.wav")
        let json = dir.appendingPathComponent("retained.json")
        let transcript = SessionTranscript(
            startedAt: Date(timeIntervalSince1970: 100),
            endedAt: Date(timeIntervalSince1970: 101), audioPath: wav.path,
            joinedText: "hello", words: [Word(text: "hello", startMs: 0, endMs: 500)],
            speakers: [], chunks: []
        )
        try writeJSON(transcript, to: json)
        let recording = Recording(wavPath: wav.path, jsonPath: json.path, startedAt: Date())
        let document = TranscriptDocument.load(recording: recording)
        #expect(document.structuredTranscript == transcript)
        let replaced = document.replacingInitialText("different presentation")
        #expect(replaced.initialText == "different presentation")
        #expect(replaced.structuredTranscript == transcript)
    }

    @Test("loads .txt + .json happy path")
    func happyPath() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("10-00-00.wav")
        let txtURL = dir.appendingPathComponent("10-00-00.txt")
        let jsonURL = dir.appendingPathComponent("10-00-00.json")
        try Data().write(to: wavURL)  // fake but present
        try "hello world".write(to: txtURL, atomically: true, encoding: .utf8)
        try writeJSON(SessionTranscript(
            startedAt: Date(), endedAt: Date(), audioPath: wavURL.path,
            joinedText: "hello world",
            words: [Word(text: "hello", startMs: 0, endMs: 500),
                    Word(text: "world", startMs: 500, endMs: 1000)],
            speakers: [],
            chunks: []
        ), to: jsonURL)

        let rec = Recording(
            wavPath: wavURL.path,
            txtPath: txtURL.path,
            jsonPath: jsonURL.path,
            startedAt: Date()
        )
        let doc = TranscriptDocument.load(recording: rec)
        #expect(doc.initialText == "hello world")
        #expect(doc.words.count == 2)
        #expect(doc.audioAvailable)
        #expect(doc.jsonAvailable)
        #expect(doc.wordIndex.entries.count == 2)
    }

    @Test("missing .txt falls back to joinedText from .json")
    func missingTxtFallsBackToJSON() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("a.wav")
        let jsonURL = dir.appendingPathComponent("a.json")
        try Data().write(to: wavURL)
        try writeJSON(SessionTranscript(
            startedAt: Date(), endedAt: Date(), audioPath: wavURL.path,
            joinedText: "from the json",
            words: [], speakers: [], chunks: []
        ), to: jsonURL)

        let rec = Recording(
            wavPath: wavURL.path,
            jsonPath: jsonURL.path,
            startedAt: Date()
        )
        let doc = TranscriptDocument.load(recording: rec)
        #expect(doc.initialText == "from the json")
    }

    @Test("flat legacy Client text recovers speaker turns from structured JSON")
    func flatLegacyTextRecoversSpeakerTurns() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("client.wav")
        let mdURL = dir.appendingPathComponent("client.md")
        let jsonURL = dir.appendingPathComponent("client.json")
        try Data().write(to: wavURL)
        try OKFMarkdown.render(OKFMarkdown.Fields(
            title: "Client capture",
            transcript: "hello there"
        )).write(to: mdURL, atomically: true, encoding: .utf8)
        try writeJSON(SessionTranscript(
            startedAt: Date(), endedAt: Date(), audioPath: wavURL.path,
            joinedText: "hello there",
            words: [
                Word(text: "hello", startMs: 0, endMs: 500),
                Word(text: "there", startMs: 500, endMs: 1_000),
            ],
            speakers: [
                SpeakerSegment(speaker: 0, startMs: 0, endMs: 500),
                SpeakerSegment(speaker: 1, startMs: 500, endMs: 1_000),
            ],
            chunks: []
        ), to: jsonURL)

        let rec = Recording(
            wavPath: wavURL.path,
            txtPath: mdURL.path,
            jsonPath: jsonURL.path,
            startedAt: Date(),
            transcriptText: "hello there"
        )
        let doc = TranscriptDocument.load(recording: rec)
        #expect(doc.initialText == "Speaker 1: hello\n\nSpeaker 2: there")
    }

    @Test("missing audio → audioAvailable false, wavURL nil")
    func missingAudio() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rec = Recording(
            wavPath: dir.appendingPathComponent("missing.wav").path,
            startedAt: Date(),
            transcriptText: "text only"
        )
        let doc = TranscriptDocument.load(recording: rec)
        #expect(!doc.audioAvailable)
        #expect(doc.wavURL == nil)
        #expect(doc.initialText == "text only")
    }

    @Test("save round-trip: write .txt, stamp manualEditAt on JSON")
    func saveRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("s.wav")
        let txtURL = dir.appendingPathComponent("s.txt")
        let jsonURL = dir.appendingPathComponent("s.json")
        try Data().write(to: wavURL)
        try "original".write(to: txtURL, atomically: true, encoding: .utf8)
        try writeJSON(SessionTranscript(
            startedAt: Date(), endedAt: Date(), audioPath: wavURL.path,
            joinedText: "original", words: [], speakers: [], chunks: []
        ), to: jsonURL)

        let rec = Recording(
            wavPath: wavURL.path,
            txtPath: txtURL.path,
            jsonPath: jsonURL.path,
            startedAt: Date()
        )
        let doc = TranscriptDocument.load(recording: rec)
        _ = try doc.save(editedText: "edited")

        let reread = try String(contentsOf: txtURL, encoding: .utf8)
        #expect(reread == "edited")

        // manualEditAt stamped
        let jsonData = try Data(contentsOf: jsonURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let transcript = try decoder.decode(SessionTranscript.self, from: jsonData)
        #expect(transcript.manualEditAt != nil)
    }

    @Test("Saving user edits never mutates a content-addressed transcript")
    func immutableEvidenceIsPreserved() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("session.wav")
        let derived = dir.appendingPathComponent(".harc-derived")
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        let json = derived.appendingPathComponent("host-transcript-fixture.json")
        try writeJSON(SessionTranscript(
            startedAt: Date(), endedAt: Date(), audioPath: wav.path,
            joinedText: "original", words: [], speakers: [], chunks: []
        ), to: json)
        let original = try Data(contentsOf: json)
        let recording = Recording(wavPath: wav.path, jsonPath: json.path, startedAt: Date())
        _ = try TranscriptDocument.load(recording: recording).save(editedText: "new")
        #expect(try Data(contentsOf: json) == original)
        #expect(TranscriptDocument.load(recording: recording).initialText == "new")
    }

    @Test("save succeeds even when JSON is missing (no stamp, no throw)")
    func saveWithoutJSON() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("s.wav")
        let txtURL = dir.appendingPathComponent("s.txt")
        try Data().write(to: wavURL)
        try "x".write(to: txtURL, atomically: true, encoding: .utf8)

        let rec = Recording(
            wavPath: wavURL.path,
            txtPath: txtURL.path,
            startedAt: Date()
        )
        let doc = TranscriptDocument.load(recording: rec)
        _ = try doc.save(editedText: "y")
        #expect(try String(contentsOf: txtURL, encoding: .utf8) == "y")
    }
}
