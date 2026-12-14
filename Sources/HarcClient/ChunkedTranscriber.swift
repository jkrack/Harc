import Foundation
import os
import AVFoundation
import HarcCore

/// Protocol boundary for testing — any client that can transcribe a WAV path.
public protocol TranscribingClient: Sendable {
    func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult
    func transcribePreview(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult
}

public extension TranscribingClient {
    func transcribePreview(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
        try await transcribe(audioPath: audioPath, diarize: diarize, vad: vad)
    }
}

/// Protocol boundary for testing — any client that can run a full-WAV
/// diarization pass at end-of-recording.
public protocol DiarizingClient: Sendable {
    func diarize(audioPath: String) async throws -> DiarizeResult
}

extension HarcSTTClient: TranscribingClient {}
extension HarcSTTClient: DiarizingClient {}

/// Result bundle returned from `finalize`. The caller persists the embeddings
/// alongside the recording row in a single transactional ingest.
public struct ChunkedTranscriberFinalize: Sendable {
    public let transcript: SessionTranscript
    /// Per-speaker WeSpeaker centroid rows from the post-stop diarize pass.
    /// Empty when diarization failed or returned nothing.
    public let speakerEmbeddings: [SpeakerEmbeddingRow]
    /// Set when the diarize pass failed; the transcript's text + words are
    /// still complete. UI layers surface a retry affordance from this.
    public let diarizationError: String?

    public init(
        transcript: SessionTranscript,
        speakerEmbeddings: [SpeakerEmbeddingRow],
        diarizationError: String?
    ) {
        self.transcript = transcript
        self.speakerEmbeddings = speakerEmbeddings
        self.diarizationError = diarizationError
    }
}

/// Drives a WAVChunker, dispatches each chunk to a TranscribingClient,
/// assembles a session transcript. After tail flush, calls `diarize` once
/// on the full WAV via the DiarizingClient and uses its segments as the
/// authoritative speaker labels for the recording.
/// A stretch of the recording that produced no transcript after all
/// retries. The audio still exists in the master WAV.
public struct FailedChunkRange: Sendable, Equatable {
    public let startMs: Int
    public let endMs: Int
    public let reason: String
    let reasonCode: String

    init(startMs: Int, endMs: Int, reason: String, reasonCode: String = "stt.chunk_failed") {
        self.startMs = startMs
        self.endMs = endMs
        self.reason = reason
        self.reasonCode = reasonCode
    }

