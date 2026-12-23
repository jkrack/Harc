import CryptoKit
import Foundation
import HarcAudioMobile
@testable import HarcClientStore
@testable import HarcClientTransport
import HarcDomain
import HarcIdentity
import HarcProtocol
import HarcTransfer
import Security
import os.lock
import XCTest
@testable import HarcMobile

@MainActor
final class HarcMobileUploadPreparationTests: XCTestCase {
    func testDeliveryBuildSelectsCAFALAC() {
        XCTAssertEqual(HarcMobileLosslessReleaseGate.selected, .cafALAC)
    }

    func testBurstOfBackgroundCompletionsCoalescesToOneFollowupBeforeRetry() async {
        let owner = HarcMobileBackgroundReconciliation()
        let entered = expectation(description: "first reconciliation started")
        var resume: CheckedContinuation<Void, Never>?
        var passes = 0
        var retries = 0
        func request() -> Task<Void, Never> {
            owner.request(
                reconcile: {
                    passes += 1
                    if passes == 1 {
                        await withCheckedContinuation {
                            resume = $0
                            entered.fulfill()
                        }
                        throw Fault.lostResponse
                    }
                },
                completed: { result in
                    if case .failure(let error) = result { XCTFail("Stale failure: \(error)") }
                    retries += 1
                }
            )
        }

        let work = request()
        let admission = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        guard admission == .completed else { return XCTFail("Reconciliation did not start") }
        for _ in 0 ..< 250 { _ = request() }
        XCTAssertEqual(passes, 1)
        XCTAssertEqual(retries, 0)
        resume?.resume()
        await work.value
        XCTAssertEqual(passes, 2)
        XCTAssertEqual(retries, 1)
        await request().value
        XCTAssertEqual(passes, 3)
        XCTAssertEqual(retries, 2)
    }

    func testUnpairedRecordingSkipsEncodingUntilAuthorizedPairing() async throws {
        let fixture = try await makeFixture()
        XCTAssertTrue(try fixture.store.forgetActiveHost())
        var calls = 0
        XCTAssertThrowsError(try HarcMobileUploadPreparation.canAttempt(origin: fixture.origin, store: fixture.store)) {
            guard case HarcMobileTransferError.notPaired = $0 else { return XCTFail("Wrong stop: \($0)") }
        }
        do {
            let _: [Int]? = try await HarcMobileUploadPreparation.artifacts(
                origin: fixture.origin, store: fixture.store, encode: { calls += 1; return [1] }
            )
            XCTFail("Unpaired encoding was admitted")
        } catch HarcMobileTransferError.notPaired {}
        XCTAssertEqual(calls, 0)
        let (adoption, _) = try await Self.open(fixture.bootstrap)
        _ = try fixture.store.adopt(adoption)
        XCTAssertTrue(try HarcMobileUploadPreparation.canAttempt(origin: fixture.origin, store: fixture.store))
        let artifacts = try await HarcMobileUploadPreparation.artifacts(
            origin: fixture.origin, store: fixture.store, encode: { calls += 1; return [1] }
        )
        XCTAssertEqual(artifacts, [1])
        XCTAssertEqual(calls, 1)
        XCTAssertNil(try fixture.store.verifiedRecordingReceipt(for: fixture.origin))
    }

    func testLostBeginReusesWholeIntentUnderAdditiveCapabilitiesWithoutEncoding() async throws {
        let fixture = try await makeFixture()
        let rpc = DroppedBeginRPC()
        var encodingCalls = 0
        let initialArtifacts: [Int]? = try await HarcMobileUploadPreparation.artifacts(
            origin: fixture.origin, store: fixture.store,
            encode: { encodingCalls += 1; return [1] }
        )
        XCTAssertEqual(initialArtifacts, [1])
        let first = try fixture.plan()
        try await fixture.loseBegin(first, session: fixture.session, rpc: rpc)
        let before = try XCTUnwrap(fixture.store.uploadBeginIntent(for: fixture.origin)).intent
        let additive = try fixture.sessionWithFeatures(["library.search.v1", "transfer.chunk.v1"])
        XCTAssertNotEqual(additive.negotiatedCapabilities.exactSHA256, fixture.session.negotiatedCapabilities.exactSHA256)
        var freshProfileCalls = 0
        var freshChunkCalls = 0
        let reusedArtifacts: [Int]? = try await HarcMobileUploadPreparation.artifacts(
            origin: fixture.origin, store: fixture.store,
            encode: { encodingCalls += 1; throw Fault.unexpectedEncoding }
        )
        XCTAssertNil(reusedArtifacts)
        let retry = try HarcMobileUploadPreparation.plan(
            origin: fixture.origin, store: fixture.store, currentTrustTuple: first.trustTuple,
            freshProfile: { freshProfileCalls += 1; return try fixture.profile(additive.negotiatedCapabilities) },
            freshChunks: { freshChunkCalls += 1; return first.chunks }
        )
        XCTAssertEqual(retry, first)
        XCTAssertEqual(freshProfileCalls, 0)
        XCTAssertEqual(freshChunkCalls, 0)
        XCTAssertEqual(encodingCalls, 1)
        try await fixture.loseBegin(retry, session: additive, rpc: rpc)
        XCTAssertEqual(try fixture.store.uploadBeginIntent(for: fixture.origin)?.intent, before)
        let requests = await rpc.requests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        XCTAssertEqual(try Data(contentsOf: fixture.masterURL), fixture.bytes)
        XCTAssertNil(try fixture.store.cleanupIntent(for: fixture.origin))
    }

    func testCurrentSessionStillMustSupportFrozenCapabilitiesAndAuthorization() async throws {
        for invalidSession in 0 ..< 3 {
            let fixture = try await makeFixture()
            let rpc = DroppedBeginRPC()
            let plan = try fixture.plan()
            try await fixture.loseBegin(plan, session: fixture.session, rpc: rpc)
            let session = try fixture.sessionWithFeatures(
                invalidSession == 0 ? [] : ["transfer.chunk.v1"],
                badAuthorization: invalidSession == 1, differentEncoding: invalidSession == 2
            )
            let replay = try HarcMobileUploadPreparation.plan(
                origin: fixture.origin, store: fixture.store, currentTrustTuple: plan.trustTuple,
                freshProfile: { throw Fault.unexpectedEncoding }, freshChunks: { throw Fault.unexpectedEncoding }
            )
            do {
                _ = try await fixture.uploader(rpc).drive(replay, openedSession: session, deviceSigner: fixture.bootstrap.deviceKey)
                XCTFail("Invalid current session must fail before BeginUpload")
            } catch {
                XCTAssertFalse(error is Fault, "Invalid session reached the synthetic transport: \(error)")
            }
            let requests = await rpc.requests()
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(try fixture.store.uploadBeginIntent(for: fixture.origin)?.intent.frozenProfile, plan.frozenProfile)
            XCTAssertEqual(try Data(contentsOf: fixture.masterURL), fixture.bytes)
        }
    }

    func testOldHostJobCannotDelayCurrentHostJobInSameQueuePass() async throws {
        let fixture = try await makeFixture()
        let oldPlan = try fixture.plan()
        try await fixture.loseBegin(oldPlan, session: fixture.session, rpc: DroppedBeginRPC())
        XCTAssertTrue(try fixture.store.forgetActiveHost())
        let hostB = try BootstrapClientFixture(
            deviceKey: fixture.bootstrap.deviceKey, libraryID: LibraryID(UUID()), authorityByte: 0x32
        )
        let (adoptionB, _) = try await Self.open(hostB)
        _ = try fixture.store.adopt(adoptionB)
        let current = OriginRecordingID(deviceID: fixture.origin.deviceID, recordingUUID: UUID())
        let currentURL = fixture.root.appendingPathComponent("host-b-master.pcm")
        try fixture.bytes.write(to: currentURL)
        _ = try fixture.store.persistFinalizedCapture(fixture.capture(current), masterFileURL: currentURL)
        let tupleB = AdoptedTrustTuple(libraryID: adoptionB.hostTrust.libraryID, hostAuthorityID: adoptionB.hostTrust.hostAuthorityID)
        XCTAssertThrowsError(try HarcMobileUploadPreparation.plan(
            origin: fixture.origin, store: fixture.store, currentTrustTuple: tupleB,
            freshProfile: { try fixture.profile(fixture.session.negotiatedCapabilities) }, freshChunks: { oldPlan.chunks }
        ))
        var queue = [fixture.origin, current]
        var completed: [OriginRecordingID] = []
        var skipped: [OriginRecordingID] = []
        var failures: [OriginRecordingID] = []
        try await HarcMobileTransferWorkQueue.drain(
            identity: { $0 },
            next: { queue.isEmpty ? nil : queue.removeFirst() },
            shouldAttempt: { try HarcMobileUploadPreparation.canAttempt(origin: $0, store: fixture.store) },
            process: {
                guard $0 == current else { throw Fault.wrongHost }
                completed.append($0) // Synthetic terminal outcome, no Host RPC or receipt.
            }, skipped: { skipped.append($0) }, failed: { origin, _ in failures.append(origin) }
        )
        XCTAssertEqual(completed, [current])
        XCTAssertEqual(skipped, [fixture.origin])
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(try fixture.store.activeAdoption()?.tuple, tupleB)
        XCTAssertEqual(try fixture.store.recordingOutboxes().count, 2)
        XCTAssertEqual(try Data(contentsOf: fixture.masterURL), fixture.bytes)
        XCTAssertEqual(try Data(contentsOf: currentURL), fixture.bytes)
        XCTAssertNil(try fixture.store.cleanupIntent(for: fixture.origin))
    }

