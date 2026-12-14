import AVFoundation
import Foundation
import FluidAudio
import HarcCore

/// Native Apple on-device transcription by default. Legacy Parakeet engines
/// remain explicit opt-ins only; unavailable Apple assets never trigger fallback.
/// Apple reads the original chunk timeline without VAD compaction so timed words
/// continue to align with independent FluidAudio diarization and saved audio.
public actor Transcriber {
    /// Which ASR engine this daemon runs. Selected at spawn; not
    /// switchable per-request (each engine holds multi-hundred-MB models).
    public enum ASREngine: String, Sendable, Equatable {
        /// Apple SpeechTranscriber; on-device, OS-managed English assets.
        case apple
        /// Legacy Parakeet TDT 0.6B v2, explicit opt-in.
        case v2
        /// Parakeet Unified EN 0.6B via the streaming manager (experimental).
        case unified
    }

    /// Observable model lifecycle, reported over IPC via `DaemonStatus` so
    /// the app can tell the user the truth about first-run downloads.
    public enum ModelState: Sendable, Equatable {
        case idle
        case downloading(progress: Double)
        case loading
        case ready
        case failed(message: String)
    }

    /// Parakeet version Harc ships. `.v2` is FluidAudio's own
    /// recommendation for English-only use (tighter vocabulary, better
    /// long-form recall than the multilingual `.v3`).
    static let asrVersion: AsrModelVersion = .v2

    public let engine: ASREngine
    private var appleReady = false
    private var appleWarm = false
    private var asrManager: AsrManager?
    private let statefulOperations = StatefulSpeechQueue()
    private var unifiedManager: StreamingUnifiedAsrManager?
    private let audioConverter = AudioConverter()
    private let vadGate: VADGate
    private var state: ModelState = .idle
    /// Failed loads retry on the next transcribe request, but not more
    /// often than this — an offline Mac shouldn't hammer Hugging Face.
    private var lastFailedLoadAt: Date?
    static let loadRetryCooldown: TimeInterval = 30
    /// Sample rate the VAD / stitcher / remapper operate at. Matches what
    /// AudioConverter.resampleAudioFile emits by default. Making this
    /// explicit prevents silent misbehaviour if the pipeline's audio
    /// format ever changes.
    private static let sampleRate: Int = 16000
    static let shortClipVADBypassSeconds: Double = 30.0

    struct AppleModels: Sendable {
        let prepare: @Sendable (@escaping @Sendable (Double) async -> Void) async throws -> Void
        let installed: @Sendable () async -> Bool
        let preheat: @Sendable () async throws -> Void
        let release: @Sendable () async -> Void
    }

    private let appleModels: AppleModels

    init(appleModels: AppleModels) {
        self.vadGate = VADGate()
        self.engine = .apple
        self.appleModels = appleModels
    }

    public init(vadGate: VADGate = VADGate(), engine: ASREngine = .apple) {
        self.vadGate = vadGate
        self.engine = engine
        appleModels = AppleModels(
            prepare: AppleSpeechEngine.prepare, installed: AppleSpeechEngine.assetsInstalled,
            preheat: AppleSpeechEngine.preheat, release: AppleSpeechEngine.releaseRetainedModels
        )
    }

    public var isLoaded: Bool {
        switch engine {
        case .apple: return appleReady
        case .v2: return asrManager != nil
        case .unified: return unifiedManager != nil
        }
    }

    public var modelState: ModelState { state }
    public var sttModelID: String? { HarcVersion.sttModelID(engine: engine.rawValue) }
    public var isWarm: Bool {
        switch engine {
        case .apple: appleWarm
        case .v2, .unified: isLoaded
        }
    }

    /// Test hook: simulate a recent failed load so the on-demand retry
    /// cooldown path can be exercised without touching the network.
    func setLastFailedLoadForTesting(_ date: Date?) {
        lastFailedLoadAt = date
        if date != nil { state = .failed(message: "test-injected failure") }
    }

    /// One load at a time. `loadModels` suspends inside `downloadAndLoad`
    /// for minutes on a first run, and actor reentrancy means the startup
    /// preload, the first chunk request, and the live-preview pass can all
    /// re-enter during that window — each passing a naive `!isLoaded` guard
    /// and kicking off its own ~460 MB download. Everyone awaits the one
    /// in-flight load instead.
    private enum Work { case load, warm }
    private struct Waiter {
        let work: Work
        let warmth: UUID?
        let continuation: CheckedContinuation<Void, Error>
    }
    private var operations: [Work: Task<Void, Never>] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var warmth = UUID()
    private var releaseTask: Task<Void, Never>?
    private var shuttingDown = false
    var modelWaiterCountForTesting: Int { waiters.count }

    /// The daemon owns the shared jobs. A disconnected caller only releases
    /// its own continuation. Shutdown must join even a job with no callers.
    func shutdown() async {
        shuttingDown = true
        let jobs = Array(operations.values)
        for job in jobs { job.cancel() }
        for id in waiters.keys { cancelWaiter(id) }
        if appleWarm || operations[.warm] != nil || releaseTask != nil {
            await releaseWarmth()
        }
        for job in jobs { await job.value }
    }

    public func loadModels() async throws {
        try Task.checkCancellation()
        guard !shuttingDown else { throw CancellationError() }
        guard !isLoaded else { return }
        try await waitFor(.load)
    }

    private func waitFor(_ work: Work, warmth generation: UUID? = nil) async throws {
        try Task.checkCancellation()
        guard !shuttingDown, generation == nil || warmth == generation else { throw CancellationError() }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = Waiter(work: work, warmth: generation, continuation: continuation)
                if operations[work] == nil {
                    operations[work] = Task { await run(work, warmth: generation) }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        try Task.checkCancellation()
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }

    private func run(_ work: Work, warmth generation: UUID?) async {
        let result: Result<Void, Error>
        do {
            try Task.checkCancellation()
            switch work {
            case .load:
                try await performLoad()
            case .warm:
                try await appleModels.preheat()
                try Task.checkCancellation()
                guard generation == warmth else { throw CancellationError() }
                appleWarm = true
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        operations[work] = nil
        for (id, waiter) in waiters where waiter.work == work {
            waiters[id] = nil
            waiter.continuation.resume(with: result)
        }
    }

    private func performLoad() async throws {
        guard !isLoaded else { return }
        state = .loading
        do {
            switch engine {
            case .apple:
                try await appleModels.prepare { [weak self] fraction in
                    await self?.noteAppleDownloadProgress(fraction)
                }
                try Task.checkCancellation()
                appleReady = true
            case .v2:
                let manager = AsrManager(config: .default)
                let models = try await AsrModels.downloadAndLoad(
                    version: Self.asrVersion,
                    progressHandler: { [weak self] progress in
                        guard let self else { return }
                        // Progress arrives on an arbitrary queue; hop to the actor.
                        Task { await self.noteDownloadProgress(progress) }
                    }
                )
                try await manager.loadModels(models)
                try Task.checkCancellation()
                self.asrManager = manager
            case .unified:
                let manager = StreamingUnifiedAsrManager()
                try await manager.loadModels(progressHandler: { [weak self] progress in
                    guard let self else { return }
                    Task { await self.noteDownloadProgress(progress) }
                })
                try Task.checkCancellation()
                self.unifiedManager = manager
            }
        } catch {
            state = .failed(message: error.localizedDescription)
            lastFailedLoadAt = Date()
            throw error
        }
        state = .ready
        lastFailedLoadAt = nil
        guard engine != .apple else { return }
        // VAD is an optimisation — its failure must never block ASR load.
        do {
            try await vadGate.loadModel()
        } catch {
            FileHandle.standardError.write(Data(
                "harc-stt: VAD model load failed (\(error.localizedDescription)) — transcription will run without VAD\n".utf8
            ))
        }
    }

    private func noteAppleDownloadProgress(_ fraction: Double) {
        guard state == .loading || isDownloadingState else { return }
        state = .downloading(progress: min(1, max(0, fraction)))
    }

    private func noteDownloadProgress(_ progress: DownloadProgress) {
        // Only surface the download phase; compiling/loading is fast and
        // reported as `.loading`. Never regress out of ready/failed.
        guard state == .loading || isDownloadingState else { return }
        if case .downloading = progress.phase {
            state = .downloading(progress: progress.fractionCompleted)
        }
    }

    private var isDownloadingState: Bool {
        if case .downloading = state { return true }
        return false
    }

    /// Pure decision: is a fresh load attempt allowed given the last
    /// failure time? Extracted for testability.
    static func shouldAttemptLoad(
        lastFailedAt: Date?,
        now: Date = Date(),
        cooldown: TimeInterval = loadRetryCooldown
    ) -> Bool {
        guard let lastFailedAt else { return true }
        return now.timeIntervalSince(lastFailedAt) >= cooldown
    }

    /// On-demand load retry: a daemon that failed its startup load (e.g.
    /// offline first launch) recovers on a later transcribe request once
    /// the cooldown has passed, instead of staying dead until restart.
    private func ensureEngineLoaded(warmth generation: UUID? = nil) async throws {
        if isLoaded { return }
        guard Self.shouldAttemptLoad(lastFailedAt: lastFailedLoadAt) else {
            throw DaemonError.modelNotLoaded
        }
        do {
            try await waitFor(.load, warmth: generation)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DaemonError.modelNotLoaded
        }
        guard isLoaded else { throw DaemonError.modelNotLoaded }
    }

    public func keepWarm() async throws {
        let generation = warmth
        if let releaseTask { await releaseTask.value }
        try Task.checkCancellation()
        guard !shuttingDown, warmth == generation else { throw CancellationError() }
        if engine == .apple, appleReady, !(await appleModels.installed()) {
            guard warmth == generation else { throw CancellationError() }
            appleReady = false
            appleWarm = false
            state = .idle
        }
        try await ensureEngineLoaded(warmth: generation)
        try Task.checkCancellation()
        guard !shuttingDown, warmth == generation else { throw CancellationError() }
        guard engine == .apple, !appleWarm else { return }
        try await waitFor(.warm, warmth: generation)
        guard warmth == generation else { throw CancellationError() }
    }

    public func releaseWarmth() async {
        guard engine == .apple else { return }
        // Invalidate even a keep-alive still waiting for the shared download.
        // New requests wait until the old preheat and release have both ended.
        warmth = UUID()
        appleWarm = false
        for (id, waiter) in waiters where waiter.warmth != nil { cancelWaiter(id) }
        if let releaseTask { await releaseTask.value; return }
        let warming = operations[.warm]
        warming?.cancel()
        let task = Task {
            await warming?.value
            await appleModels.release()
            releaseTask = nil
        }
        releaseTask = task
        await task.value
    }

    public func transcribe(
        audioPath: String,
        language: String = "en",
        wantTimestamps: Bool = true,
        vad: Bool
    ) async throws -> TranscribeResult {
        guard AppleSpeechEngine.supports(language: language) else {
            throw DaemonError.transcriptionFailed(
                "This speech engine currently supports English (en-US) only"
            )
        }
        // OS-managed assets may have been evicted since startup. Re-enter the
        // visible preparation/retry lifecycle rather than claiming readiness.
        if engine == .apple, appleReady, !(await appleModels.installed()) {
            appleReady = false
            appleWarm = false
            state = .idle
        }
        try await ensureEngineLoaded()
        try Task.checkCancellation()
        if engine == .apple {
            var result = try await AppleSpeechEngine.transcribe(
                audioPath: audioPath,
                wantTimestamps: wantTimestamps,
                retainModel: appleWarm
            )
            result.vadApplied = false
            return result
        }

        let samples: [Float]
        do {
            samples = try audioConverter.resampleAudioFile(path: audioPath)
        } catch {
            throw DaemonError.audioLoadFailed(error.localizedDescription)
        }

        if !Self.shouldRunVAD(
            requested: vad,
            sampleCount: samples.count,
            sampleRate: Self.sampleRate
        ) {
            var result = try await runEngine(on: samples, regions: nil, wantTimestamps: wantTimestamps)
            result.vadApplied = false
            return result
        }

        let vadStart = DispatchTime.now()
        let segments: [VadSegment]
        do {
            segments = try await vadGate.segments(in: samples)
        } catch {
            // Deliberately no file path — daemon.log persists on disk and
            // recording paths encode dates/meeting names.
            FileHandle.standardError.write(Data(
                "harc-stt: VAD failed (\(error.localizedDescription)) — falling back to full chunk transcription (\(samples.count) samples)\n".utf8
            ))
            var result = try await runEngine(on: samples, regions: nil, wantTimestamps: wantTimestamps)
            result.vadApplied = false
            return result
        }
        let vadMs = Int((DispatchTime.now().uptimeNanoseconds - vadStart.uptimeNanoseconds) / 1_000_000)

        guard VADGate.hasMinimumVoicedDuration(segments) else {
            return TranscribeResult(text: "", words: [], speakers: [], processingMs: vadMs, vadApplied: true)
        }

        let stitch = VoicedStitcher.stitch(
            samples: samples,
            segments: segments,
            sampleRate: Self.sampleRate,
            preservingGapsUpTo: 0.1
        )
        var result = try await runEngine(
            on: stitch.compactSamples,
            regions: stitch.regions,
            wantTimestamps: wantTimestamps
        )
        result.vadApplied = true
        return result
    }

    /// Engine dispatch — both engines share the VAD/stitch/remap pipeline.
    private func runEngine(
        on samples: [Float],
        regions: [VoicedRegion]?,
        wantTimestamps: Bool
    ) async throws -> TranscribeResult {
        switch engine {
        case .apple:
            // Apple uses the original file, never a compacted or synthetic timeline.
            throw DaemonError.transcriptionFailed("Apple speech requires the original audio file")
        case .v2:
            guard let manager = asrManager else { throw DaemonError.modelNotLoaded }
            var result = try await statefulOperations.perform {
                try await self.runParakeet(on: samples, with: manager, regions: regions)
            }
            if !wantTimestamps { result.words = [] }
            return result
        case .unified:
            guard let manager = unifiedManager else { throw DaemonError.modelNotLoaded }
            var result = try await statefulOperations.perform {
                try await self.runUnified(on: samples, with: manager, regions: regions)
            }
            if !wantTimestamps { result.words = [] }
            return result
        }
    }

    /// Parakeet Unified EN via the streaming manager: feed the request's
    /// samples, flush, and drain word-level timings. State is reset per
    /// request — every chunk/clip is an independent utterance at Harc's
    /// IPC boundary, and the RNNT decoder state must not leak across.
    private func runUnified(
        on samples: [Float],
        with manager: StreamingUnifiedAsrManager,
        regions: [VoicedRegion]?
    ) async throws -> TranscribeResult {
        let start = DispatchTime.now()
        let text: String
        let timings: [WordTiming]
        do {
            try await manager.reset()
            guard let buffer = Self.pcmBuffer(from: samples, sampleRate: Self.sampleRate) else {
                throw DaemonError.audioLoadFailed("could not allocate PCM buffer")
            }
            try await manager.appendAudio(buffer)
            text = try await manager.finish()
            timings = await manager.consumeWordTimings()
        } catch let error as DaemonError {
            throw error
        } catch {
            throw DaemonError.transcriptionFailed(error.localizedDescription)
        }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds

        let compactWords: [Word] = timings.map { t in
            Word(
                text: t.word,
                startMs: Int(t.startTime * 1000),
                endMs: Int(t.endTime * 1000)
            )
        }
        let words = regions.map {
            VADTimestampRemapper.remap(
                words: compactWords,
                regions: $0,
                sampleRate: Self.sampleRate
            )
        } ?? compactWords

        return TranscribeResult(
            text: text,
            words: words,
            speakers: [],
            processingMs: Int(elapsedNs / 1_000_000)
        )
    }

    /// 16 kHz mono Float32 samples → AVAudioPCMBuffer for the streaming
    /// manager's `appendAudio`. Static + pure for testability.
    static func pcmBuffer(from samples: [Float], sampleRate: Int) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: samples.count)
            }
        }
        return buffer
    }

    private func runParakeet(
        on samples: [Float],
        with manager: AsrManager,
        regions: [VoicedRegion]?
    ) async throws -> TranscribeResult {
        let start = DispatchTime.now()
        let result: ASRResult
        do {
            // Fresh decoder state per request: every chunk/clip is an
            // independent utterance at Harc's IPC boundary. (FluidAudio 0.15
            // exposes the state so callers *can* carry it across windows;
            // Harc's chunk seams are stitched client-side instead.)
            var decoderState = try TdtDecoderState(
                decoderLayers: Self.asrVersion.decoderLayers
            )
            result = try await manager.transcribe(samples, decoderState: &decoderState)
        } catch {
            throw DaemonError.transcriptionFailed(error.localizedDescription)
        }
        let elapsedNs = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds

        let compactWords: [Word] = (result.tokenTimings ?? []).map { t in
            Word(
                text: t.token,
                startMs: Int(t.startTime * 1000),
                endMs: Int(t.endTime * 1000)
            )
        }
        let words = regions.map {
            VADTimestampRemapper.remap(
                words: compactWords,
                regions: $0,
                sampleRate: Self.sampleRate
            )
        } ?? compactWords

        return TranscribeResult(
            text: result.text,
            words: words,
            speakers: [],
            processingMs: Int(elapsedNs / 1_000_000)
        )
    }

    static func shouldRunVAD(
        requested: Bool,
        sampleCount: Int,
        sampleRate: Int
    ) -> Bool {
        guard requested else { return false }
        guard sampleRate > 0 else { return false }
        let durationSeconds = Double(sampleCount) / Double(sampleRate)
        return durationSeconds > shortClipVADBypassSeconds
    }
}

/// Actor reentrancy alone cannot protect reset → append → finish → timings.
/// The daemon separately caps admission. Cancellation removes waiting jobs,
/// while a running owner retains the lease through its last suspension.
actor StatefulSpeechQueue {
    private var busy = false
    private var pending: [(UUID, CheckedContinuation<Void, Error>)] = []
    var waitingCount: Int { pending.count }

    func perform<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    pending.append((id, continuation))
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        busy = true
        defer {
            if pending.isEmpty { busy = false }
            else { pending.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func cancel(_ id: UUID) {
        guard let i = pending.firstIndex(where: { $0.0 == id }) else { return }
        pending.remove(at: i).1.resume(throwing: CancellationError())
    }
}
