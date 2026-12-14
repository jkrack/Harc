import Testing
import Foundation
@preconcurrency import AVFoundation
import HarcCore
@testable import HarcClient

/// Fake client that returns canned results based on call count.
/// Defined at file scope so both test suites can use it.
actor FakeClient: TranscribingClient {
    var calls: [(path: String, diarize: Bool, vad: Bool)] = []
    var results: [TranscribeResult]
    init(results: [TranscribeResult]) { self.results = results }
    func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
        calls.append((audioPath, diarize, vad))
        if results.isEmpty {
            return TranscribeResult(text: "", words: [], speakers: [], processingMs: 0)
        }
        return results.removeFirst()
    }
}

@Suite("ChunkedTranscriber")
struct ChunkedTranscriberTests {

    private func tempWAVPath() -> URL {
        URL(fileURLWithPath: "/tmp/harc-ct-\(UUID().uuidString.prefix(8)).wav")
    }

    private func writeSineWAV(to url: URL, seconds: Double) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * 16000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) {
            ch[i] = sinf(Float(2.0 * .pi * 440.0 * Double(i) / 16000.0))
        }
        try file.write(from: buf)
    }

    private actor HeldFirstChunk: TranscribingClient {
        var held: CheckedContinuation<Void, Never>?
        var calls = 0
        var wasCancelled = false

        func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
            calls += 1
            if calls == 1 {
                #expect(try AVAudioFile(forReading: URL(fileURLWithPath: audioPath)).length == 32_000)
                await withCheckedContinuation { held = $0 }
                wasCancelled = Task.isCancelled
            }
            return TranscribeResult(text: "first", words: [], speakers: [], processingMs: 1)
        }
        func release() {
            held?.resume()
            held = nil
        }
    }

    @Test("Stop completes before a held preview, retains its WAV and rejects its late text")
    func stopDoesNotWaitForPreview() async throws {
        actor HeldPreview: TranscribingClient {
            var held: CheckedContinuation<Void, Never>?
            var paths: [String] = []
            var retired = false
            var completed = false

            func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
                paths.append(audioPath)
                if paths.count == 1 {
                    await withCheckedContinuation { held = $0 }
                    retired = Task.isCancelled
                    return TranscribeResult(text: "obsolete", words: [], speakers: [], processingMs: 1)
                }
                return TranscribeResult(text: "final", words: [], speakers: [], processingMs: 1)
            }

            func markCompleted() { completed = true }

            func release() {
                held?.resume()
                held = nil
            }
        }
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 4)
        let client = HeldPreview()
        let transcriber = ChunkedTranscriber(
            client: client, vadEnabled: false, livePreviewIntervalSeconds: 0.01, livePreviewWindowSeconds: 1.5
        )
        await transcriber.start(audioURL: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while await client.held == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await client.held != nil)
        let previewPath = try #require(await client.paths.first)
        #expect(try AVAudioFile(forReading: URL(fileURLWithPath: previewPath)).length == 24_000)
        let stop = Task {
            let result = try await transcriber.finalize(startedAt: Date(), endedAt: Date())
            await client.markCompleted()
            return result
        }
        let limit = ContinuousClock.now + .seconds(3)
        while await !client.completed, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await client.completed)
        #expect(await client.paths.count == 2)
        #expect(FileManager.default.fileExists(atPath: previewPath))
        await client.release()
        let result = try await stop.value
        #expect(result.transcript.joinedText == "final")
        let cleanupLimit = ContinuousClock.now + .seconds(3)
        while FileManager.default.fileExists(atPath: previewPath), ContinuousClock.now < cleanupLimit {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await client.retired)
        #expect(!FileManager.default.fileExists(atPath: previewPath))
        var updates: [String] = []
        for await update in await transcriber.updates { updates.append(update.joinedTextSoFar) }
        #expect(updates == ["final"])
    }

    @Test("sparse energetic audio retries only if the VAD gate could have been applied")
    func vadApplicationGatesRetry() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 4)
        let cases: [(String, Bool?, [Bool])] = [
            ("apple-speech-transcriber", nil, [true]),
            ("apple-speech-transcriber", false, [true]),
            ("legacy", false, [true]),
            ("legacy", true, [true, false]),
            ("legacy", nil, [true, false])
        ]
        for (engine, applied, expected) in cases {
            let first = TranscribeResult(text: "test", words: [], speakers: [], processingMs: 1,
                                         sttModelID: engine, vadApplied: applied)
            let decoded = try JSONDecoder().decode(TranscribeResult.self, from: JSONEncoder().encode(first))
            #expect(decoded.vadApplied == applied)
            let client = FakeClient(results: [decoded])
            let transcriber = ChunkedTranscriber(client: client, livePreviewIntervalSeconds: 0)
            await transcriber.start(audioURL: url)
            let result = try await transcriber.finalize(startedAt: Date(), endedAt: Date())
            #expect(await client.calls.map(\.vad) == expected)
            #expect(result.transcript.joinedText == "test")
        }
    }

    @Test("a slow display receives the latest snapshot while all committed chunks survive")
    func newestDisplaySnapshot() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 2.5)
        let client = FakeClient(results: ["a", "b", "c"].map {
            TranscribeResult(text: $0, words: [], speakers: [], processingMs: 1)
        })
        let transcriber = ChunkedTranscriber(client: client, vadEnabled: false, chunkDurationSeconds: 1,
                                             livePreviewIntervalSeconds: 0, chunkOverlapSeconds: 0)
        await transcriber.start(audioURL: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while await client.calls.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let final = try await transcriber.finalize(startedAt: Date(), endedAt: Date())
        #expect(final.transcript.chunks.map(\.text) == ["a", "b", "c"])
        var snapshots: [String] = []
        for await update in await transcriber.updates { snapshots.append(update.joinedTextSoFar) }
        #expect(snapshots == ["a b c"])
    }

    @Test("a held first decoder leaves bounded catch-up slices and an exact final remainder")
    func boundedCatchUp() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 9.25)
        let original = try Data(contentsOf: url)
        let client = HeldFirstChunk()
        let transcriber = ChunkedTranscriber(
            client: client, vadEnabled: false, chunkDurationSeconds: 2,
            livePreviewIntervalSeconds: 0, chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while await client.held == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await transcriber.stopPolling()
        try #require(await client.held != nil)
        await client.release()
        let result = try await transcriber.finalize(startedAt: Date(), endedAt: Date())
        #expect(await !client.wasCancelled)
        #expect(result.transcript.chunks.map(\.startMs) == [0, 2_000, 4_000, 6_000, 8_000])
        #expect(result.transcript.chunks.map(\.endMs) == [2_000, 4_000, 6_000, 8_000, 9_250])
        #expect(result.transcript.processingCoverage == .complete)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test("an unreadable final extent cannot turn two of four seconds into complete coverage")
    func inaccessibleTailFailsFinalization() async throws {
        let url = tempWAVPath()
        let parked = tempWAVPath()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: parked)
        }
        try writeSineWAV(to: url, seconds: 4)
        let original = try Data(contentsOf: url)
        let client = HeldFirstChunk()
        let transcriber = ChunkedTranscriber(
            client: client, vadEnabled: false, chunkDurationSeconds: 2,
            livePreviewIntervalSeconds: 0, chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while await client.held == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await transcriber.stopPolling()
        try #require(await client.held != nil)
        try FileManager.default.moveItem(at: url, to: parked)
        await client.release()
        let start = Date()
        // The wall clock deliberately disagrees with the recording length.
        do {
            let result = try await transcriber.finalize(startedAt: start, endedAt: start.addingTimeInterval(9))
            Issue.record("Unknown final extent returned chunk ends \(result.transcript.chunks.map(\.endMs)), coverage \(String(describing: result.transcript.processingCoverage))")
        } catch ClientError.chunkerFailed {
            // Audio-first recovery may retry from the intact master.
        }
        try FileManager.default.moveItem(at: parked, to: url)
        #expect(try Data(contentsOf: url) == original)
        #expect(await client.calls == 1)
    }

    @Test("temporary slice errors retry the same cursor or publish visible frame-derived gaps",
          arguments: [false, true])
    func temporaryTailWriteFailure(recover: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.wav")
        try writeSineWAV(to: url, seconds: 4)
        let original = try Data(contentsOf: url)
        let client = HeldFirstChunk()
        let transcriber = ChunkedTranscriber(
            client: client, vadEnabled: false, chunkDurationSeconds: 2,
            livePreviewIntervalSeconds: 0, chunkOverlapSeconds: 0
        )
        await transcriber.setFinalSliceDirectory { attempt in
            recover && attempt > 0 ? root : root.appendingPathComponent("does-not-exist")
        }
        await transcriber.start(audioURL: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while await client.held == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await transcriber.stopPolling()
        try #require(await client.held != nil)
        await client.release()
        let start = Date()
        let result = try await transcriber.finalize(startedAt: start, endedAt: start.addingTimeInterval(9))
        #expect(await !client.wasCancelled)
        #expect(result.transcript.chunks.map(\.endMs) == [2_000, 4_000])
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["fixture.wav"])
        if recover {
            #expect(await client.calls == 2)
            #expect(result.transcript.processingCoverage == .complete)
            #expect(await transcriber.failedRanges.isEmpty)
        } else {
            #expect(await client.calls == 1)
            let marker = UntranscribedAudioMarker.text(startMs: 2_000, endMs: 4_000)
            #expect(result.transcript.joinedText == "first " + marker)
            #expect(result.transcript.processingCoverage?.failedRanges == [
                .init(startMs: 2_000, endMs: 4_000, reasonCode: "stt.slice_failed")
            ])
            try TranscriptWriter.writeSiblings(transcript: result.transcript, nextTo: url)
            let markdown = try String(contentsOf: root.appendingPathComponent("fixture.md"), encoding: .utf8)
            #expect(OKFMarkdown.extractTranscript(from: markdown) == "first " + marker)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let json = try decoder.decode(SessionTranscript.self, from: Data(contentsOf: root.appendingPathComponent("fixture.json")))
            #expect(json.processingCoverage == result.transcript.processingCoverage)
        }
    }

    @Test("short final PCM cannot be mistaken for a complete recording")
    func shortFinalMaster() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 4)
        let bytes = try Data(contentsOf: url)
        try bytes.dropLast(32_000).write(to: url)
        let client = FakeClient(results: [])
        let transcriber = ChunkedTranscriber(client: client, livePreviewIntervalSeconds: 0)
        await transcriber.start(audioURL: url)
        await #expect(throws: ClientError.self) {
            try await transcriber.finalize(startedAt: Date(), endedAt: Date())
        }
        #expect(await client.calls.isEmpty)
        // A fresh attempt can read the fully restored original master.
        try bytes.write(to: url)
        let retry = ChunkedTranscriber(client: client, vadEnabled: false, livePreviewIntervalSeconds: 0)
        await retry.start(audioURL: url)
        let result = try await retry.finalize(startedAt: Date(), endedAt: Date())
        #expect(result.transcript.processingCoverage == .complete)
        #expect(result.transcript.chunks.map(\.endMs) == [4_000])
    }

    @Test("finalize assembles chunk results with rebased word timings")
    func assemblesMultipleChunks() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 2.5)

        let fake = FakeClient(results: [
            TranscribeResult(
                text: "hello",
                words: [Word(text: "hello", startMs: 0, endMs: 500)],
                speakers: [SpeakerSegment(speaker: 0, startMs: 0, endMs: 1000)],
                processingMs: 10
            ),
            TranscribeResult(
                text: "world",
                words: [Word(text: "world", startMs: 0, endMs: 400)],
                speakers: [SpeakerSegment(speaker: 0, startMs: 0, endMs: 1000)],
                processingMs: 12
            ),
            TranscribeResult(
                text: "tail",
                words: [Word(text: "tail", startMs: 0, endMs: 200)],
                speakers: [],
                processingMs: 5
            ),
        ])

        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.05,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        // Give the pump time to consume 2 full chunks.
        try await Task.sleep(nanoseconds: 500_000_000)

        let start = Date().addingTimeInterval(-3)
        let end = Date()
        let result = try await transcriber.finalize(startedAt: start, endedAt: end)
        let transcript = result.transcript

        #expect(transcript.chunks.count == 3, "expected 2 full + 1 tail chunk, got \(transcript.chunks.count)")
        #expect(transcript.joinedText == "hello world tail")
        // Second chunk's "world" word was at chunk-local 0ms; should rebase to 1000ms.
        let worldWord = transcript.words.first { $0.text == "world" }
        #expect(worldWord?.startMs == 1000, "expected world rebased to 1000ms, got \(worldWord?.startMs ?? -1)")
        // Tail chunk's "tail" word was at chunk-local 0ms; should rebase to 2000ms.
        let tailWord = transcript.words.first { $0.text == "tail" }
        #expect(tailWord?.startMs == 2000)
    }

    @Test("vadEnabled:false forwards vad=false to client per chunk")
    func vadEnabledForwardsToClient() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.2)

        let fake = FakeClient(results: [
            TranscribeResult(text: "one", words: [], speakers: [], processingMs: 1),
            TranscribeResult(text: "two", words: [], speakers: [], processingMs: 1),
        ])

        let transcriber = ChunkedTranscriber(
            client: fake,
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.05,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 400_000_000)

        _ = try await transcriber.finalize(startedAt: Date(), endedAt: Date())
        #expect(await fake.calls.first?.vad == false)
    }

    @Test("applies vocabulary to chunk text and joinedText")
    func vocabularyIsApplied() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.2)

        let fake = FakeClient(results: [
            TranscribeResult(
                text: "Arakeet is up",
                words: [Word(text: "Arakeet", startMs: 0, endMs: 500)],
                speakers: [],
                processingMs: 1
            ),
            TranscribeResult(
                text: "arakeet again",
                words: [Word(text: "arakeet", startMs: 0, endMs: 400)],
                speakers: [],
                processingMs: 1
            ),
        ])

        let vocab = Vocabulary(entries: [VocabularyEntry(from: "Arakeet", to: "Parakeet")])
        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.05,
            vocabulary: vocab,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 400_000_000)

        let finalized = try await transcriber.finalize(startedAt: Date(), endedAt: Date())
        let final = finalized.transcript
        // Both chunks rewritten with case preservation; joinedText reflects per-chunk passes.
        let chunkTexts = final.chunks.map(\.text)
        #expect(chunkTexts.contains("Parakeet is up"))
        #expect(chunkTexts.contains("parakeet again"))
        #expect(!final.joinedText.contains("Arakeet"))
    }
}

