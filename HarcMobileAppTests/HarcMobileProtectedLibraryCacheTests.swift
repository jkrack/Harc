import Foundation
import HarcClientStore
import HarcDomain
import HarcIdentity
import Testing
import UIKit
@testable import HarcMobile

@Suite("Mobile protected Library cache lifecycle")
@MainActor
struct HarcMobileProtectedLibraryCacheTests {
    @Test("lock notifications synchronously block the cache and unlock reopens retained state")
    func lockUnlockNotifications() throws {
        try withRoot { root in
            let notifications = NotificationCenter()
            let lifetime = HarcMobileProtectedLibraryCache(
                protectedDataAvailable: true, isForeground: true, notifications: notifications
            )
            let cache = try lifetime.makeCache(rootDirectory: root)
            let libraryID = LibraryID.random()
            try cache.replace(with: AnchoredLibrarySnapshot(
                libraryID: libraryID, anchor: ChangeCursor(4), recordings: [], tombstones: []
            ))
            for _ in 0..<3 {
                notifications.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
                #expect(!lifetime.isCacheAccessAvailable)
                #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
                notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
                #expect(lifetime.isCacheAccessAvailable)
                #expect(try cache.state()?.libraryID == libraryID)
                #expect(try cache.state()?.changeCursor == ChangeCursor(4))
            }
        }
    }

    @Test("unlock in the background does not reopen the cache until a current foreground event")
    func backgroundUnlockStaysClosed() throws {
        try withRoot { root in
            let notifications = NotificationCenter()
            let lifetime = HarcMobileProtectedLibraryCache(
                protectedDataAvailable: true, isForeground: true, notifications: notifications
            )
            let cache = try lifetime.makeCache(rootDirectory: root)
            notifications.post(name: UIApplication.willResignActiveNotification, object: nil)
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
            notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            notifications.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            #expect(!lifetime.isCacheAccessAvailable)
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
            // A delayed foreground callback must carry current UIKit state.
            lifetime.resumeForForeground(protectedDataAvailable: false)
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
            lifetime.resumeForForeground(protectedDataAvailable: true)
            #expect(try cache.state() == nil)
        }
    }

    @Test("a lock during asynchronous bootstrap rejects cache creation without touching disk")
    func lockBeforeCacheCreation() throws {
        try withRoot { root in
            let notifications = NotificationCenter()
            let lifetime = HarcMobileProtectedLibraryCache(
                protectedDataAvailable: true, isForeground: true, notifications: notifications
            )
            notifications.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try lifetime.makeCache(rootDirectory: root) }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("LibraryCache").path))
            notifications.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            let cache = try lifetime.makeCache(rootDirectory: root)
            #expect(try cache.state() == nil)
        }
    }

    @Test("bootstrap in the background retains transfer persistence while its cache stays closed")
    func backgroundBootstrap() throws {
        try withRoot { root in
            let lifetime = HarcMobileProtectedLibraryCache(
                protectedDataAvailable: true, isForeground: false, notifications: NotificationCenter()
            )
            let cache = try lifetime.makeCache(rootDirectory: root)
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
            let identity = try SoftwareP256SigningKey()
            let transfer = try HarcTransferStore(rootDirectory: root, installationDeviceID: identity.publicKey.deviceID)
            #expect(try transfer.activeAdoption() == nil)
            lifetime.resumeForForeground(protectedDataAvailable: true)
            #expect(try cache.state() == nil)
        }
    }

    @Test("current bootstrap availability repairs an early snapshot without reopening a background cache",
          arguments: [false, true])
    func refreshesEarlyStartupAvailability(foreground: Bool) throws {
        try withRoot { root in
            let lifetime = HarcMobileProtectedLibraryCache(
                protectedDataAvailable: false, isForeground: foreground,
                notifications: NotificationCenter()
            )
            #expect(throws: ClientStoreError.protectedDataUnavailable) {
                try lifetime.makeCache(rootDirectory: root)
            }
            // No unlock notification was observed between initialization and
            // bootstrap's current UIKit sample.
            lifetime.updateProtectedDataAvailability(true)
            let cache = try lifetime.makeCache(rootDirectory: root)
            #expect(lifetime.isCacheAccessAvailable == foreground)
            if foreground {
                #expect(try cache.state() == nil)
            } else {
                #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
                lifetime.resumeForForeground(protectedDataAvailable: true)
                #expect(try cache.state() == nil)
            }
            lifetime.updateProtectedDataAvailability(false)
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
        }
    }

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("protected-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }
}
