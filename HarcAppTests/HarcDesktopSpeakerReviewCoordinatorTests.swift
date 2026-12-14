import CryptoKit
import Foundation
import HarcClient
import HarcAudioMobile
import HarcClientStore
import HarcCore
import HarcDomain
@testable import HarcIdentity
@testable import HarcProtocol
import HarcTransfer
import Synchronization
import Testing
@testable import Harc

@Suite("Desktop speaker review coordinator", .serialized, .timeLimit(.minutes(1)))
struct HarcDesktopSpeakerReviewCoordinatorTests {
    @Test @MainActor func artifactWorkerRejectsReplacedInputsAndRetiredAdoption() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        try fixture.prepareRecording()
        try fixture.commitRecording()
        let worker = HarcDesktopClientTransferCoordinator.ArtifactWorker(identity: fixture.identity,
            store: fixture.store, libraryCache: fixture.cache, clientRoot: fixture.root)
        let origin = fixture.evidence.origin
        let adoption = fixture.evidence.adoption
        let base = fixture.root.appendingPathComponent("Captures/" + origin.recordingUUID.uuidString.lowercased())
        let sidecar = base.appendingPathExtension("capture.json")
        let marker = base.appendingPathExtension("edge-accepted.json")
        let bytes = try Data(contentsOf: sidecar)
        let digest = Data(SHA256.hash(data: bytes))
        let selection = try Data(contentsOf: marker)
        let committed = try await worker.verifiedCanonicalID(origin: origin, adoption: adoption)
        #expect(committed == fixture.evidence.receiptEvidence.canonicalRecordingID)
        let otherHost = try ClientStoreValidatedEvidenceFixture(library: 900)
        await #expect(throws: (any Error).self) {
            _ = try await worker.verifiedCanonicalID(origin: origin, adoption: otherHost.adoption)
        }
        let generation = try await worker.authorize(adoption, scope: .recordingUploadOwn)
        func verify() async throws {
            try await worker.checkGeneration(generation, adoption: adoption, scope: .recordingUploadOwn,
                origin: origin, digest: digest, selection: selection)
        }
        try await verify()
        try (bytes + Data([32])).write(to: sidecar, options: .atomic)
        await #expect(throws: (any Error).self) { try await verify() }
        try bytes.write(to: sidecar, options: .atomic)
        try Data().write(to: marker, options: .atomic)
        await #expect(throws: (any Error).self) { try await verify() }
        try selection.write(to: marker, options: .atomic)
        try await verify()
        try fixture.store.forgetActiveHost()
        await #expect(throws: (any Error).self) { try await verify() }
    }

    @Test @MainActor func blockedInventoryReaderLeavesMainActorResponsive() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        let (observations, observed) = AsyncStream<Bool>.makeStream()
        let coordinator = try fixture.makeCoordinator(readOutboxes: {
            let release = DispatchSemaphore(value: 0)
            // Queue the UI probe only after the real inventory read has begun.
            Task { @MainActor in release.signal() }
            let responsive = release.wait(timeout: .now() + 2) == .success
            observed.yield(responsive)
            observed.finish()
            return []
        })
        coordinator.retryPending()
        var iterator = observations.makeAsyncIterator()
        let responsive = await iterator.next()
        await coordinator.inventoryTask?.value
        #expect(responsive == true, "Main actor could not service input while inventory was reading")
    }

    @Test @MainActor func supersededInventoryCannotPublishOrScheduleDelivery() async throws {
        for shutdown in [false, true] {
            let fixture = try DeliveryFailureFixture()
            defer { fixture.cleanup() }
            try fixture.prepareRecording()
            let store = try #require(fixture.store)
            let calls = Mutex(0)
            let release = DispatchSemaphore(value: 0)
            let (entries, entered) = AsyncStream<Void>.makeStream()
            let coordinator = try fixture.makeCoordinator(readOutboxes: {
                let call = calls.withLock { count in
                    count += 1
                    return count
                }
                if call == 1 {
                    entered.yield(())
                    entered.finish()
                    guard release.wait(timeout: .now() + 5) == .success else { throw DeliveryFixtureError.inventory }
                }
                return try store.recordingOutboxes()
            }, transferOverride: { _ in
                Issue.record("Stale inventory scheduled a blocked recording")
                return nil
            })
            coordinator.retryPending()
            let original = try #require(coordinator.inventoryTask)
            for await _ in entries { break }
            if shutdown {
                coordinator.shutdown()
            } else {
                coordinator.setRecoveryBlockedOrigins([fixture.evidence.origin])
                for _ in 0..<4 { coordinator.retryPending() }
            }
            release.signal()
            await original.value
            let reads = calls.withLock { $0 }
            #expect(reads == (shutdown ? 1 : 2))
            #expect(fixture.log.entries.filter { $0.stage == "queue-inventory" }.count == (shutdown ? 0 : 1))
            #expect(coordinator.uncommittedCount == (shutdown ? 0 : 1))
            #expect(coordinator.pendingCount == 0)
            #expect(coordinator.nextAutomaticRetryAt == nil)
        }
    }

    @Test @MainActor func blockedPostTransferBreakdownLeavesMainActorResponsive() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        try fixture.prepareRecording()
        let store = try #require(fixture.store)
        let reads = Mutex(0)
        let (observations, observed) = AsyncStream<Bool>.makeStream()
        let coordinator = try fixture.makeCoordinator(readOutboxes: {
            let isBreakdown = reads.withLock { count in
                count += 1
                return count == 2
            }
            if isBreakdown {
                let release = DispatchSemaphore(value: 0)
                Task { @MainActor in release.signal() }
                observed.yield(release.wait(timeout: .now() + 2) == .success)
                observed.finish()
            }
            return try store.recordingOutboxes()
        }, transferOverride: { _ in
            try fixture.commitRecording()
            return nil
        })
        coordinator.retryPending()
        var iterator = observations.makeAsyncIterator()
        #expect(await iterator.next() == true)
        try await fixture.waitForUpload(coordinator)
    }

    @Test @MainActor func replacedAdoptionDiscardsInFlightInventory() async throws {
        let key = SoftwareP256SigningKey()
        let fixture = try DeliveryFailureFixture(key: key)
        defer { fixture.cleanup() }
        try fixture.prepareRecording()
        try fixture.commitRecording()
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("synthetic-master.wav"))
        _ = try fixture.store.reconcileLocalArtifacts()
        try fixture.removeSpeakerMarker()
        let store = try #require(fixture.store)
        let calls = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let (entries, entered) = AsyncStream<Void>.makeStream()
        let coordinator = try fixture.makeCoordinator(readOutboxes: {
            let outboxes = try store.recordingOutboxes()
            let first = calls.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                entered.yield(())
                entered.finish()
                guard release.wait(timeout: .now() + 5) == .success else { throw DeliveryFixtureError.inventory }
            }
            return outboxes
        }, transferOverride: { _ in
            Issue.record("A receipt from the previous adoption scheduled a missing master")
            return nil
        })
        coordinator.retryPending()
        let scan = try #require(coordinator.inventoryTask)
        for await _ in entries { break }
        let replacement = try ClientStoreValidatedEvidenceFixture(library: 900, deviceKey: key)
        _ = try store.forgetActiveHost()
        _ = try store.adopt(replacement.adoption)
        release.signal()
        await scan.value
        #expect(calls.withLock { $0 } == 2)
        #expect(coordinator.pendingSpeakerCount == 0)
        #expect(coordinator.state == .idle)
        #expect(fixture.log.entries.filter { $0.stage == "queue-inventory" }.count == 1)
    }

    @Test @MainActor func transferFinishingDuringInventoryIsNotQueuedAgain() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        try fixture.prepareRecording()
        let store = try #require(fixture.store)
        let reads = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        let (entries, entered) = AsyncStream<Void>.makeStream()
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (completions, finish) = AsyncStream<Void>.makeStream()
        var attempts = 0
        let coordinator = try fixture.makeCoordinator(readOutboxes: {
            let outboxes = try store.recordingOutboxes()
            let holdRead = reads.withLock { count in
                count += 1
                return count == 3
            }
            if holdRead {
                entered.yield(())
                entered.finish()
                guard release.wait(timeout: .now() + 5) == .success else { throw DeliveryFixtureError.inventory }
            }
            return outboxes
        }, transferOverride: { _ in
            attempts += 1
            started.yield(())
            started.finish()
            for await _ in completions { break }
            try fixture.commitRecording()
            // Release the old read on the next main run-loop turn, once this attempt returns.
            DispatchQueue.main.async { release.signal() }
            return nil
        })
        coordinator.retryPending()
        for await _ in starts { break }
        // An in-flight reservation must survive temporary recovery blocks.
        coordinator.setRecoveryBlockedOrigins([fixture.evidence.origin])
        coordinator.setRecoveryBlockedOrigins([])
        coordinator.retryPending()
        await coordinator.inventoryTask?.value
        coordinator.retryPending()
        for await _ in entries { break }
        finish.yield(())
        finish.finish()
        try await fixture.waitForUpload(coordinator)
        #expect(attempts == 1)
        #expect(coordinator.uncommittedCount == 0)
        let applied = fixture.log.entries.filter { $0.stage == "queue-inventory" }
        #expect(applied.map { $0.context["pending"] } == ["1", "1", "0"])
    }

    @Test @MainActor func unpairedMetadataWorkWaitsForPairing() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        try fixture.prepareRecording()
        try fixture.commitRecording()
        try fixture.removeSpeakerMarker()
        _ = try fixture.store.forgetActiveHost()
        let coordinator = try fixture.makeCoordinator()
        coordinator.retryPending()
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if case .waitingForPairing = coordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.state == .waitingForPairing(pending: 2))
        #expect(coordinator.uncommittedCount == 0)
        #expect(coordinator.nextAutomaticRetryAt == nil)
    }

    @Test @MainActor func inventoryFailureDoesNotInventRecording() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        let failRead = Mutex(true)
        let store = try #require(fixture.store)
        _ = try fixture.makeCoordinator(readOutboxes: {
            if failRead.withLock({ value in
                defer { value = false }
                return value
            }) { throw DeliveryFixtureError.inventory }
            return try store.recordingOutboxes()
        })
        fixture.coordinator!.retryPending()
        await fixture.coordinator!.inventoryTask?.value
        #expect(fixture.coordinator!.statusMessage.contains("synthetic inventory failure"))
        fixture.coordinator!.retryPending()
        await fixture.coordinator!.inventoryTask?.value
        #expect(fixture.coordinator!.state == .idle)
        #expect(!fixture.coordinator!.statusMessage.contains("synthetic inventory failure"))
        #expect(!fixture.coordinator!.statusMessage.contains("Recording "))
    }

    @Test @MainActor func postCommitFailureReconcilesFromDurableEvidence() async throws {
        for committed in [true, false] {
            let fixture = try DeliveryFailureFixture()
            defer { fixture.cleanup() }
            try fixture.prepareRecording()
            var attempts = 0
            _ = try fixture.makeCoordinator(transferOverride: { _ in
                attempts += 1
                if committed { try fixture.commitRecording() }
                throw DeliveryFixtureError.shutdown
            })
            fixture.coordinator!.retryPending()
            await fixture.coordinator!.inventoryTask?.value
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline {
                if case .retryNeeded = fixture.coordinator!.state { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(attempts == 1)
            #expect(fixture.coordinator!.statusMessage.contains("synthetic shutdown failure"))
            if !committed {
                // A successful inventory can have no eligible work while an
                // actual unresolved recording remains security/recovery blocked.
                fixture.coordinator!.setRecoveryBlockedOrigins([fixture.evidence.origin])
            }
            fixture.coordinator!.retryPending()
            await fixture.coordinator!.inventoryTask?.value
            #expect(fixture.coordinator!.state == .idle)
            #expect(fixture.coordinator!.statusMessage.contains("synthetic shutdown failure") == !committed)
            #expect(attempts == 1)
        }
    }

    @Test @MainActor func completionProofRequiresReceiptAndBoundMetadata() async throws {
        let fixture = try DeliveryFailureFixture()
        defer { fixture.cleanup() }
        try fixture.prepareRecording()
        _ = try fixture.makeCoordinator()
        func completed(_ trust: AdoptedTrustTuple?) async throws -> Set<UUID> {
            try await fixture.coordinator!.durablyCompletedRecordings(fixture.store.recordingOutboxes(), expectedTrust: trust)
        }
        #expect(try await completed(fixture.evidence.tuple).isEmpty)
        try fixture.commitRecording()
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("synthetic-master.wav"))
        #expect(try await completed(fixture.evidence.tuple) == [fixture.evidence.origin.recordingUUID])
        #expect(try await completed(nil).isEmpty)
        let captures = fixture.root.appendingPathComponent("Captures")
        let prefix = fixture.evidence.origin.recordingUUID.uuidString.lowercased()
        let sidecarURL = captures.appendingPathComponent(prefix + ".capture.json")
        let processingURL = captures.appendingPathComponent(prefix + ".edge-accepted.json")
        let originalSidecar = try Data(contentsOf: sidecarURL)
        let originalMarker = try Data(contentsOf: processingURL)
        let foreign = HarcDesktopHostEvidenceBinding(trust: AdoptedTrustTuple(libraryID: .random(),
            hostAuthorityID: fixture.evidence.tuple.hostAuthorityID))
        let wrongHost = HarcDesktopProcessingMarker(exactSignedMetadataSHA256: Data(repeating: 5, count: 32),
            disposition: 1, sidecarSHA256: Data(SHA256.hash(data: originalSidecar)), acceptedAt: Date(), hostBinding: foreign)
        try DurableFileIO.writeAtomically(JSONEncoder().encode(wrongHost), to: processingURL)
        #expect(try await completed(fixture.evidence.tuple).isEmpty)
        try DurableFileIO.writeAtomically(originalMarker, to: processingURL)
        try DurableFileIO.writeAtomically(Data("invalid synthetic sidecar".utf8), to: sidecarURL)
        #expect(try await completed(fixture.evidence.tuple).isEmpty)
        try FileManager.default.removeItem(at: sidecarURL)
        #expect(try await completed(fixture.evidence.tuple).isEmpty)
        try DurableFileIO.writeAtomically(originalSidecar, to: sidecarURL)
        fixture.coordinator!.setRecoveryBlockedOrigins([fixture.evidence.origin])
        #expect(try await completed(fixture.evidence.tuple).isEmpty)
        fixture.coordinator!.setRecoveryBlockedOrigins([])
        #expect(try await completed(fixture.evidence.tuple) == [fixture.evidence.origin.recordingUUID])
    }

    @Test @MainActor func persistedDeadlineWakesInventoryAndRespectsCancellationAndBackoff() async throws {
        for mode in ["review", "cancel", "backoff", "host-review", "host-missing-master", "host-missing-both"] {
            let cancel = mode == "cancel", backoff = mode == "backoff", hostReview = mode.hasPrefix("host-")
            let root = temporaryClientStoreDirectory()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let deviceKey = SoftwareP256SigningKey()
            let evidence = try ClientStoreValidatedEvidenceFixture(deviceKey: deviceKey)
            let identity = InstallationSigningIdentity(key: InstallationSigningKey(keychainSoftware: deviceKey))
            let store = try HarcTransferStore(rootDirectory: root, installationDeviceID: identity.deviceID,
                storageAttributes: RecordingStorageAttributes())
            _ = try store.adopt(evidence.adoption)
            let master = root.appendingPathComponent("master.wav")
            try Data([1,2,3]).write(to: master)
            _ = try store.persistFinalizedCapture(evidence.capture, masterFileURL: master)
            _ = try store.updateRecordingOutbox(for: evidence.origin) { machine in
                try machine.queue(); try machine.beginAuthorization()
                try machine.beginActiveUpload(); try machine.awaitHostCommit()
            }
            var attempt = evidence.attempt
            _ = try attempt.bindFinalManifest(using: evidence.manifestEvidence,
                generation: attempt.generation, at: attempt.generationBeganAt)
            try store.persistUploadAttempt(attempt, for: evidence.tuple)
            if mode.hasPrefix("host-missing") {
                let pending = try #require(try store.recordingOutbox(for: evidence.origin))
                #expect(try !HarcDesktopClientTransferCoordinator.hasVerifiedHostCopy(pending,
                    store: store, expectedTrust: evidence.tuple))
            }
            _ = try store.persistVerifiedRecordingReceipt(HarcAuthenticatedRecordingReceiptV1(evidence: evidence.receiptEvidence))
            let cache = try HarcLibraryCache(rootDirectory: root, storageAttributes: RecordingStorageAttributes())
            let log = try HarcDiagnosticLogStore(fileURL: root.appendingPathComponent("diagnostics.jsonl"))
            if backoff {
                var schedule = HarcDesktopRetrySchedule()
                for _ in 0..<8 { _ = schedule.recordFailure(now: Date(), jitterMultiplier: 1) }
                try JSONEncoder().encode(schedule).write(to: root.appendingPathComponent("host-retry.json"))
            }
            let coordinator = try HarcDesktopClientTransferCoordinator(identity: identity, store: store,
                libraryCache: cache, clientRoot: root, routeURL: root.appendingPathComponent("absent-route.json"),
                diagnosticLog: log)
            defer { coordinator.shutdown() }
            let captures = root.appendingPathComponent("Captures", isDirectory: true)
            try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
            let prefix = evidence.origin.recordingUUID.uuidString.lowercased()
            let sidecar = HarcDesktopClientCaptureSidecar(capture: evidence.capture, transcript: nil,
                speakerEmbeddings: hostReview ? [] : [SpeakerEmbeddingRow(speakerIndex: 0, vector: [1,0], totalMs: 50, segmentCount: 1)],
                persistedAt: Date())
            let sidecarData = try JSONEncoder().encode(sidecar)
            try sidecarData.write(to: captures.appendingPathComponent(prefix + ".capture.json"))
            let digest = Data(SHA256.hash(data: sidecarData)), artifact = Data(repeating: 4, count: 32)
            let host = HarcDesktopHostEvidenceBinding(trust: evidence.tuple)
            let processing = HarcDesktopProcessingMarker(exactSignedMetadataSHA256: Data(repeating: 5, count: 32),
                disposition: 1, sidecarSHA256: digest, acceptedAt: Date(), hostBinding: host,
                selectedEdgeBundleSHA256: artifact)
            try JSONEncoder().encode(processing).write(to: captures.appendingPathComponent(prefix + ".edge-accepted.json"))
            let deadline = Date().addingTimeInterval(1)
            let outcome = try HostSpeakerProcessingOutcome(canonicalRecordingID: evidence.receiptEvidence.canonicalRecordingID,
                canonicalPCMHash: evidence.capture.canonicalPCMSHA256,
                producerDeviceID: DeviceID(evidence.tuple.hostAuthorityID.rawBytes),
                processingArtifactSHA256: artifact, diarization: .completed,
                clusters: [HostSpeakerProcessingOutcome.Cluster(speakerIndex: 0)])
            let marker = HarcDesktopSpeakerObservationMarker(canonicalRecordingID: evidence.receiptEvidence.canonicalRecordingID,
                sourcePackRevision: nil, decisions: hostReview ? nil : [], acceptedAt: Date(), nextReviewAt: deadline,
                hostBinding: host, sidecarSHA256: digest, processingArtifactSHA256: hostReview ? nil : artifact,
                hostOutcome: hostReview ? outcome : nil)
            try JSONEncoder().encode(marker).write(to: captures.appendingPathComponent(prefix + ".speakers-accepted.json"))
            if mode.hasPrefix("host-missing") {
                try FileManager.default.removeItem(at: master)
                _ = try store.reconcileLocalArtifacts()
                let outbox = try #require(try store.recordingOutbox(for: evidence.origin))
                #expect(outbox.finalizedCapture.masterFileState == .missing)
                #expect(try HarcDesktopClientTransferCoordinator.hasVerifiedHostCopy(outbox,
                    store: store, expectedTrust: evidence.tuple))
                #expect(try !HarcDesktopClientTransferCoordinator.hasVerifiedHostCopy(outbox,
                    store: store, expectedTrust: nil))
                #expect(try !HarcDesktopClientTransferCoordinator.hasVerifiedHostCopy(outbox,
                    store: store, expectedTrust: AdoptedTrustTuple(libraryID: .random(),
                        hostAuthorityID: evidence.tuple.hostAuthorityID)))
                let recovery = try HarcDesktopClientRecovery.reconcile(root: root, store: store, deviceID: identity.deviceID)
                #expect(recovery.blockedOrigins.isEmpty)
                #expect(recovery.report.alreadyOnHost == 1)
                #expect(recovery.localCandidates.isEmpty)
                let sidecarURL = captures.appendingPathComponent(prefix + ".capture.json")
                try Data("invalid sidecar".utf8).write(to: sidecarURL)
                let corrupted = try HarcDesktopClientRecovery.reconcile(root: root, store: store, deviceID: identity.deviceID)
                #expect(corrupted.blockedOrigins.contains(evidence.origin))
                try sidecarData.write(to: sidecarURL)
                if mode == "host-missing-both" {
                    try FileManager.default.removeItem(at: sidecarURL)
                    let rebuilt = try HarcDesktopClientRecovery.reconcile(root: root, store: store, deviceID: identity.deviceID)
                    #expect(rebuilt.blockedOrigins.isEmpty)
                    #expect(rebuilt.report.sidecarsRebuilt == 1)
                    #expect(rebuilt.localCandidates.isEmpty)
                    #expect(!FileManager.default.fileExists(atPath: master.path))
                    let reconstructedData = try Data(contentsOf: sidecarURL)
                    let reconstructed = try JSONDecoder().decode(HarcDesktopClientCaptureSidecar.self, from: reconstructedData)
                    #expect(reconstructed.capture == evidence.capture)
                    #expect(reconstructed.transcript == nil && reconstructed.speakerEmbeddings == nil)
                    let resumedMarker = HarcDesktopSpeakerObservationMarker(
                        canonicalRecordingID: evidence.receiptEvidence.canonicalRecordingID,
                        sourcePackRevision: nil, decisions: nil, acceptedAt: Date(), nextReviewAt: deadline,
                        hostBinding: host, sidecarSHA256: Data(SHA256.hash(data: reconstructedData)), hostOutcome: outcome)
                    try JSONEncoder().encode(resumedMarker).write(to: captures.appendingPathComponent(prefix + ".speakers-accepted.json"))
                }
                coordinator.setRecoveryBlockedOrigins(recovery.blockedOrigins)
            }
            coordinator.resumePending()
            await coordinator.inventoryTask?.value
            func inventories() -> Int { log.entries.filter { $0.stage == "queue-inventory" }.count }
            #expect(inventories() == (backoff ? 0 : 1))
            #expect(coordinator.pendingSpeakerCount == 0)
            #expect(!log.entries.contains { $0.stage == "encode" })
            #expect(coordinator.speakerReviewCount == (hostReview && !backoff ? 1 : 0))
            if cancel { coordinator.shutdown() }
            let limit = Date().addingTimeInterval(5)
            while Date() < ((cancel || backoff) ? deadline.addingTimeInterval(0.2) : limit) {
                if !cancel && !backoff && inventories() > 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            if backoff {
                #expect(inventories() == 0)
                #expect(log.entries.contains { $0.stage == "retry-restored" })
                #expect(try #require(coordinator.nextAutomaticRetryAt) > deadline)
            } else if cancel {
                #expect(inventories() == 1)
            } else {
                #expect(inventories() > 1)
                #expect(coordinator.pendingSpeakerCount == 1)
                #expect(coordinator.pendingProcessingCount == 0)
            }
        }
    }
}