/// Fake client that throws `model_not_loaded` for the first N calls, then
/// succeeds — simulates a daemon still downloading the model on first run.
actor ModelWarmupClient: TranscribingClient {
    private var failuresRemaining: Int
    private(set) var calls: [String] = []
    private let successText: String

    init(failuresBeforeSuccess: Int, successText: String = "recovered") {
        self.failuresRemaining = failuresBeforeSuccess
        self.successText = successText
    }

    func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
        calls.append(audioPath)
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw ClientError.transcribeFailed(
                code: "model_not_loaded",
                message: "Model not loaded — call loadModels() first"
            )
        }
        return TranscribeResult(text: successText, words: [], speakers: [], processingMs: 1)
    }
}

@Suite("ChunkedTranscriber — model-not-loaded retry")
struct ChunkedTranscriberRetryTests {
    private func tempWAVPath() -> URL {
        URL(fileURLWithPath: "/tmp/harc-ct-\(UUID().uuidString.prefix(8)).wav")
    }

    private func writeSineWAV(to url: URL, seconds: Double) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * 16000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) {
            ch[i] = sinf(Float(2.0 * .pi * 440.0 * Double(i) / 16000.0))
        }
        try file.write(from: buf)
    }

    @Test("chunk that fails with model_not_loaded is retried and recovered — no transcript hole")
    func modelNotLoadedChunkRecovers() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.2)

        // First two attempts fail (model downloading), third succeeds.
        let fake = ModelWarmupClient(failuresBeforeSuccess: 2)
        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.02,
            chunkRetryDelaySeconds: 0.02,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 300_000_000)

        let result = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-2), endedAt: Date()
        )
        #expect(result.transcript.joinedText.contains("recovered"),
                "retried chunk should land in the transcript, got: \(result.transcript.joinedText)")
        #expect(await fake.calls.count >= 3)
    }

    @Test("every chunk failure is retried, and an exhausted chunk becomes a visible hole")
    func genericErrorsAreRetriedThenMarked() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.2)

        actor AlwaysFailingClient: TranscribingClient {
            private(set) var calls = 0
            func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
                calls += 1
                throw ClientError.transcribeFailed(code: "audio_load_failed", message: "corrupt")
            }
        }
        let fake = AlwaysFailingClient()
        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.02,
            chunkRetryDelaySeconds: 0.06,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 400_000_000)

        let result = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-2), endedAt: Date()
        )
        // Retried beyond the first attempt — the old policy deleted the
        // chunk WAV on first failure, which is how a field recording lost
        // seven and a half minutes with one stderr line as the only witness.
        #expect(await fake.calls > 2)
        // The hole is part of the record now: a range, and a marker in the
        // transcript naming the repair path.
        let failed = await transcriber.failedRanges
        #expect(!failed.isEmpty)
        #expect(result.transcript.joinedText.contains("could not be transcribed"))
        #expect(result.transcript.joinedText.contains("Re-transcribe"))
        #expect(
            result.transcript.processingCoverage?.failedRanges
                == failed.map {
                    TranscriptCoverageIssue(
                        startMs: $0.startMs,
                        endMs: $0.endMs,
                        reasonCode: "stt.chunk_failed"
                    )
                }
        )
    }

    @Test("an energetic chunk that comes back empty under VAD is retried without VAD")
    func vadEmptyFallsBackToUnvadded() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        // Full-scale sine: unambiguous audible energy.
        try writeSineWAV(to: url, seconds: 1.2)

        actor QuietRoomClient: TranscribingClient {
            private(set) var calls: [(vad: Bool, path: String)] = []
            func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
                calls.append((vad, audioPath))
                if vad {
                    // VAD classified the far-field speaker as silence.
                    return TranscribeResult(text: "", words: [], speakers: [], processingMs: 1)
                }
                return TranscribeResult(
                    text: "neal from across the room",
                    words: [Word(text: "neal", startMs: 0, endMs: 300)],
                    speakers: [], processingMs: 1
                )
            }
        }
        let fake = QuietRoomClient()
        let transcriber = ChunkedTranscriber(
            client: fake,
            vadEnabled: true,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.02,
            chunkRetryDelaySeconds: 0.02,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 300_000_000)

        let result = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-2), endedAt: Date()
        )
        #expect(result.transcript.joinedText.contains("neal from across the room"))
        let calls = await fake.calls
        #expect(calls.contains { $0.vad == false }, "expected a no-VAD retry for the energetic empty chunk")
        #expect(await transcriber.failedRanges.isEmpty)
        #expect(result.transcript.processingCoverage == .complete)
    }

    @Test("a shredded-but-nonempty VAD result is also retried, and the longer text wins")
    func sparseVadResultFallsBack() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.2)

        actor ShreddingClient: TranscribingClient {
            private(set) var calls: [(vad: Bool, path: String)] = []
            func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
                calls.append((vad, audioPath))
                if vad {
                    // The field-recording failure mode: VAD keeps a fragment
                    // and reports success. 96% of the minute is gone.
                    return TranscribeResult(text: "to", words: [], speakers: [], processingMs: 1)
                }
                return TranscribeResult(
                    text: "the full minute of what neal actually said about the renewal plan",
                    words: [], speakers: [], processingMs: 1
                )
            }
        }
        let fake = ShreddingClient()
        let transcriber = ChunkedTranscriber(
            client: fake,
            vadEnabled: true,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.02,
            chunkRetryDelaySeconds: 0.02,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 300_000_000)

        let result = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-2), endedAt: Date()
        )
        #expect(result.transcript.joinedText.contains("what neal actually said"))
        #expect(!result.transcript.joinedText.contains("to\n"))
        #expect(await fake.calls.contains { $0.vad == false })
    }

    @Test("a genuinely silent chunk is not retried without VAD")
    func silentChunkStaysCheap() {
        // Below the −50 dBFS floor: hasAudibleEnergy must be false so the
        // fallback never fires on true silence.
        let url = URL(fileURLWithPath: "/tmp/harc-ct-silence-\(UUID().uuidString.prefix(6)).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try! AVAudioFile(forWriting: url, settings: settings)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16000)!
        buf.frameLength = 16000
        for i in 0..<16000 { buf.floatChannelData![0][i] = Float.random(in: -0.0005...0.0005) }
        try! file.write(from: buf)

        #expect(!ChunkedTranscriber.hasAudibleEnergy(url))
    }

    @Test("late-retried chunks assemble in spoken order, not completion order")
    func retriedChunksStaySorted() {
        let assembler = TranscriptAssembler()
        // Chunk at 1000ms completes first (its transcribe succeeded
        // immediately); chunk at 0ms lands later after a model-wait retry.
        assembler.add(ChunkResult(
            startMs: 1000, endMs: 2000, text: "world",
            words: [Word(text: "world", startMs: 0, endMs: 300)],
            speakers: [], processingMs: 1
        ))
        assembler.add(ChunkResult(
            startMs: 0, endMs: 1000, text: "hello",
            words: [Word(text: "hello", startMs: 0, endMs: 300)],
            speakers: [], processingMs: 1
        ))
        #expect(assembler.currentJoinedText == "hello world")
        let final = assembler.finalize(startedAt: Date(), endedAt: Date(), audioPath: "/tmp/x.wav")
        #expect(final.joinedText == "hello world")
        #expect(final.words.map(\.text) == ["hello", "world"])
    }
}

