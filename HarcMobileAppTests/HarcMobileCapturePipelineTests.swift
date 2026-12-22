import AVFoundation
import CryptoKit
import Foundation
import HarcAudioMobile
import HarcDomain
import XCTest
@testable import HarcMobile

final class HarcMobileCapturePipelineTests: XCTestCase {
    func testDroppedBufferBeforeCheckpointSurvivesQuotaRecovery() async throws {
        try await checkGap(
            rate: 16_000, counts: [16_000, 16_000, 16_000, 16_000, 15_999, 512],
            gapBefore: 5, expectedBoundary: 79_999, quota: 160_000
        )
    }

    func testDroppedBufferMarksFirstPostGapSampleOnNormalStop() async throws {
        try await checkGap(
            rate: 16_000, counts: [16_000, 16_000, 16_000, 16_000, 15_999, 512],
            gapBefore: 5, expectedBoundary: 79_999
        )
    }

    func testHostTimeGapOnEmptyConversionSurvivesBufferedOutput() async throws {
        try await checkGap(
            rate: 48_000, counts: [48, 3, 2_400], gapBefore: 1, expectedBoundary: 16
        )
    }

    func testHostTimeGapOnEmptyConversionSurvivesFinalDrain() async throws {
        try await checkGap(
            rate: 48_000, counts: [48, 3], gapBefore: 1, expectedBoundary: 16
        )
    }

