#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HarcCore

@Suite("Automatic local hang diagnostics")
struct HarcHangMonitorTests {
    @Test func responsiveHeartbeatsNeverCaptureAndOnlyOnePingIsPending() throws {
        var detector = HarcHangDetector()
        let token = try ping(detector.tick(at: 0))
        #expect(isNone(detector.tick(at: 0.5)))
        #expect(isNone(detector.tick(at: 1)))
        #expect(detector.acknowledge(token: token, at: 1.1) == nil)
        _ = try ping(detector.tick(at: 1.5))
        #expect(isNone(detector.tick(at: 2)))
    }

    @Test func sustainedStallCapturesOnceAndMeasuresRecovery() throws {
        var detector = HarcHangDetector()
        let token = try ping(detector.tick(at: 0))
        for value in [0.5, 1, 1.5] { #expect(isNone(detector.tick(at: value))) }
        let incident = try capture(detector.tick(at: 2))
        for value in stride(from: 2.5, through: 10, by: 0.5) {
            #expect(isNone(detector.tick(at: value)))
        }
        let acknowledgement = detector.acknowledge(token: token, at: 10.1)
        let recovered = try #require(acknowledgement)
        #expect(recovered.id == incident.id)
        #expect(recovered.duration == 10.1)
    }

    @Test func sleepAndSchedulerGapsInvalidateOldHeartbeats() throws {
        var detector = HarcHangDetector()
        let old = try ping(detector.tick(at: 0))
        _ = detector.reset()
        let new = try ping(detector.tick(at: 100))
        #expect(detector.acknowledge(token: old, at: 100.1) == nil)
        #expect(isNone(detector.tick(at: 100.5)))
        #expect(detector.acknowledge(token: new, at: 100.6) == nil)
        _ = try ping(detector.tick(at: 101))
        if case .interrupted(nil) = detector.tick(at: 200) {} else { Issue.record("Scheduling gap was counted as a UI stall") }
        _ = try ping(detector.tick(at: 200.5))
    }

    @Test func rateBudgetSurvivesResetAndExpiresAfterAnHour() throws {
        var detector = HarcHangDetector()
        for index in 0..<6 {
            _ = detector.reset()
            let base = Double(index * 61)
            _ = try ping(detector.tick(at: base))
            for delta in [0.5, 1, 1.5] { _ = detector.tick(at: base + delta) }
            _ = try capture(detector.tick(at: base + 2))
        }
        _ = detector.reset()
        _ = try ping(detector.tick(at: 366))
        for time in [366.5, 367, 367.5, 368, 368.5] { #expect(isNone(detector.tick(at: time))) }
        _ = detector.reset()
        _ = try ping(detector.tick(at: 3_602))
        for time in [3_602.5, 3_603, 3_603.5] { _ = detector.tick(at: time) }
        _ = try capture(detector.tick(at: 3_604))
    }

    @Test func cooldownSuppressesAnotherStallRatherThanRetryingItLater() throws {
        var detector = HarcHangDetector()
        let token = try ping(detector.tick(at: 0))
        for time in [0.5, 1, 1.5] { _ = detector.tick(at: time) }
        _ = try capture(detector.tick(at: 2))
        _ = detector.acknowledge(token: token, at: 2.1)
        _ = try ping(detector.tick(at: 2.5))
        for time in stride(from: 3.0, through: 65, by: 0.5) { #expect(isNone(detector.tick(at: time))) }
    }

    @Test func reportsRetainOriginalMetadataRecoveryAndPrivatePermissions() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = HarcHangReportStore(directory: fixture.root) { url, _ in
            try Data("main thread blocked in fixture".utf8).write(to: url)
            return "captured"
        }
        var report = makeReport()
        report.appVersion = "fixture-version"
        report.residentMemoryBytes = 123
        try store.capture(report, cancellation: HarcHangCancellation())
        try store.end(id: report.id, duration: 10, reason: "responsive")
        let saved = try fixture.read(report.id)
        #expect(saved.appVersion == "fixture-version")
        #expect(saved.residentMemoryBytes == 123)
        #expect(saved.samplerStatus == "captured")
        #expect(saved.recoveredAfterSeconds == 10)
        #expect(saved.lastResponsiveContext.capture == .recording)
        #expect(saved.lastResponsiveContext.recordingElapsedSeconds == 2_160)
        #expect(try FileManager.default.attributesOfItem(atPath: fixture.root.path)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: fixture.json(report.id).path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func samplerFailureStillLeavesActionableMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = HarcHangReportStore(directory: fixture.root) { _, _ in throw CocoaError(.executableNotLoadable) }
        let report = makeReport()
        try store.capture(report, cancellation: HarcHangCancellation())
        try store.end(id: report.id, duration: nil, reason: "system-sleep")
        let saved = try fixture.read(report.id)
        #expect(saved.samplerStatus == "launch-failed")
        #expect(saved.endReason == "system-sleep")
        #expect(saved.recoveredAfterSeconds == nil)
    }

    @Test func oversizedSampleIsCapped() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = HarcHangReportStore(directory: fixture.root) { url, _ in
            try Data(repeating: 65, count: HarcHangReportStore.maximumSampleBytes + 100).write(to: url)
            return "captured"
        }
        let report = makeReport()
        try store.capture(report, cancellation: HarcHangCancellation())
        let size = try FileManager.default.attributesOfItem(atPath: fixture.sample(report.id).path)[.size] as? Int
        #expect(size == HarcHangReportStore.maximumSampleBytes)
        #expect(try fixture.read(report.id).samplerStatus == "size-limit")
    }

    @Test func retentionOnlyRemovesOldOwnedReportsAndPreservesUnrelatedFiles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = HarcHangReportStore(directory: fixture.root)
        try store.prepareDirectory()
        let unrelated = fixture.root.appending(path: "keep.txt")
        try Data("preserve".utf8).write(to: unrelated)
        var ids: [UUID] = []
        for index in 0..<12 {
            let id = UUID()
            ids.append(id)
            for url in [fixture.json(id), fixture.sample(id)] {
                try Data("fixture".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: url.path)
            }
        }
        try store.prune()
        #expect(!FileManager.default.fileExists(atPath: fixture.json(ids[0]).path))
        #expect(!FileManager.default.fileExists(atPath: fixture.sample(ids[1]).path))
        #expect(FileManager.default.fileExists(atPath: fixture.json(ids[11]).path))
        #expect(try String(contentsOf: unrelated, encoding: .utf8) == "preserve")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).count == 21)
    }

