import AVFAudio
import XCTest
@testable import HarcMobile

@MainActor
final class HarcMobilePlaybackSessionTests: XCTestCase {
    func testReactivationRequiresCurrentOwnerAndCannotInterruptCapture() async throws {
        let fixture = Fixture()
        let first = try await fixture.session.acquire {}
        try await fixture.session.reactivate(first)
        XCTAssertEqual(fixture.activations, 2)
        let second = try await fixture.session.acquire {}
        do { try await fixture.session.reactivate(first); XCTFail("Stale player resumed") } catch {}
        XCTAssertEqual(fixture.activations, 3)
        fixture.session.beginCapture()
        do { try await fixture.session.reactivate(second); XCTFail("Stale player resumed") } catch {}
        fixture.session.endCapture()
        do { try await fixture.session.reactivate(second); XCTFail("Stale player resumed") } catch {}
        XCTAssertEqual(fixture.activations, 3)
    }

    func testCapturePreemptsPlaybackWhileActivationIsSuspended() async {
        var gate: CheckedContinuation<Void, Never>?
        var deactivations = 0
        let session = HarcMobilePlaybackSession(
            activate: { await withCheckedContinuation { gate = $0 } },
            deactivate: { deactivations += 1 }
        )
        let player = Player()
        let controller = HarcMobileLocalRecordingAudioController(
            url: URL(fileURLWithPath: "/synthetic.wav"), session: session, makePlayer: { _ in player }
        )
        let task = Task { await controller.playOrPause() }
        let deadline = ContinuousClock.now + .seconds(3)
        while gate == nil, ContinuousClock.now < deadline { await Task.yield() }
        guard let activation = gate else {
            task.cancel()
            XCTFail("Playback did not request activation")
            return
        }
        session.beginCapture()
        XCTAssertEqual(deactivations, 1)
        activation.resume()
        await task.value
        XCTAssertEqual(player.plays, 0)
        XCTAssertEqual(deactivations, 1)
        session.endCapture()
    }

    func testCapturePreemptsWhilePlayerIsPreparing() async throws {
        let fixture = Fixture()
        let player = Player()
        var gate: CheckedContinuation<Void, Never>?
        let controller = HarcMobileLocalRecordingAudioController(
            url: URL(fileURLWithPath: "/synthetic.wav"), session: fixture.session,
            makePlayer: { _ in
                await withCheckedContinuation { gate = $0 }
                return player
            }
        )
        let task = Task { await controller.playOrPause() }
        let deadline = ContinuousClock.now + .seconds(3)
        while gate == nil, ContinuousClock.now < deadline { await Task.yield() }
        guard let preparation = gate else {
            task.cancel()
            XCTFail("Player preparation did not begin")
            return
        }
        fixture.session.beginCapture()
        preparation.resume()
        await task.value
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(player.plays, 0)
        XCTAssertEqual(fixture.deactivations, 1)
        fixture.session.endCapture()
    }

    func testIdleRowDisappearanceCannotReleaseCaptureOrAnotherPlayer() async throws {
        let fixture = Fixture()
        let idle = fixture.controller()
        let playing = fixture.controller()
        await playing.playOrPause()
        idle.stop()
        XCTAssertEqual(fixture.deactivations, 0)
        XCTAssertEqual(playing.state, .playing)
        fixture.session.beginCapture()
        XCTAssertEqual(fixture.deactivations, 1)
        idle.stop()
        playing.stop()
        XCTAssertEqual(fixture.deactivations, 1)
    }

    func testOwnedReleaseIsExactlyOnceAndOldCompletionCannotReleaseNewPlayer() async {
        let fixture = Fixture()
        let firstPlayer = Player()
        let first = fixture.controller(player: firstPlayer)
        let second = fixture.controller()
        await first.playOrPause()
        await second.playOrPause()
        XCTAssertEqual(first.state, .idle)
        XCTAssertEqual(firstPlayer.stops, 1)
        first.playbackFinished(firstPlayer, successfully: true)
        first.stop()
        XCTAssertEqual(fixture.deactivations, 0)
        second.stop()
        second.stop()
        XCTAssertEqual(fixture.deactivations, 1)
    }

