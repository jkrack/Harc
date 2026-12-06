import Foundation
import Testing
@testable import HarcUI

@Suite("Waveform audio readiness")
@MainActor
struct WaveformPlayerModelTests {
    @Test("an unfinished load is loading, not missing audio")
    func loadingThenReady() async {
        let audio = ControlledWaveformAudio(.duration(42))
        let model = WaveformPlayerModel { audio }
        let task = Task { await model.load(url: url("first")) }
        await audio.waitForLoad()
        #expect(model.audioState == .loading)
        #expect(model.duration == 0)
        await model.play()
        #expect(!(await audio.isPlaying))
        await audio.finishLoad()
        await task.value
        #expect(model.audioState == .ready)
        #expect(model.duration == 42)
        await model.unload()
    }

    @Test("missing and unreadable files have different outcomes")
    func unavailableAndFailure() async {
        for (result, expected) in [
            (ControlledWaveformAudio.Result.missing, WaveformAudioState.unavailable),
            (.unreadable, .failed),
            (.duration(0), .unavailable)
        ] {
            let audio = ControlledWaveformAudio(result)
            let model = WaveformPlayerModel { audio }
            let task = Task { await model.load(url: url("missing")) }
            await audio.waitForLoad()
            await audio.finishLoad()
            await task.value
            #expect(model.audioState == expected)
            #expect(model.duration == 0)
            #expect(!model.isPlaying)
        }
    }

    @Test("a late predecessor cannot replace the selected audio")
    func selectionChangesDuringLoad() async {
        let first = ControlledWaveformAudio(.duration(12))
        let second = ControlledWaveformAudio(.duration(84))
        var players = [first, second]
        let model = WaveformPlayerModel { players.removeFirst() }
        let oldLoad = Task { await model.load(url: url("first")) }
        await first.waitForLoad()
        let newLoad = Task { await model.load(url: url("second")) }
        await second.waitForLoad()
        await second.finishLoad()
        await newLoad.value
        await first.finishLoad()
        await oldLoad.value
        #expect(model.audioState == .ready)
        #expect(model.duration == 84)
        await model.seek(to: 60, andPlay: false)
        #expect(model.currentTime == 60)
        #expect(await first.currentTime == 0)
        #expect(await second.currentTime == 60)
        await model.unload()
    }

    @Test("cancelled work cannot clear its successor's readiness")
    func cancelledPredecessor() async {
        let first = ControlledWaveformAudio(.duration(12))
        let second = ControlledWaveformAudio(.duration(84))
        var players = [first, second]
        let model = WaveformPlayerModel { players.removeFirst() }
        let oldLoad = Task { await model.load(url: url("first")) }
        await first.waitForLoad()
        oldLoad.cancel()
        let newLoad = Task { await model.load(url: url("second")) }
        await second.waitForLoad()
        await second.finishLoad()
        await newLoad.value
        await first.finishLoad()
        await oldLoad.value
        #expect(model.audioState == .ready)
        #expect(model.duration == 84)
        await model.unload()
    }

    @Test("unloading invalidates a loader that ignores cancellation")
    func unloadDuringLoad() async {
        let audio = ControlledWaveformAudio(.duration(42))
        let model = WaveformPlayerModel { audio }
        let task = Task { await model.load(url: url("first")) }
        await audio.waitForLoad()
        await model.unload()
        await audio.finishLoad()
        await task.value
        #expect(model.audioState == .idle)
        #expect(model.duration == 0)
    }

    @Test("already cancelled work leaves the current recording untouched")
    func cancelledBeforeLoad() async {
        let audio = ControlledWaveformAudio(.duration(42))
        var players = [audio]
        let model = WaveformPlayerModel { players.removeFirst() }
        let load = Task { await model.load(url: url("selected")) }
        await audio.waitForLoad()
        await audio.finishLoad()
        await load.value
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.load(url: url("obsolete"))
        }
        await cancelled.value
        #expect(model.audioState == .ready)
        #expect(model.duration == 42)
        await model.unload()
    }

    @Test("retrying the same URL can recover unavailable audio")
    func retryMissingAudio() async {
        let missing = ControlledWaveformAudio(.missing)
        let ready = ControlledWaveformAudio(.duration(42))
        var players = [missing, ready]
        let model = WaveformPlayerModel { players.removeFirst() }
        let first = Task { await model.load(url: url("retry")) }
        await missing.waitForLoad()
        await missing.finishLoad()
        await first.value
        #expect(model.audioState == .unavailable)
        let retry = Task { await model.load(url: url("retry")) }
        await ready.waitForLoad()
        #expect(model.audioState == .loading)
        await ready.finishLoad()
        await retry.value
        #expect(model.audioState == .ready)
        #expect(model.duration == 42)
        await model.unload()
    }

    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/synthetic/\(name).wav") }
}

private actor ControlledWaveformAudio: WaveformAudioPlaying {
    enum Result: Sendable { case duration(Double), missing, unreadable }
    private let result: Result
    private var loadContinuation: CheckedContinuation<Void, Never>?
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasStarted = false
    private(set) var duration: Double = 0
    private(set) var currentTime: Double = 0
    private(set) var isPlaying = false

    init(_ result: Result) { self.result = result }

    func load(url: URL) async throws {
        await withCheckedContinuation { continuation in
            loadContinuation = continuation
            hasStarted = true
            loadWaiters.forEach { $0.resume() }
            loadWaiters.removeAll()
        }
        switch result {
        case .duration(let seconds): duration = seconds
        case .missing: throw AudioPlaybackError.fileMissing(url)
        case .unreadable: throw AudioPlaybackError.fileUnreadable("Invalid audio")
        }
    }

    func waitForLoad() async {
        if hasStarted { return }
        await withCheckedContinuation { loadWaiters.append($0) }
    }
    func finishLoad() { loadContinuation?.resume(); loadContinuation = nil }
    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func seek(to seconds: Double) { currentTime = min(duration, max(0, seconds)) }
}
