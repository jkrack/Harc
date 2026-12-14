import Testing
import Foundation
import Darwin
import HarcCore
@testable import HarcSTT

@Suite("ClientConnection")
struct ClientConnectionTests {
    /// Helper: returns (serverSideFd, clientSideFd) connected via AF_UNIX socketpair.
    private func makePair() throws -> (Int32, Int32) {
        var pair: [Int32] = [-1, -1]
        let ok = pair.withUnsafeMutableBufferPointer { buf -> Int32 in
            socketpair(AF_UNIX, SOCK_STREAM, 0, buf.baseAddress)
        }
        try #require(ok == 0, "socketpair failed, errno=\(errno)")
        do {
            try configureSocketTestClient(fd: pair[1])
        } catch {
            close(pair[0])
            close(pair[1])
            throw error
        }
        return (pair[0], pair[1])
    }

    @Test("a preview retires on EOF while the client waits for cleanup", .timeLimit(.minutes(1)))
    func previewRetirement() async throws {
        let (server, client) = try makePair()
        defer { close(client) }
        let task = Task {
            await ClientConnection(fd: server).serve { request in
                #expect(request.isPreview)
                do {
                    try await Task.sleep(for: .seconds(10))
                    Issue.record("Preview was never cancelled")
                } catch { #expect(Task.isCancelled) }
                return .error(IPCError(code: "cancelled", message: "cancelled"))
            }
        }
        var request = TranscribeRequest(audioPath: "synthetic")
        request.preview = true
        let data = try JSONEncoder().encode(IPCRequest.transcribe(request)) + Data([10])
        let response = try await socketTestRoundTrip(fd: client, request: data)
        #expect(response == .error(IPCError(code: "cancelled", message: "cancelled")))
        #expect(await task.value == false)
    }

    @Test("shutdown interrupts an idle reader and releases its owned socket")
    func cancelIdleConnection() async throws {
        let (server, client) = try makePair()
        defer { close(client) }
        let task = Task {
            await ClientConnection(fd: server).serve { _ in
                Issue.record("unexpected request")
                return .error(IPCError(code: "unexpected", message: "unexpected"))
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        task.cancel()
        #expect(await task.value == false)
        let count = try await HarcBlockingIO.run {
            var byte: UInt8 = 0
            return read(client, &byte, 1)
        }
        #expect(count == 0)
    }

    @Test("a cancelled waiter cannot acquire or release another operation's speech engine", .timeLimit(.minutes(1)))
    func exclusiveEngineOperations() async throws {
        let queue = StatefulSpeechQueue()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let (starts, started) = AsyncStream<String>.makeStream()
        let first = Task {
            try await queue.perform {
                started.yield("A")
                for await _ in stream { break }
                started.yield("A-end")
            }
        }
        var events = starts.makeAsyncIterator()
        #expect(await events.next() == "A")
        let cancelled = Task { try await queue.perform { Issue.record("Cancelled job entered engine") } }
        while await queue.waitingCount == 0 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let last = Task { try await queue.perform { started.yield("B"); return "B" } }
        while await queue.waitingCount == 0 { await Task.yield() }
        gate.finish()
        try await first.value
        #expect(try await last.value == "B")
        #expect(await events.next() == "A-end")
        #expect(await events.next() == "B")
        #expect(await queue.waitingCount == 0)
    }

    @Test("reads one request, invokes handler, writes the response")
    func singleRequestRoundTrip() async throws {
        let (serverFd, clientFd) = try makePair()
        defer { close(clientFd) }

        let expectedResponse = IPCResponse.status(
            DaemonStatus(version: "0.1.0", modelLoaded: true, uptimeSeconds: 42)
        )

        let connTask = Task<Void, Error> {
            let conn = ClientConnection(fd: serverFd)
            await conn.serve { request in
                #expect(request == .status)
                return expectedResponse
            }
        }

        let reqData = try JSONEncoder().encode(IPCRequest.status) + Data([0x0A])
        let decoded = try await socketTestRoundTrip(fd: clientFd, request: reqData)
        #expect(decoded == expectedResponse)

        try await connTask.value
    }

    @Test("invalid JSON yields an IPCResponse.error with decode_failed code")
    func invalidJSONYieldsError() async throws {
        let (serverFd, clientFd) = try makePair()
        defer { close(clientFd) }

        let connTask = Task<Void, Error> {
            let conn = ClientConnection(fd: serverFd)
            await conn.serve { _ in
                Issue.record("handler should not be called for invalid JSON")
                return IPCResponse.status(DaemonStatus(version: "0", modelLoaded: false, uptimeSeconds: 0))
            }
        }

        let junk = Data("not-a-json-object\n".utf8)
        let decoded = try await socketTestRoundTrip(fd: clientFd, request: junk)
        if case .error(let err) = decoded {
            #expect(err.code == "decode_failed")
        } else {
            Issue.record("expected .error response, got: \(decoded)")
        }

        try await connTask.value
    }

    @Test("a closed peer fails the fixture write without terminating the test process")
    func closedPeerFailsWrite() async throws {
        let (server, client) = try makePair()
        defer { close(client) }
        close(server)
        do {
            _ = try await socketTestRoundTrip(fd: client, request: Data([0x0A]))
            Issue.record("A closed peer cannot return a response")
        } catch let error as POSIXError {
            #expect(error.code == .EPIPE || error.code == .ECONNRESET)
        }
    }

    @Test("a valid request split across reads still reaches the handler")
    func fragmentedRequest() async throws {
        let (server, client) = try makePair()
        defer { close(client) }
        let response = IPCResponse.status(DaemonStatus(version: "test", modelLoaded: true, uptimeSeconds: 1))
        let connection = Task {
            await ClientConnection(fd: server).serve { request in
                #expect(request == .status)
                return response
            }
        }
        var payload = Data(repeating: 0x20, count: 128 * 1024)
        payload.append(try JSONEncoder().encode(IPCRequest.status))
        payload.append(0x0A)
        let decoded = try await socketTestRoundTrip(fd: client, request: payload)
        #expect(decoded == response)
        #expect(await connection.value == false)
    }

    @Test("oversized IPC request is rejected")
    func oversizedRequestYieldsError() async throws {
        let (serverFd, clientFd) = try makePair()
        defer { close(clientFd) }

        let connTask = Task<Void, Error> {
            let conn = ClientConnection(fd: serverFd)
            await conn.serve { _ in
                Issue.record("handler should not be called for oversized request")
                return IPCResponse.status(DaemonStatus(version: "0", modelLoaded: false, uptimeSeconds: 0))
            }
        }

        let payload = Data(repeating: UInt8(ascii: "x"), count: ClientConnection.maxRequestBytes + 1)
        let decoded = try await socketTestRoundTrip(fd: clientFd, request: payload)
        if case .error(let err) = decoded {
            #expect(err.code == "request_too_large")
        } else {
            Issue.record("expected .error response, got: \(decoded)")
        }

        try await connTask.value
    }
}