private enum DeliveryFixtureError: LocalizedError {
    case inventory, shutdown
    var errorDescription: String? {
        switch self {
        case .inventory: "synthetic inventory failure"
        case .shutdown: "synthetic shutdown failure"
        }
    }
}

@MainActor
private final class DeliveryFailureFixture {
    let root: URL
    let identity: InstallationSigningIdentity
    let evidence: ClientStoreValidatedEvidenceFixture
    var store: HarcTransferStore!
    var cache: HarcLibraryCache!
    var log: HarcDiagnosticLogStore!
    var coordinator: HarcDesktopClientTransferCoordinator?

    init(key: SoftwareP256SigningKey = SoftwareP256SigningKey()) throws {
        root = temporaryClientStoreDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        evidence = try ClientStoreValidatedEvidenceFixture(deviceKey: key)
        identity = InstallationSigningIdentity(key: InstallationSigningKey(keychainSoftware: key))
        store = try HarcTransferStore(rootDirectory: root, installationDeviceID: identity.deviceID,
            storageAttributes: RecordingStorageAttributes())
        _ = try store.adopt(evidence.adoption)
        cache = try HarcLibraryCache(rootDirectory: root, storageAttributes: RecordingStorageAttributes())
        log = try HarcDiagnosticLogStore(fileURL: root.appendingPathComponent("diagnostics.jsonl"))
    }