    func testCompletionReleasesOnlyItsOwnSessionOnce() async {
        let fixture = Fixture()
        let player = Player()
        let controller = fixture.controller(player: player)
        await controller.playOrPause()
        controller.playbackFinished(player, successfully: true)
        controller.playbackFinished(player, successfully: true)
        controller.stop()
        XCTAssertEqual(fixture.deactivations, 1)
        XCTAssertEqual(controller.state, .idle)
    }

    func testPlayerConstructionAndStartFailuresReleaseSuccessfulActivation() async {
        let fixture = Fixture()
        let controller = HarcMobileLocalRecordingAudioController(
            url: URL(fileURLWithPath: "/synthetic.wav"), session: fixture.session,
            makePlayer: { _ in throw Failure.injected }
        )
        await controller.playOrPause()
        controller.stop()
        XCTAssertEqual(fixture.activations, 1)
        XCTAssertEqual(fixture.deactivations, 1)
        let player = Player()
        player.canPlay = false
        let failedStart = fixture.controller(player: player)
        await failedStart.playOrPause()
        failedStart.stop()
        XCTAssertEqual(player.stops, 1)
        XCTAssertEqual(fixture.deactivations, 2)
    }

    func testActivationFailureDoesNotReleaseExistingOwner() async {
        let fixture = Fixture()
        let owner = fixture.controller()
        await owner.playOrPause()
        fixture.failActivation = true
        let failed = fixture.controller()
        await failed.playOrPause()
        failed.stop()
        XCTAssertEqual(owner.state, .playing)
        XCTAssertEqual(fixture.deactivations, 0)
        owner.stop()
        XCTAssertEqual(fixture.deactivations, 1)
    }

    func testFailedResumeReleasesOwnedSession() async {
        let fixture = Fixture()
        let player = Player()
        let controller = fixture.controller(player: player)
        await controller.playOrPause()
        await controller.playOrPause()
        player.canPlay = false
        await controller.playOrPause()
        controller.stop()
        XCTAssertEqual(player.stops, 1)
        XCTAssertEqual(fixture.deactivations, 1)
    }

    func testCaptureClaimBlocksLatePlayThroughPermissionAndStartup() async {
        let fixture = Fixture()
        let player = Player()
        let controller = fixture.controller(player: player)
        // Capture claims the session before requesting permission, retaining it
        // throughout starting/recording/stopping. No microphone is used here.
        fixture.session.beginCapture()
        await controller.playOrPause()
        controller.stop() // navigation away while capture owns the session
        XCTAssertEqual(fixture.activations, 0)
        XCTAssertEqual(fixture.deactivations, 0)
        XCTAssertEqual(player.plays, 0)
        fixture.session.endCapture()
        await controller.playOrPause()
        XCTAssertEqual(player.plays, 1)
        controller.stop()
        XCTAssertEqual(fixture.deactivations, 1)
    }

    func testCaptureRevokesPausedPlaybackAndRejectsItsLateCompletion() async {
        let fixture = Fixture()
        let player = Player()
        let controller = fixture.controller(player: player)
        await controller.playOrPause()
        await controller.playOrPause()
        XCTAssertEqual(controller.state, .paused)
        fixture.session.beginCapture()
        XCTAssertEqual(controller.state, .idle)
        let releasedBeforeCapture = fixture.deactivations
        controller.playbackFinished(player, successfully: false)
        controller.stop()
        await controller.playOrPause()
        XCTAssertEqual(fixture.deactivations, releasedBeforeCapture)
        XCTAssertEqual(player.plays, 1)
    }