    private func checkGap(
        rate: Double, counts: [Int], gapBefore: Int, expectedBoundary: UInt64,
        quota: UInt64? = nil
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let format = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: rate, channels: 1
        ))
        // Reference conversion uses the same accepted input, with no dropped
        // buffer and no checkpointing. Compare every sample, including the tail.
        let reference = try HarcMobileCanonicalPCMConverter(inputFormat: format)
        var buffers: [AVAudioPCMBuffer] = []
        var pcm = Data()
        for (index, count) in counts.enumerated() {
            let buffer = try makeBuffer(
                format: format, frameCount: AVAudioFrameCount(count),
                value: index < gapBefore ? 0.25 : -0.5
            )
            let converted = try reference.convert(buffer)
            if rate == 48_000 && index == gapBefore {
                XCTAssertTrue(converted.isEmpty)
            }
            pcm.append(converted)
            buffers.append(buffer)
        }
        pcm.append(try reference.finish())
        XCTAssertEqual(pcm.count / 2, Int(Double(counts.reduce(0, +)) * 16_000 / rate))
        let expected = pcm.prefix(Int(quota ?? UInt64(pcm.count)))
        let completed = expectation(description: "capture completed")
        let pipeline = try HarcMobileCapturePipeline(
            locations: HarcMobileCaptureLocations(applicationSupportRoot: root),
            producingDeviceID: DeviceID(Data(repeating: 0x57, count: 32)),
            inputFormat: format, tapFrameCapacity: 16_000,
            captureStartedAt: Date().addingTimeInterval(-6),
            captureStartedMonotonicNanoseconds: 0,
            storageAttributes: NoopStorageAttributes(),
            storageExhaustionAfterCanonicalBytesForTesting: quota
        ) { result in
            defer { completed.fulfill() }
            do {
                let master = try result.get()
                XCTAssertEqual(master.finalizationReason, quota == nil ? .userStopped : .storageExhausted)
                XCTAssertEqual(master.totalCanonicalFrames, UInt64(expected.count / 2))
                let actual = try Data(contentsOf: master.masterFileURL).dropFirst(44)
                XCTAssertTrue(actual.elementsEqual(expected))
                let hash = try CanonicalPCMHash(Data(SHA256.hash(data: expected)))
                XCTAssertEqual(master.canonicalPCMSHA256, hash)
                XCTAssertEqual(master.discontinuities.map(\.reason), quota == nil
                    ? [.bufferOverrun] : [.bufferOverrun, .writerFailure, .recovery])
                let gap = try XCTUnwrap(master.discontinuities.first)
                XCTAssertEqual(gap.affectedFrames.startFrame, expectedBoundary)
                XCTAssertEqual(gap.affectedFrames.endFrameExclusive, expectedBoundary)
                XCTAssertEqual(gap.canonicalizationPolicy, .annotateGapWithoutInsertedSilence)
            } catch {
                XCTFail("Expected a master with a gap, got \(error)")
            }
        }
        var frames = 0
        for (index, buffer) in buffers.enumerated() {
            if index == gapBefore {
                if rate == 16_000 {
                    // Too large for a handoff slot. Keep host times contiguous
                    // so the following lease's actual drop count is the signal.
                    pipeline.initialInput.offer(
                        try makeBuffer(format: format, frameCount: 16_001, value: 0.75),
                        hostTime: AVAudioTime.hostTime(forSeconds: Double(frames) / rate)
                    )
                } else {
                    frames += 4_800
                }
            }
            pipeline.initialInput.offer(
                buffer, hostTime: AVAudioTime.hostTime(forSeconds: Double(frames) / rate)
            )
            frames += Int(buffer.frameLength)
        }
        pipeline.requestFinish(reason: .userStopped)
        pipeline.start()
        let outcome = await XCTWaiter.fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(outcome, .completed)
    }

    func testQuotaInsideConvertedBufferReportsOnlyDurablePrefix() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let format = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: 16_000, channels: 1
        ))
        let meter = HarcMobileAudioLevelMeter()
        let completed = expectation(description: "writer recovered the first five seconds")
        let pipeline = try HarcMobileCapturePipeline(
            locations: HarcMobileCaptureLocations(applicationSupportRoot: root),
            producingDeviceID: DeviceID(Data(repeating: 0x57, count: 32)),
            inputFormat: format,
            tapFrameCapacity: 16_000,
            captureStartedAt: Date().addingTimeInterval(-6),
            captureStartedMonotonicNanoseconds: 0,
            levelMeter: meter,
            storageAttributes: NoopStorageAttributes(),
            storageExhaustionAfterCanonicalBytesForTesting: 160_000
        ) { result in
            defer { completed.fulfill() }
            do {
                let master = try result.get()
                XCTAssertEqual(master.finalizationReason, .storageExhausted)
                XCTAssertEqual(master.totalCanonicalFrames, 80_000)
                XCTAssertEqual(master.discontinuities.map(\.reason), [.writerFailure, .recovery])
                XCTAssertEqual(master.discontinuities.last?.affectedFrames.startFrame, 80_000)
                XCTAssertEqual(meter.durableAudioSeconds, 5)
            } catch {
                XCTFail("Expected a recovered master, got \(error)")
            }
        }

        // Queue six contiguous buffers before starting the consumer. Only the
        // first frame of the last buffer fits in the qualification quota.
        var frames = 0
        for count in [16_000, 16_000, 16_000, 16_000, 15_999, 512] {
            pipeline.initialInput.offer(
                try makeBuffer(format: format, frameCount: AVAudioFrameCount(count), value: 0.25),
                hostTime: AVAudioTime.hostTime(forSeconds: Double(frames) / 16_000)
            )
            frames += count
        }
        pipeline.requestFinish(reason: .userStopped)
        pipeline.start()
        let outcome = await XCTWaiter.fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(outcome, .completed)
    }

    @MainActor
    func testDequeuedReconfigurationCheckpointFailureReleasesEveryCaller()
        async throws
    {
        try await assertCheckpointFailureReleasesEveryCaller(cancelAtCheckpoint: false)
    }

    @MainActor
    func testCancelledReconfigurationCheckpointFailureReleasesEveryCaller()
        async throws
    {
        try await assertCheckpointFailureReleasesEveryCaller(cancelAtCheckpoint: true)
    }

    @MainActor
    private func assertCheckpointFailureReleasesEveryCaller(
        cancelAtCheckpoint: Bool
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let locations = try HarcMobileCaptureLocations(applicationSupportRoot: root)
        let format = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: 48_000,
            channels: 2
        ))
        let trace = CaptureAdmissionTrace()
        trace.mark("fixture_begin")
        defer {
            let attachment = XCTAttachment(string: trace.report())
            attachment.name = "Capture route admission timing"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let attributes = FailSecondCheckpointAttributes()
        let enqueued = expectation(description: "all route requests queued before writer starts")
        enqueued.expectedFulfillmentCount = 3
        enqueued.assertForOverFulfill = true
        let completed = expectation(description: "pipeline completed once")
        completed.assertForOverFulfill = true
        let rebuilt = expectation(description: "all route rebuild awaits returned")
        rebuilt.expectedFulfillmentCount = 3
        rebuilt.assertForOverFulfill = true
        let pipeline = try HarcMobileCapturePipeline(
            locations: locations,
            producingDeviceID: DeviceID(Data(repeating: 0x59, count: 32)),
            inputFormat: format,
            tapFrameCapacity: 4_096,
            captureStartedAt: Date(timeIntervalSince1970: 1_700_000_000),
            captureStartedMonotonicNanoseconds: 1_000_000_000,
            storageAttributes: attributes,
            reconfigurationEnqueuedForTesting: {
                trace.mark("request_enqueued")
                enqueued.fulfill()
            }
        ) { result in
            trace.mark("pipeline_completion")
            switch result {
            case .success:
                XCTFail("An empty failed capture unexpectedly produced a master")
            case .failure(let error):
                XCTAssertEqual(error as? CheckpointFault, .injected)
            }
            completed.fulfill()
        }

        // No microphone or audio buffers: initialization writes checkpoint #1;
        // the first dequeued route request forces checkpoint #2 and throws.
        // Observe admission before starting the writer: its first request is
        // in-flight at the fault while exactly two more remain queued.
        trace.mark("callers_scheduled")
        let callers = (0 ..< 3).map { ordinal in
            Task { @MainActor in
                trace.mark("caller_started_\(ordinal)")
                do {
                    _ = try await pipeline.prepareReplacementInput(
                        replacing: pipeline.initialInput,
                        inputFormat: format,
                        tapFrameCapacity: 4_096,
                        discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                            reason: .routeChanged
                        )
                    )
                    XCTFail("A failed checkpoint accepted a replacement input")
                } catch {
                    XCTAssertEqual(error as? CheckpointFault, .injected)
                }
                trace.mark("caller_returned_\(ordinal)")
                rebuilt.fulfill()
            }
        }
        // Do not await task values or use a task group: the pre-fix continuation
        // leak must fail a bounded expectation instead of hanging test teardown.
        defer { callers.forEach { $0.cancel() } }
        if cancelAtCheckpoint {
            // The fault is reached only after dequeue. Cancel on the writer
            // thread just before it throws, without racing a timer or sleeping.
            attributes.beforeFailure {
                trace.mark("checkpoint_cancellation")
                callers.forEach { $0.cancel() }
            }
        }
        trace.mark("admission_wait_begin")
        let admissionResult = await XCTWaiter.fulfillment(of: [enqueued], timeout: 5)
        trace.mark("admission_wait_end_\(admissionResult.rawValue)")
        XCTAssertEqual(admissionResult, .completed, trace.report())
        trace.mark("writer_start")
        pipeline.start()
        let result = await XCTWaiter.fulfillment(
            of: [completed, rebuilt], timeout: 5
        )
        trace.mark("release_wait_end_\(result.rawValue)")
        XCTAssertEqual(result, .completed, "Every rebuild await must terminate; \(trace.report())")
        XCTAssertEqual(attributes.checkpointApplications, 2)

        let late = expectation(description: "post-failure route request returned")
        late.assertForOverFulfill = true
        let lateCaller = Task { @MainActor in
            do {
                _ = try await pipeline.prepareReplacementInput(
                    replacing: pipeline.initialInput,
                    inputFormat: format,
                    tapFrameCapacity: 4_096,
                    discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                        reason: .routeChanged
                    )
                )
                XCTFail("A terminated pipeline accepted a replacement input")
            } catch {
                XCTAssertEqual(error as? CheckpointFault, .injected)
            }
            late.fulfill()
        }
        defer { lateCaller.cancel() }
        let lateResult = await XCTWaiter.fulfillment(of: [late], timeout: 5)
        XCTAssertEqual(lateResult, .completed)
    }

    func testReconfigurationAfterWriterFailureFailsInsteadOfWaiting()
        async throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let locations = try HarcMobileCaptureLocations(
            applicationSupportRoot: root
        )
        let format = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: 48_000,
            channels: 2
        ))
        let (results, resultContinuation) = AsyncStream<
            Result<HarcMobileFinalizedMaster, any Error>
        >.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pipeline = try HarcMobileCapturePipeline(
            locations: locations,
            producingDeviceID: DeviceID(Data(repeating: 0x58, count: 32)),
            inputFormat: format,
            tapFrameCapacity: 4_096,
            captureStartedAt: Date().addingTimeInterval(60),
            captureStartedMonotonicNanoseconds: 1_000_000_000,
            storageAttributes: NoopStorageAttributes()
        ) { result in
            resultContinuation.yield(result)
            resultContinuation.finish()
        }

        pipeline.start()
        pipeline.initialInput.offer(
            try makeBuffer(
                format: format,
                frameCount: 2_400,
                value: 0.15
            ),
            hostTime: 10_000
        )

        var iterator = results.makeAsyncIterator()
        let maybeCompletedResult = await iterator.next()
        let completedResult = try XCTUnwrap(maybeCompletedResult)
        if case .success = completedResult {
            XCTFail("Invalid writer chronology unexpectedly succeeded")
        }

        do {
            _ = try await pipeline.prepareReplacementInput(
                replacing: pipeline.initialInput,
                inputFormat: format,
                tapFrameCapacity: 4_096,
                discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                    reason: .routeChanged
                )
            )
            XCTFail("A terminated pipeline accepted a reconfiguration")
        } catch {
            XCTAssertEqual(
                error as? HarcMobileCaptureStorageError,
                .invalidCanonicalBytes
            )
        }
    }

    func testFormatChangingRouteRebuildsConverterWithoutSplittingMaster()
        async throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let locations = try HarcMobileCaptureLocations(
            applicationSupportRoot: root
        )
        let deviceID = try DeviceID(Data(repeating: 0x57, count: 32))
        let initialFormat = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: 48_000,
            channels: 2
        ))
        let replacementFormat = try XCTUnwrap(AVAudioFormat(
            standardFormatWithSampleRate: 44_100,
            channels: 1
        ))
        let oldRoute = try CaptureRouteDescriptor(
            identifier: "built-in-mic",
            name: "Built-in Microphone",
            sampleRateHz: initialFormat.sampleRate,
            channelCount: UInt32(initialFormat.channelCount)
        )
        let newRoute = try CaptureRouteDescriptor(
            identifier: "usb-mic",
            name: "USB Microphone",
            sampleRateHz: replacementFormat.sampleRate,
            channelCount: UInt32(replacementFormat.channelCount)
        )
        let (results, resultContinuation) = AsyncStream<
            Result<HarcMobileFinalizedMaster, any Error>
        >.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pipeline = try HarcMobileCapturePipeline(
            locations: locations,
            producingDeviceID: deviceID,
            inputFormat: initialFormat,
            tapFrameCapacity: 4_096,
            captureStartedAt: Date(timeIntervalSince1970: 1_700_000_000),
            captureStartedMonotonicNanoseconds: 1_000_000_000,
            storageAttributes: NoopStorageAttributes()
        ) { result in
            resultContinuation.yield(result)
            resultContinuation.finish()
        }

        pipeline.start()
        pipeline.initialInput.offer(
            try makeBuffer(
                format: initialFormat,
                frameCount: 2_400,
                value: 0.15
            ),
            hostTime: 10_000
        )
        let replacement = try await pipeline.prepareReplacementInput(
            replacing: pipeline.initialInput,
            inputFormat: replacementFormat,
            tapFrameCapacity: 4_096,
            discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                reason: .routeChanged,
                oldRoute: oldRoute,
                newRoute: newRoute
            )
        )
        let repeated = expectation(description: "stale repeated request returned")
        repeated.assertForOverFulfill = true
        let repeatedCaller = Task {
            do {
                let format = try XCTUnwrap(AVAudioFormat(
                    standardFormatWithSampleRate: 44_100,
                    channels: 1
                ))
                _ = try await pipeline.prepareReplacementInput(
                    replacing: pipeline.initialInput,
                    inputFormat: format,
                    tapFrameCapacity: 4_096,
                    discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                        reason: .routeChanged
                    )
                )
                XCTFail("A repeated request replaced a stale input generation")
            } catch {
                if let pipelineError = error as? HarcMobileCapturePipelineError,
                   case .staleInputSegment = pipelineError {
                    // The original replacement remains the writer's active input.
                } else {
                    XCTFail("Unexpected repeated-request error: \(error)")
                }
            }
            repeated.fulfill()
        }
        defer { repeatedCaller.cancel() }
        let repeatedResult = await XCTWaiter.fulfillment(of: [repeated], timeout: 5)
        XCTAssertEqual(repeatedResult, .completed)
        replacement.offer(
            try makeBuffer(
                format: replacementFormat,
                frameCount: 2_205,
                value: 0.25
            ),
            hostTime: 20_000
        )
        pipeline.requestFinish(reason: .userStopped)

        var iterator = results.makeAsyncIterator()
        let completedResult = await iterator.next()
        let result = try XCTUnwrap(completedResult)
        let master: HarcMobileFinalizedMaster
        switch result {
        case .success(let finalized):
            master = finalized
        case .failure(let error):
            XCTFail("Capture pipeline failed: \(error)")
            return
        }

        XCTAssertEqual(master.producingDeviceID, deviceID)
        XCTAssertEqual(master.finalizationReason, .userStopped)
        XCTAssertEqual(master.totalCanonicalFrames, 1_600)
        XCTAssertEqual(master.discontinuities.count, 1)
        XCTAssertEqual(master.discontinuities.first?.reason, .routeChanged)
        XCTAssertEqual(master.discontinuities.first?.oldRoute, oldRoute)
        XCTAssertEqual(master.discontinuities.first?.newRoute, newRoute)
        XCTAssertEqual(
            try Data(contentsOf: master.masterFileURL).count,
            44 + 1_600 * 2
        )
    }

    private func makeBuffer(
        format: AVAudioFormat,
        frameCount: AVAudioFrameCount,
        value: Float
    ) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ))
        buffer.frameLength = frameCount
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0 ..< Int(format.channelCount) {
            for frame in 0 ..< Int(frameCount) {
                channels[channel][frame] = value
            }
        }
        return buffer
    }
}

