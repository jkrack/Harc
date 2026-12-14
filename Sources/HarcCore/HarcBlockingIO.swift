import Foundation

/// Suspend an async caller while kernel-blocking I/O runs on a dedicated thread.
/// Detached Swift tasks still use the cooperative executor and cannot provide
/// this isolation when the operation's peer needs async work on that executor.
package enum HarcBlockingIO {
    package static func run<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            Thread {
                continuation.resume(with: Result { try operation() })
            }.start()
        }
    }
}

/// Cancellation may shut down a socket but never owns its close. Unregister
/// under the same lock before close so a late cancellation cannot hit a reused fd.
package final class HarcSocketLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    private var cancelled = false

    package init() {}

    package func attach(_ fd: Int32) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            descriptor = fd
        }
    }

    // shutdown on an unconnected socket can return ENOTCONN. Re-check
    // after connect to prevent this cancellation racing the first write.
    package func checkCancellation() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
        }
    }

    package func retire() { lock.withLock { descriptor = nil } }

    package func cancel(writeOnly: Bool = false) {
        lock.withLock {
            cancelled = true
            if let descriptor { _ = Darwin.shutdown(descriptor, writeOnly ? SHUT_WR : SHUT_RDWR) }
        }
    }
}
