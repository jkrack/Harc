import Foundation
import Darwin
import HarcCore

/// Connect-per-request client to the harc-stt daemon. Opens a Unix socket,
/// sends one newline-delimited JSON request, reads one response, closes.
public struct HarcSTTClient: Sendable {
    public static let defaultSocketPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".harc/stt.sock").path
    }()

    private let socketPath: String?
    private let preconnectedFd: Int32?

    public init(socketPath: String = HarcSTTClient.defaultSocketPath) {
        self.socketPath = socketPath
        self.preconnectedFd = nil
    }

    /// Test-only init: skip connect, reuse an already-open fd (e.g. from socketpair).
    public init(connectedFd: Int32) {
        self.socketPath = nil
        self.preconnectedFd = connectedFd
    }

    /// One monotonic deadline covers connection, send, and receive. Socket
    /// work runs outside the cooperative executor and cancellation wakes I/O.
    public static let statusTimeout: Int = 5
    public static let transcribeTimeout: Int = 60
    public static let diarizeTimeout: Int = 300   // 5 min for full-WAV diarize on long meetings
    public static let shutdownTimeout: Int = 5
    /// Preparing an OS-managed model can take longer than a health check on a
    /// cold machine. This runs only in the opt-in background warm controller.
    public static let keepWarmTimeout: Int = 60
    /// Dictation clips are a few seconds; a warm daemon transcribes them in
    /// well under a second. Cap tighter than `transcribeTimeout` so a hung
    /// daemon can't leave the dictation flow spinning.
    public static let dictateTimeout: Int = 20

    public func status() async throws -> DaemonStatus {
        let response = try await roundTripWithTimeout(.status, seconds: Self.statusTimeout)
        return try decodeStatus(response)
    }

    /// Explicitly prepare and retain the speech model while renewing the
    /// daemon's idle lifetime. Ordinary `status()` is a non-refreshing health
    /// check. Only the opt-in dictation keep-warm controller calls this.
    public func keepAlive() async throws -> DaemonStatus {
        let response = try await roundTripWithTimeout(
            .keepAlive,
            seconds: Self.keepWarmTimeout
        )
        return try decodeStatus(response)
    }

    /// Release Apple Speech's process-retained models without extending the
    /// daemon's idle lifetime. This never launches the daemon.
    public func releaseSpeechModels() async throws -> DaemonStatus {
        let response = try await roundTripWithTimeout(
            .releaseSpeechModels,
            seconds: Self.statusTimeout
        )
        return try decodeStatus(response)
    }

    private func decodeStatus(_ response: IPCResponse) throws -> DaemonStatus {
        switch response {
        case .status(let s): return s
        case .error(let e): throw ClientError.transcribeFailed(code: e.code, message: e.message)
        default: throw ClientError.ipcDecodeFailed("unexpected response: \(response)")
        }
    }

    public func transcribe(audioPath: String, diarize: Bool = true, vad: Bool = true) async throws -> TranscribeResult {
        try await submit(TranscribeRequest(audioPath: audioPath, diarize: diarize, vad: vad))
    }

    public func transcribePreview(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
        try await transcribePreview(audioPath: audioPath, diarize: diarize, vad: vad, wantTimestamps: true)
    }

    public func transcribePreview(
        audioPath: String, diarize: Bool, vad: Bool, wantTimestamps: Bool
    ) async throws -> TranscribeResult {
        var request = TranscribeRequest(
            audioPath: audioPath, wantTimestamps: wantTimestamps, diarize: diarize, vad: vad
        )
        request.preview = true
        return try await submit(request)
    }

    private func submit(_ request: TranscribeRequest) async throws -> TranscribeResult {
        let response = try await roundTripWithTimeout(.transcribe(request), seconds: Self.transcribeTimeout)
        switch response {
        case .result(let r):
            try Self.validateEngine(r)
            return r
        case .error(let e): throw ClientError.transcribeFailed(code: e.code, message: e.message)
        default: throw ClientError.ipcDecodeFailed("unexpected response: \(response)")
        }
    }

    /// Low-latency single-shot transcription for dictation. Skips diarization
    /// and VAD (the daemon also auto-bypasses VAD for short clips) and drops
    /// word timestamps — we only want the text — with a tighter timeout.
    public func dictate(audioPath: String) async throws -> String {
        let request = IPCRequest.transcribe(TranscribeRequest(
            audioPath: audioPath,
            language: "en",
            wantTimestamps: false,
            diarize: false,
            vad: false
        ))
        let response = try await roundTripWithTimeout(request, seconds: Self.dictateTimeout)
        switch response {
        case .result(let r):
            try Self.validateEngine(r)
            return r.text
        case .error(let e): throw ClientError.transcribeFailed(code: e.code, message: e.message)
        default: throw ClientError.ipcDecodeFailed("unexpected response: \(response)")
        }
    }

    static func validateEngine(_ result: TranscribeResult) throws {
        guard result.sttModelID == HarcVersion.sttEngineVersion else {
            throw ClientError.transcribeFailed(
                code: "speech_engine_mismatch",
                message: "The speech helper returned a different or unverified engine. Restart Harc before retrying; audio is retained."
            )
        }
    }

    public func diarize(audioPath: String) async throws -> DiarizeResult {
        let request = IPCRequest.diarize(DiarizeRequest(audioPath: audioPath))
        let response = try await roundTripWithTimeout(request, seconds: Self.diarizeTimeout)
        switch response {
        case .diarization(let d): return d
        case .error(let e): throw ClientError.transcribeFailed(code: e.code, message: e.message)
        default: throw ClientError.ipcDecodeFailed("unexpected response: \(response)")
        }
    }

    public func shutdown() async throws {
        _ = try await roundTripWithTimeout(.shutdown, seconds: Self.shutdownTimeout)
    }

    /// Internal (not private) so the timeout behavior itself is testable
    /// with a silent socketpair peer and a short deadline.
    func roundTripWithTimeout(_ request: IPCRequest, seconds: Int) async throws -> IPCResponse {
        let outbound: IPCRequest
        switch request {
        case .transcribe(var payload):
            payload.cancelOnDisconnect = true
            outbound = .transcribe(payload)
        case .diarize(var payload):
            payload.cancelOnDisconnect = true
            outbound = .diarize(payload)
        default: outbound = request
        }
        return try await roundTrip(outbound, timeoutSeconds: seconds)
    }

    // Never spend the last control slots on model work. Suspended requests
    // consume no I/O thread and share the original request deadline.
    private static let control = Admission(capacity: 4)
    private static let inference = Admission(capacity: 4)

    actor Admission {
        private var available: Int
        private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []
        var waitingCount: Int { waiters.count }
        init(capacity: Int) { available = capacity }

        func perform<T: Sendable>(preview: Bool, deadline: ContinuousClock.Instant, seconds: Int,
                                  operation: @Sendable () async throws -> T) async throws -> T {
            try Task.checkCancellation()
            if preview && available < 3 {
                throw ClientError.daemonNotReachable("speech helper busy")
            }
            if available > 0 {
                available -= 1
            } else {
                guard waiters.count < 12 else { throw ClientError.daemonNotReachable("speech helper busy") }
                let id = UUID()
                let timer = Task {
                    try await Task.sleep(until: deadline)
                    reject(id, error: ClientError.timeout(seconds: seconds))
                }
                defer { timer.cancel() }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
                } onCancel: {
                    Task { await self.reject(id, error: CancellationError()) }
                }
            }
            defer {
                if waiters.isEmpty { available += 1 }
                else { waiters.removeFirst().1.resume() }
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ClientError.timeout(seconds: seconds) }
            return try await operation()
        }

        private func reject(_ id: UUID, error: Error) {
            guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
            waiters.remove(at: index).1.resume(throwing: error)
        }
    }

    private func roundTrip(_ request: IPCRequest, timeoutSeconds: Int) async throws -> IPCResponse {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        let admission: Admission
        switch request {
        case .transcribe, .diarize, .keepAlive: admission = Self.inference
        case .status, .shutdown, .releaseSpeechModels: admission = Self.control
        }
        return try await admission.perform(preview: request.isPreview, deadline: deadline, seconds: timeoutSeconds) {
            try await performRequest(request, timeoutSeconds: timeoutSeconds, deadline: deadline)
        }
    }

    private func performRequest(_ request: IPCRequest, timeoutSeconds: Int,
                                deadline: ContinuousClock.Instant) async throws -> IPCResponse {
        let lifetime = HarcSocketLifetime()
        // A preview owns its temporary slice until the daemon acknowledges
        // cancellation. EOF signals retirement without releasing the read end.
        return try await withTaskCancellationHandler {
            do {
                let response = try await HarcBlockingIO.run {
                    try roundTripBlocking(request, timeoutSeconds: timeoutSeconds, lifetime: lifetime, deadline: deadline)
                }
                try Task.checkCancellation()
                return response
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            lifetime.cancel(writeOnly: request.isPreview)
        }
    }

    func roundTripBlocking(_ request: IPCRequest, timeoutSeconds: Int,
                           lifetime: HarcSocketLifetime = HarcSocketLifetime(),
                           deadline suppliedDeadline: ContinuousClock.Instant? = nil) throws -> IPCResponse {
        let deadline = suppliedDeadline ?? (ContinuousClock.now + .seconds(timeoutSeconds))
        let fd = preconnectedFd ?? socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.daemonNotReachable("socket errno \(errno)") }
        defer {
            lifetime.retire()
            if preconnectedFd == nil { Darwin.close(fd) }
        }
        try lifetime.attach(fd)
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw ClientError.daemonNotReachable("socket configuration failed")
        }
        func waitFor(_ event: Int32) throws {
            while true {
                let remaining = ContinuousClock.now.duration(to: deadline).components
                let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
                guard ms >= 0 else { throw ClientError.timeout(seconds: timeoutSeconds) }
                var item = pollfd(fd: fd, events: Int16(event), revents: 0)
                let n = poll(&item, 1, Int32(clamping: ms + 1))
                if n > 0 { return }
                if n == 0 { throw ClientError.timeout(seconds: timeoutSeconds) }
                if errno != EINTR { throw ClientError.daemonNotReachable("poll errno \(errno)") }
            }
        }
        if preconnectedFd == nil {
            try connectToDaemon(fd: fd, wait: { try waitFor(POLLOUT) })
        }

        var data: Data
        do {
            data = try JSONEncoder().encode(request)
        } catch {
            throw ClientError.ipcEncodeFailed(error.localizedDescription)
        }
        data.append(0x0A)
        try data.withUnsafeBytes { (rawBuf: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < data.count {
                try lifetime.checkCancellation()
                try waitFor(POLLOUT)
                let n = send(fd, rawBuf.baseAddress!.advanced(by: offset), data.count - offset, MSG_DONTWAIT)
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                } else {
                    throw ClientError.daemonNotReachable("write errno \(errno)")
                }
            }
        }
        // Signal EOF on our write side so the daemon knows the request is complete.
        // Only applies when we own the fd; for preconnected test fds the peer drives it.
        if preconnectedFd == nil && !request.monitorsDisconnect { Darwin.shutdown(fd, SHUT_WR) }

        // A deadline alone cannot bound a peer continuously streaming bytes
        // without a delimiter. Allow room for long-form turns and embeddings.
        let responseLimit: Int
        switch request {
        case .transcribe, .diarize: responseLimit = 64 * 1024 * 1024
        default: responseLimit = 1024 * 1024
        }
        var buf = Data()
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { scratch.deallocate() }
        while true {
            try waitFor(POLLIN)
            let n = recv(fd, scratch, 64 * 1024, MSG_DONTWAIT)
            if n > 0 {
                let newline = memchr(scratch, 0x0A, n)
                let count = newline.map { UnsafeMutableRawPointer(scratch).distance(to: $0) } ?? n
                guard count <= responseLimit - buf.count else {
                    throw ClientError.ipcDecodeFailed("Response exceeds byte limit")
                }
                buf.append(scratch, count: count)
                if newline != nil { break }
            } else if n == 0 {
                break
            } else if errno != EINTR && errno != EAGAIN {
                throw ClientError.daemonNotReachable("read errno \(errno)")
            }
        }

        do {
            return try JSONDecoder().decode(IPCResponse.self, from: buf)
        } catch {
            throw ClientError.ipcDecodeFailed(error.localizedDescription)
        }
    }

    private func connectToDaemon(fd: Int32, wait: () throws -> Void) throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard let socketPath, socketPath.utf8.count < MemoryLayout.size(ofValue: addr.sun_path),
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw ClientError.daemonNotReachable("invalid socket configuration")
        }
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            socketPath.withCString { cpath in
                memcpy(ptr, cpath, min(strlen(cpath) + 1, MemoryLayout.size(ofValue: ptr.pointee)))
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let status = withUnsafePointer(to: &addr) { ap in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                connect(fd, sp, addrLen)
            }
        }
        if status != 0 {
            guard errno == EINPROGRESS else {
                throw ClientError.daemonNotReachable("connect errno \(errno)")
            }
            try wait()
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                throw ClientError.daemonNotReachable("connect errno \(error)")
            }
        }
    }
}
