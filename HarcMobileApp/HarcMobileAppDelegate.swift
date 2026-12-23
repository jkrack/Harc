import HarcClientStore
import HarcClientTransport
@preconcurrency import UIKit

final class HarcMobileAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        HarcMobileBackgroundSessionBridge.shared.install(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@MainActor
final class HarcMobileBackgroundSessionBridge {
    typealias Client = HarcBackgroundURLSessionUploadClientV1
    typealias OpenStore = @MainActor () async throws -> HarcTransferStore
    typealias MakeClient = @MainActor (HarcTransferStore, @escaping @Sendable () async -> Void) -> Client

    static let shared = HarcMobileBackgroundSessionBridge(
        restore: HarcMobileAppModel.restoreBackgroundTransferStore,
        makeClient: { store, finished in
            Client.makeProduction(
                store: store,
                completionReporter: { _ in
#if DEBUG
                    print("[Harc host-transfer] background task ACK persisted")
#endif
                    await finished()
                },
                failureReporter: { failure in
#if DEBUG
                    print("[Harc host-transfer] background task \(failure.taskIdentifier) failed: "
                        + failure.errorDescription)
#endif
                    await finished()
                }
            )
        }
    )

    struct Session {
        let store: HarcTransferStore
        let client: Client
    }

    private let restore: OpenStore
    private let makeClient: MakeClient
    private var session: Session?
    private var opening: Task<Session, Error>?

    @MainActor
    private final class Wake {
        var handlers: [() -> Void]
        init(_ handler: @escaping () -> Void) { handlers = [handler] }
        func complete() { handlers.forEach { $0() } }
    }

    private var pending: Wake?
    private var lockedReconciliation: HarcMobileBackgroundReconciliation?
    private weak var coordinator: HarcMobileTransferCoordinator?

    init(restore: @escaping OpenStore, makeClient: @escaping MakeClient) {
        self.restore = restore
        self.makeClient = makeClient
    }

    // UIKit may wake us without constructing a scene. Unlock and a concurrent
    // event must share one delegate, one SQLite connection and one task gate.
    func prepareForApp(open: @escaping OpenStore) async throws -> Session {
        // If unlock races a failed key read, allow normal bootstrap to open
        // with its independently resolved identity.
        if let opening { _ = await opening.result }
        return try await prepare(open: open)
    }

    private func prepare(open: @escaping OpenStore) async throws -> Session {
        if let session { return session }
        if let opening { return try await opening.value }
        let task = Task { [self] in
            defer { opening = nil }
            let store = try await open()
            let client = makeClient(store) { [weak self] in
                await self?.reconcileIfIdle()
            }
            let session = Session(store: store, client: client)
            self.session = session
            if let pending { arm(pending, on: client) }
            return session
        }
        opening = task
        return try await task.value
    }

    func attach(_ coordinator: HarcMobileTransferCoordinator) {
        self.coordinator = coordinator
    }

    func reconcileIfIdle() {
        // An already completed OS task may be absent from getAllTasks while
        // its signed response is still queued. Do not retire its mapping.
        guard lockedReconciliation == nil, pending == nil else { return }
        coordinator?.reconcileBackgroundUploads()
    }

    func install(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == HarcBackgroundURLSessionConfigurationV1.stableIdentifier else {
            completionHandler()
            return
        }
        if let session {
            // Invalidate any suspended inventory in this same UIKit turn.
            arm(Wake(completionHandler), on: session.client)
        } else if let pending {
            pending.handlers.append(completionHandler)
        } else {
            let wake = Wake(completionHandler)
            pending = wake
            Task {
                do {
                    _ = try await prepare(open: restore)
                } catch {
                    // Before first unlock there is no session to drain.
                    guard pending === wake, session == nil else { return }
                    pending = nil
                    wake.complete()
                }
            }
        }
    }

    private func arm(_ wake: Wake, on client: Client) {
        do {
            try client.installBackgroundEventsCompletionHandler(
                sessionIdentifier: HarcBackgroundURLSessionConfigurationV1.stableIdentifier
            ) {
                MainActor.assumeIsolated { self.finishEvents(wake, on: client) }
            }
            pending = wake
        } catch HarcBackgroundURLSessionUploadError.duplicateBackgroundCompletionHandler {
            // Only the gate knows whether the last finish has been consumed.
            // Its lock still saw a live handler, so join that exact wake.
            if let pending, pending !== wake {
                pending.handlers.append(contentsOf: wake.handlers)
            } else {
                assertionFailure("Background session handler has no matching wake")
                wake.complete()
            }
        } catch {
            if pending === wake { pending = nil }
            wake.complete()
        }
    }

    private func finishEvents(_ wake: Wake, on client: Client) {
        // A new handler may already be armed while this delivery waited on
        // main. Its own finish will request the next inventory.
        guard pending === wake else {
            wake.complete()
            return
        }
        pending = nil
        if let coordinator, lockedReconciliation == nil {
            // UIKit owns the execution window through the resulting outbox
            // writes. Join the existing coalesced pass, excluding foreground work.
            let pass = coordinator.reconcileBackgroundUploads()
            Task {
                await pass.value
                wake.complete()
            }
            return
        }

        // With no foreground coordinator, serialize getAllTasks passes too.
        // Overlapping inventories must never reschedule the same absent task.
        let owner = lockedReconciliation ?? HarcMobileBackgroundReconciliation()
        lockedReconciliation = owner
        let pass = owner.request(
            reconcile: { _ = try await client.reconcileAfterRelaunch() },
            completed: { [self] result in
                lockedReconciliation = nil
#if DEBUG
                if case .failure = result {
                    print("[Harc host-transfer] background reconciliation deferred")
                }
#endif
                // Unlock may have installed a coordinator during this pass.
                reconcileIfIdle()
            }
        )
        Task {
            await pass.value
            wake.complete()
        }
    }
}
