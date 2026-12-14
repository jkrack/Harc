import Foundation
import Darwin
import HarcCore

/// Serves one client connection over an already-accepted fd. Reads
/// newline-delimited JSON `IPCRequest` messages, invokes the handler, writes
/// each returned `IPCResponse` + `\n`. Closes the fd on exit.
public struct ClientConnection: Sendable {
    public static let maxRequestBytes = 1 * 1024 * 1024

    private let fd: Int32

    public init(fd: Int32) {
        self.fd = fd
    }

    /// Read-dispatch-write loop until EOF or the client sends `.shutdown`.
    /// Returns `true` if the handler processed a `.shutdown` request.
    @discardableResult
    public func serve(
        onIdle: @escaping @Sendable () async -> Void = {},
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) async -> Bool {
        let lifetime = HarcSocketLifetime()
        defer { lifetime.retire(); close(fd) }
        do { try lifetime.attach(fd) } catch { return false }
        return await withTaskCancellationHandler {
            await serveRequests(onIdle: onIdle, handler: handler)
        } onCancel: {
            lifetime.cancel()
        }
    }

    private func serveRequests(
        onIdle: @escaping @Sendable () async -> Void,
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) async -> Bool {
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }
        var buffer = Data()
        let decoder = JSONDecoder()

        // Harc uses one request per connection. Bound legacy multi-request
        // peers as well as the total time allowed to assemble each frame.
        var remaining = 16
        var deadline = ContinuousClock.now + .seconds(5)
        while !Task.isCancelled, remaining > 0 {
            let readDeadline = deadline
            let partial = buffer
            do {
                guard let next = try await HarcBlockingIO.run({
                    try readRequestBytes(after: partial, until: readDeadline)
                }) else { return false }
                buffer = next
            } catch { return false }
            if buffer.count > Self.maxRequestBytes {
                try? await HarcBlockingIO.run {
                    try writeResponse(.error(IPCError(
                        code: "request_too_large",
                        message: "IPC request exceeded \(Self.maxRequestBytes) bytes."
                    )))
                }
                return false
            }

            // Drain as many complete messages as we have.
            while !Task.isCancelled, remaining > 0, let nlIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlIndex)
                buffer.removeSubrange(buffer.startIndex...nlIndex)

                let response: IPCResponse
                let wasShutdown: Bool
                do {
                    let request = try decoder.decode(IPCRequest.self, from: lineData)
                    if request.monitorsDisconnect {
                        response = await monitorDisconnect(request, handler: handler)
                    } else {
                        response = await handler(request)
                    }
                    wasShutdown = (request == .shutdown)
                } catch {
                    response = .error(IPCError(
                        code: "decode_failed",
                        message: error.localizedDescription
                    ))
                    wasShutdown = false
                }

                do {
                    try await HarcBlockingIO.run { try writeResponse(response) }
                } catch {
                    return wasShutdown
                }
                remaining -= 1
                deadline = .now + .seconds(5)
                if wasShutdown { return true }
                await onIdle()
            }
        }
        return false
    }

    /// Only opted-in clients leave the write half open. EOF requests retirement.
    /// Wait for dispatch to relinquish the descriptor before its owner closes it.
    private func monitorDisconnect(_ request: IPCRequest,
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse) async -> IPCResponse {
        let task = Task { await handler(request) }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        source.setEventHandler { task.cancel() }
        source.resume()
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        await withCheckedContinuation { continuation in
            source.setCancelHandler { continuation.resume() }
            source.cancel()
        }
        return result
    }

    private func waitFor(_ event: Int32, until deadline: ContinuousClock.Instant) throws {
        while true {
            let duration = ContinuousClock.now.duration(to: deadline).components
            let ms = duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000
            guard ms >= 0 else { throw POSIXError(.ETIMEDOUT) }
            var item = pollfd(fd: fd, events: Int16(event), revents: 0)
            let ready = poll(&item, 1, Int32(clamping: ms + 1))
            if ready > 0 { return }
            if ready == 0 || errno != EINTR { throw POSIXError(.ETIMEDOUT) }
        }
    }

    // Keep a fragmented request on one I/O thread. Hopping back to the cooperative
    // executor for every chunk can exhaust the frame deadline under load.
    private func readRequestBytes(after partial: Data, until deadline: ContinuousClock.Instant) throws -> Data? {
        var bytes = partial
        while let chunk = try readChunk(until: deadline) {
            bytes.append(chunk)
            // Retain any subsequent messages for the existing drain loop.
            if bytes.count > Self.maxRequestBytes || chunk.contains(0x0A) { return bytes }
        }
        return nil
    }

    private func readChunk(until deadline: ContinuousClock.Instant) throws -> Data? {
        var chunk = Data(count: 64 * 1024)
        while true {
            try waitFor(POLLIN, until: deadline)
            let count = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if count > 0 {
                chunk.count = count
                return chunk
            }
            if count == 0 { return nil }
            if errno == EINTR || errno == EAGAIN { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func writeResponse(_ response: IPCResponse) throws {
        var payload = try JSONEncoder().encode(response)
        payload.append(0x0A)
        let deadline = ContinuousClock.now + .seconds(5)
        try payload.withUnsafeBytes { raw in
            var written = 0
            while written < payload.count {
                try waitFor(POLLOUT, until: deadline)
                let w = send(fd, raw.baseAddress!.advanced(by: written), payload.count - written, MSG_DONTWAIT)
                if w < 0, errno == EINTR || errno == EAGAIN { continue }
                guard w > 0 else { throw POSIXError(.EPIPE) }
                written += w
            }
        }
    }
}
