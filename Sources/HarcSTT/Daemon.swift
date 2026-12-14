import Foundation
import Darwin
import HarcCore

/// Top-level daemon actor. Owns socket server, transcriber, diarizer, and
/// idle/shutdown state. Call `run()` from `@main`; it returns when the
/// daemon has shut down.
public actor Daemon {
    public static let defaultSocketPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".harc/stt.sock").path
    }()

    public static let defaultIdleTimeout: TimeInterval = 30 * 60

    private let socketPath: String
    private let idleTimeout: TimeInterval
    private let preloadModels: Bool
    private let transcriber: Transcriber
    private let diarizer: Diarizer
    private let startedAt: Date
    private var lastActivity: Date
    private var shutdownRequested = false
    private var connections: [UUID: Task<Void, Never>] = [:]
    private static let maximumConnections = 12
    private var awaitingFrame: [UUID] = []
    private var inferenceCount = 0
    private var preview: Task<IPCResponse, Never>?
    var connectionCountForTesting: Int { connections.count }

    public init(
        socketPath: String = Daemon.defaultSocketPath,
        idleTimeout: TimeInterval = Daemon.defaultIdleTimeout,
        asrEngine: Transcriber.ASREngine = .apple,
        preloadModels: Bool = true
    ) {
        self.socketPath = socketPath
        self.idleTimeout = idleTimeout
        self.preloadModels = preloadModels
        self.transcriber = Transcriber(engine: asrEngine)
        self.diarizer = Diarizer()
        self.startedAt = Date()
        self.lastActivity = Date()
    }

    public func run() async throws {
        let server = try SocketServer(socketPath: socketPath)
        FileHandle.standardError.write(Data(
            "harc-stt: listening on \(socketPath)\n".utf8
        ))

        // Pre-load models in the background so first transcribe doesn't block.
        // Socket-only tests disable this explicitly so detached Core ML work
        // cannot escape the test lifetime and contaminate unrelated suites.
        var preload: [Task<Void, Never>] = []
        if preloadModels {
            preload.append(Task.detached { [transcriber] in
                do {
                    try await transcriber.loadModels()
                    FileHandle.standardError.write(Data("harc-stt: ASR model loaded\n".utf8))
                } catch {
                    FileHandle.standardError.write(Data(
                        "harc-stt: ASR model load failed: \(error.localizedDescription)\n".utf8
                    ))
                }
            })

            preload.append(Task.detached { [diarizer] in
                do {
                    try await diarizer.loadModels()
                    FileHandle.standardError.write(Data("harc-stt: diarizer model loaded\n".utf8))
                } catch {
                    // Diarizer is optional — log but don't fail the daemon.
                    FileHandle.standardError.write(Data(
                        "harc-stt: diarizer load failed (diarization will return empty): \(error.localizedDescription)\n".utf8
                    ))
                }
            })
        }

        let idleTask = Task.detached { [self] in
            await self.monitorIdle(server: server)
        }

        let handler = RequestHandler(
            transcriber: transcriber,
            diarizer: diarizer,
            version: HarcVersion.current,
            startedAt: startedAt
        )

        // Keep draining already-accepted descriptors even if run() is
        // cancelled. A cancelled AsyncStream iterator would abandon its buffer.
        let consumer = Task { await accept(server: server, handler: handler) }
        await withTaskCancellationHandler {
            await consumer.value
        } onCancel: {
            server.shutdown()
        }
        shutdownRequested = true
        idleTask.cancel()
        server.shutdown()
        let workers = Array(connections.values) + preload + [idleTask]
        for task in workers { task.cancel() }
        await transcriber.shutdown()
        for task in workers { await task.value }
    }

    private func accept(server: SocketServer, handler: RequestHandler) async {
        for await fd in server.clients {
            // An idle or partial frame must not monopolize the last control
            // slot. Retire the oldest reader, never a dispatched operation.
            if connections.count == Self.maximumConnections, let oldest = awaitingFrame.first,
               let reader = connections[oldest] {
                reader.cancel()
                await reader.value
            }
            guard !shutdownRequested, connections.count < Self.maximumConnections else { close(fd); continue }
            let id = UUID()
            awaitingFrame.append(id)
            connections[id] = Task {
                let stop = await ClientConnection(fd: fd).serve(onIdle: { [self] in
                    await self.markIdle(id)
                }) { [self] request in
                    await self.handle(request, connection: id, using: handler)
                }
                awaitingFrame.removeAll { $0 == id }
                connections[id] = nil
                if stop {
                    shutdownRequested = true
                    server.shutdown()
                }
            }
        }
    }

    private func recordActivity() {
        lastActivity = Date()
    }

    private func markIdle(_ id: UUID) {
        if !awaitingFrame.contains(id) { awaitingFrame.append(id) }
    }

    private func handle(_ request: IPCRequest, connection id: UUID, using handler: RequestHandler) async -> IPCResponse {
        awaitingFrame.removeAll { $0 == id }
        guard !Task.isCancelled, connections[id]?.isCancelled == false else {
            return .error(IPCError(code: "cancelled", message: "Connection retired."))
        }
        switch request {
        case .status, .releaseSpeechModels, .shutdown:
            return await handler.handle(request)
        case .transcribe, .diarize, .keepAlive:
            break
        }
        // Control requests never queue behind this admission limit. Reserve
        // capacity for committed work and retire speculative inference first.
        guard inferenceCount < 4, !request.isPreview || inferenceCount == 0 else {
            return .error(IPCError(code: "busy", message: "Speech helper is busy. Retry this request."))
        }
        recordActivity()
        inferenceCount += 1
        defer { inferenceCount -= 1 }
        if request.isPreview {
            let task = Task { await handler.handle(request) }
            preview = task
            defer { preview = nil }
            return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
        preview?.cancel()
        return await handler.handle(request)
    }

    /// Test hook: the last time the daemon saw model work or an explicit
    /// keep-alive request. Non-refreshing status checks do not change it.
    var lastActivityForTesting: Date { lastActivity }

    private func monitorIdle(server: SocketServer) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 60_000_000_000) // 60s
            guard !Task.isCancelled, inferenceCount == 0 else { continue }
            let idle = Date().timeIntervalSince(lastActivity)
            if idle >= idleTimeout {
                FileHandle.standardError.write(Data(
                    "harc-stt: idle timeout (\(Int(idle))s), shutting down\n".utf8
                ))
                shutdownRequested = true
                server.shutdown()
                break
            }
        }
    }
}