    func testRecoverableFailureDoesNotStrandNextJobAndGlobalFailureStillStops() async throws {
        for globalStop in [false, true] {
            var queue = [1, 2]
            var completed: [Int] = []
            do {
                try await HarcMobileTransferWorkQueue.drain(
                    identity: { $0 },
                    next: { queue.isEmpty ? nil : queue.removeFirst() }, shouldAttempt: { _ in true },
                    process: { if $0 == 1 { throw Fault.lostResponse }; completed.append($0) },
                    skipped: { _ in }, failed: { _, error in if globalStop { throw error } }
                )
            } catch { XCTAssertTrue(globalStop) }
            XCTAssertEqual(completed, globalStop ? [] : [2])
            XCTAssertEqual(queue, globalStop ? [2] : [])
        }
    }

    func testFailedOriginRequeuedDuringPassIsAttemptedOnlyOnce() async throws {
        var queue = [1, 2]
        var attempts: [Int] = []
        var skipped: [Int] = []
        try await HarcMobileTransferWorkQueue.drain(
            identity: { $0 }, next: { queue.isEmpty ? nil : queue.removeFirst() },
            shouldAttempt: { _ in true }, process: {
                attempts.append($0)
                if $0 == 1 { throw Fault.lostResponse }
            }, skipped: { skipped.append($0) }, failed: { _, _ in queue.append(1) }
        )
        XCTAssertEqual(attempts, [1, 2])
        XCTAssertEqual(skipped, [1])
    }

    func testProductionFailureAdapterControlsQueueAndRetainsFailedMaster() async throws {
        let cases: [(String, any Error, Bool)] = [
            ("encodingFailed", HarcMobileALACEncodingError.encodingFailed(chunkIndex: 0), false),
            ("codecNotQualified", HarcMobileTransferError.codecNotQualified, true),
            ("notPaired", HarcMobileTransferError.notPaired, true),
            ("connectorNotPaired", HarcMobileHostSessionConnectorError.notPaired, true),
            ("pairingRepairRequired", HarcMobileHostSessionConnectorError.pairingRepairRequired, true),
            ("cancellation", CancellationError(), true),
            ("ordinary", Fault.lostResponse, false),
        ]
        for (name, injectedError, expectsStop) in cases {
            let fixture = try await makeFixture()
            let second = OriginRecordingID(deviceID: fixture.origin.deviceID, recordingUUID: UUID())
            let secondURL = fixture.root.appendingPathComponent("second-master.pcm")
            try fixture.bytes.write(to: secondURL)
            _ = try fixture.store.persistFinalizedCapture(fixture.capture(second), masterFileURL: secondURL)
            var queue = [fixture.origin, second]
            var completed: [OriginRecordingID] = []
            var presentations: [HarcMobileTransferFailurePresentation] = []
            var stopped = false
            do {
                try await HarcMobileTransferWorkQueue.drain(
                    identity: { $0 }, next: { queue.isEmpty ? nil : queue.removeFirst() },
                    shouldAttempt: { _ in true },
                    process: {
                        if $0 == fixture.origin { throw injectedError }
                        completed.append($0)
                    }, skipped: { _ in XCTFail("Unexpected skipped work for \(name)") },
                    failed: { origin, error in
                        // No test-chosen stop callback: this is the adapter used
                        // by the production coordinator's error handler.
                        try HarcMobileTransferFailureAdapter.handle(
                            error, origin: origin, store: fixture.store,
                            report: { presentations.append($0) },
                            persistenceFailure: { XCTFail("Adapter persistence failed: \($0)") }
                        )
                    }
                )
            } catch {
                stopped = true
                XCTAssertEqual(String(reflecting: error), String(reflecting: injectedError), name)
            }
            XCTAssertEqual(stopped, expectsStop, name)
            XCTAssertEqual(completed, expectsStop ? [] : [second], name)
            XCTAssertEqual(queue, expectsStop ? [second] : [], name)
            XCTAssertEqual(presentations.count, 1, name)
            switch (name, presentations.first) {
            case ("encodingFailed", .some(.retryNeeded)), ("ordinary", .some(.retryNeeded)),
                 ("codecNotQualified", .some(.codecQualificationRequired)),
                 ("notPaired", .some(.waitingForPairing)),
                 ("connectorNotPaired", .some(.waitingForPairing)),
                 ("pairingRepairRequired", .some(.securityBlocked)),
                 ("cancellation", .some(.cancelled)):
                break
            default:
                XCTFail("Wrong production presentation for \(name): \(presentations)")
            }
            if name == "encodingFailed", case .retryNeeded(let message)? = presentations.first {
                XCTAssertTrue(message.contains("saved on this iPhone"))
                XCTAssertFalse(message.lowercased().contains("qualification"))
            }
            if name == "pairingRepairRequired" {
                XCTAssertEqual(try fixture.store.recordingOutbox(for: fixture.origin)?.stateMachine.state, .securityBlocked)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.masterURL), fixture.bytes, name)
            XCTAssertEqual(try Data(contentsOf: secondURL), fixture.bytes, name)
            XCTAssertEqual(try fixture.store.recordingOutbox(for: fixture.origin)?.finalizedCapture.masterFileState, .present, name)
            XCTAssertNil(try fixture.store.cleanupIntent(for: fixture.origin), name)
            XCTAssertNil(try fixture.store.verifiedRecordingReceipt(for: fixture.origin), name)
        }
    }

    private static func open(_ fixture: BootstrapClientFixture) async throws -> (ValidatedClientAdoptionEvidence, HarcOpenedClientSession) {
        let client = try fixture.client(rpc: BootstrapClientFakeRPC(fixture: fixture))
        _ = try await client.beginPairing(ticket: fixture.ticket, deviceSigner: fixture.deviceKey,
                                        requestedScopes: fixture.scopes, deviceLabel: "Synthetic upload composition")
        guard case .approved(let adoption, _) = try await client.getPairingStatus() else { throw Fault.unexpectedCall }
        return (adoption, try await client.openSession(adoption: adoption, negotiatedCapabilities: fixture.negotiated, deviceSigner: fixture.deviceKey))
    }

    private func makeFixture(bootstrap: BootstrapClientFixture? = nil) async throws -> Fixture {
        let fixture = try await Fixture.make(bootstrap: bootstrap)
        let root = fixture.root
        let lifetime = fixture.lifetime
        _ = try lifetime.track(fixture.store)
        addTeardownBlock {
            try await lifetime.drain(root: root)
            try FileManager.default.removeItem(at: root)
        }
        return fixture
    }

    /// A fixture owns only ephemeral clients. Even an injected fake leaves a
    /// Foundation session retaining the delegate and its store until invalidation.
    private final class FixtureLifetime: Sendable {
        typealias Client = HarcBackgroundURLSessionUploadClientV1
        @MainActor private var clients = [Client]()
        private let probes = OSAllocatedUnfairLock(initialState: [@Sendable () -> Bool]())

        func track(_ store: HarcTransferStore) throws -> HarcTransferStore {
            let queue = try store.database.queue
            probes.withLock { checks in
                checks.append { [weak store, weak queue] in store != nil || queue != nil }
            }
            return store
        }

        @MainActor
        func makeClient(
            store: HarcTransferStore, now: @escaping @Sendable () -> Date,
            systemSession: (any HarcBackgroundUploadSessionV1)? = nil,
            recovery: HarcBackgroundRouteRecoveryV1? = nil,
            reconciliationBudget: Duration = .seconds(6),
            completionReporter: @escaping Client.CompletionReporter = { _ in },
            failureReporter: @escaping Client.FailureReporter = { _ in }
        ) -> Client {
            let client = Client.make(
                store: store, configuration: .ephemeral, now: now, systemSession: systemSession,
                recovery: recovery, reconciliationBudget: reconciliationBudget,
                completionReporter: completionReporter, failureReporter: failureReporter)
            clients.append(client)
            probes.withLock { checks in
                checks.append { [weak client, weak delegate = client.delegate] in client != nil || delegate != nil }
            }
            return client
        }

        @MainActor
        private func invalidateSessions() {
            for client in clients { client.abandonAllPendingSystemUploadsAfterUserConfirmation() }
            clients.removeAll()
        }

        // Weak references clear at the start of deinit. SQLite can still be
        // closing files then, so also check the fixture's actual file identities.
        func drain(root: URL) async throws {
            let path = try ClientStoreLocations(rootDirectory: root).transferDatabase.path
            let files = try ["", "-wal", "-shm"].compactMap { suffix -> stat? in
                var file = stat()
                if lstat(path + suffix, &file) == 0 { return file }
                if errno == ENOENT && !suffix.isEmpty { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            await invalidateSessions()
            let deadline = ContinuousClock.now + .seconds(5)
            while probes.withLock({ $0.contains { $0() } }) || Self.hasOpenFile(files) {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Upload fixture still owns a client, delegate, store, queue or file at \(path)")
                    throw Fault.unexpectedCall
                }
                await Task.yield()
            }
        }

        private static func hasOpenFile(_ files: [stat]) -> Bool {
            var opened = stat()
            for fd in 0..<getdtablesize() where fstat(fd, &opened) == 0 {
                if files.contains(where: { $0.st_dev == opened.st_dev && $0.st_ino == opened.st_ino }) {
                    return true
                }
            }
            return false
        }
    }

    private struct Fixture {
        let lifetime = FixtureLifetime()
        let root: URL
        let bootstrap: BootstrapClientFixture
        let session: HarcOpenedClientSession
        let store: HarcTransferStore
        let origin: OriginRecordingID
        let masterURL: URL
        let bytes = Data([1, 2, 3, 4, 5, 6, 7, 8])
        static func make(bootstrap: BootstrapClientFixture?) async throws -> Self {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let bootstrap = try bootstrap ?? BootstrapClientFixture()
            let (adoption, session) = try await HarcMobileUploadPreparationTests.open(bootstrap)
            let store = try HarcTransferStore(rootDirectory: root, installationDeviceID: bootstrap.deviceKey.publicKey.deviceID,
                                             storageAttributes: UploadStorageAttributes(),
                                             now: { Date(timeIntervalSince1970: Double(bootstrap.now) / 1000) })
            _ = try store.adopt(adoption)
            let origin = OriginRecordingID(deviceID: bootstrap.deviceKey.publicKey.deviceID, recordingUUID: UUID())
            let result = Self(root: root, bootstrap: bootstrap, session: session, store: store,
                              origin: origin, masterURL: root.appendingPathComponent("master.pcm"))
            try result.bytes.write(to: result.masterURL)
            _ = try store.persistFinalizedCapture(result.capture(origin), masterFileURL: result.masterURL)
            return result
        }
        func capture(_ origin: OriginRecordingID) throws -> FinalizedCapture {
            try FinalizedCapture(producingDeviceID: origin.deviceID, originRecordingID: origin,
                captureStartedAt: Date(timeIntervalSince1970: Double(bootstrap.now - 1000) / 1000),
                captureEndedAt: Date(timeIntervalSince1970: Double(bootstrap.now) / 1000),
                captureStartedMonotonicNanoseconds: 1000, captureEndedMonotonicNanoseconds: 2000,
                finalizationReason: .userStopped, totalCanonicalFrames: 4, totalCanonicalBytes: 8,
                canonicalPCMSHA256: CanonicalPCMHash(Data(SHA256.hash(data: bytes))), discontinuities: [])
        }
        func profile(_ negotiated: HarcValidatedNegotiatedCapabilitiesV1) throws -> FrozenUploadProfile {
            let provisional = try FrozenUploadProfile(protocolVersion: TransferProtocolVersion(minor: 0), encoding: .rawPCMFixture,
                requiredCapabilities: negotiated.selectedFeatureIDs.map(TransferCapabilityID.init).sorted(),
                negotiatedCapabilitiesSHA256: NegotiatedCapabilitiesSHA256(negotiated.exactSHA256),
                profileSHA256: UploadProfileSHA256(Data(repeating: 0, count: 32)), purpose: .fixtureLoopback)
            let payload = try HarcExactProtobufPayload(serializingOnce: Harc_V1_UploadProfileV1(provisional))
            return try FrozenUploadProfile(protocolVersion: provisional.protocolVersion, encoding: provisional.encoding,
                requiredCapabilities: provisional.requiredCapabilities, negotiatedCapabilitiesSHA256: provisional.negotiatedCapabilitiesSHA256,
                profileSHA256: UploadProfileSHA256(HarcSignedEnvelopeV1.payloadDigest(payload.exactBytes)), purpose: .fixtureLoopback)
        }
        func plan() throws -> HarcForegroundRecordingUploadPlan {
            let chunkURL = root.appendingPathComponent("chunk.pcm")
            try bytes.write(to: chunkURL)
            let hash = Data(SHA256.hash(data: bytes))
            let chunk = try LogicalChunkDescriptor(originRecordingID: origin, chunkID: ChunkID(UUID()), chunkIndex: 0,
                canonicalStartFrame: 0, canonicalFrameCount: 4, encoding: .rawPCMFixture, encodedByteLength: 8,
                encodedSHA256: EncodedChunkSHA256(hash), canonicalDecodedByteLength: 8, canonicalDecodedSHA256: CanonicalPCMHash(hash))
            return try HarcMobileUploadPreparation.plan(origin: origin, store: store,
                currentTrustTuple: AdoptedTrustTuple(libraryID: session.grant.hostTrust.libraryID, hostAuthorityID: session.grant.hostTrust.hostAuthorityID),
                freshProfile: { try profile(session.negotiatedCapabilities) },
                freshChunks: { [try HarcForegroundEncodedChunk(descriptor: chunk, encodedFileURL: chunkURL)] })
        }
        func sessionWithFeatures(_ features: [String], badAuthorization: Bool = false, differentEncoding: Bool = false) throws -> HarcOpenedClientSession {
            var raw = BootstrapClientFixture.makeNegotiatedCapabilities()
            raw.selectedFeatureIds = features
            if differentEncoding { raw.encoding = Harc_V1_LosslessEncodingConfigurationV1(.cafALAC) }
            let negotiated = try HarcValidatedNegotiatedCapabilitiesV1(serializingOnce: raw,
                policy: HarcCapabilityPolicyV1(supportedFeatureIDs: ["library.search.v1", "transfer.chunk.v1"],
                    supportedDescriptorSchemaIDs: [ChunkDescriptorSchema.v1.rawValue], supportedEncodings: [.rawPCMFixture, .cafALAC], allowRawPCMFixture: true))
            let credential = Data([1]) + Data(repeating: 0x73, count: 47)
            return HarcOpenedClientSession(credential: credential,
                authorizationHeader: badAuthorization ? "HarcSession invalid" : try HarcBootstrapAuthorization.sessionHeader(credential: credential),
                issuedAtUnixMilliseconds: session.issuedAtUnixMilliseconds, expiresAtUnixMilliseconds: session.expiresAtUnixMilliseconds,
                serverTimeUnixMilliseconds: session.serverTimeUnixMilliseconds, grant: session.grant,
                negotiatedCapabilities: negotiated, tlsSPKISHA256: session.tlsSPKISHA256)
        }
        func uploader(_ rpc: DroppedBeginRPC) -> HarcForegroundRecordingOutboxCoordinator {
            HarcForegroundRecordingOutboxCoordinator(store: store, transport: rpc,
                now: { Date(timeIntervalSince1970: Double(bootstrap.now) / 1000) })
        }
        func loseBegin(_ plan: HarcForegroundRecordingUploadPlan, session: HarcOpenedClientSession, rpc: DroppedBeginRPC) async throws {
            do {
                _ = try await uploader(rpc).drive(plan, openedSession: session, deviceSigner: bootstrap.deviceKey)
                XCTFail("Synthetic transport must drop the Begin response")
            } catch let fault as Fault { XCTAssertEqual(fault, .lostResponse) }
        }
    }
}

