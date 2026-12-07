import Foundation
import GRDB
import HarcDomain
import Testing
@testable import HarcClientStore

@Suite("Protected Library cache connection lifetime")
struct ProtectedCacheLifetimeTests {
    @Test("suspension closes the mapped connection and blocks reads and writes until unlock")
    func closesAndReopensWithoutLosingCache() throws {
        let root = temporaryClientStoreDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let attributes = RecordingStorageAttributes()
        let cache = try HarcLibraryCache(rootDirectory: root, storageAttributes: attributes)
        let snapshot = try AnchoredLibrarySnapshot(
            libraryID: LibraryID.random(), anchor: ChangeCursor(7),
            recordings: [ClientStoreFixtures.summary()], tombstones: []
        )
        try cache.replace(with: snapshot)
        let original = try cache.database.queue

        for _ in 0..<3 {
            cache.suspendProtectedDataAccess()
            cache.suspendProtectedDataAccess()
            let events = attributes.events
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.recordings() }
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.replace(with: snapshot) }
            #expect(attributes.events == events)
            #expect(throws: DatabaseError.self) {
                try original.read { try Int.fetchOne($0, sql: "SELECT 1") }
            }

            attributes.setAvailable(false)
            cache.resumeProtectedDataAccess()
            #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
            #expect(attributes.events == events)
            attributes.setAvailable(true)
            #expect(try cache.state()?.changeCursor == ChangeCursor(7))
            #expect(try cache.recordings() == snapshot.recordings)
            let reopened = try cache.database.queue
            #expect(reopened !== original)
            #expect(try reopened.read { try Int.fetchOne($0, sql: "PRAGMA synchronous") } == 2)
            #expect(try reopened.read { try Int.fetchOne($0, sql: "PRAGMA fullfsync") } == 1)
            #expect(attributes.events.allSatisfy { $0.policy == .libraryCache })
        }
    }

    @Test("closing the protected cache leaves background transfer persistence usable")
    func transferRemainsAvailable() throws {
        let root = temporaryClientStoreDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try HarcLibraryCache(rootDirectory: root)
        let store = try HarcTransferStore(rootDirectory: root, installationDeviceID: ClientStoreFixtures.device())
        cache.suspendProtectedDataAccess()
        let capture = ClientStoreFixtures.capture()
        _ = try store.persistFinalizedCapture(capture, masterFileURL: root.appendingPathComponent("fixture.wav"))
        #expect(try store.recordingOutbox(for: capture.originRecordingID) != nil)
        #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
        cache.resumeProtectedDataAccess()
        #expect(try cache.state() == nil)
    }

    @Test("a failed SQLite close never permits reuse of the old connection")
    func failedCloseIsRetriedBeforeReopen() throws {
        let root = temporaryClientStoreDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try HarcLibraryCache(rootDirectory: root)
        let original = try cache.database.queue
        var heldStatement: Statement? = try original.read { try $0.makeStatement(sql: "SELECT 1") }
        cache.suspendProtectedDataAccess()
        #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
        cache.resumeProtectedDataAccess()
        #expect(throws: DatabaseError.self) { try cache.state() }
        withExtendedLifetime(heldStatement) {}
        heldStatement = nil
        #expect(try cache.state() == nil)
        #expect(try cache.database.queue !== original)
    }

    @Test("suspension drains an in-flight SQL read before returning")
    func drainsConcurrentRead() async throws {
        let root = temporaryClientStoreDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try HarcLibraryCache(rootDirectory: root)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let closing = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
        let reader = Task {
            try await onThread {
                try cache.database.read { db in
                    _ = try Int.fetchOne(db, sql: "SELECT 1")
                    entered.signal()
                    guard release.wait(timeout: .now() + 5) == .success else { throw Timeout.wait }
                    return try Int.fetchOne(db, sql: "SELECT 2")
                }
            }
        }
        #expect(try await onThread { entered.wait(timeout: .now() + 3) == .success })
        let suspension = Task {
            try await onThread {
                closing.signal()
                cache.suspendProtectedDataAccess()
                closed.signal()
            }
        }
        #expect(try await onThread { closing.wait(timeout: .now() + 3) == .success })
        #expect(try await onThread { closed.wait(timeout: .now() + 0.05) == .timedOut })
        release.signal()
        #expect(try await reader.value == 2)
        try await suspension.value
        #expect(throws: ClientStoreError.protectedDataUnavailable) { try cache.state() }
        cache.resumeProtectedDataAccess()
        #expect(try cache.state() == nil)
    }

    private enum Timeout: Error { case wait }

    private func onThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(with: Result(catching: body)) }
        }
    }
}
