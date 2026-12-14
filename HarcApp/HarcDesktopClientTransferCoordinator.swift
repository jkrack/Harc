import Combine
import CryptoKit
import Foundation
import os
import HarcAudioMobile
import HarcClientStore
import HarcClientTransport
import HarcCore
import HarcDomain
import HarcIdentity
import HarcProtocol
import HarcTransfer

/// Durable exponential retry state for recoverable Client-to-Host work.
/// The recording outbox remains the source of truth; this only controls when
/// the next self-healing inventory pass should run.
struct HarcDesktopRetrySchedule: Codable, Equatable {
    private static let delays: [TimeInterval] = [
        1, 2, 5, 10, 30, 60, 120, 300,
    ]

    private(set) var consecutiveFailures = 0
    private(set) var nextRetryAt: Date?

    mutating func recordFailure(
        now: Date,
        jitterMultiplier: Double = 1
    ) -> TimeInterval {
        consecutiveFailures = min(
            consecutiveFailures + 1,
            Self.delays.count
        )
        let base = Self.delays[consecutiveFailures - 1]
        let delay = base * min(1.15, max(0.85, jitterMultiplier))
        nextRetryAt = now.addingTimeInterval(delay)
        return delay
    }

    mutating func reset() {
        consecutiveFailures = 0
        nextRetryAt = nil
    }

    func remainingDelay(at now: Date) -> TimeInterval? {
        nextRetryAt.map { max(0, $0.timeIntervalSince(now)) }
    }
}

struct HarcDesktopHostContactEvidence: Codable, Equatable {
    enum Route: String, Codable {
        case direct
        case encryptedRelay = "encrypted-relay"
    }

    let authenticatedAt: Date
    let route: Route
    /// Binds display-only contact history to the exact adopted authority.
    /// Optional solely so pre-upgrade evidence decodes and is then ignored.
    let libraryID: String?
    let hostAuthorityID: String?
}

/// Binds a durable Client-side completion marker to the exact adopted Host.
/// A missing binding is intentionally not trusted: pre-upgrade markers remain
/// decodable, but are resubmitted after the next authenticated adoption.
struct HarcDesktopHostEvidenceBinding: Codable, Equatable, Sendable {
    let libraryID: String
    let hostAuthorityID: String

    init(trust: AdoptedTrustTuple) {
        libraryID = trust.libraryID.description
        hostAuthorityID = trust.hostAuthorityID.description
    }

    init(adoption: ValidatedClientAdoptionEvidence) {
        libraryID = adoption.hostTrust.libraryID.description
        hostAuthorityID = adoption.hostTrust.hostAuthorityID.description
    }

    func matches(_ trust: AdoptedTrustTuple?) -> Bool {
        guard let trust else { return false }
        return libraryID == trust.libraryID.description
            && hostAuthorityID == trust.hostAuthorityID.description
    }
}

/// Presentation history survives an automatic retry, but each recording's
/// successful delivery clears only its own failure. Never infer audio safety
/// from this display state; the verified-receipt store remains authoritative.
struct HarcDesktopDeliveryFailures {
    private var messages: [UUID: String] = [:]
    private var inventoryFailure: String?

    var recordingIDs: Set<UUID> { Set(messages.keys) }

    mutating func recordInventoryFailure(_ message: String) {
        inventoryFailure = message
    }

    mutating func inventorySucceeded(completedRecordings: Set<UUID>) {
        inventoryFailure = nil
        messages = messages.filter { !completedRecordings.contains($0.key) }
    }

    mutating func record(_ recording: UUID, message: String) {
        messages[recording] = message
    }

    mutating func resolve(_ recording: UUID) {
        messages.removeValue(forKey: recording)
    }

    var summary: String? {
        if let inventoryFailure { return "Archive inventory: " + inventoryFailure }
        guard let recording = messages.keys.sorted(by: { $0.uuidString < $1.uuidString }).first,
              let message = messages[recording] else { return nil }
        let others = messages.count > 1 ? " (and \(messages.count - 1) other recording(s))" : ""
        return "Recording \(recording.uuidString.prefix(8).lowercased()): \(message)" + others
    }
}

@MainActor
final class HarcDesktopClientTransferCoordinator: ObservableObject {
    enum HostProbeState: Equatable, Sendable {
        case notChecked
        case checking
        case reachable
        case unavailable(String)
        case pairingRepairRequired(String)
    }

    enum State: Equatable {
        case idle
        case encoding(UUID)
        case waitingForPairing(pending: Int)
        case connecting(UUID)
        case uploading(UUID)
        case uploaded(UUID)
        case edgeArtifactDeferred(UUID, String)
        case retryNeeded(UUID?, String)
        case securityBlocked(UUID, String)
    }

    @Published private(set) var state: State = .idle {
        didSet {
            switch state {
            case .retryNeeded(let recording, let message):
                if let recording {
                    deliveryFailures.record(recording, message: message)
                } else {
                    deliveryFailures.recordInventoryFailure(message)
                }
            case .securityBlocked(let recording, let message),
                 .edgeArtifactDeferred(let recording, let message):
                deliveryFailures.record(recording, message: message)
            case .uploaded(let recording):
                deliveryFailures.resolve(recording)
            default:
                break
            }
        }
    }
    private var deliveryFailures = HarcDesktopDeliveryFailures()
    @Published private var counts = InventoryCounts()
    var uncommittedCount: Int { counts.uncommitted }
    var pendingCount: Int { counts.recordings }
    var pendingProcessingCount: Int { counts.processing }
    var pendingSpeakerCount: Int { counts.speakers }
    var speakerRepairCount: Int { counts.repairs }
    var speakerReviewCount: Int { counts.reviews }
    @Published private(set) var hostProbeState: HostProbeState = .notChecked
    @Published private(set) var lastAuthenticatedContact:
        HarcDesktopHostContactEvidence?
    @Published private(set) var nextAutomaticRetryAt: Date? = nil

    private let identity: InstallationSigningIdentity
    private let store: HarcTransferStore
    private let locations: HarcMobileCaptureLocations
    private let clientRoot: URL
    private let routeURL: URL
    private let retryURL: URL
    private let contactURL: URL
    private let diagnosticLog: HarcDiagnosticLogStore
    private let artifactWorker: ArtifactWorker
    private let inventoryReader: InventoryReader
    private(set) var inventoryTask: Task<Void, Never>?
    enum InventoryTrigger: String, Sendable {
        case retry, newAdoption, launch, timer, captureAccepted, recovery, connection
    }
    private let inventoryTrace = OSSignposter(subsystem: "com.harc.Harc", category: "ClientInventory")
    private var inventoryTrigger = InventoryTrigger.retry
    private var inventoryRevision: UInt64 = 0
    private var nextReviewDeadline: Date?
    private var probeAfterInventory = false
    private let transferOverride: ((HarcMobileFinalizedMaster) async throws -> String?)?
    private var queue: [HarcMobileFinalizedMaster] = []
    private var queuedOrigins = Set<OriginRecordingID>()
    /// Set by Client archive reconciliation. These origins remain fail-closed
    /// until a later successful inventory proves their local facts again.
    private var recoveryBlockedOrigins = Set<OriginRecordingID>()
    private var activeStages: [UUID: String] = [:]
    private var worker: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var hostProbeTask: Task<Void, Never>?
    private var retrySchedule = HarcDesktopRetrySchedule()

    init(
        identity: InstallationSigningIdentity,
        store: HarcTransferStore,
        libraryCache: HarcLibraryCache,
        clientRoot: URL,
        routeURL: URL,
        diagnosticLog: HarcDiagnosticLogStore,
        initialUncommittedCount: Int = 0,
        inventoryStore: HarcTransferStore? = nil,
        readOutboxes: (@Sendable () throws -> [StoredRecordingOutbox])? = nil,
        transferOverride: ((HarcMobileFinalizedMaster) async throws -> String?)? = nil
    ) throws {
        self.identity = identity
        self.store = store
        self.clientRoot = clientRoot
        locations = try HarcMobileCaptureLocations(
            applicationSupportRoot: clientRoot
        )
        self.routeURL = routeURL
        retryURL = clientRoot.appendingPathComponent("host-retry.json")
        contactURL = clientRoot.appendingPathComponent("host-contact.json")
        self.diagnosticLog = diagnosticLog
        artifactWorker = ArtifactWorker(identity: identity, store: store,
            libraryCache: libraryCache, clientRoot: clientRoot)
        let readerStore = inventoryStore ?? store
        inventoryReader = InventoryReader(
            store: readerStore, root: clientRoot, deviceID: identity.deviceID,
            readOutboxes: readOutboxes ?? { try readerStore.recordingOutboxes() }
        )
        self.transferOverride = transferOverride
        counts.uncommitted = initialUncommittedCount
        if let data = try? Data(contentsOf: retryURL, options: .mappedIfSafe),
           let persisted = try? JSONDecoder().decode(
               HarcDesktopRetrySchedule.self,
               from: data
           ) {
            retrySchedule = persisted
            nextAutomaticRetryAt = persisted.nextRetryAt
        }
        if let data = try? Data(
            contentsOf: contactURL,
            options: .mappedIfSafe
        ) {
            lastAuthenticatedContact = try? JSONDecoder().decode(
                HarcDesktopHostContactEvidence.self,
                from: data
            )
        }
    }

    var statusMessage: String {
        switch state {
        case .connecting, .encoding, .uploading:
            if let failure = deliveryFailures.summary {
                return currentStatusMessage + ". Unresolved sync problem: " + failure
            }
        case .idle, .uploaded:
            if let failure = deliveryFailures.summary {
                return "Client sync still needs attention. Unresolved sync problem: " + failure
            }
        default:
            break
        }
        return currentStatusMessage
    }

    private var currentStatusMessage: String {
        switch state {
        case .idle:
            if case .pairingRepairRequired(let message) = hostProbeState {
                message
            } else if case .unavailable = hostProbeState {
                "Host is unavailable; local capture remains ready"
            } else if pendingCount > 0 {
                "\(pendingCount) recording(s) waiting for Host"
            } else if pendingProcessingCount + pendingSpeakerCount > 0 {
                "\(pendingProcessingCount + pendingSpeakerCount) Host update(s) waiting"
            } else if speakerRepairCount > 0 {
                "\(speakerRepairCount) local speaker pass(es) retrying"
            } else if speakerReviewCount > 0 {
                "\(speakerReviewCount) speaker outcome(s) need attention"
            } else {
                "Client storage ready"
            }
        case .encoding:
            "Compressing a recording for Host"
        case .waitingForPairing(let pending):
            if pendingCount > 0 {
                "\(pendingCount) recording(s) waiting for Host pairing"
            } else {
                "\(pending) processing or speaker update(s) waiting for Host pairing"
            }
        case .connecting:
            "Connecting securely to Host"
        case .uploading:
            "Delivering audio or updates to Host"
        case .uploaded:
            if pendingCount > 0 {
                "\(pendingCount) recording(s) still waiting for Host"
            } else if pendingProcessingCount + pendingSpeakerCount > 0 {
                "Audio is safe on Host; local updates are still syncing"
            } else {
                "All Client recordings and updates are on Host"
            }
        case .edgeArtifactDeferred(_, let message):
            "Audio is safe on Host; local metadata handoff will retry: \(message)"
        case .retryNeeded(let recording, let message):
            recording == nil
                ? "Client archive check needs retry: \(message)"
                : "Host transfer needs retry: \(message)"
        case .securityBlocked(_, let message):
            "Host transfer blocked for security: \(message)"
        }
    }

