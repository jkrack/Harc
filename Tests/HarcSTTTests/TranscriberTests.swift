import Testing
import Foundation
import HarcCore
@testable import HarcSTT

@Suite("Transcriber VAD policy")
struct TranscriberVADPolicyTests {
    @Test("Apple language policy accepts only the implemented English locale")
    func appleLanguagePolicy() {
        #expect(AppleSpeechEngine.supports(language: "en"))
        #expect(AppleSpeechEngine.supports(language: "en-US"))
        #expect(AppleSpeechEngine.supports(language: "EN_us"))
        #expect(!AppleSpeechEngine.supports(language: "es"))
        #expect(!AppleSpeechEngine.supports(language: ""))
    }

    @Test("unsupported language is rejected before reading audio")
    func rejectsUnsupportedLanguage() async {
        let transcriber = Transcriber()
        await #expect(throws: DaemonError.self) {
            _ = try await transcriber.transcribe(
                audioPath: "/private/path/that-must-not-be-read.wav",
                language: "es",
                wantTimestamps: false,
                vad: false
            )
        }
    }

    @Test("VAD bypasses short clips even when requested")
    func bypassesShortClips() {
        let rate = 16_000
        #expect(!Transcriber.shouldRunVAD(
            requested: true,
            sampleCount: 24 * rate,
            sampleRate: rate
        ))
    }

    @Test("VAD runs for longer clips when requested")
    func runsForLongerClips() {
        let rate = 16_000
        #expect(Transcriber.shouldRunVAD(
            requested: true,
            sampleCount: 31 * rate,
            sampleRate: rate
        ))
    }

    @Test("VAD stays off when disabled")
    func disabledStaysOff() {
        #expect(!Transcriber.shouldRunVAD(
            requested: false,
            sampleCount: 120 * 16_000,
            sampleRate: 16_000
        ))
    }
}

@Suite("Transcriber", .tags(.slow))
struct TranscriberTests {
    @Test(
        "transcribing short-speech.wav with vad: false produces non-empty text and word timings",
        .enabled(
            if: ProcessInfo.processInfo.environment["HARC_INTEGRATION_TESTS"] == "1",
            "Set HARC_INTEGRATION_TESTS=1 to run real transcription model tests."
        )
    )
    func transcribeShortSpeechVADOff() async throws {
        let url = try #require(
            Bundle.module.url(forResource: "short-speech", withExtension: "wav", subdirectory: "Fixtures")
        )

        let transcriber = Transcriber()
        try await transcriber.loadModels()

        let result: TranscribeResult = try await transcriber.transcribe(audioPath: url.path, vad: false)

        #expect(!result.text.isEmpty, "expected transcribed text from fixture")
        #expect(result.words.count >= 3, "expected multiple word-level timing runs")
        for pair in zip(result.words, result.words.dropFirst()) {
            #expect(pair.0.startMs <= pair.1.startMs, "timings must stay in source order")
        }
        print("APPLE-FIXTURE words=\(result.words.count) timing=\(result.words.map { "\($0.text):\($0.startMs)-\($0.endMs)" })")
        #expect(result.processingMs > 0, "processingMs should be positive")
        #expect(result.text.lowercased().contains("test"), "expected 'test' in transcription; got: \(result.text)")
    }

    @Test(
        "transcribing short-speech.wav with vad: true keeps transcript similar and timestamps in range",
        .enabled(
            if: ProcessInfo.processInfo.environment["HARC_INTEGRATION_TESTS"] == "1",
            "Set HARC_INTEGRATION_TESTS=1 to run real transcription model tests."
        )
    )
    func transcribeShortSpeechVADOn() async throws {
        let url = try #require(
            Bundle.module.url(forResource: "short-speech", withExtension: "wav", subdirectory: "Fixtures")
        )

        let transcriber = Transcriber()
        try await transcriber.loadModels()

        let result: TranscribeResult = try await transcriber.transcribe(audioPath: url.path, vad: true)

        #expect(!result.text.isEmpty, "expected transcribed text from fixture")
        // Fixture is ~3 seconds of speech with minimal silence — VAD should not produce empty output.
        #expect(result.text.lowercased().contains("test"), "expected 'test' in transcription; got: \(result.text)")
        // Every word's timestamps must fit within the fixture's 3-second duration.
        for w in result.words {
            #expect(w.startMs >= 0, "negative startMs: \(w)")
            #expect(w.endMs <= 3_200, "endMs past fixture duration: \(w)")   // 3s + tiny padding slack
            #expect(w.endMs >= w.startMs, "endMs before startMs: \(w)")
        }
    }

    @Test(
        "dictation transcription omits word timing work when timestamps are not requested",
        .enabled(
            if: ProcessInfo.processInfo.environment["HARC_INTEGRATION_TESTS"] == "1",
            "Set HARC_INTEGRATION_TESTS=1 to run real transcription model tests."
        )
    )
    func transcribeWithoutTimestamps() async throws {
        let url = try #require(
            Bundle.module.url(forResource: "short-speech", withExtension: "wav", subdirectory: "Fixtures")
        )
        let transcriber = Transcriber()
        try await transcriber.loadModels()
        let result = try await transcriber.transcribe(
            audioPath: url.path,
            wantTimestamps: false,
            vad: false
        )
        #expect(!result.text.isEmpty)
        #expect(result.words.isEmpty)
    }

    @Test("transcribe inside the failed-load cooldown throws .modelNotLoaded without re-attempting")
    func transcribeDuringCooldownThrows() async throws {
        let transcriber = Transcriber()
        // Simulate a load that just failed — the on-demand retry must be
        // gated by the cooldown, not hammer the network per request.
        await transcriber.setLastFailedLoadForTesting(Date())
        await #expect(throws: DaemonError.modelNotLoaded) {
            _ = try await transcriber.transcribe(audioPath: "/tmp/does-not-matter.wav", vad: false)
        }
        #expect(await transcriber.isLoaded == false)
    }

    @Test("load-retry cooldown decision")
    func loadRetryCooldownDecision() {
        let now = Date()
        // Never failed → always allowed.
        #expect(Transcriber.shouldAttemptLoad(lastFailedAt: nil, now: now))
        // Failed 5s ago with 30s cooldown → blocked.
        #expect(!Transcriber.shouldAttemptLoad(
            lastFailedAt: now.addingTimeInterval(-5), now: now, cooldown: 30
        ))
        // Failed 31s ago with 30s cooldown → allowed again.
        #expect(Transcriber.shouldAttemptLoad(
            lastFailedAt: now.addingTimeInterval(-31), now: now, cooldown: 30
        ))
    }
}