    func makeCoordinator(
        readOutboxes: (@Sendable () throws -> [StoredRecordingOutbox])? = nil,
        transferOverride: ((HarcMobileFinalizedMaster) async throws -> String?)? = nil
    ) throws -> HarcDesktopClientTransferCoordinator {
        let result = try HarcDesktopClientTransferCoordinator(identity: identity, store: store,
            libraryCache: cache, clientRoot: root, routeURL: root.appendingPathComponent("absent-route.json"),
            diagnosticLog: log, readOutboxes: readOutboxes, transferOverride: transferOverride)
        coordinator = result
        return result
    }

    func prepareRecording() throws {
        let master = root.appendingPathComponent("synthetic-master.wav")
        try Data([1, 2, 3]).write(to: master)
        _ = try store.persistFinalizedCapture(evidence.capture, masterFileURL: master)
        _ = try store.updateRecordingOutbox(for: evidence.origin) { machine in
            try machine.queue(); try machine.beginAuthorization()
            try machine.beginActiveUpload(); try machine.awaitHostCommit()
        }
        var attempt = evidence.attempt
        _ = try attempt.bindFinalManifest(using: evidence.manifestEvidence,
            generation: attempt.generation, at: attempt.generationBeganAt)
        try store.persistUploadAttempt(attempt, for: evidence.tuple)
    }

