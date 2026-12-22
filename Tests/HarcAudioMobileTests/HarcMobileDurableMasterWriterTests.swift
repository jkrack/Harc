import CryptoKit
import Foundation
import HarcDomain
import HarcTransfer
import Testing
@testable import HarcAudioMobile

@Suite("Mobile durable canonical master")
struct HarcMobileDurableMasterWriterTests {
    @Test("finalized metadata survives the filesystem-to-outbox crash window")
    func finalizedRegistrationRecovery() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let master = try fixture.finalized()
        // This is the old bootstrap's entire recovery input: finalize removed
        // the Active checkpoint before any application/store callback ran.
        #expect(try HarcMobileCaptureRecovery.recoverDurablePrefixes(
            locations: fixture.locations, attributes: NoopStorageAttributes()
        ).isEmpty)
        let recovered = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID,
            registeredOrigins: [], attributes: NoopStorageAttributes()
        )
        #expect(recovered.masters == [master])
        #expect(recovered.rejectedMetadataFiles.isEmpty)
        #expect(try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID,
            registeredOrigins: [master.originRecordingID], attributes: NoopStorageAttributes()
        ).masters.isEmpty)
    }

    @Test("orphan recovery rejects modified PCM, headers, missing masters and foreign identities")
    func finalizedRegistrationRejectsCorruption() throws {
        for mutation in 0 ..< 4 {
            let fixture = try Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let master = try fixture.finalized()
            if mutation == 2 {
                try FileManager.default.removeItem(at: master.masterFileURL)
            } else if mutation != 3 {
                var data = try Data(contentsOf: master.masterFileURL)
                data[mutation == 0 ? 44 : 0] ^= 1
                try data.write(to: master.masterFileURL)
            }
            let device = mutation == 3 ? try DeviceID(Data(repeating: 0x43, count: 32)) : fixture.deviceID
            let result = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
                locations: fixture.locations, producingDeviceID: device,
                registeredOrigins: [], attributes: NoopStorageAttributes()
            )
            #expect(result.masters.isEmpty)
            #expect(result.rejectedMetadataFiles.map(\.lastPathComponent) == [fixture.metadataURL(master).lastPathComponent])
            #expect(FileManager.default.fileExists(atPath: fixture.metadataURL(master).path))
        }
    }

    @Test("orphan metadata invariants and regular-file boundaries are revalidated")
    func finalizedRegistrationRejectsUnsafeMetadata() throws {
        for mutation in 0 ..< 4 {
            let fixture = try Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let master = try fixture.finalized()
            let metadata = fixture.metadataURL(master)
            if mutation == 0 {
                var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
                object["totalCanonicalFrames"] = 0
                try JSONSerialization.data(withJSONObject: object).write(to: metadata)
            } else if mutation == 1 {
                try FileManager.default.removeItem(at: metadata)
                try FileManager.default.createSymbolicLink(at: metadata, withDestinationURL: master.masterFileURL)
            } else if mutation == 2 {
                let target = fixture.root.appendingPathComponent("outside.wav")
                try FileManager.default.moveItem(at: master.masterFileURL, to: target)
                try FileManager.default.createSymbolicLink(at: master.masterFileURL, withDestinationURL: target)
            } else {
                try FileManager.default.moveItem(at: metadata, to: metadata.deletingLastPathComponent().appendingPathComponent("not-a-uuid.capture.json"))
            }
            let result = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
                locations: fixture.locations, producingDeviceID: fixture.deviceID,
                registeredOrigins: [], attributes: NoopStorageAttributes()
            )
            #expect(result.masters.isEmpty)
            #expect(result.rejectedMetadataFiles.count == 1)
        }
    }

    @Test("registered cleanup is not resurrected and relocated orphan paths use the current container")
    func finalizedRegistrationRespectsCleanupAndRelocation() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let master = try fixture.finalized()
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.metadataURL(master))) as? [String: Any])
        object["masterFileURL"] = "file:///retired-container/" + master.masterFileURL.lastPathComponent
        try JSONSerialization.data(withJSONObject: object).write(to: fixture.metadataURL(master))
        let recovered = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID,
            registeredOrigins: [], attributes: NoopStorageAttributes()
        )
        #expect(recovered.masters.first?.masterFileURL == master.masterFileURL)
        try FileManager.default.removeItem(at: master.masterFileURL)
        #expect(try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID,
            registeredOrigins: [master.originRecordingID], attributes: NoopStorageAttributes()
        ).masters.isEmpty)
    }

    @Test("one invalid orphan cannot hide a valid finalized master")
    func mixedOrphansAreIsolated() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let good = try fixture.finalized()
        let bad = try fixture.finalized()
        let metadata = fixture.metadataURL(bad)
        let invalidBytes = Data("malformed".utf8)
        try invalidBytes.write(to: metadata)
        let originalWAV = try Data(contentsOf: bad.masterFileURL)
        let report = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID,
            registeredOrigins: [], attributes: NoopStorageAttributes()
        )
        #expect(report.masters == [good])
        #expect(report.rejectedMetadataFiles.map(\.lastPathComponent) == [metadata.lastPathComponent])
        #expect(try Data(contentsOf: metadata) == invalidBytes)
        #expect(try Data(contentsOf: bad.masterFileURL) == originalWAV)
    }

    @Test("unrecoverable directory setup errors still surface")
    func finalizedRecoverySetupErrorsSurface() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(throws: HarcMobileCaptureStorageError.self) {
            try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
                locations: fixture.locations, producingDeviceID: fixture.deviceID,
                registeredOrigins: [], attributes: RejectingStorageAttributes()
            )
        }
    }

    @Test("transfer-domain admission rejects one orphan without hiding a healthy master")
    func domainAdmissionIsPerArtifact() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let good = try fixture.finalized()
        let bad = try fixture.finalized()
        let metadata = fixture.metadataURL(bad)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
        let discontinuities = try [UInt64(1_500_000_000), 1_100_000_000].map {
            try CaptureDiscontinuity(
                recordingID: bad.originRecordingID, monotonicTimeNanoseconds: $0,
                wallTime: bad.captureStartedAt, reason: .routeChanged,
                affectedFrames: CanonicalFrameRange(startFrame: 0, endFrameExclusive: 1),
                canonicalizationPolicy: .annotateGapWithoutInsertedSilence
            )
        }
        object["discontinuities"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(discontinuities))
        let exactMetadata = try JSONSerialization.data(withJSONObject: object)
        try exactMetadata.write(to: metadata)
        let originalWAV = try Data(contentsOf: bad.masterFileURL)
        let report = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID, registeredOrigins: [],
            validateMaster: { master in
                _ = try FinalizedCapture(
                    producingDeviceID: master.producingDeviceID, originRecordingID: master.originRecordingID,
                    captureStartedAt: master.captureStartedAt, captureEndedAt: master.captureEndedAt,
                    captureStartedMonotonicNanoseconds: master.captureStartedMonotonicNanoseconds,
                    captureEndedMonotonicNanoseconds: master.captureEndedMonotonicNanoseconds,
                    finalizationReason: .userStopped, totalCanonicalFrames: master.totalCanonicalFrames,
                    totalCanonicalBytes: master.totalCanonicalBytes,
                    canonicalPCMSHA256: master.canonicalPCMSHA256, discontinuities: master.discontinuities
                )
            }, attributes: NoopStorageAttributes()
        )
        #expect(report.masters == [good])
        #expect(report.rejectedMetadataFiles.map(\.lastPathComponent) == [metadata.lastPathComponent])
        #expect(try Data(contentsOf: metadata) == exactMetadata)
        #expect(try Data(contentsOf: bad.masterFileURL) == originalWAV)
    }

    @Test("finalization publishes an exact protected canonical WAV")
    func finalize() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bytes = Data((0 ..< 32_000).map { UInt8(truncatingIfNeeded: $0) })
        let writer = try fixture.writer()
        try writer.appendCanonicalPCM(
            bytes,
            endedAt: fixture.started.addingTimeInterval(1),
            endedMonotonicNanoseconds: 2_000_000_000
        )
        #expect(writer.durableCanonicalFrameCount == 0)
        let result = try writer.finalize(reason: .userStopped)
        #expect(writer.durableCanonicalFrameCount == 16_000)

        #expect(result.totalCanonicalFrames == 16_000)
        #expect(result.totalCanonicalBytes == UInt64(bytes.count))
        let expectedHash = try CanonicalPCMHash(
            Data(SHA256.hash(data: bytes))
        )
        #expect(result.canonicalPCMSHA256 == expectedHash)
        let wav = try Data(contentsOf: result.masterFileURL)
        #expect(String(data: wav.prefix(4), encoding: .ascii) == "RIFF")
        #expect(String(data: wav[8 ..< 12], encoding: .ascii) == "WAVE")
        #expect(String(data: wav[36 ..< 40], encoding: .ascii) == "data")
        #expect(wav.dropFirst(44) == bytes)
    }

    @Test("an exact or straddling append checkpoints both clocks at frame 80,000",
          arguments: [1, 512])
    func crossingCheckpoint(lastBufferFrames: Int) throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        let frames = 79_999 + lastBufferFrames
        let pcm = patternedPCM(frames: frames)
        try writer.appendCanonicalPCM(
            pcm.prefix(79_999 * 2),
            endedAt: fixture.started.addingTimeInterval(4.9999375),
            endedMonotonicNanoseconds: 5_999_937_500
        )
        #expect(writer.durableCanonicalFrameCount == 0)
        try writer.appendCanonicalPCM(
            pcm.dropFirst(79_999 * 2),
            endedAt: fixture.started.addingTimeInterval(Double(frames) / 16_000),
            endedMonotonicNanoseconds: 1_000_000_000 + UInt64(frames) * 62_500
        )
        #expect(writer.acceptedCanonicalFrameCount == UInt64(frames))
        #expect(writer.durableCanonicalFrameCount == 80_000)
        try writer.simulateProcessTerminationForTesting()
        let result = try #require(fixture.reopen().first)
        try checkMaster(result, pcm: pcm.prefix(160_000))
        #expect(result.captureEndedAt == fixture.started.addingTimeInterval(5))
        #expect(result.captureEndedMonotonicNanoseconds == 6_000_000_000)
        #expect(try fixture.reopen().isEmpty)
    }

    @Test("one append spans checkpoints and finalizes the exact remaining samples")
    func multipleCheckpoints() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        let pcm = patternedPCM(frames: 240_017)
        let end = fixture.started.addingTimeInterval(15.0010625)
        try writer.appendCanonicalPCM(
            pcm, endedAt: end, endedMonotonicNanoseconds: 16_001_062_500
        )
        #expect(writer.durableCanonicalFrameCount == 240_000)
        let result = try writer.finalize(reason: .userStopped)
        try checkMaster(result, pcm: pcm)
        #expect(result.captureEndedAt == end)
        #expect(result.captureEndedMonotonicNanoseconds == 16_001_062_500)
    }

    @Test("queued PCM cannot backdate a recovered cut past the route checkpoint")
    func queuedAudioAfterRouteChange() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        let pcm = patternedPCM(frames: 80_513)
        try writer.appendCanonicalPCM(
            pcm.prefix(4), endedAt: fixture.started,
            endedMonotonicNanoseconds: 1_000_000_000
        )
        let routeTime = fixture.started.addingTimeInterval(1)
        try writer.recordDiscontinuity(CaptureDiscontinuity(
            recordingID: writer.originRecordingID,
            monotonicTimeNanoseconds: 2_000_000_000, wallTime: routeTime,
            reason: .routeChanged,
            affectedFrames: CanonicalFrameRange(startFrame: 2, endFrameExclusive: 2),
            canonicalizationPolicy: .annotateGapWithoutInsertedSilence
        ))
        #expect(writer.durableCanonicalFrameCount == 2)
        try writer.appendCanonicalPCM(
            pcm.dropFirst(4), endedAt: routeTime.addingTimeInterval(0.001),
            endedMonotonicNanoseconds: 2_001_000_000
        )
        try writer.simulateProcessTerminationForTesting()
        let master = try #require(fixture.reopen().first)
        try checkMaster(master, pcm: pcm.prefix(80_002 * 2))
        #expect(master.discontinuities.map(\.reason) == [.routeChanged, .recovery])
        #expect(master.captureEndedAt >= routeTime)
        #expect(master.captureEndedMonotonicNanoseconds >= 2_000_000_000)
    }

    @Test("interrupted writes never outrun the last checkpoint by more than five seconds",
          arguments: HarcMobileDurableMasterWriter.CheckpointStage.allCases,
          [80_000, 160_000, 240_000] as [UInt64])
    func interruptedCheckpoint(
        stage: HarcMobileDurableMasterWriter.CheckpointStage, cut: UInt64
    ) throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        let pcm = patternedPCM(frames: cut == 80_000 ? 80_511 : 240_017)
        let initial = cut == 80_000 ? 79_999 : 0
        if initial > 0 {
            try writer.appendCanonicalPCM(
                pcm.prefix(initial * 2),
                endedAt: fixture.started.addingTimeInterval(4.9999375),
                endedMonotonicNanoseconds: 5_999_937_500
            )
        }
        let failure = HarcMobileCaptureStorageError.posix(operation: "injected", code: EIO)
        writer.checkpointFaultForTesting = { point, frames in
            if point == stage && frames == cut { throw failure }
        }
        #expect(throws: failure) {
            try writer.appendCanonicalPCM(
                pcm.dropFirst(initial * 2),
                endedAt: fixture.started.addingTimeInterval(Double(pcm.count) / 32_000),
                endedMonotonicNanoseconds: 1_000_000_000 + UInt64(pcm.count / 2) * 62_500
            )
        }
        let partial = fixture.locations.partialMasterURL(
            recordingUUID: writer.originRecordingID.recordingUUID
        )
        let written = try Data(contentsOf: partial).dropFirst(44)
        #expect(written.elementsEqual(pcm.prefix(Int(cut * 2))))
        #expect(writer.acceptedCanonicalFrameCount == cut)
        #expect(writer.durableCanonicalFrameCount == cut - 80_000)
        #expect(throws: HarcMobileCaptureStorageError.writerClosed) {
            try writer.appendCanonicalPCM(
                Data([1, 2]), endedAt: fixture.started.addingTimeInterval(16),
                endedMonotonicNanoseconds: 17_000_000_000
            )
        }
        #expect(throws: HarcMobileCaptureStorageError.writerClosed) {
            try writer.checkpointNow()
        }

        // Atomic publication already synchronized the new file and directory.
        // Recovery sees it even if the live attribute check never returned.
        let expected = stage == .afterPublication ? cut : cut - 80_000
        let recovered = try fixture.reopen()
        if expected == 0 {
            #expect(recovered.isEmpty)
        } else {
            let master = try #require(recovered.first)
            try checkMaster(master, pcm: pcm.prefix(Int(expected * 2)))
            let expectedEnd = fixture.started.addingTimeInterval(Double(expected) / 16_000)
            #expect(master.captureEndedAt == expectedEnd)
            #expect(master.captureEndedMonotonicNanoseconds == 1_000_000_000 + expected * 62_500)
            #expect(master.discontinuities.last?.affectedFrames.startFrame == expected)
        }
        #expect(try fixture.reopen().isEmpty)
    }

    @Test("reopen includes only input gaps reached by the published prefix")
    func bufferedGapsAtPublication() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        let pcm = patternedPCM(frames: 80_511)
        try writer.appendCanonicalPCM(
            pcm.prefix(79_990 * 2), endedAt: fixture.started.addingTimeInterval(4.99),
            endedMonotonicNanoseconds: 5_990_000_000
        )
        for heldFrames: UInt64 in [9, 11] {
            try writer.stageBufferOverrun(
                afterBufferedFrames: heldFrames, at: fixture.started.addingTimeInterval(5),
                monotonic: 6_000_000_000
            )
        }
        let fault = HarcMobileCaptureStorageError.posix(operation: "injected", code: EIO)
        writer.checkpointFaultForTesting = { stage, _ in
            if stage == .afterPublication { throw fault }
        }
        #expect(throws: fault) {
            try writer.appendCanonicalPCM(
                pcm.dropFirst(79_990 * 2), endedAt: fixture.started.addingTimeInterval(5.0319375),
                endedMonotonicNanoseconds: 6_031_937_500
            )
        }
        let master = try #require(fixture.reopen().first)
        try checkMaster(master, pcm: pcm.prefix(160_000))
        #expect(master.discontinuities.map(\.reason) == [.bufferOverrun, .recovery])
        #expect(master.discontinuities.map(\.affectedFrames.startFrame) == [79_999, 80_000])
        #expect(master.captureEndedMonotonicNanoseconds == 6_000_000_000)
    }

    @Test("staged gaps reserve two entries for writer failure and recovery")
    func metadataEntryLimit() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        func stageGap() throws {
            try writer.stageBufferOverrun(
                afterBufferedFrames: 0, at: fixture.started, monotonic: 1_000_000_000
            )
        }
        for _ in 0 ..< 4_094 { try stageGap() }
        #expect(throws: HarcMobileCaptureStorageError.metadataCapacityExceeded) {
            try stageGap()
        }
    }

    @Test("a full checkpoint budget preserves a readable prefix and both repair markers",
          arguments: [0, 1])
    func metadataCapacity(extraEntries: Int) throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        let checkpoint = fixture.locations.checkpointURL(
            recordingUUID: writer.originRecordingID.recordingUUID
        )
        let pcm = Data([1, 2])
        try writer.appendCanonicalPCM(
            pcm, endedAt: fixture.started, endedMonotonicNanoseconds: 1_000_000_000
        )
        try writer.checkpointNow()
        let base = try Data(contentsOf: checkpoint).count
        let gap = try CaptureDiscontinuity(
            recordingID: writer.originRecordingID, monotonicTimeNanoseconds: 1_000_000_000,
            wallTime: fixture.started, reason: .bufferOverrun,
            affectedFrames: CanonicalFrameRange(startFrame: 1, endFrameExclusive: 1),
            canonicalizationPolicy: .annotateGapWithoutInsertedSilence
        )
        // Size repeated entries in memory and batch them into two checkpoints.
        // Test both the largest fitting active JSON and one entry beyond it.
        let bytesPerGap = try JSONEncoder().encode(gap).count + 1
        let lastFit = (1_048_576 - base + 1) / bytesPerGap
        let safeCount = lastFit - 32
        for _ in 0 ..< safeCount {
            try writer.stageBufferOverrun(
                afterBufferedFrames: 0, at: fixture.started, monotonic: 1_000_000_000
            )
        }
        try writer.checkpointNow()
        let prior = try Data(contentsOf: checkpoint)
        #expect(prior.count == base + safeCount * bytesPerGap - 1)
        for _ in safeCount ..< (lastFit + extraEntries) {
            try writer.stageBufferOverrun(
                afterBufferedFrames: 0, at: fixture.started, monotonic: 1_000_000_000
            )
        }
        #expect(throws: HarcMobileCaptureStorageError.metadataCapacityExceeded) {
            try writer.appendCanonicalPCM(
                Data([3, 4]), endedAt: fixture.started, endedMonotonicNanoseconds: 1_000_000_000
            )
        }
        #expect(writer.acceptedCanonicalFrameCount == 2)
        #expect(writer.durableCanonicalFrameCount == 1)
        let current = try Data(contentsOf: checkpoint)
        #expect(current.elementsEqual(prior))
        let recovered = try writer.recoverDurablePrefixAfterFailure(reason: .writerFailure)
        let master = try #require(recovered)
        try checkMaster(master, pcm: pcm)
        #expect(master.discontinuities.count == safeCount + 2)
        #expect(master.discontinuities.suffix(2).map(\.reason) == [.writerFailure, .recovery])
        #expect(try Data(contentsOf: fixture.metadataURL(master)).count <= 1_048_576)
        let report = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: fixture.locations, producingDeviceID: fixture.deviceID,
            registeredOrigins: [], attributes: NoopStorageAttributes()
        )
        #expect(report.rejectedMetadataFiles.isEmpty)
        #expect(report.masters.first?.totalCanonicalFrames == 1)
    }

    @Test("quota partway through a slice preserves complete writes and repairs a torn tail")
    func partialAppendFailure() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer(storageExhaustionAfterCanonicalBytesForTesting: 160_014)
        let pcm = patternedPCM(frames: 80_511)
        #expect(throws: HarcMobileCaptureStorageError.posix(
            operation: "captureQualificationQuota", code: ENOSPC
        )) {
            try writer.appendCanonicalPCM(
                pcm, endedAt: fixture.started.addingTimeInterval(5.0319375),
                endedMonotonicNanoseconds: 6_031_937_500
            )
        }
        #expect(writer.acceptedCanonicalFrameCount == 80_007)
        #expect(writer.durableCanonicalFrameCount == 80_000)
        let partial = fixture.locations.partialMasterURL(
            recordingUUID: writer.originRecordingID.recordingUUID
        )
        let written = try Data(contentsOf: partial).dropFirst(44)
        #expect(written.elementsEqual(pcm.prefix(160_014)))
        // Model an interrupted system write leaving half of the next sample.
        let file = try FileHandle(forWritingTo: partial)
        try file.seekToEnd()
        try file.write(contentsOf: Data([0xff]))
        try file.close()
        let recovered = try writer.recoverDurablePrefixAfterFailure(reason: .storageExhausted)
        let master = try #require(recovered)
        try checkMaster(master, pcm: pcm.prefix(160_000))
        #expect(master.discontinuities.map(\.reason) == [.writerFailure, .recovery])
        #expect(master.captureEndedMonotonicNanoseconds == 6_000_000_000)
        #expect(try fixture.reopen().isEmpty)
    }

    private func patternedPCM(frames: Int) -> Data {
        let samples = (0 ..< frames).map { UInt16(truncatingIfNeeded: $0).littleEndian }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func checkMaster(_ master: HarcMobileFinalizedMaster, pcm: Data) throws {
        #expect(master.totalCanonicalFrames == UInt64(pcm.count / 2))
        let wav = try Data(contentsOf: master.masterFileURL)
        #expect(wav.count == 44 + pcm.count)
        #expect(wav.dropFirst(44).elementsEqual(pcm))
        #expect(try master.canonicalPCMSHA256 == CanonicalPCMHash(Data(SHA256.hash(data: pcm))))
    }

    @Test("recovery truncates unsynchronized tail to the durable checkpoint")
    func recovery() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let durable = Data(
            repeating: 0x4a,
            count: Int(HarcMobileDurableMasterWriter.checkpointFrames * 2)
        )
        let tail = Data(repeating: 0x7b, count: 64)
        let writer = try fixture.writer()
        try writer.appendCanonicalPCM(
            durable,
            endedAt: fixture.started.addingTimeInterval(5),
            endedMonotonicNanoseconds: 6_000_000_000
        )
        try writer.appendCanonicalPCM(
            tail,
            endedAt: fixture.started.addingTimeInterval(5.002),
            endedMonotonicNanoseconds: 6_002_000_000
        )
        #expect(writer.durableCanonicalFrameCount == HarcMobileDurableMasterWriter.checkpointFrames)
        try writer.simulateProcessTerminationForTesting()

        let results = try HarcMobileCaptureRecovery.recoverDurablePrefixes(
            locations: fixture.locations,
            attributes: NoopStorageAttributes()
        )
        let result = try #require(results.first)
        #expect(results.count == 1)
        #expect(result.totalCanonicalFrames
            == HarcMobileDurableMasterWriter.checkpointFrames)
        #expect(result.finalizationReason == .recoveredDurablePrefix)
        #expect(result.discontinuities.last?.reason == .recovery)
        let expectedHash = try CanonicalPCMHash(
            Data(SHA256.hash(data: durable))
        )
        #expect(result.canonicalPCMSHA256 == expectedHash)
        #expect(try Data(contentsOf: result.masterFileURL).dropFirst(44) == durable)
    }

    @Test("writer failure publishes only the last durable checkpoint")
    func writerFailureRecovery() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let durable = Data(
            repeating: 0x31,
            count: Int(HarcMobileDurableMasterWriter.checkpointFrames * 2)
        )
        let unsynchronizedTail = Data(repeating: 0x72, count: 128)
        let writer = try fixture.writer()
        try writer.appendCanonicalPCM(
            durable,
            endedAt: fixture.started.addingTimeInterval(5),
            endedMonotonicNanoseconds: 6_000_000_000
        )
        try writer.appendCanonicalPCM(
            unsynchronizedTail,
            endedAt: fixture.started.addingTimeInterval(5.004),
            endedMonotonicNanoseconds: 6_004_000_000
        )

        let recovered = try writer.recoverDurablePrefixAfterFailure(
            reason: .writerFailure
        )
        let result = try #require(recovered)

        #expect(result.totalCanonicalFrames
            == HarcMobileDurableMasterWriter.checkpointFrames)
        #expect(result.finalizationReason == .writerFailure)
        #expect(result.discontinuities.map(\.reason).suffix(2) == [
            .writerFailure,
            .recovery,
        ])
        #expect(try Data(contentsOf: result.masterFileURL).dropFirst(44)
            == durable)
    }

    @Test("qualification quota reports storage exhaustion and keeps a durable prefix")
    func storageExhaustionQualificationRecovery() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let durable = Data(
            repeating: 0x55,
            count: Int(HarcMobileDurableMasterWriter.checkpointFrames * 2)
        )
        let writer = try fixture.writer(
            storageExhaustionAfterCanonicalBytesForTesting:
                UInt64(durable.count)
        )
        try writer.appendCanonicalPCM(
            durable,
            endedAt: fixture.started.addingTimeInterval(5),
            endedMonotonicNanoseconds: 6_000_000_000
        )

        #expect(throws: HarcMobileCaptureStorageError.posix(
            operation: "captureQualificationQuota",
            code: ENOSPC
        )) {
            try writer.appendCanonicalPCM(
                Data(repeating: 0x66, count: 2),
                endedAt: fixture.started.addingTimeInterval(5.001),
                endedMonotonicNanoseconds: 6_001_000_000
            )
        }

        let recovered = try writer.recoverDurablePrefixAfterFailure(
            reason: .storageExhausted
        )
        let result = try #require(recovered)
        #expect(result.finalizationReason == .storageExhausted)
        #expect(result.totalCanonicalFrames
            == HarcMobileDurableMasterWriter.checkpointFrames)
        #expect(result.discontinuities.map(\.reason).suffix(2) == [
            .writerFailure,
            .recovery,
        ])
        #expect(try Data(contentsOf: result.masterFileURL).count
            == 44 + durable.count)
        #expect(try Data(contentsOf: result.masterFileURL).dropFirst(44)
            == durable)
    }

    @Test("a process death before the first frame never publishes zero-byte success")
    func emptyRecovery() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let writer = try fixture.writer()
        try writer.simulateProcessTerminationForTesting()
        #expect(try HarcMobileCaptureRecovery.recoverDurablePrefixes(
            locations: fixture.locations,
            attributes: NoopStorageAttributes()
        ).isEmpty)
    }

    @Test("immutable transfer artifacts replay exactly and never overwrite")
    func immutableTransferArtifactPublication() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("batch.harcab1")
        let attributes = RecordingTransferAttributes()
        let exact = Data("HARCAB1-test-body".utf8)

        try HarcMobileTransferArtifactPublisher.publishImmutable(
            exact,
            to: destination,
            attributes: attributes
        )
        try HarcMobileTransferArtifactPublisher.publishImmutable(
            exact,
            to: destination,
            attributes: attributes
        )

        #expect(try Data(contentsOf: destination) == exact)
        #expect(attributes.policies == [
            .transferArtifact,
            .transferArtifact,
        ])
        #expect(throws: HarcMobileCaptureStorageError.self) {
            try HarcMobileTransferArtifactPublisher.publishImmutable(
                Data("different-body".utf8),
                to: destination,
                attributes: attributes
            )
        }
        #expect(try Data(contentsOf: destination) == exact)
    }
}

