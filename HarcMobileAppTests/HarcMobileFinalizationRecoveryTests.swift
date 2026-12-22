import AVFoundation
import CryptoKit
import Foundation
import HarcAudioMobile
import HarcClientStore
import HarcDomain
import XCTest
@testable import HarcMobile

@MainActor
final class HarcMobileFinalizationRecoveryTests: XCTestCase {
    func testWriterExhaustionStopsEngineBeforeRegistrationAndAllowsImmediateRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let device = try DeviceID(Data(repeating: 0x55, count: 32))
        let store = try openStore(root, device: device)
        let activity = CaptureActivitySpy()
        let engines = [CaptureEngineSpy(), CaptureEngineSpy()]
        engines[0].secondsOnStart = 6
        engines[1].secondsOnStart = 1
        var activations = 0
        var deactivations = 0
        var registered = [HarcMobileFinalizedMaster]()
        let first = expectation(description: "writer terminated without stop")
        let second = expectation(description: "successor stopped")
        var terminals = 0
        let owner = HarcMobileCaptureCoordinator(
            producingDeviceID: device, locations: locations,
            storageExhaustionAfterCanonicalBytesForTesting: 160_000,
            hardware: .init(requestPermission: { true }, activate: { _ in
                defer { activations += 1 }
                return engines[activations]
            }, deactivate: {
                deactivations += 1
                XCTAssertEqual(try store.recordingOutboxes().count, deactivations)
            }, canStart: { true }),
            liveActivity: activity, storageAttributes: SyntheticStorageAttributes(),
            onCaptureActivityChanged: { active in
                guard !active else { return }
                terminals += 1
                (terminals == 1 ? first : second).fulfill()
            },
            onFinalized: { master in
                let engine = engines[registered.count]
                XCTAssertEqual(engine.stops, 1, "writer-led completion retained a running engine")
                XCTAssertNil(engine.input, "tap retained the terminated input")
                _ = try store.persistFinalizedCapture(
                    try HarcMobileAppModel.finalizedCapture(master), masterFileURL: master.masterFileURL
                )
                registered.append(master)
            }
        )
        await owner.start()
        let staleStop = try XCTUnwrap(activity.stop)
        let result = await XCTWaiter.fulfillment(of: [first], timeout: 5)
        XCTAssertEqual(result, .completed)
        let master = try XCTUnwrap(registered.first)
        XCTAssertEqual(owner.state, .storageExhausted(recordingUUID: master.originRecordingID.recordingUUID))
        XCTAssertEqual(master.totalCanonicalFrames, 80_000)
        let pcm = try Data(contentsOf: master.masterFileURL).dropFirst(44)
        XCTAssertEqual(try CanonicalPCMHash(Data(SHA256.hash(data: pcm))), master.canonicalPCMSHA256)
        XCTAssertEqual(engines[0].stops, 1)
        XCTAssertEqual(activity.finishes, 1)