    func testSeekClampsFinitePositionsAndPreservesPause() async {
        let fixture = Fixture()
        let player = Player()
        let controller = fixture.controller(player: player)
        XCTAssertFalse(controller.canSeek)
        controller.seek(to: 10)
        XCTAssertEqual(controller.currentTime, 0)
        await controller.playOrPause()
        XCTAssertEqual(controller.duration, 60)
        XCTAssertTrue(controller.canSeek)
        controller.seek(to: 25)
        XCTAssertEqual(player.currentTime, 25)
        controller.seek(to: .nan)
        controller.seek(to: .infinity)
        XCTAssertEqual(player.currentTime, 25)
        await controller.playOrPause()
        controller.seek(to: -1)
        XCTAssertEqual(controller.currentTime, 0)
        XCTAssertEqual(controller.state, .paused)
        controller.seek(to: 100)
        XCTAssertEqual(controller.currentTime, 60)
        controller.stop()
        XCTAssertEqual(controller.currentTime, 0)
        XCTAssertEqual(fixture.deactivations, 1)
    }

    func testFinishedPlaybackCanSeekBeforeRestartWithoutClaimingSession() async {
        let fixture = Fixture()
        let player = Player()
        let controller = fixture.controller(player: player)
        await controller.playOrPause()
        controller.playbackFinished(player, successfully: true)
        XCTAssertEqual(controller.currentTime, 60)
        XCTAssertEqual(fixture.activations, 1)
        controller.seek(to: 12)
        XCTAssertEqual(controller.currentTime, 12)
        XCTAssertEqual(fixture.activations, 1)
        await controller.playOrPause()
        XCTAssertEqual(player.currentTime, 12)
        XCTAssertEqual(fixture.activations, 2)
        controller.stop()
    }

    func testPlaybackFeedbackOnlyAfterSuccessfulStartAndResume() async {
        let fixture = Fixture()
        let player = Player()
        var feedbackCount = 0
        let controller = HarcMobileLocalRecordingAudioController(
            url: URL(fileURLWithPath: "/synthetic.wav"), session: fixture.session,
            onPlaybackStarted: { feedbackCount += 1 }, makePlayer: { _ in player }
        )
        await controller.playOrPause()
        XCTAssertEqual(feedbackCount, 1)
        await controller.playOrPause() // Pause is not a start.
        controller.seek(to: 12)
        XCTAssertEqual(feedbackCount, 1)
        await controller.playOrPause()
        XCTAssertEqual(feedbackCount, 2)
        await controller.playOrPause()
        player.canPlay = false
        await controller.playOrPause()
        XCTAssertEqual(feedbackCount, 2)
        controller.stop()
    }

    func testPlaybackFeedbackNotEmittedForFailedOrCaptureBlockedStart() async {
        let fixture = Fixture()
        let player = Player()
        player.canPlay = false
        var feedbackCount = 0
        let controller = HarcMobileLocalRecordingAudioController(
            url: URL(fileURLWithPath: "/synthetic.wav"), session: fixture.session,
            onPlaybackStarted: { feedbackCount += 1 }, makePlayer: { _ in player }
        )
        await controller.playOrPause()
        XCTAssertEqual(feedbackCount, 0)
        player.canPlay = true
        fixture.session.beginCapture()
        await controller.playOrPause()
        XCTAssertEqual(feedbackCount, 0)
        fixture.session.endCapture()
        controller.stop()
    }

    private enum Failure: Error { case injected }

    @MainActor
    private final class Fixture {
        var activations = 0
        var deactivations = 0
        var failActivation = false
        lazy var session = HarcMobilePlaybackSession(
            activate: { [unowned self] in
                if failActivation { throw Failure.injected }
                activations += 1
            },
            deactivate: { [unowned self] in deactivations += 1 }
        )
        func controller(player: Player = Player()) -> HarcMobileLocalRecordingAudioController {
            HarcMobileLocalRecordingAudioController(
                url: URL(fileURLWithPath: "/synthetic.wav"),
                session: session, makePlayer: { _ in player }
            )
        }
    }

    @MainActor
    private final class Player: HarcMobileLocalAudioPlayer {
        var delegate: (any AVAudioPlayerDelegate)?
        var isPlaying = false
        var duration: TimeInterval = 60
        var currentTime: TimeInterval = 0
        var canPlay = true
        var plays = 0
        var stops = 0
        func prepareToPlay() -> Bool { true }
        func play() -> Bool { plays += 1; isPlaying = canPlay; return canPlay }
        func pause() { isPlaying = false }
        func stop() { stops += 1; isPlaying = false }
    }
}