    func retryPending(_ trigger: InventoryTrigger = .retry) {
        hostProbeTask?.cancel()
        hostProbeTask = nil
        retryTask?.cancel()
        retryTask = nil
        retrySchedule.reset()
        nextAutomaticRetryAt = nil
        persistRetrySchedule()
        inventoryPending(trigger)
    }

    /// A newly persisted adoption is the only event allowed to clear a
    /// terminal pairing-repair probe result.
    func hostAdoptionDidChange() {
        hostProbeState = .notChecked
        retryPending(.newAdoption)
    }

    /// Restores pending work at launch without erasing the durable failure
    /// count. A failed first attempt therefore continues the bounded backoff
    /// instead of restarting a tight retry loop after every app relaunch.
    func resumePending() {
        retryTask?.cancel()
        retryTask = nil
        if let delay = retrySchedule.remainingDelay(at: Date()), delay > 0 {
            nextAutomaticRetryAt = retrySchedule.nextRetryAt
            diagnosticLog.append(
                severity: .info,
                area: "transfer",
                stage: "retry-restored",
                message: "Saved Host retry backoff remains active",
                context: [
                    "attempt": String(retrySchedule.consecutiveFailures),
                    "delay_seconds": String(Int(delay.rounded(.up))),
                ]
            )
            scheduleInventory(after: delay)
            return
        }
        nextAutomaticRetryAt = nil
        inventoryPending(.launch)
    }

    /// Performs a lightweight authenticated session check only while no
    /// transfer is active. It verifies trust, repairs a stale direct route, and
    /// closes immediately; capture and durable outbox work always take
    /// precedence over this presentation/health signal.
    func probeHostIfIdle() {
        if inventoryTask != nil {
            probeAfterInventory = true
            return
        }
        guard hostProbeTask == nil,
              worker == nil,
              queue.isEmpty,
              !Self.hasPendingWork(
                  recordings: pendingCount,
                  processing: pendingProcessingCount,
                  speakers: pendingSpeakerCount
              ),
              !Self.probeIsTerminal(hostProbeState) else { return }
        hostProbeState = .checking
        hostProbeTask = Task { [weak self] in
            await self?.performHostProbe()
        }
    }

    nonisolated static func probeIsTerminal(_ state: HostProbeState) -> Bool {
        if case .pairingRepairRequired = state { return true }
        return false
    }

    private func performHostProbe() async {
        defer { hostProbeTask = nil }
        do {
            let opened = try await HarcDesktopHostSessionConnector.open(
                identity: identity,
                store: store,
                routeURL: routeURL
            )
            do {
                recordAuthenticatedContact(
                    route: opened.path,
                    adoption: opened.adoption
                )
                try await opened.connection.shutdownGracefully()
                hostProbeState = .reachable
                diagnosticLog.append(
                    severity: .success,
                    area: "connection",
                    stage: "idle-health-authenticated",
                    message: "Idle Host health check authenticated",
                    context: ["route": Self.routeName(opened.path)]
                )
            } catch {
                await opened.connection.shutdownImmediately()
                throw error
            }
        } catch is CancellationError {
            hostProbeState = .notChecked
        } catch HarcDesktopHostConnectionError.notPaired {
            hostProbeState = .notChecked
        } catch HarcDesktopHostConnectionError.pairingRepairRequired {
            let message = HarcDesktopHostConnectionError
                .pairingRepairRequired.localizedDescription
            hostProbeState = .pairingRepairRequired(message)
            diagnosticLog.append(
                severity: .warning,
                area: "connection",
                stage: "idle-health-pairing-repair",
                message: message
            )
        } catch {
            let message = privacyBounded(
                HarcTransportErrorDiagnostic.describe(error).summary
            )
            hostProbeState = .unavailable(message)
            diagnosticLog.append(
                severity: .info,
                area: "connection",
                stage: "idle-health-unavailable",
                message: message
            )
        }
    }

    /// Only one full scan runs at a time. Requests arriving during I/O invalidate
    /// its snapshot and share one follow-up using the latest recovery inputs.
    private func inventoryPending(_ trigger: InventoryTrigger) {
        inventoryTrigger = trigger
        inventoryTrace.emitEvent("Request inventory", "\(trigger.rawValue, privacy: .public)")
        inventoryRevision &+= 1
        guard inventoryTask == nil else { return }
        inventoryTask = Task {
            defer {
                if !Task.isCancelled {
                    inventoryTask = nil
                    if probeAfterInventory {
                        probeAfterInventory = false
                        probeHostIfIdle()
                    }
                }
            }
            while !Task.isCancelled {
                let revision = inventoryRevision
                do {
                    let result = try await inventoryReader.scan(.inventory,
                        blocked: recoveryBlockedOrigins, failedIDs: deliveryFailures.recordingIDs)
                    guard !Task.isCancelled else { return }
                    guard revision == inventoryRevision else { continue }
                    guard result.trust == (try store.activeAdoption()?.tuple) else { continue }
                    inventoryTrace.emitEvent("Apply inventory", "\(self.inventoryTrigger.rawValue, privacy: .public)")
                    publish(result)
                    diagnosticLog.append(severity: result.masters.isEmpty ? .success : .info,
                        area: "transfer", stage: "queue-inventory",
                        message: result.masters.isEmpty ? "No recordings need Host transfer" : "Queued recoverable recordings for Host transfer",
                        context: ["pending": String(result.masters.count)])
                    for master in result.masters where queuedOrigins.insert(master.originRecordingID).inserted {
                        queue.append(master)
                    }
                    deliveryFailures.inventorySucceeded(completedRecordings: result.proof.recordings)
                    if result.masters.isEmpty, worker == nil {
                        state = .idle
                        clearAutomaticRetry()
                        scheduleNextSpeakerReview()
                    }
                    startWorkerIfNeeded()
                } catch {
                    guard !Task.isCancelled else { return }
                    guard revision == inventoryRevision else { continue }
                    logFailure(error, stage: "queue-inventory", recording: nil)
                    state = .retryNeeded(nil, error.localizedDescription)
                    scheduleAutomaticRetry(reason: "queue-inventory")
                }
                return
            }
        }
    }

    private func publish(_ result: InventorySnapshot) {
        if counts != result.counts { counts = result.counts }
        nextReviewDeadline = result.nextReview
        for (id, type) in result.proof.deferred {
            diagnosticLog.append(severity: .info, area: "transfer", stage: "completion-proof-deferred",
                message: "Retained delivery failure because completion evidence could not be verified",
                context: recordingContext(id, extra: ["error_type": type]))
        }
    }

    func durablyCompletedRecordings(
        _ outboxes: [StoredRecordingOutbox], expectedTrust: AdoptedTrustTuple?
    ) async throws -> Set<UUID> {
        try await inventoryReader.completedRecordings(outboxes, expectedTrust: expectedTrust,
            recoveryBlockedOrigins: recoveryBlockedOrigins).recordings
    }

    func setRecoveryBlockedOrigins(_ origins: Set<OriginRecordingID>) {
        if origins != recoveryBlockedOrigins { inventoryRevision &+= 1 }
        recoveryBlockedOrigins = origins
        // Only the worker may release an origin already in flight.
        queue.removeAll { master in
            guard origins.contains(master.originRecordingID) else { return false }
            queuedOrigins.remove(master.originRecordingID)
            return true
        }
    }

    func shutdown() {
        probeAfterInventory = false
        inventoryTask?.cancel()
        inventoryTask = nil
        inventoryRevision &+= 1
        nextReviewDeadline = nil
        worker?.cancel()
        worker = nil
        hostProbeTask?.cancel()
        hostProbeTask = nil
        retryTask?.cancel()
        retryTask = nil
        queue.removeAll()
        queuedOrigins.removeAll()
        state = .idle
        hostProbeState = .notChecked
    }

    /// Clears display and retry state only after the adoption and route have
    /// been removed. Durable recordings and their outboxes are untouched.
    func forgetHostState() {
        shutdown()
        deliveryFailures = HarcDesktopDeliveryFailures()
        lastAuthenticatedContact = nil
        retrySchedule.reset()
        nextAutomaticRetryAt = nil
        counts = InventoryCounts(uncommitted: counts.uncommitted, recordings: counts.recordings)
        hostProbeState = .notChecked
        for url in [contactURL, retryURL] {
            do {
                try HarcDesktopClientFiles.removeProtectedRegularFileIfPresent(
                    url
                )
            } catch {
                diagnosticLog.append(
                    severity: .warning,
                    area: "connection",
                    stage: "forget-local-state",
                    message: "Forgotten Host display state could not be removed",
                    context: [
                        "error_type": String(reflecting: Swift.type(of: error)),
                    ]
                )
            }
        }
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, !queue.isEmpty else { return }
        worker = Task { [weak self] in
            await self?.drainQueue()
        }
    }