        await owner.start()
        staleStop()
        XCTAssertEqual(engines[1].stops, 0, "a retired activity stopped its successor")
        owner.stop()
        let restarted = await XCTWaiter.fulfillment(of: [second], timeout: 5)
        XCTAssertEqual(restarted, .completed)
        XCTAssertEqual(terminals, 2)
        XCTAssertEqual(activity.finishes, 2)
        XCTAssertEqual(deactivations, 2)
        XCTAssertEqual(engines[1].stops, 1)
        XCTAssertEqual(try store.recordingOutboxes().count, 2)
        XCTAssertTrue(try HarcMobileAppModel.recoverCaptures(
            store: store, locations: locations, attributes: SyntheticStorageAttributes()
        ).isEmpty)
    }

    func testRouteRebuildWriterFailureBeforeAndAfterAudioCheckpoint() async throws {
        for hasAudio in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
            let engine = CaptureEngineSpy()
            engine.secondsOnStart = hasAudio ? 5 : 0
            let replacement = CaptureEngineSpy()
            let activity = CaptureActivitySpy()
            var deactivations = 0
            var registered = [HarcMobileFinalizedMaster]()
            let terminal = expectation(description: "writer fault terminated once")
            let owner = HarcMobileCaptureCoordinator(
                producingDeviceID: try DeviceID(Data(repeating: 0x56, count: 32)), locations: locations,
                hardware: .init(requestPermission: { true }, activate: { initial in
                    initial ? engine : replacement
                }, deactivate: { deactivations += 1 }, canStart: { true }),
                liveActivity: activity, storageAttributes: FailRouteCheckpoint(hasAudio: hasAudio),
                onCaptureActivityChanged: { if !$0 { terminal.fulfill() } },
                onFinalized: { registered.append($0) }
            )
            await owner.start()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
            let result = await XCTWaiter.fulfillment(of: [terminal], timeout: 5)
            XCTAssertEqual(result, .completed)
            XCTAssertEqual(deactivations, 1)
            XCTAssertEqual(activity.finishes, 1)
            XCTAssertEqual(engine.stops, 1)
            XCTAssertNil(engine.input)
            XCTAssertNil(replacement.input)
            if hasAudio {
                let master = try XCTUnwrap(registered.first)
                XCTAssertEqual(registered.count, 1)
                XCTAssertEqual(master.totalCanonicalFrames, 80_000)
                XCTAssertEqual(master.finalizationReason, .writerFailure)
                guard case .failed(let message) = owner.state else {
                    return XCTFail("Recovered writer failure was presented as a complete save")
                }
                XCTAssertTrue(message.contains("last save"))
            } else {
                XCTAssertTrue(registered.isEmpty)
                guard case .failed = owner.state else { return XCTFail("No durable audio") }
            }
        }
    }

    func testFailedEngineStartRemovesInstalledTapAndAbandonsEmptyWriter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let engine = CaptureEngineSpy()
        engine.failToStart = true
        let activity = CaptureActivitySpy()
        var deactivations = 0
        let owner = HarcMobileCaptureCoordinator(
            producingDeviceID: try DeviceID(Data(repeating: 0x57, count: 32)), locations: locations,
            hardware: .init(requestPermission: { true }, activate: { _ in engine },
                            deactivate: { deactivations += 1 }, canStart: { true }),
            liveActivity: activity, storageAttributes: SyntheticStorageAttributes(),
            onFinalized: { _ in XCTFail("Empty master") }
        )
        await owner.start()
        guard case .failed = owner.state else { return XCTFail("Expected failed start") }
        XCTAssertEqual(deactivations, 1)
        XCTAssertEqual(engine.stops, 1)
        XCTAssertNil(engine.input)
        XCTAssertNil(activity.stop)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: locations.active.path).isEmpty)
    }

    func testBlockedWriterSetupCannotStartAfterLockAndLeavesMainActorResponsive() async throws {
        try await verifyInterruptedSetup { engine, _, _ in engine.canStart = false }
    }

    func testReturningToForegroundCannotReactivateAnInvalidatedSetup() async throws {
        try await verifyInterruptedSetup { _, owner, _ in owner.invalidatePendingStart() }
    }

    func testCancelledSetupAbandonsEmptyWriterWithoutStartingEngine() async throws {
        try await verifyInterruptedSetup { _, _, task in task.cancel() }
    }

    private func verifyInterruptedSetup(
        interrupt: (CaptureEngineSpy, HarcMobileCaptureCoordinator, Task<Void, Never>) -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let engine = CaptureEngineSpy()
        let entered = expectation(description: "setup admitted")
        let gate = BlockedStorage(entered: entered)
        defer { gate.resume() }
        var deactivations = 0
        let owner = HarcMobileCaptureCoordinator(
            producingDeviceID: try DeviceID(Data(repeating: 0x5A, count: 32)), locations: locations,
            hardware: .init(requestPermission: { true }, activate: { _ in engine },
                            deactivate: { deactivations += 1 }, canStart: { engine.canStart }),
            liveActivity: CaptureActivitySpy(), storageAttributes: gate,
            onFinalized: { _ in XCTFail("Interrupted setup must not finalize") }
        )
        let start = Task { await owner.start() }
        let admission = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(admission, .completed)
        XCTAssertEqual(owner.state, .starting)
        interrupt(engine, owner, start)
        await owner.start() // A second Start cannot replace a preparing capture.
        gate.resume()
        await start.value
        guard case .failed = owner.state else { return XCTFail("Expected unavailable setup") }
        XCTAssertEqual(deactivations, 1)
        XCTAssertEqual(engine.stops, 0)
        XCTAssertNil(engine.input)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: locations.active.path).isEmpty)
    }

    func testRegistrationBlocksRestartAndDeactivationButNotMainActor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let device = try DeviceID(Data(repeating: 0x5B, count: 32))
        let store = try openStore(root, device: device)
        let engine = CaptureEngineSpy()
        engine.secondsOnStart = 1
        let entered = expectation(description: "registration admitted")
        let terminal = expectation(description: "registered")
        let gate = BlockedStorage(entered: entered)
        defer { gate.resume() }
        let storage = HarcMobileStorageWorker()
        var deactivations = 0
        let owner = HarcMobileCaptureCoordinator(
            producingDeviceID: device, locations: locations,
            hardware: .init(requestPermission: { true }, activate: { _ in engine },
                            deactivate: { deactivations += 1 }, canStart: { true }),
            liveActivity: CaptureActivitySpy(), storageAttributes: SyntheticStorageAttributes(),
            storage: storage,
            onCaptureActivityChanged: { if !$0 { terminal.fulfill() } },
            onFinalized: { master in
                try await storage.perform {
                    gate.blockOnce()
                    _ = try store.persistFinalizedCapture(
                        HarcMobileAppModel.finalizedCapture(master), masterFileURL: master.masterFileURL
                    )
                }
            }
        )
        await owner.start()
        owner.stop()
        let admission = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(admission, .completed)
        let before = ContinuousClock.now
        var lastTick = before
        var longestTick = Duration.zero
        for _ in 0 ..< 50 {
            try await Task.sleep(for: .milliseconds(20))
            let tick = ContinuousClock.now
            longestTick = max(longestTick, lastTick.duration(to: tick))
            lastTick = tick
        }
        print("main actor registration stall=\(before.duration(to: .now)) max tick=\(longestTick)")
        let attempt = ContinuousClock.now
        await owner.start()
        XCTAssertEqual(owner.state, .stopping)
        XCTAssertEqual(deactivations, 0)
        XCTAssertEqual(engine.stops, 1)
        XCTAssertNil(engine.input)
        let gap = attempt.duration(to: .now)
        print("main actor refused second Start in \(gap) while registration blocked")
        XCTAssertLessThan(gap, .milliseconds(100))
        gate.resume()
        let completion = await XCTWaiter.fulfillment(of: [terminal], timeout: 5)
        XCTAssertEqual(completion, .completed)
        XCTAssertEqual(deactivations, 1)
        XCTAssertEqual(try store.recordingOutboxes().count, 1)
    }

    func testEncodingYieldsBetweenChunksAndRevalidatesExistingChunkOnResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let started = Date(timeIntervalSince1970: 1_900_000_000)
        let writer = try HarcMobileDurableMasterWriter(
            locations: locations, producingDeviceID: DeviceID(Data(repeating: 0x5C, count: 32)),
            captureStartedAt: started, captureStartedMonotonicNanoseconds: 1_000,
            attributes: SyntheticStorageAttributes()
        )
        try writer.appendCanonicalPCM(
            Data(repeating: 0, count: 32_000 * 61), endedAt: started.addingTimeInterval(61),
            endedMonotonicNanoseconds: 61_000_001_000
        )
        let master = try writer.finalize(reason: .userStopped)
        let gate = HarcMobileEncodingGate()
        let encoder = HarcMobileALACChunkEncoder()
        var checks = 0
        do {
            _ = try encoder.encode(master, locations: locations, attributes: SyntheticStorageAttributes()) {
                checks += 1
                if checks == 2 { gate.setActive(true) }
                try gate.check()
            }
            XCTFail("Second chunk started during capture")
        } catch HarcMobileEncodingGate.Paused.captureActive {}
        XCTAssertEqual(checks, 2)
        let first = locations.encodedChunkURL(recordingUUID: master.originRecordingID.recordingUUID, chunkIndex: 0)
        let second = locations.encodedChunkURL(recordingUUID: master.originRecordingID.recordingUUID, chunkIndex: 1)
        let retained = try Data(contentsOf: first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        gate.setActive(false)
        let chunks = try encoder.encode(
            master, locations: locations, attributes: SyntheticStorageAttributes(), beforeChunk: gate.check
        )
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks.map(\.canonicalFrameCount), [960_000, 16_000])
        XCTAssertEqual(try Data(contentsOf: first), retained)
        XCTAssertEqual(chunks.first?.encodedSHA256, Data(SHA256.hash(data: retained)))
    }

    func testRelaunchRegistersFinalizedMasterAfterCallbackWasNeverRunExactlyOnce() async throws {
        try await withFinalized { root, locations, master in
            let store = try self.openStore(root, device: master.producingDeviceID)
            XCTAssertTrue(try store.recordingOutboxes().isEmpty)
            XCTAssertEqual(try HarcMobileAppModel.recoverCaptures(
                store: store, locations: locations, attributes: SyntheticStorageAttributes()
            ), [master])
            let reopened = try self.openStore(root, device: master.producingDeviceID)
            XCTAssertTrue(try HarcMobileAppModel.recoverCaptures(
                store: reopened, locations: locations, attributes: SyntheticStorageAttributes()
            ).isEmpty)
            XCTAssertEqual(try reopened.recordingOutboxes().count, 1)
            let local = try HarcMobileLocalRecording.load(from: reopened)
            XCTAssertEqual(local.count, 1)
            XCTAssertEqual(local.first?.masterFileURL, master.masterFileURL)
            XCTAssertEqual(local.first?.transferState, .localOnly)
        }
    }

    func testFailedOutboxCallbackStillDeactivatesAndRelaunchRecoversMaster() async throws {
        try await withFinalized { root, locations, master in
            let store = try self.openStore(root, device: master.producingDeviceID)
            var deactivated = false
            do {
                try await HarcMobileCaptureCoordinator.persistBeforeDeactivating(
                    master, persist: { _ in throw Failure.store }, deactivate: { deactivated = true }
                )
                XCTFail("Failed registration must be reported")
            } catch Failure.store {}
            XCTAssertTrue(deactivated)
            XCTAssertTrue(try store.recordingOutboxes().isEmpty)
            _ = try HarcMobileAppModel.recoverCaptures(
                store: store, locations: locations, attributes: SyntheticStorageAttributes()
            )
            XCTAssertEqual(try HarcMobileLocalRecording.load(from: store).count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: master.masterFileURL.path))
            XCTAssertNil(try store.verifiedRecordingReceipt(for: master.originRecordingID))
            XCTAssertNil(try store.cleanupIntent(for: master.originRecordingID))
        }
    }

    func testDeactivationFailureCannotPreventDurableOutboxRegistration() async throws {
        try await withFinalized { root, locations, master in
            let store = try self.openStore(root, device: master.producingDeviceID)
            do {
                try await HarcMobileCaptureCoordinator.persistBeforeDeactivating(
                    master,
                    persist: {
                        _ = try store.persistFinalizedCapture(
                            try HarcMobileAppModel.finalizedCapture($0), masterFileURL: $0.masterFileURL
                        )
                    },
                    deactivate: {
                        XCTAssertEqual(try store.recordingOutboxes().count, 1)
                        throw Failure.audioSession
                    }
                )
                XCTFail("Failed deactivation must be reported")
            } catch Failure.audioSession {}
            XCTAssertTrue(try HarcMobileAppModel.recoverCaptures(
                store: store, locations: locations, attributes: SyntheticStorageAttributes()
            ).isEmpty)
            XCTAssertEqual(try HarcMobileLocalRecording.load(from: store).count, 1)
            XCTAssertNil(try store.verifiedRecordingReceipt(for: master.originRecordingID))
        }
    }

    func testMixedOrphansPreserveHealthyLibraryAndCaptureReadiness() async throws {
        try await withFinalized { root, locations, healthy in
            let store = try self.openStore(root, device: healthy.producingDeviceID)
            _ = try store.persistFinalizedCapture(
                try HarcMobileAppModel.finalizedCapture(healthy), masterFileURL: healthy.masterFileURL
            )
            let orphan = try self.finalize(locations, device: healthy.producingDeviceID)
            var rejected: [URL] = []
            // Each invalid artifact is preserved and excluded independently.
            for mutation in 0 ..< 5 {
                let device = mutation == 3
                    ? try DeviceID(Data(repeating: 0x52, count: 32))
                    : healthy.producingDeviceID
                let bad = try self.finalize(locations, device: device)
                let metadata = locations.finalized.appendingPathComponent(
                    bad.originRecordingID.recordingUUID.uuidString.lowercased() + ".capture.json"
                )
                if mutation == 0 {
                    try Data("malformed".utf8).write(to: metadata)
                } else if mutation == 1 {
                    try FileManager.default.removeItem(at: bad.masterFileURL)
                } else if mutation == 2 {
                    var bytes = try Data(contentsOf: bad.masterFileURL)
                    bytes[44] ^= 1
                    try bytes.write(to: bad.masterFileURL)
                } else if mutation == 4 {
                    // Valid WAV/hash and independently valid discontinuities,
                    // but transfer-domain admission rejects their ordering.
                    let reversed = try [UInt64(1_500), 1_100].map {
                        try CaptureDiscontinuity(
                            recordingID: bad.originRecordingID, monotonicTimeNanoseconds: $0,
                            wallTime: bad.captureStartedAt, reason: .routeChanged,
                            affectedFrames: CanonicalFrameRange(startFrame: 0, endFrameExclusive: 1),
                            canonicalizationPolicy: .annotateGapWithoutInsertedSilence
                        )
                    }
                    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
                    object["discontinuities"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reversed))
                    try JSONSerialization.data(withJSONObject: object).write(to: metadata)
                }
                rejected.append(metadata)
            }
            let filesBefore = try self.captureFileBytes(locations)
            let model = HarcMobileAppModel()
            let recovered = try await model.prepareLocalCapture(
                store: store, locations: locations, attributes: SyntheticStorageAttributes()
            )
            XCTAssertTrue(recovered.contains(orphan))
            XCTAssertEqual(Set(model.rejectedCaptureMetadataFiles.map { $0.resolvingSymlinksInPath() }),
                           Set(rejected.map { $0.resolvingSymlinksInPath() }))
            XCTAssertEqual(model.captureCoordinator?.state, .idle)
            let local = try HarcMobileLocalRecording.load(from: store)
            XCTAssertTrue(local.contains { $0.masterFileURL == healthy.masterFileURL })
            XCTAssertTrue(local.contains { $0.masterFileURL == orphan.masterFileURL })
            XCTAssertEqual(local.count, 2)
            XCTAssertEqual(try self.captureFileBytes(locations), filesBefore)
            for metadata in rejected {
                XCTAssertTrue(FileManager.default.fileExists(atPath: metadata.path))
            }
            let before = try store.recordingOutboxes().count
            let secondPass = try await model.prepareLocalCapture(
                store: store, locations: locations, attributes: SyntheticStorageAttributes()
            )
            XCTAssertTrue(secondPass.isEmpty)
            XCTAssertEqual(try store.recordingOutboxes().count, before)
            XCTAssertEqual(model.captureCoordinator?.state, .idle)
        }
    }

    private func captureFileBytes(_ locations: HarcMobileCaptureLocations) throws -> [URL: Data] {
        let files = try FileManager.default.contentsOfDirectory(
            at: locations.finalized, includingPropertiesForKeys: nil
        )
        return try Dictionary(uniqueKeysWithValues: files.map { ($0, try Data(contentsOf: $0)) })
    }

    private func finalize(
        _ locations: HarcMobileCaptureLocations, device: DeviceID
    ) throws -> HarcMobileFinalizedMaster {
        let started = Date(timeIntervalSince1970: 1_900_000_000)
        let writer = try HarcMobileDurableMasterWriter(
            locations: locations, producingDeviceID: device,
            captureStartedAt: started, captureStartedMonotonicNanoseconds: 1_000,
            attributes: SyntheticStorageAttributes()
        )
        try writer.appendCanonicalPCM(Data([1, 2, 3, 4, 5, 6, 7, 8]),
                                      endedAt: started.addingTimeInterval(1),
                                      endedMonotonicNanoseconds: 2_000)
        return try writer.finalize(reason: .userStopped)
    }

    private enum Failure: Error { case store, audioSession }

    private func openStore(_ root: URL, device: DeviceID) throws -> HarcTransferStore {
        try HarcTransferStore(rootDirectory: root, installationDeviceID: device,
                              storageAttributes: SyntheticStorageAttributes())
    }

    private func withFinalized(
        _ body: @MainActor (URL, HarcMobileCaptureLocations, HarcMobileFinalizedMaster) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let started = Date(timeIntervalSince1970: 1_900_000_000)
        let writer = try HarcMobileDurableMasterWriter(
            locations: locations, producingDeviceID: DeviceID(Data(repeating: 0x51, count: 32)),
            captureStartedAt: started, captureStartedMonotonicNanoseconds: 1_000,
            attributes: SyntheticStorageAttributes()
        )
        try writer.appendCanonicalPCM(Data([1, 2, 3, 4, 5, 6, 7, 8]),
                                      endedAt: started.addingTimeInterval(1),
                                      endedMonotonicNanoseconds: 2_000)
        try await body(root, locations, writer.finalize(reason: .userStopped))
    }
}

