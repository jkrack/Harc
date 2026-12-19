import Testing
import Foundation
@testable import HarcUI

/// Async signal that resolves once a counter reaches a target.
@MainActor
private final class Counter {
    private(set) var count = 0
    func bump() { count += 1 }

    func waitForCount(_ target: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while count < target, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(count >= target)
    }
}

@Suite("DictationKeepWarmController")
@MainActor
struct DictationKeepWarmTests {
    @Test("pings while enabled and the daemon is running")
    func pingsWhenRunning() async throws {
        let pings = Counter()
        let controller = DictationKeepWarmController(
            interval: 0.02,
            isDaemonRunning: { true },
            ping: { pings.bump() }
        )
        controller.setEnabled(true)
        #expect(controller.isRunning)
        // Poll instead of a fixed sleep — wall-clock timing is unreliable
        // under full parallel suite load.
        let deadline = ContinuousClock.now + .seconds(180)
        while pings.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.stop()
        #expect(pings.count >= 2)
    }

    @Test("never pings when the daemon isn't running — and never launches it")
    func skipsWhenNotRunning() async throws {
        let pings = Counter()
        let probes = Counter()
        let controller = DictationKeepWarmController(
            interval: 0.02,
            isDaemonRunning: { probes.bump(); return false },
            ping: { pings.bump() }
        )
        controller.setEnabled(true)
        // Wait for at least two probe cycles so "no ping" is meaningful.
        let deadline = ContinuousClock.now + .seconds(180)
        while probes.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.stop()
        #expect(probes.count >= 1)   // it checked
        #expect(pings.count == 0)    // but never pinged (nor launched)
    }

    @Test("setEnabled(false) stops the loop; re-enable restarts it")
    func stopByPref() async throws {
        let pings = Counter()
        let controller = DictationKeepWarmController(
            interval: 0.02,
            isDaemonRunning: { true },
            ping: { pings.bump() }
        )
        controller.setEnabled(true)
        let deadline = ContinuousClock.now + .seconds(180)
        while pings.count < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.setEnabled(false)
        #expect(!controller.isRunning)
        let after = pings.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(pings.count == after)

        controller.setEnabled(true)
        #expect(controller.isRunning)
        controller.stop()
    }

    @Test("setEnabled(true) twice doesn't stack loops")
    func idempotentStart() {
        let controller = DictationKeepWarmController(
            interval: 60,
            isDaemonRunning: { true },
            ping: {}
        )
        controller.setEnabled(true)
        controller.setEnabled(true)
        #expect(controller.isRunning)
        controller.stop()
        #expect(!controller.isRunning)
    }

    @Test("stops pinging once the active window since last dictation elapses")
    func activeWindowElapses() async throws {
        let pings = Counter()
        let releases = Counter()
        // Deterministic clock: pretend the last activity was 10 minutes ago
        // against a 1-minute window — the loop must idle, never ping.
        nonisolated(unsafe) var fakeNow = Date()
        let controller = DictationKeepWarmController(
            interval: 0.02,
            activeWindow: 60,
            isDaemonRunning: { true },
            ping: { pings.bump() },
            release: { releases.bump() },
            now: { fakeNow }
        )
        controller.setEnabled(true)
        defer { controller.stop() }
        try await pings.waitForCount(1)
        let pingsBeforeExpiry = pings.count
        fakeNow = fakeNow.addingTimeInterval(10 * 60)
        #expect(!controller.withinActiveWindow)
        // The loop and the release callback are separate main-actor tasks.
        // Wait for their observable effect, even when CI schedules them late.
        try await releases.waitForCount(1)
        #expect(pings.count == pingsBeforeExpiry)
        #expect(releases.count == 1)

        // A new dictation re-opens the window and pinging resumes.
        controller.noteActivity()
        #expect(controller.withinActiveWindow)
        try await pings.waitForCount(pingsBeforeExpiry + 1)
        #expect(releases.count == 1)
    }

    @Test("disabling releases retained model state once")
    func disablingReleasesWarmth() async throws {
        let releases = Counter()
        let controller = DictationKeepWarmController(
            interval: 60,
            isDaemonRunning: { true },
            ping: {},
            release: { releases.bump() }
        )
        controller.setEnabled(true)
        controller.setEnabled(false)
        let deadline = ContinuousClock.now + .seconds(5)
        while releases.count < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        controller.setEnabled(false)
        try await Task.sleep(for: .milliseconds(20))
        #expect(releases.count == 1)
    }

    @Test("nil active window never expires")
    func unboundedWindow() {
        nonisolated(unsafe) var fakeNow = Date()
        let controller = DictationKeepWarmController(
            interval: 60,
            activeWindow: nil,
            isDaemonRunning: { true },
            ping: {},
            now: { fakeNow }
        )
        fakeNow = fakeNow.addingTimeInterval(365 * 24 * 3600)
        #expect(controller.withinActiveWindow)
    }
}