    /// The marker inserted into the transcript where the audio should be —
    /// a hole the user can see beats a silence the user discovers in a
    /// meeting's minutes three weeks later.
    var markerText: String {
        UntranscribedAudioMarker.text(startMs: startMs, endMs: endMs)
    }
}

public actor ChunkedTranscriber {
    public struct FinalizationPreferences: Codable, Equatable, Sendable {
        public let diarize: Bool
        public let vad: Bool
        public let vocabulary: Vocabulary
    }

    public nonisolated var finalizationPreferences: FinalizationPreferences {
        FinalizationPreferences(diarize: diarizer != nil, vad: vadEnabled, vocabulary: vocabulary)
    }

    private let client: any TranscribingClient
    private let diarizer: (any DiarizingClient)?
    private let vadEnabled: Bool
    private let chunkDurationSeconds: Double
    private let pollIntervalSeconds: Double
    private let vocabulary: Vocabulary
    private let chunkRetryDelaySeconds: Double
    private let livePreviewIntervalSeconds: Double
    private let livePreviewWindowSeconds: Double
    /// Audio shared between adjacent chunks so boundary words arrive whole
    /// in both; the assembler stitches the duplicate away. See issue #102.
    private let chunkOverlapSeconds: Double

    private let assembler = TranscriptAssembler()
    private var chunker: WAVChunker?
    private var audioURL: URL?
    private var pumpTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var pollDelay: Task<Void, Never>?
    private var finalizing = false
    private var lastComposedPreview: String?
    private var stopped = false

    /// Chunks whose transcription failed and are awaiting another attempt.
    ///
    /// Every failure is retried, not just `model_not_loaded`. The original
    /// policy retried only the model-loading case and *deleted the chunk WAV*
    /// for anything else — a daemon timeout or socket hiccup silently erased
    /// minutes of a meeting from the transcript, with one line on stderr as
    /// the only witness. A field recording produced a transcript with a
    /// seven-and-a-half-minute hole this way.
    private struct PendingChunkRetry {
        let chunk: WAVChunker.Chunk
        var attempts: Int
        var maxAttempts: Int
        var retryDelay: Double
        var nextAttemptAt: Date
        var lastError: String
    }
    private var retryQueue: [PendingChunkRetry] = []

    /// Time ranges whose audio never produced a transcript, after all
    /// retries. Recorded so the hole is visible in the transcript itself and
    /// repairable via the archive re-transcribe — the durable master WAV
    /// still has the audio; only this pass lost it.
    public private(set) var failedRanges: [FailedChunkRange] = []
    /// 40 × 15s default delay ≈ 10 minutes of cover — enough for the
    /// ~460 MB first-run model download on a slow connection.
    static let maxChunkRetries = 40
    /// Transient failures (timeouts, socket errors) either recover fast or
    /// not at all — four tries at a shorter delay.
    static let maxTransientRetries = 4
    /// Below this, a VAD-gated chunk is suspect. Engaged speech runs
    /// 700–900 chars/min; even a sparse meeting minute clears 150. The
    /// field recording's VAD-shredded chunks all sat under 105.
    static let suspiciouslySparseCharsPerMinute: Double = 120
    /// Bounded patience at finalize: keep retrying `model_not_loaded`
    /// chunks for up to this long after stop before giving up. Reliability
    /// over stop-latency, per the project north star.
    static let finalizeRetryBudgetSeconds: Double = 180

    public let updates: AsyncStream<TranscriptUpdate>
    private let updatesContinuation: AsyncStream<TranscriptUpdate>.Continuation

    public init(
        client: any TranscribingClient,
        diarizer: (any DiarizingClient)? = nil,
        vadEnabled: Bool = true,
        chunkDurationSeconds: Double = 60.0,
        pollIntervalSeconds: Double = 2.0,
        vocabulary: Vocabulary = .empty,
        chunkRetryDelaySeconds: Double = 15.0,
        livePreviewIntervalSeconds: Double = 5.0,
        livePreviewWindowSeconds: Double = 30.0,
        chunkOverlapSeconds: Double = 2.0
    ) {
        self.client = client
        self.diarizer = diarizer
        self.vadEnabled = vadEnabled
        self.chunkDurationSeconds = chunkDurationSeconds
        self.pollIntervalSeconds = pollIntervalSeconds
        self.vocabulary = vocabulary
        self.chunkRetryDelaySeconds = chunkRetryDelaySeconds
        self.livePreviewIntervalSeconds = livePreviewIntervalSeconds
        self.livePreviewWindowSeconds = livePreviewWindowSeconds
        self.chunkOverlapSeconds = chunkOverlapSeconds
        let (stream, cont) = AsyncStream<TranscriptUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.updates = stream
        self.updatesContinuation = cont
    }

    public func start(audioURL: URL) {
        // The assembler, update stream and stopped flag belong to one recording.
        guard self.audioURL == nil, !stopped else { return }
        self.audioURL = audioURL
        self.chunker = WAVChunker(
            audioURL: audioURL,
            chunkDurationSeconds: chunkDurationSeconds,
            overlapSeconds: chunkOverlapSeconds
        )
        self.pumpTask = Task.detached { [self] in await self.pump() }
        if livePreviewIntervalSeconds > 0, livePreviewWindowSeconds >= 1 {
            startPreviews(audioURL: audioURL)
        }
    }

    public func stopPolling() {
        stopped = true
        // Interrupt only the poll delay. A decoder already holding a real
        // chunk must finish or transfer ownership to the retry queue.
        pollDelay?.cancel()
        previewTask?.cancel()
        previewTask = nil
    }

    public func useFinalizedAudio(at url: URL) {
        audioURL = url
        chunker?.useFinalizedAudio(at: url)
    }

    // The injected directory allows tests to exercise actual temporary
    // write failures without changing permissions on the shared temp root.
    private var finalSliceDirectory: @Sendable (Int) -> URL = { _ in FileManager.default.temporaryDirectory }

    func setFinalSliceDirectory(_ directory: @escaping @Sendable (Int) -> URL) {
        finalSliceDirectory = directory
    }

    /// Retry file work at the same cursor. Unlike decoder failures, these
    /// failures have no owned temporary WAV in the speech retry queue.
    private func retrySliceIO<T>(_ operation: (Int) throws -> T) async throws -> T {
        for attempt in 0..<2 {
            do { return try operation(attempt) }
            catch { try await Task.sleep(for: .milliseconds(50 << attempt)) }
        }
        return try operation(2)
    }

    private func finishSlices() async throws {
        guard let chunker else { throw ClientError.chunkerFailed("Missing recording source") }
        let source: WAVChunker.FinalSource
        do {
            source = try await retrySliceIO { _ in try chunker.openFinalSource() }
        } catch {
            // An inaccessible or invalid final header is not evidence of
            // elapsed audio. Leave the master to audio-first recovery.
            throw ClientError.chunkerFailed("Cannot verify the saved recording length")
        }
        defer { try? source.file.close() }
        var cursor = source.firstFrame
        while cursor < source.endFrame {
            let start = cursor
            let slice: (chunk: WAVChunker.Chunk, nextFrame: Int64)
            do {
                try Task.checkCancellation()
                slice = try await retrySliceIO { attempt in
                    try chunker.finalSlice(source, from: start, outputDirectory: finalSliceDirectory(attempt))
                }
            } catch {
                // A storage failure or cancellation leaves the entire unprocessed
                // remainder visible, including the last fractional millisecond.
                failedRanges.append(.init(
                    startMs: Int(start / 16), endMs: Int((source.endFrame + 15) / 16),
                    reason: "Could not prepare a slice from the saved recording", reasonCode: "stt.slice_failed"
                ))
                return
            }
            // processChunk owns every speech failure, including its retries.
            try? await processChunk(slice.chunk)
            cursor = slice.nextFrame
        }
    }

    /// Stops polling, processes any remaining tail chunk, runs the full-WAV
    /// diarize pass, and returns the assembled transcript + embeddings.
    public func finalize(startedAt: Date, endedAt: Date) async throws -> ChunkedTranscriberFinalize {
        guard !finalizing else { throw ClientError.chunkerFailed("Already finalizing") }
        let trace = OSSignposter(subsystem: "com.harc.Harc", category: "Recording")
        let interval = trace.beginInterval("Finalize transcript", id: trace.makeSignpostID())
        defer { trace.endInterval("Finalize transcript", interval) }
        finalizing = true
        stopPolling()
        _ = await pumpTask?.value
        pumpTask = nil

        do {
            try await finishSlices()
        } catch {
            // We cannot publish a transcript at all. Release only owned
            // scratch files and unblock update consumers on this exit too.
            for retry in retryQueue { try? FileManager.default.removeItem(at: retry.chunk.audioURL) }
            retryQueue.removeAll()
            updatesContinuation.finish()
            throw error
        }

        // Drain chunks still waiting on the model (first-run download):
        // keep retrying within a bounded budget so the transcript comes
        // back complete. Reliability over stop-latency — the retries only
        // spin while the daemon reports model_not_loaded.
        let drainDeadline = Date().addingTimeInterval(Self.finalizeRetryBudgetSeconds)
        while !Task.isCancelled, !retryQueue.isEmpty, Date() < drainDeadline {
            let wait = max(0, retryQueue.map(\.nextAttemptAt).min()!.timeIntervalSinceNow)
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(min(wait, 5) * 1_000_000_000))
            }
            await processDueRetries()
        }
        for abandoned in retryQueue {
            FileHandle.standardError.write(Data(
                "harc-client: giving up on chunk \(abandoned.chunk.startMs)ms after retry budget\n".utf8
            ))
            failedRanges.append(FailedChunkRange(
                startMs: abandoned.chunk.startMs,
                endMs: abandoned.chunk.coverageEndMs,
                reason: abandoned.lastError
            ))
            try? FileManager.default.removeItem(at: abandoned.chunk.audioURL)
        }
        retryQueue = []