actor FakeDiarizingClient: DiarizingClient {
    var calls: [String] = []
    var result: DiarizeResult = DiarizeResult(segments: [], speakers: [], processingMs: 0)
    var shouldThrow: Error?

    init(result: DiarizeResult = DiarizeResult(segments: [], speakers: [], processingMs: 0)) {
        self.result = result
    }

    func setOverlapRanges(_ ranges: [SpeechOverlapRange]) { result.overlapRanges = ranges }

    func diarize(audioPath: String) async throws -> DiarizeResult {
        calls.append(audioPath)
        if let err = shouldThrow { throw err }
        return result
    }

    func setShouldThrow(_ err: Error?) { self.shouldThrow = err }
}

@Suite("ChunkedTranscriber — diarize")
struct ChunkedTranscriberDiarizeTests {
    private func tempWAVPath() -> URL {
        URL(fileURLWithPath: "/tmp/harc-ct-\(UUID().uuidString.prefix(8)).wav")
    }

    private func writeSineWAV(to url: URL, seconds: Double) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * 16000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) {
            ch[i] = sinf(Float(2.0 * .pi * 440.0 * Double(i) / 16000.0))
        }
        try file.write(from: buf)
    }

    @Test("finalize calls diarize once on the full WAV and uses its segments")
    func finalizeRunsFullWAVDiarize() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 2.0)

        let fake = FakeClient(results: [
            TranscribeResult(text: "hi", words: [Word(text: "hi", startMs: 0, endMs: 200)],
                             speakers: [], processingMs: 1),
            TranscribeResult(text: "bye", words: [Word(text: "bye", startMs: 0, endMs: 200)],
                             speakers: [], processingMs: 1),
        ])
        let fakeDi = FakeDiarizingClient(result: DiarizeResult(
            segments: [
                SpeakerSegment(speaker: 0, startMs: 0, endMs: 1000),
                SpeakerSegment(speaker: 1, startMs: 1000, endMs: 2000),
            ],
            speakers: [
                SpeakerEmbeddingRow(
                    speakerIndex: 0,
                    vector: [Float](repeating: 0.0625, count: 256),
                    totalMs: 1000,
                    segmentCount: 1
                ),
                SpeakerEmbeddingRow(
                    speakerIndex: 1,
                    vector: [Float](repeating: 0.0625, count: 256),
                    totalMs: 1000,
                    segmentCount: 1
                ),
            ],
            processingMs: 50
        ))

        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            diarizer: fakeDi,
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.05,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        let overlaps = [try SpeechOverlapRange(startMs: 500, endMs: 750)]
        await fakeDi.setOverlapRanges(overlaps)
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 400_000_000)

        let result = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-3),
            endedAt: Date()
        )

        #expect(await fakeDi.calls == [url.path])
        #expect(result.transcript.speakers.count == 2)
        #expect(result.speakerEmbeddings.count == 2)
        #expect(result.diarizationError == nil)
        #expect(result.transcript.overlapRanges == overlaps)
        let saved = try JSONEncoder().encode(result.transcript)
        #expect(try JSONDecoder().decode(SessionTranscript.self, from: saved).overlapRanges == overlaps)
    }

    @Test("finalize tolerates diarize errors — transcript still returned")
    func finalizeToleratesDiarizeError() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.5)

        let fake = FakeClient(results: [
            TranscribeResult(text: "hi", words: [Word(text: "hi", startMs: 0, endMs: 200)],
                             speakers: [], processingMs: 1),
        ])
        let fakeDi = FakeDiarizingClient()
        await fakeDi.setShouldThrow(NSError(
            domain: "test", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "diarize blew up"]
        ))

        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            diarizer: fakeDi,
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.05,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 400_000_000)

        let result = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-3),
            endedAt: Date()
        )

        #expect(result.transcript.joinedText.contains("hi"))
        #expect(result.transcript.speakers.isEmpty)
        #expect(result.speakerEmbeddings.isEmpty)
        #expect(result.diarizationError == "diarize blew up")
    }

    @Test("per-chunk transcribe always sends diarize=false")
    func perChunkSendsDiarizeFalse() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSineWAV(to: url, seconds: 1.5)

        let fake = FakeClient(results: [
            TranscribeResult(text: "hi", words: [], speakers: [], processingMs: 1),
        ])
        let transcriber = ChunkedTranscriber(
            client: fake,
            // Canned-result fakes: VAD fallback must not consume extra
            // queued results — these tests are not about VAD.
            vadEnabled: false,
            chunkDurationSeconds: 1.0,
            pollIntervalSeconds: 0.05,
            // Previews off: canned fakes must see only chunk-pump calls.
            livePreviewIntervalSeconds: 0,
            // Overlap off: these tests assert exact nominal chunk cadence.
            chunkOverlapSeconds: 0
        )
        await transcriber.start(audioURL: url)
        try await Task.sleep(nanoseconds: 400_000_000)
        _ = try await transcriber.finalize(
            startedAt: Date().addingTimeInterval(-3), endedAt: Date()
        )

        #expect(await fake.calls.allSatisfy { $0.diarize == false })
    }
}

