import Foundation

/// Main-actor ownership of the shared session used by playback surfaces.
/// Revocation clears ownership before stopping a player, so stale row teardown
/// and completion callbacks cannot deactivate a newer player or capture.
@MainActor
final class HarcMobilePlaybackSession {
    private let activate: @MainActor () async throws -> Void
    private var activating = false
    private var releaseAfterActivation = false
    private let deactivate: () -> Void
    private var owner: (id: UUID, revoke: () -> Void)?
    private var captureActive = false
    private(set) var captureGeneration: UInt64 = 0

    init(activate: @escaping @MainActor () async throws -> Void, deactivate: @escaping () -> Void) {
        self.activate = activate
        self.deactivate = deactivate
    }

    func acquire(
        isCurrent: () -> Bool = { true }, onRevoked: @escaping () -> Void
    ) async throws -> UUID {
        try await performActivation(isCurrent: isCurrent)
        revokeCurrent()
        let id = UUID()
        owner = (id, onRevoked)
        return id
    }

    func release(_ id: UUID) {
        guard owner?.id == id else { return }
        owner = nil
        if activating { releaseAfterActivation = true } else { deactivate() }
    }

    func reactivate(_ id: UUID?) async throws {
        guard let id, owner?.id == id else { throw PlaybackError.ownershipLost }
        try await performActivation { self.owner?.id == id }
    }

    private func performActivation(isCurrent: () -> Bool) async throws {
        guard !captureActive else { throw PlaybackError.captureActive }
        guard !activating else { throw PlaybackError.busy }
        let generation = captureGeneration
        activating = true
        defer {
            activating = false
            if releaseAfterActivation && generation == captureGeneration { deactivate() }
            releaseAfterActivation = false
        }
        // Keep the previous owner until activation succeeds. Capture and view
        // teardown can revoke a suspended request before it receives ownership.
        try await activate()
        guard generation == captureGeneration else { throw CancellationError() }
        guard !Task.isCancelled, isCurrent() else {
            releaseAfterActivation = owner == nil
            throw CancellationError()
        }
        releaseAfterActivation = false
    }

    func beginCapture() {
        captureActive = true
        captureGeneration &+= 1
        let mustDeactivate = activating || owner != nil
        revokeCurrent()
        if mustDeactivate { deactivate() }
    }

    func endCapture() { captureActive = false }

    private func revokeCurrent() {
        guard let previous = owner else { return }
        owner = nil
        previous.revoke()
    }

    private enum PlaybackError: LocalizedError {
        case captureActive
        case ownershipLost
        case busy
        var errorDescription: String? {
            switch self {
            case .captureActive: "Playback is paused while recording."
            case .ownershipLost: "Another recording or player took over audio playback."
            case .busy: "Audio is starting. Try again in a moment."
            }
        }
    }
}