extension Tag {
    @Tag static var slow: Self
}

@Suite("Speech model ownership", .timeLimit(.minutes(1)))
struct TranscriberOwnershipTests {
    private actor Models {
        var loads = 0
        var preheats = 0
        var releases = 0
        private var loadGate: CheckedContinuation<Void, Never>?
        private var heatGate: CheckedContinuation<Void, Never>?

        // Like an OS-managed operation, the first load and preheat ignore
        // cancellation until explicitly released by the test.
        func prepare() async {
            loads += 1
            if loads == 1 { await withCheckedContinuation { loadGate = $0 } }
        }
        func preheat() async {
            preheats += 1
            if preheats == 1 { await withCheckedContinuation { heatGate = $0 } }
        }
        func resumeLoad() { loadGate?.resume(); loadGate = nil }
        func resumeHeat() { heatGate?.resume(); heatGate = nil }
        func release() { releases += 1 }

        nonisolated func transcriber() -> Transcriber {
            Transcriber(appleModels: Transcriber.AppleModels(
                prepare: { _ in await self.prepare() }, installed: { true },
                preheat: { await self.preheat() }, release: { await self.release() }
            ))
        }
    }

    private func until(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await predicate()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Disconnecting the first caller frees its slot without interrupting the shared download")
    func disconnect() async throws {
        let models = Models()
        let transcriber = models.transcriber()
        let first = Task { try await transcriber.loadModels() }
        try await until { await models.loads == 1 }
        let second = Task { try await transcriber.loadModels() }
        try await until { await transcriber.modelWaiterCountForTesting == 2 }
        first.cancel()
        try await until { await transcriber.modelWaiterCountForTesting == 1 }
        await #expect(throws: CancellationError.self) { try await first.value }
        await models.resumeLoad()
        try await second.value
        #expect(await models.loads == 1)
        #expect(await transcriber.isLoaded)
        #expect(await transcriber.modelWaiterCountForTesting == 0)
    }

    @Test("Opt-out during cold startup retires only the pending warmth request")
    func releaseDuringLoad() async throws {
        let models = Models()
        let transcriber = models.transcriber()
        let keep = Task { try await transcriber.keepWarm() }
        try await until { await models.loads == 1 }
        let load = Task { try await transcriber.loadModels() }
        try await until { await transcriber.modelWaiterCountForTesting == 2 }
        await transcriber.releaseWarmth()
        await #expect(throws: CancellationError.self) { try await keep.value }
        await models.resumeLoad()
        try await load.value
        #expect(await models.preheats == 0)
        #expect(await models.releases == 1)
        #expect(await transcriber.isLoaded)
        #expect(await !transcriber.isWarm)
    }

    @Test("Release joins late preheat before a newer keep-alive acquires retention")
    func releaseDuringPreheat() async throws {
        let models = Models()
        let transcriber = models.transcriber()
        let old = Task { try await transcriber.keepWarm() }
        try await until { await models.loads == 1 }
        await models.resumeLoad()
        try await until { await models.preheats == 1 }
        let release = Task { await transcriber.releaseWarmth() }
        try await until { await transcriber.modelWaiterCountForTesting == 0 }
        await #expect(throws: CancellationError.self) { try await old.value }
        let fresh = Task { try await transcriber.keepWarm() }
        #expect(await models.releases == 0)
        await models.resumeHeat()
        await release.value
        try await fresh.value
        #expect(await models.preheats == 2)
        #expect(await models.releases == 1)
        #expect(await transcriber.isWarm)
    }

    @Test("Shutdown cancels and joins an unowned download without publishing it")
    func shutdown() async throws {
        let models = Models()
        let transcriber = models.transcriber()
        let load = Task { try await transcriber.loadModels() }
        try await until { await models.loads == 1 }
        let shutdown = Task { await transcriber.shutdown() }
        try await until { await transcriber.modelWaiterCountForTesting == 0 }
        await #expect(throws: CancellationError.self) { try await load.value }
        await models.resumeLoad()
        await shutdown.value
        #expect(await !transcriber.isLoaded)
        await #expect(throws: CancellationError.self) { try await transcriber.loadModels() }
        #expect(await models.loads == 1)
    }
}