    func commitRecording() throws {
        _ = try store.persistVerifiedRecordingReceipt(HarcAuthenticatedRecordingReceiptV1(evidence: evidence.receiptEvidence))
        let captures = root.appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let prefix = evidence.origin.recordingUUID.uuidString.lowercased()
        let sidecar = HarcDesktopClientCaptureSidecar(capture: evidence.capture,
            transcript: SessionTranscript(startedAt: evidence.capture.captureStartedAt,
                endedAt: evidence.capture.captureEndedAt, audioPath: "synthetic-master.wav",
                joinedText: "synthetic", words: [], speakers: [], chunks: []),
            speakerEmbeddings: [], persistedAt: Date())
        let data = try JSONEncoder().encode(sidecar)
        try DurableFileIO.writeAtomically(data, to: captures.appendingPathComponent(prefix + ".capture.json"))
        let host = HarcDesktopHostEvidenceBinding(trust: evidence.tuple)
        let processing = HarcDesktopProcessingMarker(exactSignedMetadataSHA256: Data(repeating: 5, count: 32),
            disposition: 1, sidecarSHA256: Data(SHA256.hash(data: data)), acceptedAt: Date(), hostBinding: host)
        try DurableFileIO.writeAtomically(JSONEncoder().encode(processing), to: captures.appendingPathComponent(prefix + ".edge-accepted.json"))
        let marker = HarcDesktopSpeakerObservationMarker(canonicalRecordingID: evidence.receiptEvidence.canonicalRecordingID,
            sourcePackRevision: nil, decisions: [], acceptedAt: Date(), hostBinding: host,
            sidecarSHA256: Data(SHA256.hash(data: data)))
        try DurableFileIO.writeAtomically(JSONEncoder().encode(marker), to: captures.appendingPathComponent(prefix + ".speakers-accepted.json"))
    }

    func waitForUpload(_ coordinator: HarcDesktopClientTransferCoordinator) async throws {
        let expected = HarcDesktopClientTransferCoordinator.State.uploaded(evidence.origin.recordingUUID)
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.state != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.state == expected)
    }

    func removeSpeakerMarker() throws {
        let name = evidence.origin.recordingUUID.uuidString.lowercased() + ".speakers-accepted.json"
        try FileManager.default.removeItem(at: root.appendingPathComponent("Captures").appendingPathComponent(name))
    }

    func cleanup() {
        coordinator?.shutdown(); coordinator = nil
        cache = nil; store = nil; log = nil
        try? FileManager.default.removeItem(at: root)
    }
}