    @Test func retentionAlsoEnforcesTheTotalByteLimit() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = HarcHangReportStore(directory: fixture.root)
        try store.prepareDirectory()
        for _ in 0..<3 {
            let url = fixture.sample(UUID())
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(HarcHangReportStore.maximumTotalBytes / 2))
            try handle.close()
        }
        try store.prune()
        let files = try FileManager.default.contentsOfDirectory(at: fixture.root, includingPropertiesForKeys: nil)
        #expect(files.count == 2)
    }

    @Test func cancellationBeforeCaptureProducesNoIncident() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cancellation = HarcHangCancellation()
        cancellation.cancel()
        let store = HarcHangReportStore(directory: fixture.root) { _, _ in Issue.record("Cancelled sampler launched"); return "unexpected" }
        try store.capture(makeReport(), cancellation: cancellation)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
    }

    @Test func symlinkedDirectoryAndFilesAreNeverFollowedOrPruned() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let target = fixture.root.appending(path: "outside.txt")
        try Data("preserve".utf8).write(to: target)
        let linkedRoot = fixture.root.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: fixture.root)
        #expect(throws: (any Error).self) { try HarcHangReportStore(directory: linkedRoot).prepareDirectory() }
        let report = makeReport()
        try FileManager.default.createSymbolicLink(at: fixture.json(report.id), withDestinationURL: target)
        let store = HarcHangReportStore(directory: fixture.root)
        #expect(throws: (any Error).self) { try store.capture(report, cancellation: HarcHangCancellation()) }
        try store.prune()
        #expect(try String(contentsOf: target, encoding: .utf8) == "preserve")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.json(report.id).path) == target.path)
    }

    private func ping(_ action: HarcHangDetector.Action) throws -> UUID {
        guard case .ping(let token) = action else { throw FixtureError.expectedPing }
        return token
    }
    private func capture(_ action: HarcHangDetector.Action) throws -> HarcHangDetector.Incident {
        guard case .capture(let incident) = action else { throw FixtureError.expectedCapture }
        return incident
    }
    private func isNone(_ action: HarcHangDetector.Action) -> Bool { if case .none = action { true } else { false } }
    private enum FixtureError: Error { case expectedPing, expectedCapture }
    private func makeReport() -> HarcHangReport {
        HarcHangReport(id: UUID(), detectedAt: Date(), observedStallSeconds: 2,
                      lastResponsiveContext: HarcHangContext(role: .client, capture: .recording, recordingElapsedSeconds: 2_160),
                      contextAgeSeconds: 2.5)
    }
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "harc-hangs-\(UUID())", directoryHint: .isDirectory)
        init() throws {}
        func remove() { try? FileManager.default.removeItem(at: root) }
        func json(_ id: UUID) -> URL { root.appending(path: "hang-\(id.uuidString).json") }
        func sample(_ id: UUID) -> URL { root.appending(path: "hang-\(id.uuidString).sample.txt") }
        func read(_ id: UUID) throws -> HarcHangReport {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(HarcHangReport.self, from: Data(contentsOf: json(id)))
        }
    }
}
#endif
