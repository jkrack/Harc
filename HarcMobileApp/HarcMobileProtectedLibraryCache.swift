import Foundation
import HarcClientStore
import UIKit

/// Owns the completely protected cache's connection lifetime. UIKit's lock
/// notification is handled synchronously, including draining and closing SQLite,
/// before the notification returns and protected mappings become inaccessible.
/// Capture and background ACKs use the separate after-first-unlock store.
final class HarcMobileProtectedLibraryCache: @unchecked Sendable {
    private final class Availability: @unchecked Sendable {
        private let lock = NSLock()
        private var available: Bool

        init(_ available: Bool) { self.available = available }
        var isAvailable: Bool { lock.withLock { available } }
        func set(_ available: Bool) { lock.withLock { self.available = available } }
    }

    private let lock = NSRecursiveLock()
    private let availability: Availability
    private let notifications: NotificationCenter
    private var isForeground: Bool
    private var cache: HarcLibraryCache?
    private var observers: [NSObjectProtocol] = []

    init(
        protectedDataAvailable: Bool,
        isForeground: Bool,
        notifications: NotificationCenter = .default
    ) {
        availability = Availability(protectedDataAvailable)
        self.isForeground = isForeground
        self.notifications = notifications
        observers.append(notifications.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.protectedDataWillBecomeUnavailable() })
        observers.append(notifications.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.protectedDataDidBecomeAvailable() })
        for name in [UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification] {
            observers.append(notifications.addObserver(
                forName: name, object: nil, queue: nil
            ) { [weak self] _ in self?.suspendForBackground() })
        }
    }

    deinit { observers.forEach(notifications.removeObserver) }

    var isCacheAccessAvailable: Bool {
        lock.withLock { isForeground && availability.isAvailable }
    }

    func makeCache(rootDirectory: URL) throws -> HarcLibraryCache {
        try lock.withLock {
            guard availability.isAvailable else { throw ClientStoreError.protectedDataUnavailable }
            // Serialize initial connection creation with the lock notification,
            // including when bootstrap resumes from an asynchronous identity read.
            let attributes = FoundationClientStoreStorageAttributes { [availability] policy in
                policy.protection != .complete || availability.isAvailable
            }
            let cache = try HarcLibraryCache(
                rootDirectory: rootDirectory, storageAttributes: attributes
            )
            self.cache = cache
            if !isForeground { cache.suspendProtectedDataAccess() }
            return cache
        }
    }

    func protectedDataWillBecomeUnavailable() {
        updateProtectedDataAvailability(false)
    }

    func protectedDataDidBecomeAvailable() {
        updateProtectedDataAvailability(true)
    }

    /// Bootstrap can begin after UIKit changed availability but before this
    /// owner observed an unlock. Accept a freshly sampled current value, while
    /// retaining the separate foreground gate established by lifecycle events.
    func updateProtectedDataAvailability(_ available: Bool) {
        lock.withLock {
            availability.set(available)
            if available && isForeground {
                cache?.resumeProtectedDataAccess()
            } else {
                cache?.suspendProtectedDataAccess()
            }
        }
    }

    func suspendForBackground() {
        lock.withLock {
            isForeground = false
            cache?.suspendProtectedDataAccess()
        }
    }

    func resumeForForeground(protectedDataAvailable: Bool) {
        lock.withLock {
            isForeground = true
            availability.set(protectedDataAvailable)
            if protectedDataAvailable {
                cache?.resumeProtectedDataAccess()
            } else {
                cache?.suspendProtectedDataAccess()
            }
        }
    }
}