    private func drainQueue() async {
        defer { if !Task.isCancelled { worker = nil } }
        while !queue.isEmpty {
            guard !Task.isCancelled else { return }
            let master = queue.removeFirst()
            do {
                let artifactFailure: String?
                if let transferOverride {
                    artifactFailure = try await transferOverride(master)
                } else {
                    artifactFailure = try await transfer(master)
                }
                guard !Task.isCancelled else { return }
                activeStages.removeValue(
                    forKey: master.originRecordingID.recordingUUID
                )
                await refreshPendingBreakdown()
                guard !Task.isCancelled else { return }
                queuedOrigins.remove(master.originRecordingID)
                if let artifactFailure {
                    state = .edgeArtifactDeferred(
                        master.originRecordingID.recordingUUID,
                        artifactFailure
                    )
                    scheduleAutomaticRetry(reason: "derived-artifact")
                } else {
                    state = .uploaded(
                        master.originRecordingID.recordingUUID
                    )
                }
            } catch HarcDesktopClientTransferError.notPaired {
                guard !Task.isCancelled else { return }
                activeStages.removeValue(
                    forKey: master.originRecordingID.recordingUUID
                )
                await refreshPendingBreakdown()
                guard !Task.isCancelled else { return }
                queuedOrigins.remove(master.originRecordingID)
                state = .waitingForPairing(
                    pending: max(
                        1,
                        pendingCount + pendingProcessingCount
                            + pendingSpeakerCount
                    )
                )
                return
            } catch is CancellationError {
                guard !Task.isCancelled else { return }
                activeStages.removeValue(
                    forKey: master.originRecordingID.recordingUUID
                )
                queuedOrigins.remove(master.originRecordingID)
                return
            } catch HarcDesktopHostConnectionError.pairingRepairRequired {
                guard !Task.isCancelled else { return }
                activeStages.removeValue(
                    forKey: master.originRecordingID.recordingUUID
                )
                await refreshPendingBreakdown()
                guard !Task.isCancelled else { return }
                queuedOrigins.remove(master.originRecordingID)
                let message = HarcDesktopHostConnectionError
                    .pairingRepairRequired.localizedDescription
                logFailure(
                    HarcDesktopHostConnectionError.pairingRepairRequired,
                    stage: "pairing-repair-required",
                    recording: master.originRecordingID.recordingUUID
                )
                state = .securityBlocked(
                    master.originRecordingID.recordingUUID,
                    message
                )
                // This cannot heal by hammering the same rejected grant.
                // Durable outboxes remain untouched and a successful re-pair
                // explicitly restarts their inventory.
                clearAutomaticRetry()
                return
            } catch {
                // A scan begun during this attempt must finish before its proof
                // can race a newer retained failure for the same recording.
                await inventoryTask?.value
                guard !Task.isCancelled else { return }
                inventoryRevision &+= 1
                logFailure(
                    error,
                    stage: activeStages[
                        master.originRecordingID.recordingUUID
                    ] ?? "transfer",
                    recording: master.originRecordingID.recordingUUID
                )
                activeStages.removeValue(
                    forKey: master.originRecordingID.recordingUUID
                )
                queuedOrigins.remove(master.originRecordingID)
                let outbox = try? store.recordingOutbox(
                    for: master.originRecordingID
                )
                if outbox?.stateMachine.state == .securityBlocked {
                    state = .securityBlocked(
                        master.originRecordingID.recordingUUID,
                        HarcTransportErrorDiagnostic.describe(error).userFacingMessage
                    )
                } else {
                    state = .retryNeeded(
                        master.originRecordingID.recordingUUID,
                        HarcTransportErrorDiagnostic.describe(error).userFacingMessage
                    )
                    scheduleAutomaticRetry(reason: "transfer")
                }
                return
            }
        }
        if !Self.hasPendingWork(
            recordings: pendingCount,
            processing: pendingProcessingCount,
            speakers: pendingSpeakerCount
        ) {
            clearAutomaticRetry()
            scheduleNextSpeakerReview()
        }
    }

    private func refreshPendingBreakdown() async {
        // A full scan may have read the origin before this transfer finished.
        inventoryRevision &+= 1
        // Keep the active origin in queuedOrigins across both awaits. A full
        // inventory may run during transport, but cannot enqueue it twice.
        while !Task.isCancelled {
            await inventoryTask?.value
            guard !Task.isCancelled else { return }
            let revision = inventoryRevision
            do {
                let result = try await inventoryReader.scan(.breakdown,
                    blocked: recoveryBlockedOrigins, failedIDs: [])
                guard !Task.isCancelled else { return }
                guard revision == inventoryRevision else { continue }
                guard result.trust == (try store.activeAdoption()?.tuple) else { continue }
                publish(result)
            } catch {
                if revision != inventoryRevision { continue }
                // A breakdown is presentation-only. Retain the last good counts.
            }
            return
        }
    }

    /// Only independently verified Host commit evidence permits metadata work
    /// after the local audio has gone. This never authorizes encoding absent audio.
    nonisolated static func hasVerifiedHostCopy(_ outbox: StoredRecordingOutbox,
        store: HarcTransferStore, expectedTrust: AdoptedTrustTuple?) throws -> Bool {
        try verifiedHostCopy(outbox, store: store, expectedTrust: expectedTrust) != nil
    }

    private nonisolated static func verifiedHostCopy(_ outbox: StoredRecordingOutbox,
        store: HarcTransferStore, expectedTrust: AdoptedTrustTuple?) throws -> StoredVerifiedRecordingReceipt? {
        let capture = outbox.finalizedCapture.capture
        guard let expectedTrust, outbox.stateMachine.state == .committed,
              outbox.integrityBlock == nil, outbox.finalizedCapture.masterFileState != .integrityMismatch,
              let receipt = try store.verifiedRecordingReceipt(for: capture.originRecordingID) else { return nil }
        guard receipt.hostTrust.libraryID == expectedTrust.libraryID
            && receipt.hostTrust.hostAuthorityID == expectedTrust.hostAuthorityID
            && receipt.originRecordingID == capture.originRecordingID
            && receipt.producingDeviceID == capture.producingDeviceID
            && receipt.canonicalPCMSHA256 == capture.canonicalPCMSHA256
            && receipt.totalCanonicalFrames == capture.totalCanonicalFrames else { return nil }
        return receipt
    }

    nonisolated static func hasPendingWork(
        recordings: Int,
        processing: Int,
        speakers: Int
    ) -> Bool {
        recordings > 0 || processing > 0 || speakers > 0
    }

    /// Reconstruct the timer from persisted evidence after launch and after a
    /// successful drain. Reviews do not increment the failure-backoff counter.
    private func scheduleNextSpeakerReview() {
        guard retryTask == nil, let nextReviewDeadline else { return }
        scheduleInventory(after: nextReviewDeadline.timeIntervalSinceNow)
    }

    private func scheduleAutomaticRetry(reason: String) {
        retryTask?.cancel()
        let delay = retrySchedule.recordFailure(
            now: Date(),
            jitterMultiplier: Double.random(in: 0.85...1.15)
        )
        nextAutomaticRetryAt = retrySchedule.nextRetryAt
        persistRetrySchedule()
        diagnosticLog.append(
            severity: .info,
            area: "transfer",
            stage: "retry-scheduled",
            message: "Recoverable Host work will retry automatically",
            context: [
                "attempt": String(retrySchedule.consecutiveFailures),
                "delay_seconds": String(Int(delay.rounded())),
                "reason": reason,
            ]
        )
        scheduleInventory(after: delay)
    }