private enum Fault: Error, Equatable { case lostResponse, unexpectedCall, unexpectedEncoding, wrongHost }
private struct UploadStorageAttributes: ClientStoreStorageAttributeApplying {
    func isProtectedDataAvailable(for _: ClientStoreStoragePolicy) -> Bool { true }
    func applyAndVerify(_: ClientStoreStoragePolicy, to _: ClientStoreStorageArtifact) throws {}
}
private actor DroppedBeginRPC: HarcRecordingTransferRPCTransport {
    private var captured: [Data] = []
    func requests() -> [Data] { captured }
    func beginUpload(_ request: Harc_V1_BeginUploadRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_BeginUploadResponseV1 {
        captured.append(try HarcExactProtobufPayload(serializingOnce: request).exactBytes)
        throw Fault.lostResponse
    }
    func declareChunks(_: Harc_V1_DeclareChunksRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_DeclareChunksResponseV1 { throw Fault.unexpectedCall }
    func uploadChunks(authorization _: HarcRecordingTransferAuthorization, requestProducer _: @escaping HarcUploadChunkRequestProducer, responseConsumer _: @escaping HarcUploadChunkResponseConsumer) async throws { throw Fault.unexpectedCall }
    func reconcileUpload(_: Harc_V1_ReconcileUploadRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_ReconcileUploadResponseV1 { throw Fault.unexpectedCall }
    func commitUpload(_: Harc_V1_CommitUploadRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_CommitUploadResponseV1 { throw Fault.unexpectedCall }
    func abandonUpload(_: Harc_V1_AbandonUploadRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_AbandonUploadResponseV1 { throw Fault.unexpectedCall }
    func getRecordingStatus(_: Harc_V1_GetRecordingStatusRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_GetRecordingStatusResponseV1 { throw Fault.unexpectedCall }
    func mintBackgroundUploadAuthorization(_: Harc_V1_MintBackgroundCapabilityRequestV1, authorization _: HarcRecordingTransferAuthorization) async throws -> Harc_V1_MintBackgroundCapabilityResponseV1 { throw Fault.unexpectedCall }
}

// System termination (T2) delivers a UIKit wake. A swipe-quit (T3) has no
// such callback and depends on manual launch. No live session or Host here.
extension HarcMobileUploadPreparationTests {
    private func stagedWake(bootstrap: BootstrapClientFixture? = nil, elapsed: TimeInterval = 120,
                            lifetime: TimeInterval = 60) async throws -> LockedWake {
        let wake = try await stageUpload(bootstrap: bootstrap, elapsed: elapsed, lifetime: lifetime)
        try await wake.lifetime.drain(root: wake.root)
        return wake
    }

    private func stageUpload(bootstrap: BootstrapClientFixture?, elapsed: TimeInterval,
                             lifetime: TimeInterval) async throws -> LockedWake {
        let fixture = try await makeFixture(bootstrap: bootstrap)
        let plan = try fixture.plan()
        let now = Date(timeIntervalSince1970: Double(fixture.bootstrap.now) / 1000)
        let store = fixture.store
        _ = try store.updateRecordingOutbox(for: fixture.origin) {
            try $0.queue()
            try $0.beginAuthorization()
            try $0.beginActiveUpload()
        }
        var attempt = try UploadAttempt(
            uploadID: plan.uploadID, ownerDeviceID: fixture.origin.deviceID,
            originRecordingID: fixture.origin, frozenProfile: plan.frozenProfile, beganAt: now
        )
        try attempt.declare(plan.chunks.map(\.descriptor), generation: .initial, at: now)
        try store.persistUploadAttempt(attempt, for: plan.trustTuple)
        for chunk in plan.chunks {
            var machine = ChunkOutboxStateMachine()
            try machine.beginEncoding()
            try machine.markReady()
            try machine.schedule()
            try store.persistEncodedChunk(uploadID: plan.uploadID, descriptor: chunk.descriptor,
                encodedFileURL: chunk.encodedFileURL, stateMachine: machine)
        }
        let preparer = try HarcMobileBackgroundBatchPreparer(
            locations: HarcMobileCaptureLocations(applicationSupportRoot: fixture.root)
        )
        let batches = try await preparer.prepareBatches(plan: plan, generation: .initial, chunks: plan.chunks)
        let batch = try XCTUnwrap(batches.first)
        let descriptor = batch.descriptor
        let path = "/v1/uploads/\(plan.uploadID)/batches/\(descriptor.batchID)"
        let credential = Data(repeating: 0xa5, count: 48)
        let binding = try HarcBackgroundUploadEndpointBindingV1(
            absoluteUploadURL: XCTUnwrap(URL(string: "https://original.local:49000" + path)),
            httpMethod: "PUT", httpPath: path, uploadID: plan.uploadID, generation: .initial,
            batchID: descriptor.batchID, exactBodyByteLength: descriptor.exactBodyByteLength,
            exactBodySHA256: descriptor.exactBodySHA256, byteCeiling: descriptor.exactBodyByteLength,
            minimumTransportSetEpoch: 1, trustTuple: plan.trustTuple,
            credentialSHA256: Data(SHA256.hash(data: credential)), expiresAt: now.addingTimeInterval(lifetime)
        )
        let capability = try OpaqueBackgroundCapability(
            credential: credential, capabilityBindings: binding.exactBytes(), expiresAt: binding.expiresAt
        )
        try store.persistBackgroundBatch(descriptor, bodyFileURL: batch.bodyFileURL, capability: capability)
        try store.persistTaskMappingBeforeResume(SystemBackgroundTaskIdentity(taskIdentifier: 7),
            batchID: descriptor.batchID)
        _ = try store.requestCleanup(for: fixture.origin, requestedAt: now)
        let job = try HarcBackgroundUploadJobV1(descriptor: descriptor, bodyFileURL: batch.bodyFileURL,
            capability: capability, endpointBinding: binding)
        let ack = try HarcBatchAcknowledgementCodecV1().issueBatchAcknowledgement(
            claims: BatchAcknowledgementClaims(hostTrust: fixture.bootstrap.hostTrust,
                batch: descriptor, acknowledgementID: UUID(), durableAt: now),
            hostAuthoritySigner: fixture.bootstrap.authorityKey
        )
        // Return only persisted identities and simulated OS data. The original
        // store, app session and pairing client do not survive the relaunch.
        return try LockedWake(lifetime: fixture.lifetime, root: fixture.root, master: fixture.masterURL, masterBytes: fixture.bytes,
            key: fixture.bootstrap.deviceKey, job: job, body: Data(contentsOf: batch.bodyFileURL),
            signedACK: ack.exactAcknowledgementObject.exactBytes, now: now.addingTimeInterval(elapsed))
    }

    private struct LockedWake {
        let lifetime: FixtureLifetime
        let root, master: URL
        let masterBytes: Data
        let key: SoftwareP256SigningKey
        let job: HarcBackgroundUploadJobV1
        let body, signedACK: Data
        let now: Date

        func event(tamper: Bool = false) throws -> HarcBackgroundUploadCompletionEventV1 {
            var bytes = signedACK
            if tamper { bytes[bytes.count - 1] ^= 1 }
            let response = try XCTUnwrap(HTTPURLResponse(
                url: job.endpointBinding.absoluteUploadURL, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": HarcBackgroundUploadHTTPRequestV1.acknowledgementContentType,
                    "Content-Length": String(bytes.count), "Cache-Control": "no-store",
                ]))
            return try HarcBackgroundUploadCompletionEventV1(
                taskIdentifier: 7,
                taskDescription: HarcBackgroundUploadHTTPRequestV1.taskDescription(batchID: job.descriptor.batchID),
                originalRequest: HarcBackgroundUploadHTTPRequestV1.makeRequest(for: job),
                response: HarcBackgroundUploadHTTPResponseV1(response), responseBody: bytes,
                responseOverflowed: false, transportFailure: nil
            )
        }

        func openStore(at date: Date? = nil) throws -> HarcTransferStore {
            try lifetime.track(HarcTransferStore(rootDirectory: root, installationDeviceID: key.publicKey.deviceID,
                now: { [now] in date ?? now }))
        }

        @MainActor
        func restore(keys: any InstallationSigningKeyStore) async throws -> HarcTransferStore {
            try await lifetime.track(HarcMobileAppModel.existingTransferStore(root: root, keys: keys, now: { [now] in now }))
        }

        // Completion callbacks deliberately read through a second connection
        // while the bridge is live. This is a visibility check, not a relaunch.
        func checkDisk(expected: BackgroundBatchState) throws {
            let store = try openStore()
            let origin = job.descriptor.originRecordingID
            let batch = try XCTUnwrap(store.backgroundBatch(id: job.descriptor.batchID))
            XCTAssertEqual(batch.state, expected)
            let accepted = expected == .completed
            XCTAssertEqual(batch.durableACK?.exactBytes, accepted ? signedACK : nil)
            let chunks = try store.chunks(uploadID: job.descriptor.uploadID)
            XCTAssertEqual(chunks.count, 1)
            XCTAssertEqual(chunks.first?.durableACK?.exactBytes, accepted ? signedACK : nil)
            XCTAssertEqual(chunks.first?.stateMachine.state == .durableAtHost, accepted)
            let taskState: BackgroundTaskMappingState
            switch expected {
            case .completed: taskState = .completed
            case .scheduled: taskState = .persistedBeforeResume
            case .needsReschedule: taskState = .missingFromSystem
            case .securityBlocked: taskState = .securityBlocked
            default: return XCTFail("Unexpected batch expectation")
            }
            XCTAssertEqual(try store.taskMappings().map(\.state), [taskState])
            let outboxes = try store.recordingOutboxes()
            XCTAssertEqual(outboxes.map { $0.finalizedCapture.masterFileURL.standardizedFileURL },
                [master.standardizedFileURL])
            XCTAssertEqual(outboxes.first?.finalizedCapture.masterFileState, .present)
            XCTAssertNil(try store.verifiedRecordingReceipt(for: origin))
            XCTAssertEqual(try store.cleanupIntent(for: origin)?.isEligible, false)
            XCTAssertEqual(try Data(contentsOf: master), masterBytes)
            XCTAssertEqual(try Data(contentsOf: job.bodyFileURL), body)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("LibraryCache").path))
        }
    }

    func testLockedRelaunchPersistsVerifiedACKBeforeEveryCompletion() async throws {
        let wake = try await stagedWake()
        let keys = InMemorySoftwareInstallationKeyStore(initialKey: wake.key)
        let locked = HarcMobileProtectedLibraryCache(protectedDataAvailable: false, isForeground: false,
            notifications: NotificationCenter())
        XCTAssertThrowsError(try locked.makeCache(rootDirectory: wake.root))
        let configuration = HarcBackgroundURLSessionConfigurationV1.makeProduction()
        let id = SystemBackgroundTaskIdentity.stableSessionIdentifier
        XCTAssertEqual(configuration.identifier, id)
        XCTAssertTrue(configuration.sessionSendsLaunchEvents)
        let event = try wake.event()
        let reported = expectation(description: "verified ACK reporter entered")
        let drained = expectation(description: "both UIKit handlers returned")
        drained.expectedFulfillmentCount = 2
        let barrier = AsyncStream<Void>.makeStream()
        defer { barrier.continuation.finish() }
        var clients = 0
        var calls = [Int]()
        let bridge = HarcMobileBackgroundSessionBridge(restore: {
            try await wake.restore(keys: keys)
        }, makeClient: { store, finished in
            clients += 1
            // Expired at relaunch so even a failed test cannot schedule a PUT.
            let client = wake.lifetime.makeClient(
                store: store, now: { wake.now },
                completionReporter: { _ in
                    reported.fulfill()
                    for await _ in barrier.stream {}
                    await finished()
                }, failureReporter: { _ in XCTFail("Valid signed response rejected") }
            )
            // Finish-events beats handler installation and durable work.
            client.delegate.receiveCompletion(event)
            client.delegate.receiveCompletion(event)
            client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
            return client
        })
        for index in 1...2 {
            bridge.install(identifier: id) {
                XCTAssertTrue(Thread.isMainThread)
                do { try wake.checkDisk(expected: .completed) }
                catch { XCTFail("Could not reopen ACK at completion: \(error)") }
                calls.append(index)
                drained.fulfill()
            }
        }
        let entered = await XCTWaiter.fulfillment(of: [reported], timeout: 5)
        XCTAssertEqual(entered, .completed)
        XCTAssertTrue(calls.isEmpty)
        barrier.continuation.finish()
        let result = await XCTWaiter.fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(calls, [1, 2])
        XCTAssertFalse(locked.isCacheAccessAvailable)
        // Only now simulate repeated unlock / app setup.
        for _ in 0..<3 {
            _ = try await bridge.prepareForApp { throw Fault.unexpectedCall }
        }
        XCTAssertEqual(clients, 1)
        XCTAssertEqual(calls, [1, 2])
        try wake.checkDisk(expected: .completed)
    }

    private struct BeforeFirstUnlock: InstallationSigningKeyStore {
        func load() async throws -> InstallationSigningKey? {
            throw InstallationKeychainError.unexpectedStatus(errSecInteractionNotAllowed)
        }

        func createPreferredIfAbsent() async throws -> InstallationSigningKeyInsertResult {
            XCTFail("A background wake must never provision an identity")
            throw Fault.unexpectedCall
        }
    }

    func testLockedWakeFailsClosedThenRetriesAndRejectsTampering() async throws {
        let wake = try await stagedWake()
        let id = SystemBackgroundTaskIdentity.stableSessionIdentifier
        let missing = InMemorySoftwareInstallationKeyStore()
        let keys = InMemorySoftwareInstallationKeyStore(initialKey: wake.key)
        var availableKeys: any InstallationSigningKeyStore = BeforeFirstUnlock()
        var attached: HarcBackgroundURLSessionUploadClientV1?
        let ready = expectation(description: "restored after first unlock")
        let bridge = HarcMobileBackgroundSessionBridge(restore: {
            try await wake.restore(keys: availableKeys)
        }, makeClient: { store, _ in
            let client = wake.lifetime.makeClient(
                store: store, now: { wake.now })
            attached = client
            ready.fulfill()
            return client
        })
        var calls = [Int]()
        bridge.install(identifier: "unrelated") { calls.append(0) }
        let unavailable = expectation(description: "unavailable identity drained")
        bridge.install(identifier: id) { calls.append(1); unavailable.fulfill() }
        let denied = await XCTWaiter.fulfillment(of: [unavailable], timeout: 5)
        XCTAssertEqual(denied, .completed)
        XCTAssertEqual(calls, [0, 1])
        XCTAssertNil(attached)
        try wake.checkDisk(expected: .scheduled)

        availableKeys = missing
        let missingKey = expectation(description: "missing key is not replaced")
        bridge.install(identifier: id) { calls.append(2); missingKey.fulfill() }
        let failed = await XCTWaiter.fulfillment(of: [missingKey], timeout: 5)
        XCTAssertEqual(failed, .completed)
        XCTAssertNil(attached)
        let absent = await missing.load()
        XCTAssertNil(absent)
        try wake.checkDisk(expected: .scheduled)

        availableKeys = keys
        let rejected = expectation(description: "rejection durable before completion")
        bridge.install(identifier: id) {
            do { try wake.checkDisk(expected: .securityBlocked) }
            catch { XCTFail("Could not reopen rejected batch: \(error)") }
            calls.append(3)
            rejected.fulfill()
        }
        let opened = await XCTWaiter.fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(opened, .completed)
        let client = try XCTUnwrap(attached)
        let reused = try await bridge.prepareForApp { throw Fault.unexpectedCall }
        XCTAssertTrue(client === reused.client)
        XCTAssertEqual(calls, [0, 1, 2])
        client.delegate.receiveCompletion(try wake.event(tamper: true))
        client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let result = await XCTWaiter.fulfillment(of: [rejected], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(calls, [0, 1, 2, 3])
        try wake.checkDisk(expected: .securityBlocked)
    }

    func testSwipeQuitWaitsForManualLaunchAndKeepsOneRetry() async throws {
        let wake = try await stagedWake()
        let bridge = HarcMobileBackgroundSessionBridge(restore: {
            throw Fault.unexpectedCall
        }, makeClient: { store, _ in
            wake.lifetime.makeClient(
                store: store, now: { wake.now })
        })
        // No UIKit wake. The absent system task first becomes eligible at
        // manual launch. An expired capability requires authenticated refresh.
        try wake.checkDisk(expected: .scheduled)
        let session = try await bridge.prepareForApp {
            try await wake.restore(keys: InMemorySoftwareInstallationKeyStore(initialKey: wake.key))
        }
        for _ in 0..<2 {
            let result = try await session.client.reconcileAfterRelaunch()
            XCTAssertEqual(result.batchesRequiringCapabilityRefresh, [wake.job.descriptor.batchID])
            XCTAssertTrue(result.newlyScheduledTasks.isEmpty)
            try wake.checkDisk(expected: .needsReschedule)
        }
    }
}

extension HarcMobileUploadPreparationTests {
    private actor StalledInventory: HarcBackgroundUploadSessionV1 {
        let entered: XCTestExpectation
        let release = AsyncStream<Void>.makeStream()
        private(set) var passes = 0

        nonisolated let uploads: FakeSession?
        init(entered: XCTestExpectation, uploads: FakeSession? = nil) {
            self.entered = entered
            self.uploads = uploads
        }

        func allTasks() async throws -> [any HarcBackgroundUploadSystemTaskV1] {
            passes += 1
            if passes == 1 {
                entered.fulfill()
                // Simulate a system callback that cannot be cancelled.
                await Task { for await _ in release.stream {} }.value
            }
            return []
        }

        nonisolated func makeUploadTask(request: URLRequest, bodyFileURL: URL) throws
            -> any HarcBackgroundUploadSystemTaskV1 {
            if let uploads { return try uploads.makeUploadTask(request: request, bodyFileURL: bodyFileURL) }
            XCTFail("A pending response must not be replaced")
            throw Fault.unexpectedCall
        }
    }

    private final class FakeUpload: HarcBackgroundUploadSystemTaskV1, @unchecked Sendable {
        var taskIdentifier = 8
        let originalRequest: URLRequest?
        let body: URL
        var taskDescription: String?
        var state = HarcBackgroundSystemTaskStateV1.suspended
        var resumes = 0

        init(request: URLRequest, body: URL) {
            originalRequest = request
            self.body = body
        }
        func resume() { resumes += 1; state = .running }
        func cancel() { state = .canceling }
    }

    // Accessed serially by the upload actor and inspected only after the wake drains.
    private final class FakeSession: HarcBackgroundUploadSessionV1, @unchecked Sendable {
        var tasks = [FakeUpload]()
        var flushes = 0
        func flushConnections() async throws { flushes += 1 }
        func allTasks() async throws -> [any HarcBackgroundUploadSystemTaskV1] { tasks.filter { $0.state != .canceling } }
        func makeUploadTask(request: URLRequest, bodyFileURL: URL) throws -> any HarcBackgroundUploadSystemTaskV1 {
            let task = FakeUpload(request: request, body: bodyFileURL)
            task.taskIdentifier += tasks.count
            tasks.append(task)
            return task
        }
    }

    func testLockedInventoryDeadlinePreservesNextWakeAndACK() async throws {
        let wake = try await stagedWake(elapsed: 10)
        let entered = expectation(description: "Inventory never replies during wake")
        let inventory = StalledInventory(entered: entered)
        defer { inventory.release.continuation.finish() }
        let bridge = HarcMobileBackgroundSessionBridge(restore: { throw Fault.unexpectedCall },
            makeClient: { store, _ in
                wake.lifetime.makeClient(
                    store: store, now: { wake.now },
                    systemSession: inventory, reconciliationBudget: .milliseconds(100))
            })
        let session = try await bridge.prepareForApp {
            try wake.openStore()
        }
        let id = SystemBackgroundTaskIdentity.stableSessionIdentifier
        let first = expectation(description: "Joined callbacks return on deadline")
        first.expectedFulfillmentCount = 2
        var calls = [Int]()
        for index in 1...2 {
            bridge.install(identifier: id) { calls.append(index); first.fulfill() }
        }
        session.client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let timeout = await XCTWaiter.fulfillment(of: [entered, first], timeout: 3, enforceOrder: true)
        guard timeout == .completed else { return XCTFail("UIKit held by getAllTasks") }
        XCTAssertEqual(calls, [1, 2])
        try wake.checkDisk(expected: .scheduled)

        let next = expectation(description: "New wake owns its own inventory and durable ACK")
        bridge.install(identifier: id) { calls.append(3); next.fulfill() }
        session.client.delegate.receiveCompletion(try wake.event())
        session.client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let drained = await XCTWaiter.fulfillment(of: [next], timeout: 3)
        XCTAssertEqual(drained, .completed)
        let passes = await inventory.passes
        XCTAssertEqual(passes, 2)
        inventory.release.continuation.finish()
        try wake.checkDisk(expected: .completed)
        XCTAssertEqual(calls, [1, 2, 3])
    }

    func testRepeatedRequestsCannotExtendFirstWakeOrDropThirdPass() async {
        let owner = HarcMobileBackgroundReconciliation()
        let third = expectation(description: "Third pass started")
        let returned = expectation(description: "First caller returned before third finishes")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        var passes = 0
        var retries = 0
        var last: Task<Void, Never>?
        func request() -> Task<Void, Never> {
            owner.request(reconcile: {
                passes += 1
                if passes < 3 {
                    for _ in 0..<50 { last = request() }
                } else {
                    third.fulfill()
                    for await _ in release.stream {}
                }
            }, completed: { _ in retries += 1 })
        }
        let first = request()
        Task { await first.value; returned.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [third, returned], timeout: 3)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(retries, 0)
        release.continuation.finish()
        await last?.value
        XCTAssertEqual(passes, 3)
        XCTAssertEqual(retries, 1)
    }

    func testLockedMissingCommitAcceptsLateExactACKBeforeCompletion() async throws {
        let wake = try await stagedWake(elapsed: 10)
        let store = try wake.openStore()
        let system = FakeSession()
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: system)
        _ = try store.reconcileBackgroundTasks(observedSystemTasks: [])
        try wake.checkDisk(expected: .needsReschedule)
        let done = expectation(description: "Exact signed ACK durable when UIKit is released")
        try client.installBackgroundEventsCompletionHandler(
            sessionIdentifier: SystemBackgroundTaskIdentity.stableSessionIdentifier) {
                do { try wake.checkDisk(expected: .completed) }
                catch { XCTFail("Unable to reopen ACK") }
                done.fulfill()
            }
        client.delegate.receiveCompletion(try wake.event())
        client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let drained = await XCTWaiter.fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(drained, .completed)
        _ = try await client.reconcileAfterRelaunch()
        XCTAssertTrue(system.tasks.isEmpty)
    }

    func testLockedRePairCannotReviveQueuedUpload() async throws {
        let host = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: host, elapsed: 10)
        let store = try wake.openStore()
        let (adoption, _) = try await Self.open(host)
        let before = try XCTUnwrap(store.activeAdoption())
        _ = try store.adoptApprovedForegroundPairing(adoption)
        XCTAssertEqual(try store.activeAdoption()?.adoptionID, before.adoptionID)
        XCTAssertTrue(try XCTUnwrap(store.taskMappings().first).state.isActive)
        XCTAssertTrue(try store.forgetActiveHost())
        _ = try store.adoptApprovedForegroundPairing(adoption)
        XCTAssertNotEqual(try store.activeAdoption()?.adoptionID, before.adoptionID)
        XCTAssertEqual(try store.taskMappings().map(\.state), [.retired])
        XCTAssertEqual(try store.backgroundBatch(id: wake.job.descriptor.batchID)?.state, .expired)
        let system = FakeSession()
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: system)
        _ = try await client.reconcileAfterRelaunch()
        XCTAssertTrue(system.tasks.isEmpty)
    }

    func testLockedHostFirst401RequiresFreshGrantAndRecordingAction() async throws {
        let host = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: host, elapsed: 10)
        let store = try wake.openStore()
        let batch = wake.job.descriptor
        let event = try wake.event()
        let system = FakeSession()
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: system)
        let done = expectation(description: "401 committed")
        try client.installBackgroundEventsCompletionHandler(
            sessionIdentifier: SystemBackgroundTaskIdentity.stableSessionIdentifier) { done.fulfill() }
        let response = try XCTUnwrap(HTTPURLResponse(url: wake.job.endpointBinding.absoluteUploadURL,
            statusCode: 401, httpVersion: nil, headerFields: nil))
        client.delegate.receiveCompletion(.init(taskIdentifier: 7, taskDescription: event.taskDescription,
            originalRequest: event.originalRequest, response: .init(response),
            responseBody: Data(), responseOverflowed: false, transportFailure: nil))
        client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let drained = await XCTWaiter.fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(drained, .completed)
        try wake.checkDisk(expected: .securityBlocked)
        XCTAssertFalse(try XCTUnwrap(HarcMobileLocalRecording.load(from: store).first).canRetryDeniedUpload)
        XCTAssertFalse(try store.resumeSecurityBlockedBackgroundUpload(for: batch.originRecordingID))
        let grant = try host.signedGrant(grantID: host.grantClaims.grantID, epoch: 2)
        let probe = try host.client(rpc: BootstrapClientFakeRPC(fixture: host, pairingGrantOverride: grant))
        _ = try await probe.beginPairing(ticket: host.ticket, deviceSigner: host.deviceKey,
            requestedScopes: host.scopes, deviceLabel: "Synthetic grant replacement")
        guard case .approved(let next, _) = try await probe.getPairingStatus() else { throw Fault.unexpectedCall }
        try await client.withDrainedUploadsForPairingChange {
            _ = try store.adoptApprovedForegroundPairing(next)
        }
        _ = try await client.reconcileAfterRelaunch()
        XCTAssertEqual(try store.recordingOutbox(for: batch.originRecordingID)?.stateMachine.state, .securityBlocked)
        // Keep the original client live to reconcile the other connection's retry.
        let reopened = try wake.openStore()
        XCTAssertTrue(try XCTUnwrap(HarcMobileLocalRecording.load(from: reopened).first).canRetryDeniedUpload)
        XCTAssertTrue(try reopened.resumeSecurityBlockedBackgroundUpload(for: batch.originRecordingID, requiringFreshGrant: true))
        XCTAssertEqual(try reopened.recordingOutbox(for: batch.originRecordingID)?.stateMachine.state, .queued)
        XCTAssertEqual(try reopened.backgroundBatch(id: batch.batchID)?.state, .expired)
        XCTAssertEqual(try reopened.taskMappings().map(\.state), [.retired])
        _ = try await client.reconcileAfterRelaunch()
        XCTAssertTrue(system.tasks.isEmpty)
        XCTAssertNil(try reopened.verifiedRecordingReceipt(for: batch.originRecordingID))
        XCTAssertEqual(try Data(contentsOf: wake.master), wake.masterBytes)
    }

    func testLockedTLSRequiresOriginalPinnedHostForTaskAndSession() async throws {
        let host = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: host, elapsed: 10)
        let store = try wake.openStore()
        let system = FakeSession()
        let request = try HarcBackgroundUploadHTTPRequestV1.makeRequest(for: wake.job)
        let task = FakeUpload(request: request, body: wake.job.bodyFileURL)
        task.taskIdentifier = 7
        task.taskDescription = try wake.event().taskDescription
        task.state = .running
        system.tasks = [task]
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: system)
        let tls = try TransportTrustFixtures.tlsKey()
        let leaf = try TransportTrustFixtures.leafCertificate(tlsKey: tls,
            exactTransportSet: host.transport.exactSignedBytes)
        func check(_ expected: Bool, leaf: Data, line: UInt = #line) async {
            for target in [nil, task] {
                let results = OSAllocatedUnfairLock(initialState: [Bool]())
                await client.delegate.authorizeServerLeaf(leaf,
                    host: "original.local", port: 49000, task: target) { accepted in
                    results.withLock { $0.append(accepted) }
                }
                XCTAssertEqual(results.withLock { $0 }, [expected], line: line)
            }
        }
        await check(true, leaf: leaf)
        await check(false, leaf: try TransportTrustFixtures.leafCertificate(
            tlsKey: TransportTrustFixtures.tlsKey(0x42), exactTransportSet: host.transport.exactSignedBytes))
        let orphan = FakeUpload(request: request, body: task.body)
        orphan.state = .running
        system.tasks.append(orphan)
        await check(false, leaf: leaf)
        system.tasks = [task]
        task.taskIdentifier = 88
        await check(false, leaf: leaf)
        task.taskIdentifier = 7
        task.taskDescription = "wrong"
        await check(false, leaf: leaf)
        task.taskDescription = try wake.event().taskDescription
        let newer = try TransportTrustFixtures.transportSet(authorityKey: host.authorityKey, tlsKeys: [tls], epoch: 2)
        await check(true, leaf: try TransportTrustFixtures.leafCertificate(tlsKey: tls,
            exactTransportSet: newer.exactSignedBytes))
        XCTAssertEqual(try store.activeAdoption()?.transportSet.epoch, 2)
        await check(false, leaf: leaf)
        XCTAssertTrue(try store.forgetActiveHost())
        await check(false, leaf: leaf)
        let other = try BootstrapClientFixture(deviceKey: host.deviceKey, libraryID: LibraryID(UUID()))
        let (adoption, _) = try await Self.open(other)
        _ = try store.adoptApprovedForegroundPairing(adoption)
        await check(false, leaf: try TransportTrustFixtures.leafCertificate(tlsKey: tls,
            exactTransportSet: other.transport.exactSignedBytes))
        XCTAssertEqual(try store.taskMappings().map(\.state), [.retired])
        XCTAssertEqual(try Data(contentsOf: wake.master), wake.masterBytes)
    }

    func testLockedPairingChangeDrainsTasksAndFlushesBeforeCommit() async throws {
        let wake = try await stagedWake(elapsed: 10)
        let store = try wake.openStore()
        let system = FakeSession()
        let task = FakeUpload(request: try HarcBackgroundUploadHTTPRequestV1.makeRequest(for: wake.job),
            body: wake.job.bodyFileURL)
        task.taskIdentifier = 7
        task.taskDescription = try wake.event().taskDescription
        task.state = .running
        system.tasks = [task]
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: system)
        let entered = expectation(description: "Pairing drain waiting for system tasks")
        let stalled = StalledInventory(entered: entered)
        defer { stalled.release.continuation.finish() }
        let interrupted = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: stalled)
        let changing = Task {
            try await interrupted.withDrainedUploadsForPairingChange { XCTFail("Cancelled pairing committed") }
        }
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(result, .completed)
        changing.cancel()
        stalled.release.continuation.finish()
        do { try await changing.value; XCTFail("Cancellation ignored") } catch is CancellationError {}
        XCTAssertNotNil(try store.activeAdoption())
        try await client.withDrainedUploadsForPairingChange {
            XCTAssertEqual(task.state, .canceling)
            XCTAssertEqual(system.flushes, 1)
            XCTAssertTrue(try store.forgetActiveHost())
        }
        XCTAssertNil(try store.activeAdoption())
        XCTAssertEqual(try store.taskMappings().map(\.state), [.retired])
        XCTAssertEqual(try Data(contentsOf: wake.master), wake.masterBytes)
    }

    func testForegroundScheduleInvalidatesPausedInventoryAndKeepsACK() async throws {
        let host = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: host, elapsed: 10)
        let store = try wake.openStore()
        _ = try store.reconcileBackgroundTasks(observedSystemTasks: [])
        let entered = expectation(description: "OS snapshot taken before foreground scheduling")
        let system = FakeSession()
        let inventory = StalledInventory(entered: entered, uploads: system)
        defer { inventory.release.continuation.finish() }
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: inventory)
        let pass = Task { try await client.reconcileAfterRelaunch() }
        let paused = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        guard paused == .completed else { return XCTFail("Inventory did not start") }
        let (adoption, _) = try await Self.open(host)
        let job = wake.job
        let identity = try await client.schedule(.init(
            descriptor: job.descriptor, bodyFileURL: job.bodyFileURL, capability: job.capability,
            endpointBinding: job.endpointBinding, transportSetEvidence: adoption.transportSet))
        inventory.release.continuation.finish()
        do {
            _ = try await pass.value
            XCTFail("Stale snapshot committed")
        } catch {
            XCTAssertEqual(error as? HarcBackgroundURLSessionUploadError, .inventorySuperseded)
        }
        XCTAssertEqual(system.tasks.map(\.resumes), [1])
        XCTAssertEqual(try store.taskMappings().filter { $0.state.isActive }.map(\.identity), [identity])
        let event = try wake.event()
        let drained = expectation(description: "Foreground ACK committed")
        try client.installBackgroundEventsCompletionHandler(
            sessionIdentifier: SystemBackgroundTaskIdentity.stableSessionIdentifier) { drained.fulfill() }
        client.delegate.receiveCompletion(.init(taskIdentifier: identity.taskIdentifier,
            taskDescription: event.taskDescription, originalRequest: event.originalRequest,
            response: event.response, responseBody: event.responseBody, responseOverflowed: false, transportFailure: nil))
        client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let result = await XCTWaiter.fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(try store.backgroundBatch(id: job.descriptor.batchID)?.durableACK?.exactBytes, wake.signedACK)
    }

    func testLockedGrantChangeDuringDiscoveryRejectsOldRetryAndLateFailure() async throws {
        let host = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: host, elapsed: 10)
        let store = try wake.openStore()
        let batch = wake.job.descriptor
        let old = try SystemBackgroundTaskIdentity(taskIdentifier: 7)
        try store.persistBackgroundTaskFailure(old, batchID: batch.batchID, disposition: .failedRecoverable)
        let grant = try host.signedGrant(grantID: host.grantClaims.grantID, epoch: 2)
        let probe = try host.client(rpc: BootstrapClientFakeRPC(fixture: host, pairingGrantOverride: grant))
        _ = try await probe.beginPairing(ticket: host.ticket, deviceSigner: host.deviceKey,
            requestedScopes: host.scopes, deviceLabel: "Synthetic grant replacement")
        guard case .approved(let next, _) = try await probe.getPairingStatus() else { throw Fault.unexpectedCall }
        let info = try await probe.getHostInfo(expectation: .init(hostTrust: host.hostTrust))
        let route = try XCTUnwrap(HarcBackgroundUploadRouteV1(
            target: "renamed.local", controlPort: 49001, uploadPort: 49002))
        let system = FakeSession()
        let recovery = HarcBackgroundRouteRecoveryV1 { _, found in
            do { _ = try store.persistNextVerifiedGrant(next.grant) }
            catch { return XCTFail("Unable to advance grant: \(error)") }
            found(.init(route: route, info: info))
        }
        let client = wake.lifetime.makeClient(
            store: store, now: { wake.now }, systemSession: system, recovery: recovery)
        for _ in 0..<2 {
            let result = try await client.reconcileAfterRelaunch()
            XCTAssertTrue(result.newlyScheduledTasks.isEmpty)
        }
        XCTAssertEqual(try store.activeAdoption()?.grant.registryEpoch, 2)
        XCTAssertTrue(system.tasks.isEmpty)
        XCTAssertEqual(try store.taskMappings().map(\.state), [.retired])
        XCTAssertEqual(try store.backgroundBatch(id: batch.batchID)?.capability, wake.job.capability)
        try store.persistBackgroundTaskFailure(old, batchID: batch.batchID, disposition: .securityBlocked)
        XCTAssertNotEqual(try store.recordingOutbox(for: batch.originRecordingID)?.stateMachine.state, .securityBlocked)
        XCTAssertEqual(try Data(contentsOf: wake.master), wake.masterBytes)
    }

    func testLockedStoragePressureDefersSameRouteAcrossReopen() async throws {
        let host = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: host, elapsed: 10, lifetime: 300)
        let event = try wake.event()
        let response = try XCTUnwrap(HTTPURLResponse(url: wake.job.endpointBinding.absoluteUploadURL,
            statusCode: 507, httpVersion: nil, headerFields: nil))
        let system = FakeSession()
        let info = try await host.client(rpc: BootstrapClientFakeRPC(fixture: host))
            .getHostInfo(expectation: .init(hostTrust: host.hostTrust))
        let route = try XCTUnwrap(HarcBackgroundUploadRouteV1(
            target: "original.local", controlPort: 49001, uploadPort: 49000))
        for pass in 0..<3 {
            if pass > 0 { try await wake.lifetime.drain(root: wake.root) }
            let store = try wake.openStore()
            let client = wake.lifetime.makeClient(
                store: store, now: { wake.now }, systemSession: system,
                recovery: .init { _, found in found(.init(route: route, info: info)) })
            if pass == 0 {
                let done = expectation(description: "507 persisted")
                try client.installBackgroundEventsCompletionHandler(
                    sessionIdentifier: SystemBackgroundTaskIdentity.stableSessionIdentifier) { done.fulfill() }
                client.delegate.receiveCompletion(.init(taskIdentifier: 7, taskDescription: event.taskDescription,
                    originalRequest: event.originalRequest, response: .init(response),
                    responseBody: Data(), responseOverflowed: false, transportFailure: nil))
                client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
                let drained = await XCTWaiter.fulfillment(of: [done], timeout: 5)
                XCTAssertEqual(drained, .completed)
            }
            _ = try await client.reconcileAfterRelaunch()
            XCTAssertTrue(system.tasks.isEmpty)
            XCTAssertEqual(try store.deferredBackgroundUploadIDs(), [wake.job.descriptor.uploadID])
            XCTAssertEqual(try store.recordingOutbox(for: wake.job.descriptor.originRecordingID)?.stateMachine.state,
                .failedRecoverable)
            XCTAssertEqual(try Data(contentsOf: wake.job.bodyFileURL), wake.body)
        }
        try await wake.lifetime.drain(root: wake.root)
        let later = wake.now.addingTimeInterval(61)
        let reopened = try wake.openStore(at: later)
        XCTAssertTrue(try reopened.deferredBackgroundUploadIDs().isEmpty)
        let client = wake.lifetime.makeClient(
            store: reopened, now: { later }, systemSession: system,
            recovery: .init { _, found in found(.init(route: route, info: info)) })
        _ = try await client.reconcileAfterRelaunch()
        XCTAssertEqual(system.tasks.map(\.resumes), [1])
    }

    func testLockedMovedHostRecovery() async throws {
        let enrolled = try BootstrapClientFixture()
        let other = try BootstrapClientFixture()
        let wake = try await stagedWake(bootstrap: enrolled, elapsed: 10)
        let keys = InMemorySoftwareInstallationKeyStore(initialKey: wake.key)
        let system = FakeSession()
        let id = SystemBackgroundTaskIdentity.stableSessionIdentifier
        let original = try wake.event()
        let failure = HarcBackgroundUploadCompletionEventV1(
            taskIdentifier: original.taskIdentifier, taskDescription: original.taskDescription,
            originalRequest: original.originalRequest, response: .init(nil), responseBody: Data(),
            responseOverflowed: false,
            transportFailure: .transportFailed(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost))
        let route = try XCTUnwrap(HarcBackgroundUploadRouteV1(
            target: "renamed.local.", controlPort: 49001, uploadPort: 49002))

        // Each pass starts from disk with no attached coordinator. Only the
        // first receives the old failure. Failed discovery must survive reopen.
        enum Candidate { case absent, wrong, substituted, enrolled }
        for candidate in [Candidate.absent, .wrong, .substituted, .enrolled] {
            if candidate != .absent { try await wake.lifetime.drain(root: wake.root) }
            let host = candidate == .wrong ? other : enrolled
            let rpc = BootstrapClientFakeRPC(fixture: host,
                hostInfoTransportOverride: candidate == .substituted ? Data([0]) : nil)
            let probe = try host.client(rpc: rpc)
            let recovery = HarcBackgroundRouteRecoveryV1 { trust, found in
                guard candidate != .absent,
                      let info = try? await probe.getHostInfo(expectation: .init(hostTrust: trust))
                else { return }
                found(.init(route: route, info: info))
            }
            let bridge = HarcMobileBackgroundSessionBridge(restore: {
                try await wake.restore(keys: keys)
            }, makeClient: { store, finished in
                let client = wake.lifetime.makeClient(
                    store: store, now: { wake.now },
                    systemSession: system, recovery: recovery,
                    completionReporter: { _ in await finished() }, failureReporter: { _ in await finished() })
                if candidate == .absent { client.delegate.receiveCompletion(failure) }
                client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
                return client
            })
            let done = expectation(description: "Completion sees the durable retry decision")
            bridge.install(identifier: id) {
                defer { done.fulfill() }
                do {
                    let store = try wake.openStore()
                    let batch = try XCTUnwrap(store.backgroundBatch(id: wake.job.descriptor.batchID))
                    XCTAssertEqual(batch.descriptor, wake.job.descriptor)
                    XCTAssertEqual(batch.capability.credential, wake.job.capability.credential)
                    XCTAssertEqual(batch.capability.expiresAt, wake.job.capability.expiresAt)
                    XCTAssertNil(batch.durableACK)
                    let origin = batch.descriptor.originRecordingID
                    XCTAssertNil(try store.verifiedRecordingReceipt(for: origin))
                    XCTAssertEqual(try store.cleanupIntent(for: origin)?.isEligible, false)
                    XCTAssertEqual(try Data(contentsOf: wake.master), wake.masterBytes)
                    XCTAssertEqual(try Data(contentsOf: wake.job.bodyFileURL), wake.body)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: wake.root.appendingPathComponent("LibraryCache").path))
                    if candidate == .enrolled {
                        XCTAssertEqual(try store.taskMappings().map(\.state), [.retired, .persistedBeforeResume])
                        let moved = try HarcBackgroundUploadEndpointBindingV1(exactBytes: batch.capability.capabilityBindings)
                        XCTAssertEqual(moved.absoluteUploadURL.absoluteString,
                            "https://renamed.local:49002" + wake.job.endpointBinding.httpPath)
                    } else {
                        XCTAssertEqual(try store.taskMappings().map(\.state), [.failedRecoverable])
                        XCTAssertEqual(batch.capability, wake.job.capability)
                        XCTAssertTrue(system.tasks.isEmpty)
                    }
                } catch { XCTFail("Could not reopen recovered batch") }
            }
            let drained = await XCTWaiter.fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(drained, .completed)
            let probes = await rpc.hostInfoCallCount()
            XCTAssertEqual(probes, candidate == .absent ? 0 : 1)
            guard candidate == .enrolled else { continue }
            let restored = try await bridge.prepareForApp { throw Fault.unexpectedCall }
            let replay = try await restored.client.reconcileAfterRelaunch()
            XCTAssertEqual(replay.storeReconciliation.matchedTasks.map(\.taskIdentifier), [8])
            XCTAssertEqual(system.tasks.count, 1)
            let task = try XCTUnwrap(system.tasks.first)
            XCTAssertEqual(task.resumes, 1)
            XCTAssertEqual(task.body, wake.job.bodyFileURL)
            let request = try XCTUnwrap(task.originalRequest)
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.allHTTPHeaderFields, original.originalRequest?.allHTTPHeaderFields)
            XCTAssertEqual(request.url?.absoluteString, "https://renamed.local:49002" + wake.job.endpointBinding.httpPath)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": HarcBackgroundUploadHTTPRequestV1.acknowledgementContentType,
                    "Content-Length": String(wake.signedACK.count), "Cache-Control": "no-store"]))
            let accepted = expectation(description: "Replacement ACK durable at completion")
            bridge.install(identifier: id) {
                defer { accepted.fulfill() }
                do {
                    let store = try wake.openStore()
                    XCTAssertEqual(try store.backgroundBatch(id: wake.job.descriptor.batchID)?.durableACK?.exactBytes,
                                   wake.signedACK)
                    XCTAssertEqual(try store.chunks(uploadID: wake.job.descriptor.uploadID).first?.durableACK?.exactBytes,
                                   wake.signedACK)
                    XCTAssertEqual(try store.cleanupIntent(for: wake.job.descriptor.originRecordingID)?.isEligible, false)
                    XCTAssertEqual(try Data(contentsOf: wake.master), wake.masterBytes)
                } catch { XCTFail("Missing durable ACK") }
            }
            restored.client.delegate.receiveCompletion(failure)
            restored.client.delegate.receiveCompletion(.init(
                taskIdentifier: task.taskIdentifier, taskDescription: task.taskDescription,
                originalRequest: request, response: HarcBackgroundUploadHTTPResponseV1(response),
                responseBody: wake.signedACK, responseOverflowed: false, transportFailure: nil))
            restored.client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
            let ack = await XCTWaiter.fulfillment(of: [accepted], timeout: 5)
            XCTAssertEqual(ack, .completed)
            XCTAssertEqual(system.tasks.count, 1)
        }
    }

    func testAttachedWakeWaitsForReconciliation() async throws {
        let wake = try await stagedWake()
        let entered = expectation(description: "Inventory paused before the missing-task write")
        let inventory = StalledInventory(entered: entered)
        defer { inventory.release.continuation.finish() }
        let keys = InMemorySoftwareInstallationKeyStore(initialKey: wake.key)
        let bridge = HarcMobileBackgroundSessionBridge(restore: { throw Fault.unexpectedCall },
            makeClient: { store, _ in
                wake.lifetime.makeClient(
                    store: store, now: { wake.now }, systemSession: inventory)
            })
        let session = try await bridge.prepareForApp {
            try await wake.restore(keys: keys)
        }
        let resolved = try await InstallationIdentityManager(keyStore: keys).resolve(
            evidence: InstallationIdentityEvidence(hasIdentityBoundCaptures: true))
        guard case .available(let identity, _) = resolved else { throw Fault.unexpectedCall }
        let coordinator = HarcMobileTransferCoordinator(
            identity: identity, store: session.store,
            locations: try HarcMobileCaptureLocations(applicationSupportRoot: wake.root),
            routeURL: wake.root.appendingPathComponent("host-route.json"),
            backgroundUploadClient: session.client, initialRecordings: [])
        coordinator.setCaptureActive(true)
        bridge.attach(coordinator)
        defer { withExtendedLifetime(coordinator) {} }
        let done = expectation(description: "Both callers see the committed transaction")
        done.expectedFulfillmentCount = 2
        var calls = 0
        for _ in 0..<2 {
            bridge.install(identifier: SystemBackgroundTaskIdentity.stableSessionIdentifier) {
                do { try wake.checkDisk(expected: .needsReschedule) }
                catch { XCTFail("Missing inventory result at completion") }
                calls += 1
                done.fulfill()
            }
        }
        session.client.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let paused = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(paused, .completed)
        XCTAssertEqual(calls, 0)
        inventory.release.continuation.finish()
        let drained = await XCTWaiter.fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(drained, .completed)
        XCTAssertEqual(calls, 2)
    }

    func testNewWakeInvalidatesLockedAndUnlockInventories() async throws {
        for locked in [true, false] {
            for tamper in [false, true] {
                try await overlapInventory(locked: locked, tamper: tamper)
            }
        }
    }

    private func overlapInventory(locked: Bool, tamper: Bool) async throws {
        let wake = try await stagedWake()
        let id = SystemBackgroundTaskIdentity.stableSessionIdentifier
        let entered = expectation(description: "A paused at getAllTasks")
        let inventory = StalledInventory(entered: entered)
        defer { inventory.release.continuation.finish() }
        let open: HarcMobileBackgroundSessionBridge.OpenStore = {
            try await wake.restore(keys: InMemorySoftwareInstallationKeyStore(initialKey: wake.key))
        }
        var client: HarcBackgroundURLSessionUploadClientV1?
        let bridge = HarcMobileBackgroundSessionBridge(restore: open, makeClient: { store, finished in
            let restored = wake.lifetime.makeClient(
                store: store,
                now: { wake.job.capability.expiresAt.addingTimeInterval(-1) },
                systemSession: inventory,
                completionReporter: { _ in await finished() },
                failureReporter: { _ in await finished() }
            )
            client = restored
            if locked { restored.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared) }
            return restored
        })
        let returned = expectation(description: "A discarded the stale inventory")
        if locked {
            bridge.install(identifier: id) { returned.fulfill() }
        } else {
            let session = try await bridge.prepareForApp(open: open)
            Task {
                defer { returned.fulfill() }
                do {
                    _ = try await session.client.reconcileAfterRelaunch()
                    XCTFail("Unlock inventory committed across B")
                } catch {
                    XCTAssertEqual(error as? HarcBackgroundURLSessionUploadError, .inventorySuperseded)
                }
            }
        }
        let paused = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        guard paused == .completed else { return XCTFail("No first inventory") }
        let restored = try XCTUnwrap(client)
        let completed = expectation(description: "B completed after durable result")
        var calls = 0
        bridge.install(identifier: id) {
            calls += 1
            do { try wake.checkDisk(expected: tamper ? .securityBlocked : .completed) }
            catch { XCTFail("Could not reopen B result: \(error)") }
            completed.fulfill()
        }
        inventory.release.continuation.finish()
        let discarded = await XCTWaiter.fulfillment(of: [returned], timeout: 5)
        XCTAssertEqual(discarded, .completed)
        try wake.checkDisk(expected: .scheduled)
        XCTAssertEqual(calls, 0)
        restored.delegate.receiveCompletion(try wake.event(tamper: tamper))
        restored.delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let drained = await XCTWaiter.fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(drained, .completed)
        let passes = await inventory.passes
        XCTAssertEqual(passes, 2)
        XCTAssertEqual(calls, 1)
    }

    func testQueuedMainDeliveryCannotConsumeTheNextWake() async throws {
        let wake = try await stagedWake()
        let id = SystemBackgroundTaskIdentity.stableSessionIdentifier
        let a = expectation(description: "A returned separately")
        let b = expectation(description: "B and duplicate B returned")
        b.expectedFulfillmentCount = 2
        let reporting = expectation(description: "B held in reporter")
        let barrier = AsyncStream<Void>.makeStream()
        defer { barrier.continuation.finish() }
        let bridge = HarcMobileBackgroundSessionBridge(restore: { throw Fault.unexpectedCall },
            makeClient: { store, finished in
                wake.lifetime.makeClient(
                    store: store, now: { wake.now },
                    completionReporter: { _ in
                        reporting.fulfill()
                        for await _ in barrier.stream {}
                        await finished()
                    }
                )
            })
        let session = try await bridge.prepareForApp {
            try await wake.restore(keys: InMemorySoftwareInstallationKeyStore(initialKey: wake.key))
        }
        let delegate = session.client.delegate
        var calls = [Int]()
        // No suspension between consuming A's signal and registering B.
        bridge.install(identifier: id) { calls.append(1); a.fulfill() }
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        for index in 2...3 {
            bridge.install(identifier: id) {
                do { try wake.checkDisk(expected: .completed) }
                catch { XCTFail("Missing B result: \(error)") }
                calls.append(index)
                b.fulfill()
            }
        }
        delegate.receiveCompletion(try wake.event())
        let held = await XCTWaiter.fulfillment(of: [a, reporting], timeout: 5)
        XCTAssertEqual(held, .completed)
        XCTAssertEqual(calls, [1])
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        XCTAssertEqual(calls, [1])
        barrier.continuation.finish()
        let result = await XCTWaiter.fulfillment(of: [b], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(calls, [1, 2, 3])

        // B's finish cannot remain latched for a third wake. A registered
        // handler must still exclude inventory until its own fresh signal.
        let c = expectation(description: "C required a fresh finish")
        bridge.install(identifier: id) { calls.append(4); c.fulfill() }
        do {
            _ = try await session.client.reconcileAfterRelaunch()
            XCTFail("Wake C consumed a stale finish")
        } catch {
            XCTAssertEqual(error as? HarcBackgroundURLSessionUploadError, .inventorySuperseded)
        }
        XCTAssertEqual(calls, [1, 2, 3])
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: .shared)
        let final = await XCTWaiter.fulfillment(of: [c], timeout: 5)
        XCTAssertEqual(final, .completed)
        XCTAssertEqual(calls, [1, 2, 3, 4])
    }
}