private struct SyntheticStorageAttributes:
    HarcMobileCaptureStorageAttributeApplying, ClientStoreStorageAttributeApplying
{
    func applyAndVerify(_: HarcMobileCaptureStoragePolicy, to _: URL) throws {}
    func isProtectedDataAvailable(for _: ClientStoreStoragePolicy) -> Bool { true }
    func applyAndVerify(_: ClientStoreStoragePolicy, to _: ClientStoreStorageArtifact) throws {}
}

@MainActor
private final class CaptureEngineSpy: NSObject, HarcMobileCaptureEngine {
    let captureFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    var input: HarcMobileCaptureInput?
    var stops = 0
    var secondsOnStart = 0
    var failToStart = false
    var canStart = true

    func startCapture(input: HarcMobileCaptureInput, format: AVAudioFormat) throws {
        self.input = input
        if failToStart { throw CocoaError(.fileReadUnknown) }
        // Fill at most six preallocated slots synchronously before the writer
        // starts. A contended real-time offer is allowed to drop, not block.
        try offer(seconds: secondsOnStart)
    }

    func stopCapture() {
        stops += 1
        input = nil
    }

    func offer(seconds: Int) throws {
        let input = try XCTUnwrap(input)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        let data = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0 ..< 16_000 { data[0][frame] = 0.125 }
        let start = mach_absolute_time()
        for second in 0 ..< seconds {
            input.offer(buffer, hostTime: start + AVAudioTime.hostTime(forSeconds: Double(second)))
        }
    }
}

