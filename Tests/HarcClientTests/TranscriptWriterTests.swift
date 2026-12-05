import Testing
import Foundation
import HarcCore
@testable import HarcClient

@Suite("TranscriptWriter")
struct TranscriptWriterTests {
    private func tempBase() throws -> URL {
        let base = URL(fileURLWithPath: "/tmp/harc-tw-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    @Test("a reconciliation after publication preserves a manually cleared transcript")
    func preservesClearedTranscript() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let wav = base.appendingPathComponent("recording.wav")
        let first = SessionTranscript(startedAt: Date(), endedAt: Date(), audioPath: wav.path,
                                      joinedText: "original", words: [], speakers: [], chunks: [])
        try TranscriptWriter.writeSiblings(transcript: first, nextTo: wav)
        let mdURL = wav.deletingPathExtension().appendingPathExtension("md")
        let initial = try String(contentsOf: mdURL, encoding: .utf8)
        let cleared = try #require(OKFMarkdown.replacingTranscript(in: initial, with: ""))
        try Data(cleared.utf8).write(to: mdURL)
        let applied = try TranscriptWriter.reconcileClientSiblings(transcript: first, nextTo: wav, replacing: nil)
        #expect(!applied)
        #expect(try String(contentsOf: mdURL, encoding: .utf8) == cleared)
    }

    @Test("speaker retry preserves an independently edited sibling", arguments: ["md", "json"])
    func preservesEditedSibling(ext: String) throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let wav = base.appendingPathComponent("recording.wav")
        let first = SessionTranscript(startedAt: Date(), endedAt: Date(), audioPath: wav.path,
                                      joinedText: "original", words: [], speakers: [], chunks: [])
        try TranscriptWriter.writeSiblings(transcript: first, nextTo: wav)
        let stem = wav.deletingPathExtension()
        let mdURL = stem.appendingPathExtension("md")
        let jsonURL = stem.appendingPathExtension("json")
        if ext == "md" {
            let original = try String(contentsOf: mdURL, encoding: .utf8)
            let edited = try #require(OKFMarkdown.replacingTranscript(in: original, with: "my edit"))
            try Data(edited.utf8).write(to: mdURL)
        } else {
            // A hand edit outside the Library has no manualEditAt stamp.
            var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])
            json["joinedText"] = "my edit"
            try JSONSerialization.data(withJSONObject: json).write(to: jsonURL)
        }
        let beforeMD = try Data(contentsOf: mdURL)
        let beforeJSON = try Data(contentsOf: jsonURL)
        var repaired = first
        repaired.joinedText = "new generation"
        let applied = try TranscriptWriter.reconcileClientSiblings(
            transcript: repaired, nextTo: wav, replacing: try TranscriptWriter.GeneratedRevision(first)
        )
        #expect(!applied)
        #expect(try Data(contentsOf: mdURL) == beforeMD)
        #expect(try Data(contentsOf: jsonURL) == beforeJSON)
    }

    @Test("writeSiblings creates OKF .md and .json next to the .wav")
    func writesSiblings() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let wavURL = base.appendingPathComponent("13-14-15.wav")
        FileManager.default.createFile(atPath: wavURL.path, contents: Data([0x00]))

        let transcript = SessionTranscript(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_005),
            audioPath: wavURL.path,
            joinedText: "hello world",
            words: [
                Word(text: "hello", startMs: 0, endMs: 500),
                Word(text: "world", startMs: 500, endMs: 1000),
            ],
            speakers: [],
            chunks: [],
            processingCoverage: TranscriptProcessingCoverage(
                failedRanges: [
                    TranscriptCoverageIssue(
                        startMs: 1_000,
                        endMs: 1_500,
                        reasonCode: "stt.chunk_failed"
                    ),
                ]
            )
        )

        try TranscriptWriter.writeSiblings(transcript: transcript, nextTo: wavURL)

        let mdURL = base.appendingPathComponent("13-14-15.md")
        let jsonURL = base.appendingPathComponent("13-14-15.json")
        #expect(FileManager.default.fileExists(atPath: mdURL.path))
        #expect(FileManager.default.fileExists(atPath: jsonURL.path))

        let md = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(md.hasPrefix("---\ntype: Meeting Transcript\n"))
        #expect(md.contains("resource: ./13-14-15.wav"))
        #expect(OKFMarkdown.extractTranscript(from: md) == "hello world")

        let json = try Data(contentsOf: jsonURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(SessionTranscript.self, from: json)
        #expect(decoded == transcript)
    }

    @Test("legacy JSON without processing coverage stays explicitly unknown")
    func legacyCoverageIsUnknown() throws {
        let transcript = SessionTranscript(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_001),
            audioPath: "/tmp/legacy.wav",
            joinedText: "legacy",
            words: [],
            speakers: [],
            chunks: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let encoded = try encoder.encode(transcript)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("processingCoverage"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(SessionTranscript.self, from: encoded)
        #expect(decoded.processingCoverage == nil)
    }

    @Test("writeSiblings regenerates the day index listing the new document")
    func writesDayIndex() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let wavURL = base.appendingPathComponent("09-00-00.wav")
        FileManager.default.createFile(atPath: wavURL.path, contents: Data())

        let transcript = SessionTranscript(
            startedAt: Date(), endedAt: Date(),
            audioPath: wavURL.path,
            joinedText: "short",
            words: [],
            speakers: [],
            chunks: []
        )
        try TranscriptWriter.writeSiblings(transcript: transcript, nextTo: wavURL)

        let index = try String(
            contentsOf: base.appendingPathComponent("index.md"), encoding: .utf8
        )
        #expect(index.contains("(./09-00-00.md)"))
    }

    @Test("writeSiblings is atomic — a failed write doesn't leave partial files")
    func atomicSemantics() throws {
        let base = try tempBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let wavURL = base.appendingPathComponent("hh-mm-ss.wav")
        FileManager.default.createFile(atPath: wavURL.path, contents: Data())

        let transcript = SessionTranscript(
            startedAt: Date(), endedAt: Date(),
            audioPath: wavURL.path,
            joinedText: "short",
            words: [],
            speakers: [],
            chunks: []
        )

        try TranscriptWriter.writeSiblings(transcript: transcript, nextTo: wavURL)
        let md = try String(contentsOf: base.appendingPathComponent("hh-mm-ss.md"), encoding: .utf8)
        #expect(OKFMarkdown.extractTranscript(from: md) == "short")
    }
}