@Suite("ChunkedTranscriber live preview")
struct ChunkedTranscriberLivePreviewTests {

    private func tempWAVPath() -> URL {
        URL(fileURLWithPath: "/tmp/harc-ctlp-\(UUID().uuidString.prefix(8)).wav")
    }

    // MARK: - composeLivePreview (pure)

    @Test("the preview is appended after committed text")
    func appendsWholePreview() {
        let composed = ChunkedTranscriber.composeLivePreview(
            committedText: "hello world",
            previewText: "and then some"
        )
        #expect(composed == "hello world and then some")
    }

    @Test("an empty preview emits nothing")
    func emptyPreviewIsNil() {
        let composed = ChunkedTranscriber.composeLivePreview(
            committedText: "hello world",
            previewText: "   "
        )
        #expect(composed == nil)
    }

    @Test("with nothing committed the preview stands alone")
    func firstPreviewStandsAlone() {
        let composed = ChunkedTranscriber.composeLivePreview(
            committedText: "",
            previewText: "first words"
        )
        #expect(composed == "first words")
    }

    // MARK: - Integration

    @Test("preview updates reach the stream while no chunk has completed")
    func previewUpdatesFlow() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(2.5 * 16000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) {
            buf.floatChannelData![0][i] = sinf(Float(2.0 * .pi * 440.0 * Double(i) / 16000.0))
        }
        try file.write(from: buf)