        // Holes become part of the transcript, in spoken order, where the
        // missing audio belongs — visible in the pane, the .md, and every
        // export, each naming the repair path.
        for range in failedRanges {
            assembler.add(ChunkResult(
                startMs: range.startMs,
                endMs: range.endMs,
                text: range.markerText,
                words: [],
                speakers: [],
                processingMs: 0
            ))
        }

        updatesContinuation.finish()

        var assembled = assembler.finalize(
            startedAt: startedAt,
            endedAt: endedAt,
            audioPath: audioURL?.path ?? ""
        )
        assembled.processingCoverage = TranscriptProcessingCoverage(
            failedRanges: failedRanges.map {
                TranscriptCoverageIssue(
                    startMs: $0.startMs,
                    endMs: $0.endMs,
                    reasonCode: $0.reasonCode
                )
            }
        )

        // Full-WAV diarization pass. On failure, return text + words and
        // surface the error string so UI layers can offer a retry.
        var speakerEmbeddings: [SpeakerEmbeddingRow] = []
        var diarizationError: String?
        if let diarizer, let url = audioURL {
            do {
                trace.emitEvent("Begin speaker analysis")
                let result = try await diarizer.diarize(audioPath: url.path)
                trace.emitEvent("Speaker analysis returned")
                assembled.speakers = result.segments
                assembled.overlapRanges = result.overlapRanges
                speakerEmbeddings = result.speakers
            } catch {
                diarizationError = error.localizedDescription
                FileHandle.standardError.write(Data(
                    "harc-client: post-stop diarize failed: \(error.localizedDescription)\n".utf8
                ))
            }
        }

