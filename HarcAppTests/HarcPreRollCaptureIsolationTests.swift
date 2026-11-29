import Foundation
@preconcurrency import AVFoundation
import HarcAudio
import HarcUI
import Testing
@testable import Harc

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct HarcPreRollCaptureIsolationTests {
    private actor FixtureMic: MicCaptureSource {
        nonisolated let stopped: AsyncStream<Int>
        private let stopContinuation: AsyncStream<Int>.Continuation
        private var audioContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
        private(set) var permissionRequests = 0
        private(set) var startCount = 0
        private(set) var stopCount = 0

        init() {
            let signal = AsyncStream<Int>.makeStream()
            stopped = signal.stream
            stopContinuation = signal.continuation
        }

        func requestPermission() async throws { permissionRequests += 1 }

        func start() async throws -> AsyncStream<AVAudioPCMBuffer> {
            startCount += 1
            let audio = AsyncStream<AVAudioPCMBuffer>.makeStream()
            audioContinuation = audio.continuation
            return audio.stream
        }

        func stop() async {
            stopCount += 1
            audioContinuation?.finish()
            audioContinuation = nil
            stopContinuation.yield(stopCount)
            stopContinuation.finish()
        }
    }

    private func fixture() async -> (FixtureMic, PreRollCapture, Timer) {
        let mic = FixtureMic()
        let capture = PreRollCapture(mic: mic, windowSeconds: 60)
        // Only the fake receives permission/start calls; no hardware, shared
        // preferences, Keychain, AppDelegate instance or application launch.
        await capture.start()
        #expect(await capture.state == .listening)
        let timer = Timer(timeInterval: 60, repeats: true) { _ in }
        #expect(timer.isValid)
        return (mic, capture, timer)
    }

    private func expectStopped(_ mic: FixtureMic) async {
        var stops = mic.stopped.makeAsyncIterator()
        // Observe the actual asynchronous cleanup, not a scheduler sleep.
        #expect(await stops.next() == 1)
        #expect(await mic.stopCount == 1)
        #expect(await mic.permissionRequests == 1)
        #expect(await mic.startCount == 1)
    }

    @Test func syntheticTestsStopPreRollEvenWhenPreparing() async {
        for preparing in [false, true] {
            let (mic, original, timer) = await fixture()
            var capture: PreRollCapture? = original
            var ticker: Timer? = timer
            var status: PreRollStatus? = .listening(banked: 10)
            // Model the user's enabled preference without reading or changing
            // UserDefaults. Synthetic isolation must win over that preference.
            let preferenceEnabled = true
            #expect(!AppDelegate.preparePreRollSynchronization(
                isUITesting: true, isPreparing: preparing, shouldRun: preferenceEnabled,
                capture: &capture, ticker: &ticker, status: &status
            ))
            #expect(capture == nil)
            #expect(ticker == nil)
            #expect(!timer.isValid)
            #expect(status == nil)
            #expect(preferenceEnabled)
            // Repeated launch emissions and route callbacks must not restart
            // the detached ring or schedule another stop.
            #expect(!AppDelegate.preparePreRollSynchronization(
                isUITesting: true, isPreparing: preparing, shouldRun: preferenceEnabled,
                capture: &capture, ticker: &ticker, status: &status
            ))
            await expectStopped(mic)
        }
    }

    @Test func productionPreparationPreservesPreRoll() async {
        let (mic, original, timer) = await fixture()
        var capture: PreRollCapture? = original
        var ticker: Timer? = timer
        var status: PreRollStatus? = .listening(banked: 10)
        // Production preparation owns the ring until promote(), including if
        // another preference/phase emission would otherwise stop idle capture.
        #expect(!AppDelegate.preparePreRollSynchronization(
            isUITesting: false, isPreparing: true, shouldRun: false,
            capture: &capture, ticker: &ticker, status: &status
        ))
        #expect(capture === original)
        #expect(ticker === timer)
        #expect(timer.isValid)
        #expect(status == .listening(banked: 10))
        #expect(await original.state == .listening)
        #expect(await mic.stopCount == 0)
        timer.invalidate()
        await original.stop()
    }

    @Test func productionIdleAllowsEligiblePreRoll() {
        var capture: PreRollCapture?
        var ticker: Timer?
        var status: PreRollStatus?
        #expect(AppDelegate.preparePreRollSynchronization(
            isUITesting: false, isPreparing: false, shouldRun: true,
            capture: &capture, ticker: &ticker, status: &status
        ))
        #expect(capture == nil)
        #expect(ticker == nil)
        #expect(status == nil)
    }

    @Test func productionIdleStopsIneligiblePreRoll() async {
        let (mic, original, timer) = await fixture()
        var capture: PreRollCapture? = original
        var ticker: Timer? = timer
        var status: PreRollStatus? = .listening(banked: 10)
        #expect(!AppDelegate.preparePreRollSynchronization(
            isUITesting: false, isPreparing: false, shouldRun: false,
            capture: &capture, ticker: &ticker, status: &status
        ))
        #expect(capture == nil)
        #expect(ticker == nil)
        #expect(!timer.isValid)
        #expect(status == nil)
        await expectStopped(mic)
    }
}