@MainActor
private final class CaptureActivitySpy: HarcMobileCaptureActivity {
    var stop: (() -> Void)?
    var finishes = 0

    func start(startedAt: Date, durableSeconds: @escaping () -> Double, stop: @escaping () -> Void) {
        self.stop = stop
    }

    func finish() {
        finishes += 1
        stop = nil
    }
}

private final class FailRouteCheckpoint: HarcMobileCaptureStorageAttributeApplying, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int

    init(hasAudio: Bool) { remaining = hasAudio ? 3 : 2 }

    func applyAndVerify(_ policy: HarcMobileCaptureStoragePolicy, to url: URL) throws {
        guard url.lastPathComponent.hasSuffix(".capture.json") else { return }
        try lock.withLock {
            remaining -= 1
            if remaining == 0 { throw CocoaError(.fileWriteUnknown) }
        }
    }
}

private final class BlockedStorage: HarcMobileCaptureStorageAttributeApplying, @unchecked Sendable {
    private let entered: XCTestExpectation
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var started = false

    init(entered: XCTestExpectation) { self.entered = entered }

    func blockOnce() {
        XCTAssertFalse(Thread.isMainThread)
        let first = lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
        guard first else { return }
        entered.fulfill()
        XCTAssertEqual(semaphore.wait(timeout: .now() + 5), .success)
    }

    func resume() { semaphore.signal() }

    func applyAndVerify(_ policy: HarcMobileCaptureStoragePolicy, to url: URL) throws {
        blockOnce()
    }
}