        let canned = TranscribeResult(
            text: "live preview",
            words: [
                Word(text: "live", startMs: 0, endMs: 300),
                Word(text: "preview", startMs: 300, endMs: 700),
            ],
            speakers: [],
            processingMs: 5
        )
        let fake = FakeClient(results: Array(repeating: canned, count: 50))
        // 60 s chunks over a 2.5 s file: the chunk pump never completes a
        // chunk while recording, so any transcribe call before finalize is
        // a preview pass.
        let transcriber = ChunkedTranscriber(
            client: fake,
            vadEnabled: false,
            chunkDurationSeconds: 60.0,
            pollIntervalSeconds: 0.05,
            livePreviewIntervalSeconds: 0.1
        )
        await transcriber.start(audioURL: url)
        // The update itself is the synchronization point. Keep a generous
        // monotonic backstop so a preview regression fails instead of hanging
        // the entire test process when the stream stays open without values.
        let update = await withTaskGroup(of: TranscriptUpdate?.self) { group in
            group.addTask {
                for await update in await transcriber.updates { return update }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(180))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let callsBeforeStop = await fake.calls.count
        // RecordingSession closes the growing writer before finalization.
        file.close()
        _ = try await transcriber.finalize(startedAt: Date(), endedAt: Date())

        #expect(callsBeforeStop >= 1, "expected at least one preview pass while recording")
        #expect(await fake.calls.prefix(callsBeforeStop).allSatisfy { $0.vad == false })
        #expect(update?.joinedTextSoFar == "live preview")
    }
}
