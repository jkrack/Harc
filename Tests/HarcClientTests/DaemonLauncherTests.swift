import Foundation
import Testing
import HarcCore
@testable import HarcClient

@Suite("DaemonLauncher lifecycle", .timeLimit(.minutes(1)))
struct DaemonLauncherTests {
    @Test("helper reuse requires actual matching engine identity")
    func engineIdentity() throws {
        let old = DaemonStatus(version: "0.14.22", modelLoaded: true, uptimeSeconds: 10)
        #expect(throws: ClientError.self) { try DaemonLauncher.validateEngine(old, requested: "apple") }
        var current = old
        current.sttModelID = "apple-speech-transcriber"
        try DaemonLauncher.validateEngine(current, requested: "apple")
        #expect(throws: ClientError.self) { try DaemonLauncher.validateEngine(current, requested: "v2") }
        current.sttModelID = "parakeet-tdt-0.6b-v2"
        try DaemonLauncher.validateEngine(current, requested: "v2")
    }

    private func fixture(script: String) throws -> (URL, DaemonLauncher) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("harc-launcher-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let binary = root.appendingPathComponent("fake-daemon")
        try Data(("#!/bin/sh\n" + script).utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return (root, DaemonLauncher(binaryURL: binary,
                                    socketPath: root.appendingPathComponent("socket").path,
                                    logURL: root.appendingPathComponent("launch.log")))
    }

    private func withFixture(
        script: String,
        _ body: (URL, DaemonLauncher) async throws -> Void
    ) async throws {
        let (root, launcher) = try fixture(script: script)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try await body(root, launcher)
        } catch {
            await launcher.stop()
            throw error
        }
        await launcher.stop()
    }

    private func waitForLaunch(in root: URL) async throws {
        let log = root.appendingPathComponent("launch.log")
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            // Read the marker even if this task resumed after the deadline.
            // The watchdog should catch a missing child, not a delayed poll.
            let marker = (try? String(contentsOf: log, encoding: .utf8))?
                .split(separator: "\n").contains("launched") == true
            if marker { return }
            if ContinuousClock.now >= deadline {
                try #require(marker, "fake daemon did not write its launch marker")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("concurrent waiters share one child; cancellation and stop invalidate waits")
    func sharedLaunch() async throws {
        try await withFixture(script: "echo launched\nexec /bin/sleep 30\n") { root, launcher in
            let first = Task { try await launcher.ensureRunning() }
            defer { first.cancel() }
            try await waitForLaunch(in: root)
            let others = (0..<6).map { _ in Task { try await launcher.ensureRunning() } }
            defer { others.forEach { $0.cancel() } }
            // Allow every waiter to enter the polling phase while no socket exists.
            try await Task.sleep(for: .milliseconds(400))
            first.cancel()
            do {
                _ = try await first.value
                Issue.record("cancelled startup returned success")
            } catch is CancellationError {} catch { Issue.record("unexpected error: \(error)") }
            let launches = try String(contentsOf: root.appendingPathComponent("launch.log"), encoding: .utf8)
            #expect(launches.split(separator: "\n").count == 1)
            await launcher.stop()
            for task in others {
                do {
                    _ = try await task.value
                    Issue.record("stopped startup returned success")
                } catch is CancellationError {} catch { Issue.record("unexpected error: \(error)") }
            }
        }
    }

    @Test("already cancelled startup never launches a child")
    func cancelledBeforeLaunch() async throws {
        let (root, launcher) = try fixture(script: "echo launched\nexit 0\n")
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await launcher.ensureRunning()
        }
        do {
            _ = try await task.value
            Issue.record("cancelled startup returned success")
        } catch is CancellationError {} catch { Issue.record("unexpected error: \(error)") }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("launch.log").path))
        await launcher.stop()
    }

    @Test("liveness probe never launches the helper")
    func livenessProbeDoesNotLaunch() async throws {
        let (root, launcher) = try fixture(script: "echo launched\nexit 0\n")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(!(await launcher.isRunningAndResponsive()))
        #expect(!FileManager.default.fileExists(
            atPath: root.appendingPathComponent("launch.log").path
        ))
        await launcher.stop()
    }

    @Test("early child exit fails promptly and a later request can retry")
    func earlyExit() async throws {
        try await withFixture(script: "echo launched\nexit 7\n") { root, launcher in
            for _ in 0..<2 {
                let began = ContinuousClock.now
                do {
                    _ = try await launcher.ensureRunning()
                    Issue.record("exited child returned success")
                } catch ClientError.daemonLaunchFailed(let reason) {
                    #expect(reason == "exited before becoming responsive (status 7)")
                } catch {
                    Issue.record("unexpected error: \(error)")
                }
                // Keep a backstop below the launcher's 60-second readiness
                // timeout, without making two process launches share one budget.
                #expect(began.duration(to: .now) < .seconds(20))
            }
            let launches = try String(contentsOf: root.appendingPathComponent("launch.log"), encoding: .utf8)
            #expect(launches.split(separator: "\n").count == 2)
        }
    }
}