private final class RecordingTransferAttributes:
    HarcMobileCaptureStorageAttributeApplying, @unchecked Sendable
{
    private let lock = NSLock()
    private var recorded: [HarcMobileCaptureStoragePolicy] = []

    var policies: [HarcMobileCaptureStoragePolicy] {
        lock.withLock { recorded }
    }

    func applyAndVerify(
        _ policy: HarcMobileCaptureStoragePolicy,
        to _: URL
    ) throws {
        lock.withLock { recorded.append(policy) }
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

private struct Fixture {
    let root: URL
    let locations: HarcMobileCaptureLocations
    let started = Date(timeIntervalSince1970: 1_900_000_000)
    let deviceID: DeviceID

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        locations = try HarcMobileCaptureLocations(
            applicationSupportRoot: root
        )
        deviceID = try DeviceID(Data(repeating: 0x42, count: 32))
    }

    func writer(
        storageExhaustionAfterCanonicalBytesForTesting: UInt64? = nil
    ) throws -> HarcMobileDurableMasterWriter {
        try HarcMobileDurableMasterWriter(
            locations: locations,
            producingDeviceID: deviceID,
            captureStartedAt: started,
            captureStartedMonotonicNanoseconds: 1_000_000_000,
            attributes: NoopStorageAttributes(),
            storageExhaustionAfterCanonicalBytesForTesting:
                storageExhaustionAfterCanonicalBytesForTesting
        )
    }

    func reopen() throws -> [HarcMobileFinalizedMaster] {
        try HarcMobileCaptureRecovery.recoverDurablePrefixes(
            locations: locations, attributes: NoopStorageAttributes()
        )
    }

    func finalized() throws -> HarcMobileFinalizedMaster {
        let writer = try writer()
        try writer.appendCanonicalPCM(
            Data([1, 2, 3, 4, 5, 6, 7, 8]),
            endedAt: started.addingTimeInterval(1),
            endedMonotonicNanoseconds: 2_000_000_000
        )
        return try writer.finalize(reason: .userStopped)
    }

    func metadataURL(_ master: HarcMobileFinalizedMaster) -> URL {
        locations.finalized.appendingPathComponent(
            master.originRecordingID.recordingUUID.uuidString.lowercased() + ".capture.json"
        )
    }
}

private struct RejectingStorageAttributes: HarcMobileCaptureStorageAttributeApplying {
    func applyAndVerify(_: HarcMobileCaptureStoragePolicy, to url: URL) throws {
        throw HarcMobileCaptureStorageError.protectionNotApplied(url.path)
    }
}