private struct NoopStorageAttributes:
    HarcMobileCaptureStorageAttributeApplying
{
    func applyAndVerify(
        _ policy: HarcMobileCaptureStoragePolicy,
        to url: URL
    ) throws {}
}

private enum CheckpointFault: Error, Equatable {
    case injected
}

private final class FailSecondCheckpointAttributes:
    HarcMobileCaptureStorageAttributeApplying, @unchecked Sendable
{
    private let lock = NSLock()
    private var applications = 0
    private var failureAction: (@Sendable () -> Void)?

    func beforeFailure(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        failureAction = action
        lock.unlock()
    }

    var checkpointApplications: Int {
        lock.lock()
        defer { lock.unlock() }
        return applications
    }

    func applyAndVerify(
        _ policy: HarcMobileCaptureStoragePolicy,
        to url: URL
    ) throws {
        guard url.lastPathComponent.hasSuffix(".capture.json") else { return }
        lock.lock()
        applications += 1
        let shouldFail = applications == 2
        let action = shouldFail ? failureAction : nil
        if shouldFail { failureAction = nil }
        lock.unlock()
        if shouldFail {
            action?()
            throw CheckpointFault.injected
        }
    }
}

/// Test-only, bounded monotonic trace. No I/O on the writer or admission path,
/// and no recording IDs, paths, exception text, or audio data are retained.
private final class CaptureAdmissionTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ProcessInfo.processInfo.systemUptime
    private var events: [String] = []

    func mark(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        guard events.count < 32 else { return }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        events.append("\(event) elapsed_ms=\(elapsed) main_thread=\(Thread.isMainThread)")
    }

    func report() -> String {
        lock.lock()
        defer { lock.unlock() }
        return events.joined(separator: "\n")
    }
}
