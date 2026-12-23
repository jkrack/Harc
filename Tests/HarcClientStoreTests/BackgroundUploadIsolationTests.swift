import Foundation
import GRDB
import HarcDomain
import HarcTransfer
import Testing
@testable import HarcClientStore

@Suite("Background upload task isolation")
struct BackgroundUploadIsolationTests {
    @Test("Interruption rolls back the moved endpoint and mapping together for retry")
    func interruptedRouteReplacement() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let batch = try fixture.stage(seed: 1)
        let store = fixture.store
        let old = try SystemBackgroundTaskIdentity(taskIdentifier: 851)
        let new = try SystemBackgroundTaskIdentity(taskIdentifier: 852)
        let original = try #require(try store.backgroundBatch(id: batch.batchID)).capability
        try store.persistTaskMappingBeforeResume(old, batchID: batch.batchID)
        try store.persistBackgroundTaskFailure(old, batchID: batch.batchID, disposition: .failedRecoverable)
        let moved = Data([0x12, 0x34])
        for attempt in 1...2 {
            let inventory = try store.reconcileBackgroundTasks(observedSystemTasks: [])
            #expect(inventory.batchesToReschedule == [batch.batchID])
            #expect(try store.taskMappings().map(\.state) == [.failedRecoverable])
            #expect(try store.backgroundBatch(id: batch.batchID)?.capability == original)
            do {
                try store.persistTaskMappingBeforeResume(new, batchID: batch.batchID,
                    replacing: (original, moved), validateBeforeCommit: {
                        if attempt == 1 { throw CancellationError() }
                    })
                #expect(attempt == 2)
            } catch is CancellationError {
                #expect(attempt == 1)
            }
        }
        #expect(try store.taskMappings().map(\.state) == [.retired, .persistedBeforeResume])
        let saved = try #require(try store.backgroundBatch(id: batch.batchID))
        #expect(saved.capability.capabilityBindings == moved)
        #expect(saved.capability.credential == original.credential)
        #expect(saved.capability.expiresAt == original.expiresAt)
        #expect(try store.reconcileBackgroundTasks(observedSystemTasks: [new]).batchesToReschedule.isEmpty)
    }

    @Test("late old-task failure cannot security-block replacement work", arguments: [false, true])
    func staleFailureAfterCapabilityRefresh(refreshCredential: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let batch = try fixture.stage(seed: 1)
        let old = try SystemBackgroundTaskIdentity(taskIdentifier: 801)
        try fixture.store.persistTaskMappingBeforeResume(old, batchID: batch.batchID)
        try fixture.store.persistBackgroundTaskFailure(old, batchID: batch.batchID, disposition: .failedRecoverable)
        let replacement = try fixture.capability(seed: refreshCredential ? 2 : 1)
        try fixture.store.persistBackgroundBatchForScheduling(
            batch, bodyFileURL: fixture.bodyURL(batch), capability: replacement
        )
        _ = try fixture.store.updateRecordingOutbox(for: batch.originRecordingID) {
            try $0.retryRecoverable(); try $0.beginAuthorization(); try $0.beginActiveUpload()
        }
        let current = try SystemBackgroundTaskIdentity(taskIdentifier: 802)
        try fixture.store.persistTaskMappingBeforeResume(current, batchID: batch.batchID)
        try fixture.store.persistBackgroundTaskFailure(old, batchID: batch.batchID, disposition: .securityBlocked)
        #expect(try fixture.store.backgroundBatch(id: batch.batchID)?.state == .scheduled)
        #expect(try fixture.store.backgroundBatch(id: batch.batchID)?.capability == replacement)
        #expect(try fixture.store.recordingOutbox(for: batch.originRecordingID)?.stateMachine.state == .activeUpload)
        #expect(try fixture.store.taskMappings().first { $0.identity == current }?.state == .persistedBeforeResume)
        let reconciled = try fixture.store.reconcileBackgroundTasks(observedSystemTasks: [current])
        #expect(reconciled.matchedTasks == [current])
        #expect(reconciled.batchesToReschedule.isEmpty)
        #expect(try fixture.store.recordingOutbox(for: batch.originRecordingID)?.stateMachine.state == .activeUpload)
        #expect(try Data(contentsOf: fixture.masterURL(batch.originRecordingID)) == fixture.masterBytes)
        #expect(try fixture.store.cleanupIntent(for: batch.originRecordingID) == nil)
    }

    @Test("Same-Host grant advancement wins at mapping commit and isolates late old failures")
    func grantAdvanceAtMappingCommit() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store
        let batch = try fixture.stage(seed: 1)
        let live = try fixture.stage(seed: 2)
        let old = try SystemBackgroundTaskIdentity(taskIdentifier: 861)
        let pending = try SystemBackgroundTaskIdentity(taskIdentifier: 862)
        let current = try SystemBackgroundTaskIdentity(taskIdentifier: 863)
        try store.persistTaskMappingBeforeResume(old, batchID: batch.batchID)
        try store.persistTaskMappingBeforeResume(pending, batchID: live.batchID)
        let inventory = try store.reconcileBackgroundTasks(observedSystemTasks: [pending])
        #expect(inventory.batchesToReschedule == [batch.batchID])
        let adoption = try #require(try store.activeAdoption())
        let next = ClientStoreFixtures.grantEvidence(tuple: adoption.tuple, keyByte: 1,
            grantID: adoption.grant.grantID, registryEpoch: 2, status: .active, exactSignedBytes: Data([7, 8]))
        _ = try store.persistNextVerifiedGrant(next)
        #expect(throws: BackgroundCapabilityRefreshRequired.self) {
            try store.persistTaskMappingBeforeResume(current, batchID: batch.batchID,
                replacing: (fixture.capability(seed: 1), Data([9])), validateBeforeCommit: {})
        }
        #expect(try store.taskMappings().map(\.state) == [.retired, .retired])
        #expect(try store.backgroundBatch(id: batch.batchID)?.state == .expired)
        let replacement = try fixture.capability(seed: 2)
        try store.persistBackgroundBatchForScheduling(live, bodyFileURL: fixture.bodyURL(live), capability: replacement)
        try store.persistTaskMappingBeforeResume(current, batchID: live.batchID)
        _ = try store.persistNextVerifiedGrant(next)
        try store.persistBackgroundTaskFailure(pending, batchID: live.batchID, disposition: .securityBlocked)
        #expect(try store.taskMappings().map(\.state) == [.retired, .retired, .persistedBeforeResume])
        #expect(try store.backgroundBatch(id: live.batchID)?.capability == replacement)
        #expect(try store.recordingOutbox(for: live.originRecordingID)?.stateMachine.state == .activeUpload)
    }

    @Test("forgotten Host work cannot abort reconciliation for the newly adopted Host")
    func forgottenHostDoesNotAbortCurrentHostReconciliation() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let oldBatch = try fixture.stage(seed: 1)
        let old = try SystemBackgroundTaskIdentity(taskIdentifier: 811)
        try fixture.store.persistTaskMappingBeforeResume(old, batchID: oldBatch.batchID)
        #expect(try fixture.store.forgetActiveHost())
        try fixture.adopt(library: 2, key: 2)
        let currentBatch = try fixture.stage(seed: 2, library: 2, key: 2)
        let current = try SystemBackgroundTaskIdentity(taskIdentifier: 812)
        try fixture.store.persistTaskMappingBeforeResume(current, batchID: currentBatch.batchID)
        let snapshot = try fixture.store.backgroundTaskMappingsForTransport()
        #expect(snapshot.first { $0.identity == old }?.state == .retired)
        #expect(snapshot.first { $0.identity == current }?.state.isActive == true)
        let result = try fixture.store.reconcileBackgroundTasks(observedSystemTasks: [old, current])
        #expect(result.matchedTasks == [current])
        #expect(result.orphanedSystemTasks == [old])
        #expect(result.batchesToReschedule.isEmpty)
        #expect(try fixture.store.activeAdoption()?.tuple == ClientStoreFixtures.tuple(library: 2, authorityByte: 2))
        #expect(try fixture.store.taskMappings().first { $0.identity == old }?.state.rawValue == "retired")
        #expect(try fixture.store.reconcileBackgroundTasks(observedSystemTasks: []).batchesToReschedule == [currentBatch.batchID])
        #expect(try Data(contentsOf: fixture.masterURL(oldBatch.originRecordingID)) == fixture.masterBytes)
        #expect(try fixture.store.cleanupIntent(for: oldBatch.originRecordingID) == nil)
    }

    @Test("revoked-grant tasks are quarantined without reviving authorization")
    func revokedGrantRemainsRevoked() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let batch = try fixture.stage(seed: 1)
        let task = try SystemBackgroundTaskIdentity(taskIdentifier: 821)
        try fixture.store.persistTaskMappingBeforeResume(task, batchID: batch.batchID)
        let adoption = try #require(try fixture.store.activeAdoption())
        _ = try fixture.store.persistNextVerifiedGrant(ClientStoreFixtures.grantEvidence(
            tuple: adoption.tuple, keyByte: 1, grantID: adoption.grant.grantID,
            registryEpoch: 2, status: .revoked, exactSignedBytes: Data([7, 8])
        ))
        let result = try fixture.store.reconcileBackgroundTasks(observedSystemTasks: [task])
        #expect(result.matchedTasks.isEmpty)
        #expect(result.batchesToReschedule.isEmpty)
        #expect(result.orphanedSystemTasks == [task])
        #expect(try fixture.store.activeAdoption()?.grant.status == .revoked)
        #expect(throws: ClientStoreError.self) {
            try fixture.store.persistTaskMappingBeforeResume(
                SystemBackgroundTaskIdentity(taskIdentifier: 822), batchID: batch.batchID
            )
        }
        #expect(try Data(contentsOf: fixture.masterURL(batch.originRecordingID)) == fixture.masterBytes)
        #expect(try fixture.store.cleanupIntent(for: batch.originRecordingID) == nil)
    }

    @Test("corrupt database facts still surface and roll back reconciliation")
    func corruptBatchStillFailsClosed() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let batch = try fixture.stage(seed: 1)
        let task = try SystemBackgroundTaskIdentity(taskIdentifier: 831)
        try fixture.store.persistTaskMappingBeforeResume(task, batchID: batch.batchID)
        try fixture.store.database.queue.write { db in
            try db.execute(sql: "UPDATE upload_batches SET descriptor_json = ? WHERE batch_id = ?",
                           arguments: [Data([0]), batch.batchID.description])
        }
        #expect(throws: (any Error).self) {
            try fixture.store.reconcileBackgroundTasks(observedSystemTasks: [task])
        }
        #expect(try fixture.store.taskMappings().first?.state == .persistedBeforeResume)
        #expect(try Data(contentsOf: fixture.masterURL(batch.originRecordingID)) == fixture.masterBytes)
    }

    @Test("A denied recording needs current upload authority for its own Host",
          arguments: ["foreign", "revoked", "noScope", "advanced"])
    func deniedRecordingRetryIsScoped(_ transition: String) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store
        let adoption = try #require(try store.activeAdoption())
        let denied = try fixture.stage(seed: 1)
        let other = try fixture.stage(seed: 2)
        let hard = try fixture.stage(seed: 3)
        for (index, batch) in [denied, other, hard].enumerated() {
            let id = try SystemBackgroundTaskIdentity(taskIdentifier: 900 + index)
            try store.persistTaskMappingBeforeResume(id, batchID: batch.batchID)
            try store.persistBackgroundTaskFailure(id, batchID: batch.batchID,
                disposition: index == 2 ? .securityBlocked : .authorizationDenied)
        }
        if transition == "foreign" {
            try fixture.adopt(library: 2, key: 2)
        } else {
            _ = try store.persistNextVerifiedGrant(ClientStoreFixtures.grantEvidence(
                tuple: adoption.tuple, keyByte: 1, grantID: adoption.grant.grantID,
                scopes: transition == "noScope" ? [.recordingReadOwn] : [.recordingUploadOwn],
                registryEpoch: 2, status: transition == "revoked" ? .revoked : .active,
                exactSignedBytes: Data([7, 8])))
        }
        if transition == "advanced" {
            #expect(try store.canRetryDeniedBackgroundUpload(for: denied.originRecordingID))
            #expect(try store.resumeSecurityBlockedBackgroundUpload(for: denied.originRecordingID, requiringFreshGrant: true))
            #expect(try !store.resumeSecurityBlockedBackgroundUpload(for: hard.originRecordingID, requiringFreshGrant: true))
            #expect(try store.recordingOutbox(for: denied.originRecordingID)?.stateMachine.state == .queued)
        } else {
            #expect(throws: ClientStoreError.self) {
                try store.resumeSecurityBlockedBackgroundUpload(for: denied.originRecordingID, requiringFreshGrant: true)
            }
            #expect(try store.recordingOutbox(for: denied.originRecordingID)?.stateMachine.state == .securityBlocked)
        }
        #expect(try store.recordingOutbox(for: other.originRecordingID)?.stateMachine.state == .securityBlocked)
        #expect(try store.recordingOutbox(for: hard.originRecordingID)?.stateMachine.state == .securityBlocked)
        #expect(try store.reconcileBackgroundTasks(observedSystemTasks: []).batchesToReschedule.isEmpty)
    }

    @Test("Migration preserves unique authority, quarantines ambiguous history and keeps all bytes",
          arguments: [false, true])
    func migrateQueuedTask(repaired: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        if repaired {
            _ = try fixture.store.forgetActiveHost()
            try fixture.adopt(library: 1, key: 1)
        }
        let batch = try fixture.stage(seed: 1)
        let identity = try SystemBackgroundTaskIdentity(taskIdentifier: 960)
        try fixture.store.persistTaskMappingBeforeResume(identity, batchID: batch.batchID)
        let original = try #require(try fixture.store.backgroundBatch(id: batch.batchID))
        // Recreate v4 in this disposable database, including an OS-owned task.
        try fixture.store.database.queue.write { db in
            try db.execute(sql: """
                ALTER TABLE upload_batches DROP COLUMN adoption_id;
                ALTER TABLE upload_batches DROP COLUMN grant_epoch;
                ALTER TABLE upload_batches DROP COLUMN rejected_grant_epoch;
                DELETE FROM grdb_migrations WHERE identifier = 'v5_background_upload_authority';
                """)
        }
        let reopened = try HarcTransferStore(rootDirectory: fixture.root, installationDeviceID: ClientStoreFixtures.device(),
            storageAttributes: RecordingStorageAttributes())
        let migrated = try #require(try reopened.backgroundBatch(id: batch.batchID))
        #expect(migrated.capability == original.capability)
        #expect(migrated.descriptor == original.descriptor)
        if repaired {
            #expect(try reopened.taskMappings().map(\.state) == [.retired])
            #expect(migrated.state == .expired)
            #expect(throws: ClientStoreError.self) { try reopened.authorizedBackgroundTask(identity) }
        } else {
            #expect(try reopened.authorizedBackgroundTask(identity).0 == original)
        }
    }

    private struct Fixture {
        let root: URL
        let store: HarcTransferStore
        let masterBytes = Data("synthetic-local-master".utf8)
        init() throws {
            root = temporaryClientStoreDirectory()
            store = try HarcTransferStore(
                rootDirectory: root, installationDeviceID: ClientStoreFixtures.device(),
                storageAttributes: RecordingStorageAttributes()
            )
            try adopt(library: 1, key: 1)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func adopt(library: UInt32, key: UInt8) throws {
            _ = try store.adopt(ClientStoreFixtures.adoption(
                tuple: ClientStoreFixtures.tuple(library: library, authorityByte: key),
                keyByte: key, transportEpoch: 1, transportByte: key, grantEpoch: 1, grantByte: key
            ))
        }
        func capability(seed: UInt8) throws -> OpaqueBackgroundCapability {
            try OpaqueBackgroundCapability(
                credential: Data([seed]), capabilityBindings: Data([seed, 9]),
                expiresAt: ClientStoreFixtures.baseDate.addingTimeInterval(600)
            )
        }
        func masterURL(_ origin: OriginRecordingID) -> URL {
            root.appendingPathComponent("\(origin.recordingUUID).wav")
        }
        func bodyURL(_ batch: ImmutableAudioBatchDescriptor) -> URL {
            root.appendingPathComponent("\(batch.batchID).harcab1")
        }
        func stage(seed: UInt32, library: UInt32 = 1, key: UInt8 = 1) throws -> ImmutableAudioBatchDescriptor {
            let origin = ClientStoreFixtures.origin(recording: seed)
            try masterBytes.write(to: masterURL(origin))
            _ = try store.persistFinalizedCapture(ClientStoreFixtures.capture(origin: origin), masterFileURL: masterURL(origin))
            _ = try store.updateRecordingOutbox(for: origin) {
                try $0.queue(); try $0.beginAuthorization(); try $0.beginActiveUpload()
            }
            let prototype = ClientStoreFixtures.chunk(origin: origin)
            let chunk = try LogicalChunkDescriptor(
                originRecordingID: origin, chunkID: ChunkID(ClientStoreFixtures.uuid(9000 + seed)),
                chunkIndex: 0, canonicalStartFrame: 0, canonicalFrameCount: prototype.canonicalFrameCount,
                encoding: prototype.encoding, encodedByteLength: prototype.encodedByteLength,
                encodedSHA256: prototype.encodedSHA256, canonicalDecodedByteLength: prototype.canonicalDecodedByteLength,
                canonicalDecodedSHA256: prototype.canonicalDecodedSHA256
            )
            var attempt = try UploadAttempt(
                uploadID: UploadID(ClientStoreFixtures.uuid(8000 + seed)), ownerDeviceID: origin.deviceID,
                originRecordingID: origin, frozenProfile: ClientStoreFixtures.profile(), beganAt: ClientStoreFixtures.baseDate
            )
            try attempt.declare([chunk], generation: .initial, at: ClientStoreFixtures.baseDate)
            try store.persistUploadAttempt(attempt, for: ClientStoreFixtures.tuple(library: library, authorityByte: key))
            let batch = try ImmutableAudioBatchDescriptor(
                batchID: AudioBatchID(ClientStoreFixtures.uuid(7000 + seed)), uploadID: attempt.uploadID,
                generation: .initial, uploadProfileSHA256: attempt.frozenProfile.profileSHA256,
                originRecordingID: origin, ownerDeviceID: origin.deviceID, chunks: [chunk],
                exactBodyByteLength: 1200, exactBodySHA256: ImmutableBatchSHA256(ClientStoreFixtures.bytes(14))
            )
            try store.persistBackgroundBatch(batch, bodyFileURL: bodyURL(batch), capability: capability(seed: 1))
            return batch
        }
    }
}