        if diarizationError == nil, !assembled.speakers.isEmpty {
            let recovery = await SpeechCoverageRecovery.recover(assembled, client: client)
            assembled = recovery.transcript
            failedRanges.append(contentsOf: recovery.failedRanges)
        }
        assembled.joinedText = VocabularyReplacer.apply(assembled.joinedText, using: vocabulary)

        return ChunkedTranscriberFinalize(
            transcript: assembled,
            speakerEmbeddings: speakerEmbeddings,
            diarizationError: diarizationError
        )
    }

    /// One replaceable preview at a time. It owns its reader and scratch
    /// file independently of the consuming cursor. A slow or cancellation-
    /// ignoring client can retain only this one preview, never the recording
    /// owner, and cannot delay finalization or publish after Stop.
    private func startPreviews(audioURL: URL) {
        let reader = WAVChunker(audioURL: audioURL)
        let interval = Duration.seconds(livePreviewIntervalSeconds)
        let windowSeconds = livePreviewWindowSeconds
        previewTask = Task.detached(priority: .utility) { [weak self, client] in
            var lastPreviewEnd = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let boundary = await self?.previewBoundary else { return }
                guard let window = try? await reader.previewWindow(
                    fromMs: boundary, maxSeconds: windowSeconds, newerThanMs: lastPreviewEnd
                ) else { continue }
                defer { try? FileManager.default.removeItem(at: window.audioURL) }
                guard !Task.isCancelled, await self?.previewBoundary == boundary else { continue }
                guard let result = try? await client.transcribePreview(
                    audioPath: window.audioURL.path, diarize: false, vad: false
                ) else { continue }
                lastPreviewEnd = window.endMs
                await self?.publishPreview(result.text, at: boundary)
            }
        }
    }

    private var previewBoundary: Int? {
        stopped ? nil : assembler.currentEndMs
    }

    private func publishPreview(_ text: String, at boundary: Int) {
        guard !Task.isCancelled, previewBoundary == boundary,
              let composed = Self.composeLivePreview(
                  committedText: assembler.currentJoinedText, previewText: text
              ), composed != lastComposedPreview else { return }
        lastComposedPreview = composed
        updatesContinuation.yield(TranscriptUpdate(
            chunkIndex: assembler.currentWordCount + text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").count,
            joinedTextSoFar: composed
        ))
    }

    /// Appends a preview transcription — which by construction covers only
    /// audio past the committed boundary — onto the committed transcript.
    /// Returns nil when the preview says nothing: emit no update this tick.
    static func composeLivePreview(committedText: String, previewText: String) -> String? {
        let preview = previewText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preview.isEmpty else { return nil }
        return committedText.isEmpty ? preview : committedText + " " + preview
    }

    private func pump() async {
        guard let chunker else { return }
        while !Task.isCancelled, !stopped {
            await processDueRetries()
            guard !stopped else { return }
            do {
                if let chunk = try await chunker.nextChunk() {
                    try await processChunk(chunk)
                } else {
                    await waitForNextPoll()
                }
            } catch {
                FileHandle.standardError.write(Data(
                    "harc-client: chunk transcription failed: \(error.localizedDescription)\n".utf8
                ))
                await waitForNextPoll()
            }
        }
    }

    private func waitForNextPoll() async {
        guard !stopped else { return }
        let delay = Task { [pollIntervalSeconds] in
            do { try await Task.sleep(for: .seconds(pollIntervalSeconds)) } catch { return }
        }
        pollDelay = delay
        await delay.value
        pollDelay = nil
    }

    /// Re-attempt queued `model_not_loaded` chunks whose backoff elapsed.
    private func processDueRetries() async {
        guard !retryQueue.isEmpty else { return }
        let now = Date()
        var stillPending: [PendingChunkRetry] = []
        let due = retryQueue
        retryQueue = []
        for entry in due {
            guard entry.nextAttemptAt <= now else {
                stillPending.append(entry)
                continue
            }
            do {
                try await processChunk(entry.chunk, retryAttempt: entry.attempts)
            } catch {
                // processChunk re-enqueued it (model still loading) or gave
                // up and cleaned up; either way nothing more to do here.
            }
        }
        retryQueue.append(contentsOf: stillPending)
    }

    /// Cheap RMS gate for the VAD fallback: read the 16 kHz mono Int16
    /// chunk and ask whether anything in it rises above a quiet-room floor.
    /// −50 dBFS is far below any audible speaker — even one across a big
    /// room — but above electrical noise, so true silence never triggers
    /// the second pass.
    static func hasAudibleEnergy(_ url: URL, thresholdDBFS: Double = -50) -> Bool {
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(min(file.length, Int64(16_000 * 120)))
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              (try? file.read(into: buffer)) != nil,
              let data = buffer.floatChannelData else { return false }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return false }
        var sum: Double = 0
        for i in 0..<n {
            let v = Double(data[0][i])
            sum += v * v
        }
        let rms = (sum / Double(n)).squareRoot()
        guard rms > 0 else { return false }
        let dbfs = 20 * log10(rms)
        return dbfs > thresholdDBFS
    }

    private static func isModelNotLoaded(_ error: Error) -> Bool {
        if case ClientError.transcribeFailed(let code, _) = error {
            return code == "model_not_loaded"
        }
        return false
    }

    private func processChunk(_ chunk: WAVChunker.Chunk, retryAttempt: Int = 0) async throws {
        // Per-chunk diarization is OFF — labels come from the post-stop
        // full-WAV diarize call in `finalize`.
        var result: TranscribeResult
        do {
            result = try await client.transcribe(audioPath: chunk.audioURL.path, diarize: false, vad: vadEnabled)
        } catch {
            let isModelWait = Self.isModelNotLoaded(error)
            let maxAttempts = isModelWait ? Self.maxChunkRetries : Self.maxTransientRetries
            if retryAttempt < maxAttempts {
                // Keep the chunk WAV and retry — every failure, not just the
                // model-loading one. Deleting on first failure is how minutes
                // of a meeting used to vanish with one stderr line as the
                // only witness.
                retryQueue.append(PendingChunkRetry(
                    chunk: chunk,
                    attempts: retryAttempt + 1,
                    maxAttempts: maxAttempts,
                    retryDelay: isModelWait ? chunkRetryDelaySeconds : max(2, chunkRetryDelaySeconds / 3),
                    nextAttemptAt: Date().addingTimeInterval(
                        isModelWait ? chunkRetryDelaySeconds : max(2, chunkRetryDelaySeconds / 3)
                    ),
                    lastError: error.localizedDescription
                ))
                FileHandle.standardError.write(Data(
                    "harc-client: chunk \(chunk.startMs)ms failed (attempt \(retryAttempt + 1)/\(maxAttempts)): \(error.localizedDescription)\n".utf8
                ))
            } else {
                // Out of retries: the hole becomes part of the record instead
                // of a silent absence. The master WAV still has the audio.
                failedRanges.append(FailedChunkRange(
                    startMs: chunk.startMs,
                    endMs: chunk.coverageEndMs,
                    reason: error.localizedDescription
                ))
                try? FileManager.default.removeItem(at: chunk.audioURL)
            }
            throw error
        }

        // Far-field guard: VAD tuned for near-field speech mangles a quiet
        // room. On a real field recording it kept 8% of the transcript —
        // four chunks returned empty and every other chunk lost 77–98% of
        // its text, all "successfully". So the trigger is sparseness, not
        // emptiness: if a chunk with audible energy yields implausibly
        // little text under VAD, run it once without VAD and keep whichever
        // result says more. Over-triggering is harmless — a genuinely quiet
        // minute returns the same text both ways and costs one extra pass;
        // true silence stays below the energy floor and is never retried.
        let vadChars = result.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        let chunkMinutes = max(0.25, Double(chunk.endMs - chunk.startMs) / 60_000.0)
        // Older daemons omit vadApplied. Apple always transcribes the
        // original file. Retain the legacy safety retry for other engines.
        let usedVAD = result.vadApplied ?? (result.sttModelID != HarcVersion.sttModelID(engine: nil))
        if vadEnabled, usedVAD,
           Double(vadChars) < Self.suspiciouslySparseCharsPerMinute * chunkMinutes,
           Self.hasAudibleEnergy(chunk.audioURL) {
            FileHandle.standardError.write(Data(
                "harc-client: chunk \(chunk.startMs)ms sparse under VAD (\(vadChars) chars) — retrying without VAD\n".utf8
            ))
            if let unvadded = try? await client.transcribe(
                audioPath: chunk.audioURL.path, diarize: false, vad: false
            ), unvadded.text.trimmingCharacters(in: .whitespacesAndNewlines).count > vadChars {
                result = unvadded
            }
        }

        try? FileManager.default.removeItem(at: chunk.audioURL)
        let cleanedText = VocabularyReplacer.apply(result.text, using: vocabulary)
        let cr = ChunkResult(
            startMs: chunk.startMs,
            endMs: chunk.endMs,
            text: cleanedText,
            words: result.words,
            speakers: [],   // Per-chunk diarization is intentionally empty.
            processingMs: result.processingMs
        )
        assembler.add(cr)
        lastComposedPreview = nil
        updatesContinuation.yield(TranscriptUpdate(
            chunkIndex: assembler.currentWordCount,
            joinedTextSoFar: assembler.currentJoinedText
        ))
    }
}
