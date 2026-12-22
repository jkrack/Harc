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
    private var pending: [() -> Void] = []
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
        guard lockedReconciliation == nil, pending.isEmpty else { return }
        coordinator?.reconcileBackgroundUploads()
    }

    func install(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == HarcBackgroundURLSessionConfigurationV1.stableIdentifier else {
            completionHandler()
            return
        }
        pending.append(completionHandler)
        guard pending.count == 1 else { return }
        Task {
            do {
                let session = try await prepare(open: restore)
                try session.client.installBackgroundEventsCompletionHandler(
                    sessionIdentifier: identifier
                ) {
                    // The transport gate delivers on main after finish-events
                    // and every verification / transaction, in either order.
                    MainActor.assumeIsolated { self.finishEvents(session.client) }
                }
            } catch {
                // Before first unlock (or on open failure) there is no session
                // to drain. Keep the outbox intact for a later wake or unlock.
                let handlers = pending
                pending.removeAll()
                handlers.forEach { $0() }
            }
        }
    }

    private func finishEvents(_ client: Client) {
        let handlers = pending
        pending.removeAll()
        if coordinator != nil, lockedReconciliation == nil {
            reconcileIfIdle()
            handlers.forEach { $0() }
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
            handlers.forEach { $0() }
        }
    }
}