    private func scheduleInventory(after delay: TimeInterval) {
        let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        retryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self else { return }
            self.retryTask = nil
            self.nextAutomaticRetryAt = nil
            self.inventoryPending(.timer)
        }
    }

    private func clearAutomaticRetry() {
        retryTask?.cancel()
        retryTask = nil
        nextAutomaticRetryAt = nil
        guard retrySchedule.consecutiveFailures != 0
                || retrySchedule.nextRetryAt != nil else { return }
        retrySchedule.reset()
        persistRetrySchedule()
    }

    private func persistRetrySchedule() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try HarcDesktopClientFiles.writeProtectedData(
                encoder.encode(retrySchedule),
                to: retryURL,
                replacingExistingRegularFile: true
            )
        } catch {
            diagnosticLog.append(
                severity: .warning,
                area: "transfer",
                stage: "retry-persistence",
                message: "Automatic retry state could not be saved",
                context: [
                    "error_type": String(reflecting: Swift.type(of: error)),
                ]
            )
        }
    }

    private func transfer(
        _ master: HarcMobileFinalizedMaster
    ) async throws -> String? {
        let alreadyCommitted = try store.recordingOutbox(
            for: master.originRecordingID
        )?.stateMachine.state == .committed
        let artifacts: [HarcMobileEncodedChunkArtifact]
        if alreadyCommitted {
            // Artifact-only retries must not re-encode or replay audio that the
            // Host has already committed and acknowledged.
            artifacts = []
        } else {
            state = .encoding(master.originRecordingID.recordingUUID)
            activeStages[master.originRecordingID.recordingUUID] = "encode"
            diagnosticLog.append(
                severity: .info,
                area: "transfer",
                stage: "encode",
                message: "Preparing lossless chunks from the protected master",
                context: recordingContext(master.originRecordingID.recordingUUID)
            )
            let locations = locations
            artifacts = try await Task.detached(priority: .utility) {
                try HarcMobileALACChunkEncoder().encode(
                    master,
                    locations: locations
                )
            }.value
            diagnosticLog.append(
                severity: .success,
                area: "transfer",
                stage: "encode",
                message: "Lossless chunks are ready",
                context: recordingContext(
                    master.originRecordingID.recordingUUID,
                    extra: [
                        "chunks": String(artifacts.count),
                        "bytes": String(
                            artifacts.reduce(UInt64(0)) {
                                $0 + $1.encodedByteLength
                            }
                        ),
                    ]
                )
            )
        }

        state = .connecting(master.originRecordingID.recordingUUID)
        activeStages[master.originRecordingID.recordingUUID] = "connection-open"
        diagnosticLog.append(
            severity: .info,
            area: "connection",
            stage: "open",
            message: "Authenticating an adopted Host route",
            context: recordingContext(master.originRecordingID.recordingUUID)
        )
        let opened: HarcDesktopOpenedHostConnection
        do {
            opened = try await HarcDesktopHostSessionConnector.open(
                identity: identity,
                store: store,
                routeURL: routeURL
            )
        } catch HarcDesktopHostConnectionError.notPaired {
            throw HarcDesktopClientTransferError.notPaired
        }
        diagnosticLog.append(
            severity: .success,
            area: "connection",
            stage: "authenticated",
            message: "Pinned Host session is ready",
            context: recordingContext(
                master.originRecordingID.recordingUUID,
                extra: ["route": Self.routeName(opened.path)]
            )
        )
        recordAuthenticatedContact(
            route: opened.path,
            adoption: opened.adoption
        )
        // Authentication is complete, including when only derived metadata
        // remains. Do not leave Activity displaying a handshake in progress.
        state = .uploading(master.originRecordingID.recordingUUID)
        let connection = opened.connection
        do {
            if alreadyCommitted {
                let committedID = try await artifactWorker.verifiedCanonicalID(
                    origin: master.originRecordingID, adoption: opened.adoption
                )
                let artifactFailure = try await submitProcessingArtifactIfPresent(
                    origin: master.originRecordingID,
                    opened: opened
                )
                let speakerFailure = try await submitSpeakerObservationsIfPresent(
                    origin: master.originRecordingID,
                    canonicalID: committedID,
                    opened: opened
                )
                try await connection.shutdownGracefully()
                return Self.combinedDeferredMessage(
                    artifactFailure,
                    speakerFailure
                )
            }
            let profile = try Self.frozenProfile(
                negotiated: opened.negotiated
            )
            let outbox = try store.recordingOutbox(
                for: master.originRecordingID
            )
            let existingIntent = try store.uploadBeginIntent(
                for: master.originRecordingID
            )
            let uploadID = existingIntent?.intent.uploadID
                ?? outbox?.uploadID
                ?? .random()
            let chunks = try artifacts.map { artifact in
                let descriptor = try LogicalChunkDescriptor(
                    originRecordingID: master.originRecordingID,
                    chunkID: Self.chunkID(
                        origin: master.originRecordingID,
                        index: artifact.chunkIndex
                    ),
                    chunkIndex: artifact.chunkIndex,
                    canonicalStartFrame: artifact.canonicalStartFrame,
                    canonicalFrameCount: artifact.canonicalFrameCount,
                    encoding: .cafALAC,
                    encodedByteLength: artifact.encodedByteLength,
                    encodedSHA256: try EncodedChunkSHA256(
                        artifact.encodedSHA256
                    ),
                    canonicalDecodedByteLength:
                        artifact.canonicalDecodedByteLength,
                    canonicalDecodedSHA256: try CanonicalPCMHash(
                        artifact.canonicalDecodedSHA256
                    )
                )
                return try HarcForegroundEncodedChunk(
                    descriptor: descriptor,
                    encodedFileURL: artifact.encodedFileURL
                )
            }
            let plan = try HarcForegroundRecordingUploadPlan(
                trustTuple: AdoptedTrustTuple(
                    libraryID: opened.adoption.hostTrust.libraryID,
                    hostAuthorityID:
                        opened.adoption.hostTrust.hostAuthorityID
                ),
                uploadID: uploadID,
                originRecordingID: master.originRecordingID,
                frozenProfile: profile,
                chunks: chunks
            )
            state = .uploading(master.originRecordingID.recordingUUID)
            let uploader = HarcForegroundRecordingOutboxCoordinator(
                store: store,
                transport: connection,
                diagnosticSink: { [weak self] event in
                    await self?.record(
                        event,
                        recording: master.originRecordingID.recordingUUID,
                        uploadID: uploadID,
                        route: opened.path
                    )
                }
            )
            let receipt = try await uploader.drive(
                plan,
                openedSession: opened.session,
                deviceSigner: identity
            )
            let artifactFailure = try await submitProcessingArtifactIfPresent(
                origin: master.originRecordingID,
                opened: opened
            )
            let speakerFailure = try await submitSpeakerObservationsIfPresent(
                origin: master.originRecordingID,
                canonicalID: receipt.canonicalRecordingID,
                opened: opened
            )
            try await connection.shutdownGracefully()
            diagnosticLog.append(
                severity: .success,
                area: "transfer",
                stage: "complete",
                message: "Recording transfer and verified receipt completed",
                context: recordingContext(
                    master.originRecordingID.recordingUUID,
                    extra: [
                        "route": Self.routeName(opened.path),
                        "upload": Self.short(uploadID.rawValue.uuidString),
                    ]
                )
            )
            return Self.combinedDeferredMessage(
                artifactFailure,
                speakerFailure
            )
        } catch {
            await connection.shutdownImmediately()
            throw error
        }
    }

    private func record(
        _ event: HarcForegroundUploadDiagnosticEvent,
        recording: UUID,
        uploadID: UploadID,
        route: HarcVerifiedRoutePath
    ) {
        activeStages[recording] = event.stage.rawValue
        var extra = [
            "route": Self.routeName(route),
            "upload": Self.short(uploadID.rawValue.uuidString),
            "chunks": String(event.chunkCount),
        ]
        if let index = event.chunkIndex {
            extra["chunk"] = "\(index + 1)/\(event.chunkCount)"
        }
        if let bytes = event.encodedByteCount {
            extra["bytes"] = String(bytes)
        }
        diagnosticLog.append(
            severity: event.stage == .chunkDurable
                || event.stage == .receiptDurable ? .success : .info,
            area: "transfer",
            stage: event.stage.rawValue,
            message: event.message,
            context: recordingContext(recording, extra: extra)
        )
    }

    private func logFailure(
        _ error: any Error,
        stage: String,
        recording: UUID?
    ) {
        let diagnostic = HarcTransportErrorDiagnostic.describe(error)
        var context = ["error_type": diagnostic.type]
        if let recording {
            context["recording"] = Self.short(recording.uuidString)
        }
        if let code = diagnostic.rpcCode { context["rpc_code"] = code }
        if let number = diagnostic.rpcCodeNumber {
            context["rpc_number"] = String(number)
        }
        if let cause = diagnostic.cause {
            context["cause"] = privacyBounded(cause)
        }
        if let routeFailure = error as? HarcDesktopHostRouteFailure {
            context["direct_error"] = privacyBounded(
                HarcTransportErrorDiagnostic.describe(
                    routeFailure.directError
                ).summary
            )
            if let relayError = routeFailure.relayError {
                context["relay_error"] = privacyBounded(
                    HarcTransportErrorDiagnostic.describe(relayError).summary
                )
            }
        }
        diagnosticLog.append(
            severity: .error,
            area: "transfer",
            stage: stage,
            message: privacyBounded(diagnostic.summary),
            context: context
        )
    }

    private func recordingContext(
        _ recording: UUID,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var result = extra
        result["recording"] = Self.short(recording.uuidString)
        return result
    }

    private func privacyBounded(_ value: String) -> String {
        value
            .replacingOccurrences(of: clientRoot.path, with: "<ClientState>")
            .replacingOccurrences(
                of: FileManager.default.homeDirectoryForCurrentUser.path,
                with: "<Home>"
            )
    }

    private static func short(_ value: String) -> String {
        String(value.lowercased().prefix(8))
    }

    private static func routeName(_ path: HarcVerifiedRoutePath) -> String {
        switch path {
        case .direct: "direct"
        case .encryptedRelay: "encrypted-relay"
        }
    }

    private func recordAuthenticatedContact(
        route: HarcVerifiedRoutePath,
        adoption: ValidatedClientAdoptionEvidence
    ) {
        let evidence = HarcDesktopHostContactEvidence(
            authenticatedAt: Date(),
            route: route == .direct ? .direct : .encryptedRelay,
            libraryID: adoption.hostTrust.libraryID.description,
            hostAuthorityID: adoption.hostTrust.hostAuthorityID.description
        )
        lastAuthenticatedContact = evidence
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try HarcDesktopClientFiles.writeProtectedData(
                encoder.encode(evidence),
                to: contactURL,
                replacingExistingRegularFile: true
            )
        } catch {
            diagnosticLog.append(
                severity: .warning,
                area: "connection",
                stage: "contact-persistence",
                message: "Authenticated Host contact could not be saved",
                context: [
                    "error_type": String(reflecting: Swift.type(of: error)),
                ]
            )
        }
    }

    func submitSpeakerObservationsIfPresent(
        origin: OriginRecordingID,
        canonicalID: CanonicalRecordingID,
        opened: HarcDesktopOpenedHostConnection
    ) async throws -> String? {
        try await artifactWorker.submitSpeakerObservationsIfPresent(
            origin: origin, canonicalID: canonicalID, opened: opened)
    }

    private func submitProcessingArtifactIfPresent(
        origin: OriginRecordingID,
        opened: HarcDesktopOpenedHostConnection
    ) async throws -> String? {
        try await artifactWorker.submitProcessingArtifactIfPresent(origin: origin, opened: opened)
    }

    /// One serial owner for protected generations. Retain the origin lease
    /// through network suspension, including shutdown and replacement races.
    actor ArtifactWorker {
        let identity: InstallationSigningIdentity
        let store: HarcTransferStore
        let libraryCache: HarcLibraryCache
        let clientRoot: URL
        private var active = Set<OriginRecordingID>()

        init(identity: InstallationSigningIdentity, store: HarcTransferStore,
             libraryCache: HarcLibraryCache, clientRoot: URL) {
            self.identity = identity
            self.store = store
            self.libraryCache = libraryCache
            self.clientRoot = clientRoot
        }

        func verifiedCanonicalID(origin: OriginRecordingID,
                                 adoption: ValidatedClientAdoptionEvidence) throws -> CanonicalRecordingID {
            try Task.checkCancellation()
            let expected = AdoptedTrustTuple(libraryID: adoption.hostTrust.libraryID,
                                             hostAuthorityID: adoption.hostTrust.hostAuthorityID)
            guard let outbox = try store.recordingOutbox(for: origin),
                  let receipt = try HarcDesktopClientTransferCoordinator.verifiedHostCopy(
                    outbox, store: store, expectedTrust: expected
                  ) else {
                throw HarcDesktopClientTransferError.missingVerifiedReceipt
            }
            return receipt.canonicalRecordingID
        }

        func authorize(_ adoption: ValidatedClientAdoptionEvidence,
                       scope: ClientAuthorizationScope) throws -> UUID {
            try Task.checkCancellation()
            let current = try store.authorizingAdoption(for: AdoptedTrustTuple(
                libraryID: adoption.hostTrust.libraryID, hostAuthorityID: adoption.hostTrust.hostAuthorityID),
                requiredScope: scope)
            guard current.grant.exactSignedBytes == adoption.grant.exactSignedBytes,
                  current.grant.deviceID == identity.deviceID else {
                throw HarcDesktopClientTransferError.invalidSpeakerEvidence
            }
            return current.adoptionID
        }

        private func processingSelection(_ origin: OriginRecordingID) throws -> Data? {
            let url = HarcDesktopClientTransferCoordinator.processingMarkerURL(origin: origin, clientRoot: clientRoot)
            do { return try Data(contentsOf: url) }
            catch CocoaError.fileReadNoSuchFile { return nil }
        }

        func checkGeneration(_ generation: UUID, adoption: ValidatedClientAdoptionEvidence,
            scope: ClientAuthorizationScope, origin: OriginRecordingID, digest: Data, selection: Data?) throws {
            let url = HarcDesktopClientTransferCoordinator.captureSidecarURL(origin: origin, clientRoot: clientRoot)
            guard try Data(SHA256.hash(data: Data(contentsOf: url))) == digest,
                  try processingSelection(origin) == selection,
                  try authorize(adoption, scope: scope) == generation else {
                throw HarcDesktopClientTransferError.invalidSpeakerEvidence
            }
            try Task.checkCancellation()
        }

        func submitSpeakerObservationsIfPresent(
            origin: OriginRecordingID,
            canonicalID: CanonicalRecordingID,
            opened: HarcDesktopOpenedHostConnection
        ) async throws -> String? {
            do {
                // A retiring sender can still be inside an RPC. Defer this
                // origin through normal backoff without cancelling the queue.
                try Task.checkCancellation()
                guard active.insert(origin).inserted else { return "Previous delivery is still finishing." }
                defer { active.remove(origin) }
                let generation = try authorize(opened.adoption, scope: .recordingReadOwn)
                let selection = try processingSelection(origin)
                let sidecarURL = HarcDesktopClientTransferCoordinator.captureSidecarURL(
                    origin: origin,
                    clientRoot: clientRoot
                )
                let sidecarData = try Data(contentsOf: sidecarURL)
                let sidecarSHA256 = Data(SHA256.hash(data: sidecarData))
                func validate(_ scope: ClientAuthorizationScope = .speakerObservationWrite) throws {
                    try checkGeneration(generation, adoption: opened.adoption, scope: scope,
                        origin: origin, digest: sidecarSHA256, selection: selection)
                }
                let sidecar = try JSONDecoder().decode(
                    HarcDesktopClientCaptureSidecar.self, from: sidecarData
                )
                guard sidecar.capture.originRecordingID == origin,
                      sidecar.capture.producingDeviceID == identity.deviceID else {
                    throw HarcDesktopClientTransferError.invalidSpeakerEvidence
                }
                guard !sidecar.hasPendingLocalPublication else { return nil }
                // Host-owned work needs no local embedding or retained edge command.
                // Fetch through the authenticated session before preparing any sender batch.
                var statusRequest = Harc_V1_GetProcessingStatusRequestV1()
                statusRequest.protocol = opened.negotiated.protocolVersion.protobufV1()
                statusRequest.originRecordingID = Harc_V1_OriginRecordingIDV1(origin)
                try validate(.recordingReadOwn)
                let statusResponse = try await opened.connection.getProcessingStatus(statusRequest,
                    authorization: HarcProcessingAuthorization(openedSession: opened.session))
                try HarcDesktopClientTransferCoordinator.validateLibraryProtocol(statusResponse.hasProtocol, statusResponse.protocol)
                try validate(.recordingReadOwn)
                guard statusResponse.hasStatus else {
                    throw HarcDesktopClientTransferError.malformedProcessingResponse
                }
                if let outcome = try statusResponse.status.validatedHostSpeakerOutcome(
                    canonicalID: canonicalID, originID: origin,
                    canonicalPCMHash: sidecar.capture.canonicalPCMSHA256,
                    producerDeviceID: DeviceID(opened.adoption.hostTrust.hostAuthorityID.rawBytes)) {
                    let now = Date()
                    let marker = HarcDesktopSpeakerObservationMarker(canonicalRecordingID: canonicalID,
                        sourcePackRevision: nil, decisions: nil, acceptedAt: now,
                        nextReviewAt: now.addingTimeInterval(6 * 60 * 60),
                        hostBinding: HarcDesktopHostEvidenceBinding(adoption: opened.adoption),
                        sidecarSHA256: sidecarSHA256, hostOutcome: outcome)
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                    let markerURL = HarcDesktopClientTransferCoordinator.speakerObservationMarkerURL(origin: origin, clientRoot: clientRoot)
                    try validate(.recordingReadOwn)
                    try HarcDesktopClientFiles.writeProtectedData(encoder.encode(marker), to: markerURL,
                        replacingExistingRegularFile: true)
                    try DurableFileIO.synchronizeFileAndParent(at: markerURL)
                    return nil
                }
                let embeddings = sidecar.speakerEmbeddings ?? []
                guard !embeddings.isEmpty else {
                    throw HarcDesktopClientTransferError.hostSpeakerOutcomePending
                }
                guard opened.adoption.grant.scopes.contains(
                    .speakerObservationWrite
                ) else {
                    throw HarcDesktopClientTransferError.speakerScopeNotGranted
                }

                let authorization = try HarcLibraryAuthorization(
                    openedSession: opened.session
                )
                var pack: SpeakerRecognitionPack? = try libraryCache
                    .speakerRecognitionPack(
                        libraryID: opened.adoption.hostTrust.libraryID
                    )
                if opened.adoption.grant.scopes.contains(.speakerIdentityRead) {
                    var packRequest = Harc_V1_GetSpeakerRecognitionPackRequestV1()
                    packRequest.protocol = HarcProtocolVersion.v1.protobufV1()
                    if let pack {
                        packRequest.afterRevision = pack.revision.rawValue
                    }
                    try validate(.speakerIdentityRead)
                    let response = try await opened.connection
                        .getSpeakerRecognitionPack(
                            packRequest,
                            authorization: authorization
                        )
                    try HarcDesktopClientTransferCoordinator.validateLibraryProtocol(
                        response.hasProtocol,
                        response.protocol
                    )
                    guard response.unchanged != response.hasPack else {
                        throw HarcDesktopClientTransferError
                            .malformedSpeakerResponse
                    }
                    if response.hasPack {
                        let refreshed = try response.pack.domainValue()
                        try validate(.speakerIdentityRead)
                        try libraryCache.persistSpeakerRecognitionPack(
                            refreshed,
                            libraryID: opened.adoption.hostTrust.libraryID
                        )
                        pack = refreshed
                    }
                }

                let features = Set(opened.negotiated.selectedFeatureIDs)
                let observations: [SpeakerEmbeddingObservation]
                let requests: [Harc_V1_SubmitSpeakerObservationRequestV1]
                let selectedArtifactSHA256: Data?
                var durableBatch: (value: HarcDesktopBoundSpeakerBatch, url: URL)?
                if features.contains(HarcSpeakerObservationRequestV1.boundFeatureID) {
                    // Read retained bytes without renewing their command lifetime:
                    // historical evidence remains usable only for the Host's selection.
                    let submissionURL = HarcDesktopClientTransferCoordinator.processingSubmissionURL(origin: origin,
                        grantID: opened.adoption.grant.grantID,
                        grantEpoch: opened.adoption.grant.registryEpoch,
                        sidecarSHA256: sidecarSHA256, clientRoot: clientRoot)
                    let submission = try JSONDecoder().decode(HarcDesktopProcessingSubmission.self,
                        from: Data(contentsOf: submissionURL))
                    let proposed = try HarcDesktopProcessingArtifactBuilder.boundSpeakerObservations(
                        submission: submission, sidecarData: sidecarData, origin: origin,
                        canonicalID: canonicalID, producerPublicKey: identity.publicKey,
                        hostTrust: AdoptedTrustTuple(libraryID: opened.adoption.hostTrust.libraryID,
                            hostAuthorityID: opened.adoption.hostTrust.hostAuthorityID), pack: pack)
                    try HarcDesktopProcessingArtifactBuilder.validateSelectedArtifactStatus(statusResponse.status,
                        submission: submission, origin: origin, canonicalID: canonicalID,
                        canonicalPCMHash: sidecar.capture.canonicalPCMSHA256)
                    selectedArtifactSHA256 = statusResponse.status.selectedEdgeBundleSha256.value
                    let bundleDigest = statusResponse.status.selectedEdgeBundleSha256.value
                        .map { String(format: "%02x", $0) }.joined()
                    let batchURL = submissionURL.appendingPathExtension("speakers-" + bundleDigest)
                    try validate()
                    let batch = try HarcDesktopProcessingArtifactBuilder.durableSpeakerBatch(at: batchURL,
                        proposed: proposed, host: HarcDesktopHostEvidenceBinding(adoption: opened.adoption),
                        sidecarSHA256: sidecarSHA256)
                    durableBatch = (batch, batchURL)
                    let bound = batch.observations
                    observations = bound.map(\.observation)
                    requests = try bound.map { try HarcSpeakerObservationRequestV1.boundRequest($0,
                        negotiatedFeatureIDs: features, protocolVersion: opened.negotiated.protocolVersion) }
                } else {
                    selectedArtifactSHA256 = nil
                    observations = try HarcDesktopClientTransferCoordinator.prepareSpeakerObservations(embeddings, origin: origin,
                        canonicalID: canonicalID, pack: pack, sidecarSHA256: sidecarSHA256)
                    requests = observations.map { observation in
                        var request = Harc_V1_SubmitSpeakerObservationRequestV1()
                        request.protocol = HarcProtocolVersion.v1.protobufV1()
                        request.observation = Harc_V1_SpeakerEmbeddingObservationV1(observation)
                        return request
                    }
                }
                var decisions: [HarcDesktopSpeakerDecisionRecord] = []
                for (observation, request) in zip(observations, requests) {
                    try validate()
                    let response = try await opened.connection
                        .submitSpeakerObservation(
                            request,
                            authorization: authorization
                        )
                    try HarcDesktopClientTransferCoordinator.validateLibraryProtocol(
                        response.hasProtocol,
                        response.protocol
                    )
                    guard response.hasDecision else {
                        throw HarcDesktopClientTransferError
                            .malformedSpeakerResponse
                    }
                    let decision = try response.decision.domainValue()
                    guard decision.operationID == observation.operationID,
                          decision.recognitionPackRevision
                            >= (observation.sourcePackRevision
                                ?? decision.recognitionPackRevision) else {
                        throw HarcDesktopClientTransferError
                            .malformedSpeakerResponse
                    }
                    decisions.append(HarcDesktopSpeakerDecisionRecord(
                        speakerIndex: Int(observation.speakerIndex),
                        decision: decision
                    ))
                }

                try validate()
                let acceptedAt = Date()
                if var batch = durableBatch {
                    batch.value.completedAt = acceptedAt
                    try batch.value.persist(to: batch.url)
                }
                let hasConcerns = decisions.contains {
                    $0.decision.disposition != .matched
                }
                let marker = HarcDesktopSpeakerObservationMarker(
                    canonicalRecordingID: canonicalID,
                    sourcePackRevision: observations.first?.sourcePackRevision ?? pack?.revision,
                    decisions: decisions,
                    acceptedAt: acceptedAt,
                    nextReviewAt: hasConcerns || selectedArtifactSHA256 != nil
                        ? acceptedAt.addingTimeInterval(6 * 60 * 60)
                        : nil,
                    hostBinding: HarcDesktopHostEvidenceBinding(
                        adoption: opened.adoption
                    ),
                    sidecarSHA256: sidecarSHA256,
                    processingArtifactSHA256: selectedArtifactSHA256
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try validate()
                try HarcDesktopClientFiles.writeProtectedData(
                    encoder.encode(marker),
                    to: HarcDesktopClientTransferCoordinator.speakerObservationMarkerURL(
                        origin: origin,
                        clientRoot: clientRoot
                    ),
                    replacingExistingRegularFile: true
                )
                return nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return error.localizedDescription
            }
        }

        func submitProcessingArtifactIfPresent(
            origin: OriginRecordingID,
            opened: HarcDesktopOpenedHostConnection
        ) async throws -> String? {
            do {
                // A retiring sender can still be inside an RPC. Defer this
                // origin through normal backoff without cancelling the queue.
                try Task.checkCancellation()
                guard active.insert(origin).inserted else { return "Previous delivery is still finishing." }
                defer { active.remove(origin) }
                // Speaker rechecks must not rotate a completed processing artifact.
                guard HarcDesktopClientTransferCoordinator.needsProcessingArtifact(origin: origin, clientRoot: clientRoot,
                    expectedTrust: AdoptedTrustTuple(libraryID: opened.adoption.hostTrust.libraryID,
                        hostAuthorityID: opened.adoption.hostTrust.hostAuthorityID)) else { return nil }
                let generation = try authorize(opened.adoption, scope: .processingSubmitOwn)
                let selection = try processingSelection(origin)
                guard let submission = try durableProcessingSubmission(
                    origin: origin,
                    adoption: opened.adoption
                ) else { return nil }
                let authorization = try HarcProcessingAuthorization(
                    openedSession: opened.session
                )
                let requests = HarcDesktopProcessingArtifactBuilder.requests(
                    for: submission
                )
                guard let digest = submission.sidecarSHA256 else {
                    throw HarcDesktopClientTransferError.invalidDurableProcessingSubmission
                }
                try checkGeneration(generation, adoption: opened.adoption, scope: .processingSubmitOwn,
                    origin: origin, digest: digest, selection: selection)
                let response = try await opened.connection.submitOwnArtifact(
                    authorization: authorization,
                    requestProducer: { [self] writer in
                        // A transport may suspend before calling or retrying
                        // the producer. Revalidate the inputs on every entry.
                        try await checkGeneration(generation, adoption: opened.adoption,
                            scope: .processingSubmitOwn, origin: origin, digest: digest, selection: selection)
                        for request in requests {
                            guard try await authorize(opened.adoption, scope: .processingSubmitOwn) == generation else {
                                throw HarcDesktopClientTransferError.invalidSpeakerEvidence
                            }
                            try Task.checkCancellation()
                            try await writer.write(request)
                        }
                    }
                )
                guard response.hasProtocol,
                      response.protocol.major == 1,
                      response.protocol.minor
                        == opened.negotiated.protocolVersion.minor,
                      response.disposition
                        != Harc_V1_ProcessingSubmissionDispositionV1
                            .processingSubmissionDispositionUnspecified else {
                    throw HarcDesktopClientTransferError.malformedProcessingResponse
                }
                let marker = HarcDesktopProcessingMarker(
                    exactSignedMetadataSHA256: Data(
                        SHA256.hash(data: submission.exactSignedMetadata)
                    ),
                    disposition: response.disposition.rawValue,
                    sidecarSHA256: submission.sidecarSHA256,
                    acceptedAt: Date(),
                    hostBinding: HarcDesktopHostEvidenceBinding(
                        adoption: opened.adoption
                    ),
                    selectedEdgeBundleSHA256: response.hasStatus && response.status.hasSelectedEdgeBundleSha256
                        ? response.status.selectedEdgeBundleSha256.value : nil
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try checkGeneration(generation, adoption: opened.adoption, scope: .processingSubmitOwn,
                    origin: origin, digest: digest, selection: selection)
                try HarcDesktopClientFiles.writeProtectedData(
                    encoder.encode(marker),
                    to: HarcDesktopClientTransferCoordinator.processingMarkerURL(
                        origin: origin,
                        clientRoot: clientRoot
                    ),
                    replacingExistingRegularFile: true
                )
                return nil
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return error.localizedDescription
            }
        }

        enum PreparationStage: Sendable { case read, build, synchronize }

        func durableProcessingSubmission(
            origin: OriginRecordingID,
            adoption: ValidatedClientAdoptionEvidence,
            beforeStage: @Sendable (PreparationStage) throws -> Void = { _ in }
        ) throws -> HarcDesktopProcessingSubmission? {
            let trace = OSSignposter(subsystem: "com.harc.Harc", category: "ClientInventory")
            let interval = trace.beginInterval("Prepare processing artifact", id: trace.makeSignpostID())
            defer { trace.endInterval("Prepare processing artifact", interval) }
            try beforeStage(.read)
            try Task.checkCancellation()
            let sidecarData = try Data(contentsOf: HarcDesktopClientTransferCoordinator.captureSidecarURL(origin: origin, clientRoot: clientRoot))
            // The generation may have changed since inventory. Gate both
            // replay and a fresh signature on the bytes consumed below.
            let sidecar = try JSONDecoder().decode(HarcDesktopClientCaptureSidecar.self, from: sidecarData)
            guard sidecar.capture.originRecordingID == origin, sidecar.capture.producingDeviceID == identity.deviceID,
                  !sidecar.hasPendingLocalPublication, sidecar.transcript != nil else { return nil }
            let sidecarSHA256 = Data(SHA256.hash(data: sidecarData))
            let url = HarcDesktopClientTransferCoordinator.processingSubmissionURL(
                origin: origin,
                grantID: adoption.grant.grantID,
                grantEpoch: adoption.grant.registryEpoch,
                sidecarSHA256: sidecarSHA256, clientRoot: clientRoot
            )
            if let persisted = try HarcDesktopProcessingArtifactBuilder.reusableSubmission(
                at: url, sidecarSHA256: sidecarSHA256, producerPublicKey: identity.publicKey) {
                return persisted
            }
            try beforeStage(.build)
            try Task.checkCancellation()
            guard let submission = try HarcDesktopProcessingArtifactBuilder
                .makeSubmission(
                    origin: origin,
                    clientRoot: clientRoot,
                    adoption: adoption,
                    identity: identity, sidecarData: sidecarData
                ) else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try Task.checkCancellation()
            try HarcDesktopClientFiles.writeProtectedData(
                encoder.encode(submission),
                to: url, replacingExistingRegularFile: true
            )
            try beforeStage(.synchronize)
            try DurableFileIO.synchronizeFileAndParent(at: url)
            return submission
        }

    }

    nonisolated static func needsProcessingArtifact(
        origin: OriginRecordingID,
        clientRoot: URL,
        expectedTrust: AdoptedTrustTuple?
    ) -> Bool {
        let sidecar = captureSidecarURL(origin: origin, clientRoot: clientRoot)
        guard let data = try? Data(contentsOf: sidecar, options: .mappedIfSafe),
              let decoded = try? JSONDecoder().decode(HarcDesktopClientCaptureSidecar.self, from: data),
              !decoded.hasPendingLocalPublication, decoded.transcript != nil else { return false }
        let marker = processingMarkerURL(origin: origin, clientRoot: clientRoot)
        if let markerData = try? Data(contentsOf: marker, options: .mappedIfSafe),
           let completed = try? JSONDecoder().decode(HarcDesktopProcessingMarker.self, from: markerData),
           completed.hostBinding?.matches(expectedTrust) == true,
           completed.matchesSidecar(Data(SHA256.hash(data: data))) {
            return false
        }
        return true
    }

    private nonisolated static func needsSpeakerObservations(
        origin: OriginRecordingID,
        clientRoot: URL,
        expectedTrust: AdoptedTrustTuple?,
        now: Date = Date()
    ) -> Bool {
        guard let data = try? Data(
            contentsOf: captureSidecarURL(
                origin: origin,
                clientRoot: clientRoot
            ),
            options: .mappedIfSafe
        ), let sidecar = try? JSONDecoder().decode(
            HarcDesktopClientCaptureSidecar.self,
            from: data
        ) else { return false }

        guard !sidecar.hasPendingLocalPublication else { return false }

        let markerURL = speakerObservationMarkerURL(
            origin: origin,
            clientRoot: clientRoot
        )
        guard let markerData = try? Data(
            contentsOf: markerURL,
            options: .mappedIfSafe
        ), let marker = try? JSONDecoder().decode(
            HarcDesktopSpeakerObservationMarker.self,
            from: markerData
        ) else {
            return true
        }
        guard marker.hostBinding?.matches(expectedTrust) == true else {
            return true
        }
        guard marker.matchesSidecar(data) else { return true }
        if let outcome = marker.hostOutcome {
            guard marker.decisions == nil, marker.processingArtifactSHA256 == nil,
                  outcome.canonicalRecordingID == marker.canonicalRecordingID,
                  outcome.canonicalPCMHash == sidecar.capture.canonicalPCMSHA256,
                  outcome.producerDeviceID.rawBytes == expectedTrust?.hostAuthorityID.rawBytes else { return true }
            // A previous save may have written the bytes but failed its barrier.
            // Existence alone must not suppress the retry that makes them durable.
            do { try DurableFileIO.synchronizeFileAndParent(at: markerURL) }
            catch { return true }
            return marker.needsReview(at: now)
        }
        if marker.processingArtifactSHA256 != nil {
            guard let processingData = try? Data(contentsOf: processingMarkerURL(origin: origin, clientRoot: clientRoot)),
                  let processing = try? JSONDecoder().decode(HarcDesktopProcessingMarker.self, from: processingData),
                  processing.hostBinding?.matches(expectedTrust) == true,
                  processing.matchesSidecar(Data(SHA256.hash(data: data))),
                  marker.matchesSelectedArtifact(processing.selectedEdgeBundleSHA256) else { return true }
        }
        return marker.needsReview(at: now)
    }

    private nonisolated static func speakerReviewCount(
        outboxes: [StoredRecordingOutbox],
        clientRoot: URL,
        expectedTrust: AdoptedTrustTuple?
    ) -> Int {
        outboxes.reduce(into: 0) { count, outbox in
            let markerURL = speakerObservationMarkerURL(
                origin: outbox.finalizedCapture.capture.originRecordingID,
                clientRoot: clientRoot
            )
            guard let data = try? Data(
                contentsOf: markerURL,
                options: .mappedIfSafe
            ), let marker = try? JSONDecoder().decode(
                HarcDesktopSpeakerObservationMarker.self,
                from: data
            ), marker.hostBinding?.matches(expectedTrust) == true,
               let sidecarData = try? Data(contentsOf: captureSidecarURL(
                    origin: outbox.finalizedCapture.capture.originRecordingID, clientRoot: clientRoot)),
               marker.matchesSidecar(sidecarData) else {
                return
            }
            count += marker.concernCount
        }
    }

    private nonisolated static func speakerRepairCount(
        outboxes: [StoredRecordingOutbox],
        clientRoot: URL
    ) -> Int {
        outboxes.reduce(into: 0) { count, outbox in
            let sidecarURL = captureSidecarURL(
                origin: outbox.finalizedCapture.capture.originRecordingID,
                clientRoot: clientRoot
            )
            guard let data = try? Data(
                contentsOf: sidecarURL,
                options: .mappedIfSafe
            ), let sidecar = try? JSONDecoder().decode(
                HarcDesktopClientCaptureSidecar.self,
                from: data
            ), sidecar.speakerProcessingNeedsRetry else { return }
            count += 1
        }
    }

    private nonisolated static func captureSidecarURL(
        origin: OriginRecordingID,
        clientRoot: URL
    ) -> URL {
        clientRoot
            .appendingPathComponent("Captures", isDirectory: true)
            .appendingPathComponent(
                "\(origin.recordingUUID.uuidString.lowercased()).capture.json"
            )
    }

    private nonisolated static func speakerObservationMarkerURL(
        origin: OriginRecordingID,
        clientRoot: URL
    ) -> URL {
        clientRoot
            .appendingPathComponent("Captures", isDirectory: true)
            .appendingPathComponent(
                "\(origin.recordingUUID.uuidString.lowercased()).speakers-accepted.json"
            )
    }

    private nonisolated static func processingMarkerURL(
        origin: OriginRecordingID,
        clientRoot: URL
    ) -> URL {
        clientRoot
            .appendingPathComponent("Captures", isDirectory: true)
            .appendingPathComponent(
                "\(origin.recordingUUID.uuidString.lowercased()).edge-accepted.json"
            )
    }

    nonisolated static func processingSubmissionURL(
        origin: OriginRecordingID,
        grantID: GrantID,
        grantEpoch: UInt64,
        sidecarSHA256: Data, clientRoot: URL
    ) -> URL {
        clientRoot
            .appendingPathComponent("Captures", isDirectory: true)
            .appendingPathComponent(
                "\(origin.recordingUUID.uuidString.lowercased()).edge-submission."
                    + "\(grantID.description).\(grantEpoch)."
                    + sidecarSHA256.map { String(format: "%02x", $0) }.joined() + ".json"
            )
    }

    private static func frozenProfile(
        negotiated: HarcValidatedNegotiatedCapabilitiesV1
    ) throws -> FrozenUploadProfile {
        let protocolVersion = try TransferProtocolVersion(
            minor: negotiated.protocolVersion.minor
        )
        let capabilities = try negotiated.selectedFeatureIDs
            .map(TransferCapabilityID.init)
            .sorted()
        let negotiatedDigest = try NegotiatedCapabilitiesSHA256(
            negotiated.exactSHA256
        )
        let provisional = try FrozenUploadProfile(
            protocolVersion: protocolVersion,
            encoding: negotiated.encoding,
            requiredCapabilities: capabilities,
            negotiatedCapabilitiesSHA256: negotiatedDigest,
            profileSHA256: try UploadProfileSHA256(
                Data(repeating: 0, count: 32)
            ),
            purpose: .production
        )
        let exact = try HarcExactProtobufPayload(
            serializingOnce: Harc_V1_UploadProfileV1(provisional)
        )
        return try FrozenUploadProfile(
            protocolVersion: protocolVersion,
            encoding: negotiated.encoding,
            requiredCapabilities: capabilities,
            negotiatedCapabilitiesSHA256: negotiatedDigest,
            profileSHA256: try UploadProfileSHA256(
                HarcSignedEnvelopeV1.payloadDigest(exact.exactBytes)
            ),
            purpose: .production
        )
    }

    private static func chunkID(
        origin: OriginRecordingID,
        index: UInt32
    ) -> ChunkID {
        var input = Data("harc-desktop-chunk-id-v1".utf8)
        input.append(origin.deviceID.rawBytes)
        input.append(Data(origin.recordingUUID.uuidString.lowercased().utf8))
        var bigEndianIndex = index.bigEndian
        withUnsafeBytes(of: &bigEndianIndex) { input.append(contentsOf: $0) }
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let uuid = bytes.withUnsafeBufferPointer { buffer in
            UUID(uuidString: NSUUID(uuidBytes: buffer.baseAddress!).uuidString)!
        }
        return ChunkID(uuid)
    }

    nonisolated static func observationOperationID(
        origin: OriginRecordingID,
        speakerIndex: Int,
        modelID: String,
        packRevision: EntityRevision?
    ) -> OperationID {
        var input = Data("harc-desktop-speaker-observation-v2".utf8)
        input.append(origin.deviceID.rawBytes)
        input.append(Data(origin.recordingUUID.uuidString.lowercased().utf8))
        var index = Int64(speakerIndex).bigEndian
        withUnsafeBytes(of: &index) { input.append(contentsOf: $0) }
        var revision = (packRevision?.rawValue ?? 0).bigEndian
        withUnsafeBytes(of: &revision) { input.append(contentsOf: $0) }
        // Preserve historical operation IDs; a new model must not replay the old model's decision.
        if modelID != SpeakerEmbeddingRow.legacyModelID {
            input.append(Data("\0speaker-model\0".utf8))
            input.append(Data(modelID.utf8))
        }
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let uuid = bytes.withUnsafeBufferPointer { buffer in
            UUID(uuidString: NSUUID(uuidBytes: buffer.baseAddress!).uuidString)!
        }
        return OperationID(uuid)
    }

    /// Validate every row before submitting any observation or recording completion.
    nonisolated static func prepareSpeakerObservations(
        _ rows: [SpeakerEmbeddingRow], origin: OriginRecordingID,
        canonicalID: CanonicalRecordingID, pack: SpeakerRecognitionPack?, sidecarSHA256: Data
    ) throws -> [SpeakerEmbeddingObservation] {
        var seen: Set<UInt32> = []
        return try rows.map { row in
            guard let speakerIndex = UInt32(exactly: row.speakerIndex),
                  let segmentCount = UInt32(exactly: row.segmentCount), segmentCount > 0,
                  let speechDurationMs = UInt64(exactly: row.totalMs), speechDurationMs > 0,
                  seen.insert(speakerIndex).inserted,
                  row.vector.contains(where: { $0 != 0 }) else {
                throw HarcDesktopClientTransferError.invalidSpeakerEvidence
            }
            let quantized = try QuantizedSpeakerEmbedding.quantizing(
                row.vector
            )
            let match = pack.flatMap {
                SpeakerRecognitionMatcher.bestMatch(
                    embedding: quantized,
                    modelID: row.modelID,
                    pack: $0
                )
            }
            let candidate = try SpeakerEmbeddingObservation(
                operationID: Self.observationOperationID(
                    origin: origin,
                    speakerIndex: row.speakerIndex,
                    modelID: row.modelID,
                    packRevision: pack?.revision
                ),
                canonicalRecordingID: canonicalID,
                speakerIndex: speakerIndex,
                embedding: quantized,
                modelID: row.modelID,
                speechDurationMs: speechDurationMs,
                segmentCount: segmentCount,
                sourcePackRevision: match?.packRevision ?? pack?.revision,
                proposedPersonID: match?.personID,
                proposedScore: match?.score
            )
            return try Self.bindSpeakerObservation(candidate, sidecarSHA256: sidecarSHA256)
        }
    }

    /// Include the exact evidence and complete proposed request in the retry identity.
    /// Identical retries stay idempotent; replaced clusters or changed proposals
    /// must not replay an older decision or collide with its request hash.
    nonisolated static func bindSpeakerObservation(
        _ observation: SpeakerEmbeddingObservation, sidecarSHA256: Data, processingArtifactSHA256: Data? = nil
    ) throws -> SpeakerEmbeddingObservation {
        guard sidecarSHA256.count == 32,
              processingArtifactSHA256 == nil || processingArtifactSHA256?.count == 32 else {
            throw HarcDesktopClientTransferError.malformedSpeakerResponse
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var input = Data((processingArtifactSHA256 == nil
            ? "harc-desktop-speaker-observation-evidence-v3"
            : "harc-desktop-speaker-observation-evidence-v4").utf8)
        input.append(sidecarSHA256)
        if let processingArtifactSHA256 { input.append(processingArtifactSHA256) }
        input.append(try encoder.encode(observation))
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let uuid = bytes.withUnsafeBufferPointer { buffer in
            UUID(uuidString: NSUUID(uuidBytes: buffer.baseAddress!).uuidString)!
        }
        return try SpeakerEmbeddingObservation(operationID: OperationID(uuid),
            canonicalRecordingID: observation.canonicalRecordingID,
            speakerIndex: observation.speakerIndex, embedding: observation.embedding,
            modelID: observation.modelID, speechDurationMs: observation.speechDurationMs,
            segmentCount: observation.segmentCount, sourcePackRevision: observation.sourcePackRevision,
            proposedPersonID: observation.proposedPersonID, proposedScore: observation.proposedScore)
    }

    private nonisolated static func validateLibraryProtocol(
        _ hasProtocol: Bool,
        _ value: Harc_V1_ProtocolVersionV1
    ) throws {
        guard hasProtocol,
              value.major == HarcProtocolVersion.v1.major,
              value.minor == HarcProtocolVersion.v1.minor else {
            throw HarcDesktopClientTransferError.malformedSpeakerResponse
        }
    }

    private static func combinedDeferredMessage(
        _ first: String?,
        _ second: String?
    ) -> String? {
        [first, second].compactMap { $0 }.nilIfEmpty?
            .joined(separator: " ")
    }

    private nonisolated static func master(
        from stored: StoredFinalizedCapture
    ) throws -> HarcMobileFinalizedMaster {
        let capture = stored.capture
        let reason: HarcMobileCaptureFinalizationReason =
            switch capture.finalizationReason {
            case .userStopped: .userStopped
            case .systemEnded: .systemEnded
            case .recoveredDurablePrefix: .recoveredDurablePrefix
            case .storageExhausted: .storageExhausted
            case .writerFailure: .writerFailure
            }
        return try HarcMobileFinalizedMaster(
            producingDeviceID: capture.producingDeviceID,
            originRecordingID: capture.originRecordingID,
            masterFileURL: stored.masterFileURL,
            captureStartedAt: capture.captureStartedAt,
            captureEndedAt: capture.captureEndedAt,
            captureStartedMonotonicNanoseconds:
                capture.captureStartedMonotonicNanoseconds,
            captureEndedMonotonicNanoseconds:
                capture.captureEndedMonotonicNanoseconds,
            finalizationReason: reason,
            totalCanonicalFrames: capture.totalCanonicalFrames,
            canonicalPCMSHA256: capture.canonicalPCMSHA256,
            discontinuities: capture.discontinuities
        )
    }
}

private extension HarcDesktopClientTransferCoordinator {
    struct InventoryCounts: Equatable, Sendable {
        var uncommitted = 0
        var recordings = 0
        var processing = 0
        var speakers = 0
        var repairs = 0
        var reviews = 0
    }

    struct CompletionProof: Sendable {
        var recordings = Set<UUID>()
        var deferred: [UUID: String] = [:]
    }

    struct InventorySnapshot: Sendable {
        let trust: AdoptedTrustTuple?
        let counts: InventoryCounts
        let masters: [HarcMobileFinalizedMaster]
        let proof: CompletionProof
        let nextReview: Date?
    }

    actor InventoryReader {
        typealias Coordinator = HarcDesktopClientTransferCoordinator
        enum Mode: String, Sendable { case inventory, breakdown }

        let store: HarcTransferStore
        let clientRoot: URL
        let deviceID: DeviceID
        let readOutboxes: @Sendable () throws -> [StoredRecordingOutbox]
        let signposter = OSSignposter(subsystem: "com.harc.Harc", category: "ClientInventory")

        init(store: HarcTransferStore, root: URL, deviceID: DeviceID,
             readOutboxes: @escaping @Sendable () throws -> [StoredRecordingOutbox]) {
            self.store = store
            clientRoot = root
            self.deviceID = deviceID
            self.readOutboxes = readOutboxes
        }

        func scan(_ mode: Mode, blocked: Set<OriginRecordingID>, failedIDs: Set<UUID>) throws -> InventorySnapshot {
            let interval = signposter.beginInterval("Read inventory", id: signposter.makeSignpostID(),
                "\(mode.rawValue, privacy: .public)")
            defer { signposter.endInterval("Read inventory", interval) }
            try Task.checkCancellation()
            let asOf = Date()
            let trust = try store.activeAdoption()?.tuple
            let outboxes = try readOutboxes()
            let eligible = outboxes.filter { outbox in
                !blocked.contains(outbox.finalizedCapture.capture.originRecordingID)
                    && outbox.stateMachine.state != .securityBlocked && outbox.integrityBlock == nil
                    && (outbox.finalizedCapture.masterFileState == .present
                        || (try? Coordinator.hasVerifiedHostCopy(outbox, store: store, expectedTrust: trust)) == true)
            }
            var counts = InventoryCounts()
            counts.uncommitted = outboxes.filter { $0.stateMachine.state != .committed }.count
            var masters: [HarcMobileFinalizedMaster] = []
            for outbox in eligible {
                try Task.checkCancellation()
                let origin = outbox.finalizedCapture.capture.originRecordingID
                let upload = outbox.stateMachine.state != .committed
                let processing = Coordinator.needsProcessingArtifact(origin: origin, clientRoot: clientRoot, expectedTrust: trust)
                let speakers = Coordinator.needsSpeakerObservations(origin: origin, clientRoot: clientRoot, expectedTrust: trust, now: asOf)
                if upload { counts.recordings += 1 }
                if processing { counts.processing += 1 }
                if speakers { counts.speakers += 1 }
                if mode == .inventory, upload || processing || speakers {
                    masters.append(try Coordinator.master(from: outbox.finalizedCapture))
                }
            }
            let displayOutboxes = mode == .inventory ? eligible : outboxes
            counts.repairs = Coordinator.speakerRepairCount(outboxes: displayOutboxes, clientRoot: clientRoot)
            counts.reviews = Coordinator.speakerReviewCount(outboxes: displayOutboxes, clientRoot: clientRoot, expectedTrust: trust)
            let proof = try completedRecordings(outboxes.filter {
                failedIDs.contains($0.finalizedCapture.capture.originRecordingID.recordingUUID)
            }, expectedTrust: trust, recoveryBlockedOrigins: blocked)
            let nextReview = counts.recordings + counts.processing + counts.speakers == 0
                ? earliestReview(in: eligible, trust: trust, asOf: asOf) : nil
            return InventorySnapshot(trust: trust, counts: counts, masters: masters, proof: proof, nextReview: nextReview)
        }

        private func earliestReview(in eligible: [StoredRecordingOutbox], trust: AdoptedTrustTuple?, asOf: Date) -> Date? {
            guard let trust else { return nil }
            var earliest: Date?
            for outbox in eligible where outbox.stateMachine.state == .committed {
                let origin = outbox.finalizedCapture.capture.originRecordingID
                guard let data = try? Data(contentsOf: Coordinator.speakerObservationMarkerURL(origin: origin, clientRoot: clientRoot)),
                      let marker = try? JSONDecoder().decode(HarcDesktopSpeakerObservationMarker.self, from: data),
                      marker.hostBinding?.matches(trust) == true,
                      let deadline = marker.reviewDeadline, deadline > asOf else { continue }
                earliest = min(earliest ?? deadline, deadline)
            }
            return earliest
        }

        /// Reconcile post-commit transport/cleanup failures without inventing a new
        /// upload for already-complete work. Missing, foreign, corrupt, blocked or
        /// pending evidence leaves the recording's original failure visible.
        func completedRecordings(
            _ outboxes: [StoredRecordingOutbox], expectedTrust: AdoptedTrustTuple?,
            recoveryBlockedOrigins: Set<OriginRecordingID>
        ) throws -> CompletionProof {
            var proof = CompletionProof()
            for outbox in outboxes {
                let capture = outbox.finalizedCapture.capture
                let origin = capture.originRecordingID
                guard origin.deviceID == deviceID,
                      !recoveryBlockedOrigins.contains(origin),
                      try Coordinator.hasVerifiedHostCopy(outbox, store: store, expectedTrust: expectedTrust) else { continue }
                let sidecarURL = Coordinator.captureSidecarURL(origin: origin, clientRoot: clientRoot)
                do {
                    let sidecarData = try Data(contentsOf: sidecarURL, options: .mappedIfSafe)
                    let sidecar = try JSONDecoder().decode(HarcDesktopClientCaptureSidecar.self, from: sidecarData)
                    try HarcDesktopClientRecovery.validateHostOnlyCapture(sidecar.capture,
                        stored: capture, recordingUUID: origin.recordingUUID, deviceID: deviceID)
                    guard !sidecar.hasPendingLocalPublication, !sidecar.speakerProcessingNeedsRetry,
                          !Coordinator.needsProcessingArtifact(origin: origin, clientRoot: clientRoot, expectedTrust: expectedTrust),
                          !Coordinator.needsSpeakerObservations(origin: origin, clientRoot: clientRoot, expectedTrust: expectedTrust) else { continue }
                    let processingURL = Coordinator.processingMarkerURL(origin: origin, clientRoot: clientRoot)
                    let speakerURL = Coordinator.speakerObservationMarkerURL(origin: origin, clientRoot: clientRoot)
                    let processingData = sidecar.transcript == nil ? nil : try Data(contentsOf: processingURL)
                    let speakerData = try Data(contentsOf: speakerURL)
                    // Existing bytes can survive a failed write barrier. Complete
                    // the barriers before allowing display history to claim success.
                    try DurableFileIO.synchronizeFileAndParent(at: sidecarURL)
                    if sidecar.transcript != nil {
                        try DurableFileIO.synchronizeFileAndParent(at: processingURL)
                    }
                    try DurableFileIO.synchronizeFileAndParent(at: speakerURL)
                    guard try Data(contentsOf: sidecarURL) == sidecarData,
                          try Data(contentsOf: speakerURL) == speakerData else { continue }
                    if let processingData {
                        guard try Data(contentsOf: processingURL) == processingData else { continue }
                    }
                    proof.recordings.insert(origin.recordingUUID)
                } catch {
                    proof.deferred[origin.recordingUUID] = String(reflecting: Swift.type(of: error))
                    continue
                }
            }
            return proof
        }
    }
}

private enum HarcDesktopClientTransferError: LocalizedError {
    case notPaired
    case malformedProcessingResponse
    case invalidDurableProcessingSubmission
    case missingVerifiedReceipt
    case speakerScopeNotGranted
    case malformedSpeakerResponse
    case hostSpeakerOutcomePending
    case invalidSpeakerEvidence

    var errorDescription: String? {
        switch self {
        case .notPaired:
            "The paired Harc Host is unavailable."
        case .malformedProcessingResponse:
            "The Host returned an invalid processing status."
        case .invalidDurableProcessingSubmission:
            "The saved processing submission is invalid."
        case .missingVerifiedReceipt:
            "The Host did not return a verified recording receipt."
        case .speakerScopeNotGranted:
            "This pairing predates shared speaker identity. Re-pair this Mac with the Host."
        case .invalidSpeakerEvidence:
            "Speaker identification could not be submitted because its saved evidence is invalid or duplicated."
        case .hostSpeakerOutcomePending:
            "Waiting for the Host to report its speaker-processing outcome."
        case .malformedSpeakerResponse:
            "The Host returned invalid speaker identity data."
        }
    }
}

struct HarcDesktopProcessingMarker: Codable, Sendable {
    let exactSignedMetadataSHA256: Data
    let disposition: Int
    let sidecarSHA256: Data?
    let acceptedAt: Date
    let hostBinding: HarcDesktopHostEvidenceBinding?

    var selectedEdgeBundleSHA256: Data? = nil

    func matchesSidecar(_ digest: Data) -> Bool {
        digest.count == 32 && sidecarSHA256 == digest
    }
}

struct HarcDesktopSpeakerObservationMarker: Codable, Sendable {
    let canonicalRecordingID: CanonicalRecordingID
    let sourcePackRevision: EntityRevision?
    let decisions: [HarcDesktopSpeakerDecisionRecord]?
    let acceptedAt: Date
    let nextReviewAt: Date?
    let hostBinding: HarcDesktopHostEvidenceBinding?
    let sidecarSHA256: Data?
    let processingArtifactSHA256: Data?
    let hostOutcome: HostSpeakerProcessingOutcome?

    init(
        canonicalRecordingID: CanonicalRecordingID,
        sourcePackRevision: EntityRevision?,
        decisions: [HarcDesktopSpeakerDecisionRecord]?,
        acceptedAt: Date,
        nextReviewAt: Date? = nil,
        hostBinding: HarcDesktopHostEvidenceBinding? = nil,
        sidecarSHA256: Data? = nil,
        processingArtifactSHA256: Data? = nil,
        hostOutcome: HostSpeakerProcessingOutcome? = nil
    ) {
        self.canonicalRecordingID = canonicalRecordingID
        self.sourcePackRevision = sourcePackRevision
        self.decisions = decisions
        self.acceptedAt = acceptedAt
        self.nextReviewAt = nextReviewAt
        self.hostBinding = hostBinding
        self.sidecarSHA256 = sidecarSHA256
        self.processingArtifactSHA256 = processingArtifactSHA256
        self.hostOutcome = hostOutcome
    }

    func matchesSelectedArtifact(_ digest: Data?) -> Bool {
        guard let digest, digest.count == 32 else { return false }
        return processingArtifactSHA256 == digest
    }

    func matchesSidecar(_ data: Data) -> Bool {
        sidecarSHA256 == Data(SHA256.hash(data: data))
    }

    var concernCount: Int {
        if let hostOutcome {
            if hostOutcome.diarization == .disabled { return 1 }
            return hostOutcome.clusters.filter { $0.disposition != .matched }.count
        }
        return decisions?.filter {
            $0.decision.disposition != .matched
        }.count ?? 0
    }

    var reviewDeadline: Date? {
        if processingArtifactSHA256 != nil || hostOutcome != nil {
            return nextReviewAt ?? acceptedAt.addingTimeInterval(6 * 60 * 60)
        }
        return concernCount > 0 ? (nextReviewAt ?? acceptedAt) : nil
    }

    func needsReview(at now: Date) -> Bool {
        reviewDeadline.map { $0 <= now } ?? false
    }
}

struct HarcDesktopSpeakerDecisionRecord: Codable, Sendable {
    let speakerIndex: Int
    let decision: SpeakerObservationDecision
}

private extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}
