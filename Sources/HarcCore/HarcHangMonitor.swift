#if os(macOS)
import Darwin
import CoreFoundation
import Foundation
import os

/// Only coarse state from the last responsive heartbeat. Never pass titles,
/// transcript text, file paths, device names, or credentials into diagnostics.
public struct HarcHangContext: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case unknown, standalone, host, client }
    public enum Capture: String, Codable, Sendable { case unknown, idle, preparing, recording, stopping }
    public var role: Role
    public var capture: Capture
    public var recordingElapsedSeconds: Int?
    public var dictationActive: Bool
    public var applicationActive: Bool

    public init(
        role: Role = .unknown, capture: Capture = .unknown,
        recordingElapsedSeconds: Int? = nil, dictationActive: Bool = false,
        applicationActive: Bool = false
    ) {
        self.role = role
        self.capture = capture
        self.recordingElapsedSeconds = recordingElapsedSeconds
        self.dictationActive = dictationActive
        self.applicationActive = applicationActive
    }
}

/// All state belongs to `queue`. Neither the timer nor sampling runs on the
/// main actor or Swift's cooperative executor. At most one main-run-loop ping is
/// outstanding, so a stalled UI cannot accumulate a backlog of heartbeat work.
public final class HarcHangMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.harc.hang-watchdog", qos: .utility)
    private let reportsQueue = DispatchQueue(label: "com.harc.hang-reports", qos: .utility)
    private let context: @MainActor @Sendable () -> HarcHangContext
    private let store: HarcHangReportStore
    private var timer: DispatchSourceTimer?
    private var detector = HarcHangDetector()
    private var generation = UUID()
    private var suspended = false
    private var lastContext = HarcHangContext()
    private var lastContextAt: TimeInterval?
    private var cancellation = HarcHangCancellation()
    private static let logger = Logger(subsystem: "com.harc.app", category: "HangDiagnostics")

    public static var defaultReportsDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Logs/Harc/Hangs", directoryHint: .isDirectory)
    }

    public init(
        reportsDirectory: URL = HarcHangMonitor.defaultReportsDirectory,
        context: @escaping @MainActor @Sendable () -> HarcHangContext
    ) {
        self.context = context
        self.store = HarcHangReportStore(directory: reportsDirectory)
    }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            generation = UUID()
            detector.reset()
            cancellation = HarcHangCancellation()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
            reportsQueue.async { [store] in
                do { try store.prune() }
                catch { Self.logger.error("Hang report maintenance failed: \(String(describing: error), privacy: .private)") }
            }
        }
    }

    /// Cancels only this monitor's sampler; never signals Harc or its daemon.
    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            reset(reason: "monitor-stopped")
            cancellation.cancel()
        }
    }

    public func setSuspended(_ suspended: Bool) {
        queue.async { [self] in
            self.suspended = suspended
            reset(reason: suspended ? "system-sleep" : "system-wake")
            cancellation.cancel()
            cancellation = HarcHangCancellation()
        }
    }

    /// Settings uses the same checked directory, without doing disk I/O on UI.
    public func prepareReportsDirectory(
        completion: @escaping @MainActor @Sendable (Result<URL, Error>) -> Void
    ) {
        reportsQueue.async { [store] in
            let result = Result { try store.prepareDirectory(); return store.directory }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func reset(reason: String) {
        generation = UUID()
        if let id = detector.reset() {
            reportsQueue.async { [store] in try? store.end(id: id, duration: nil, reason: reason) }
        }
        lastContext = HarcHangContext()
        lastContextAt = nil
    }

    private func tick() {
        guard !suspended else { return }
        let now = Self.uptime()
        switch detector.tick(at: now) {
        case .none: break
        case .ping(let token):
            let generation = generation
            // Common modes also run during menu tracking and modal UI. A
            // default-mode-only heartbeat can falsely label those as hangs.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self] in
                guard let self else { return }
                let context = MainActor.assumeIsolated { self.context() }
                let acknowledgedAt = Self.uptime()
                self.queue.async { [self] in
                    guard self.generation == generation, timer != nil else { return }
                    if let recovery = detector.acknowledge(token: token, at: acknowledgedAt) {
                        reportsQueue.async { [store] in
                            try? store.end(id: recovery.id, duration: recovery.duration, reason: "responsive")
                        }
                    }
                    lastContext = context
                    lastContextAt = acknowledgedAt
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        case .capture(let incident):
            let report = HarcHangReport(
                id: incident.id, detectedAt: Date(), observedStallSeconds: now - incident.startedAt,
                lastResponsiveContext: lastContext,
                contextAgeSeconds: lastContextAt.map { max(0, now - $0) }
            )
            let cancellation = cancellation
            reportsQueue.async { [store] in
                guard !cancellation.isCancelled else { return }
                do { try store.capture(report, cancellation: cancellation) }
                catch { Self.logger.error("Hang report capture failed: \(String(describing: error), privacy: .private)") }
            }
        case .interrupted(let id):
            if let id {
                reportsQueue.async { [store] in try? store.end(id: id, duration: nil, reason: "watchdog-scheduling-gap") }
            }
        }
    }

    // This clock excludes sleep and cannot jump with wall-clock corrections.
    static func uptime() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }
}

/// Pure timing policy, also exercised with a synthetic clock. One capture per
/// stall, >=60 seconds apart, at most six per rolling hour. Retain the rate
/// budget across sleep and enable/disable so those cannot trigger a storm.
struct HarcHangDetector {
    struct Incident { let id: UUID; let startedAt: TimeInterval }
    struct Recovery { let id: UUID; let duration: TimeInterval }
    enum Action {
        case none, ping(UUID), capture(Incident), interrupted(UUID?)
    }
    var threshold: TimeInterval = 2
    private var pending: (token: UUID, sentAt: TimeInterval)?
    private var evaluated = false
    private var incident: Incident?
    private var lastTick: TimeInterval?
    private var captures: [TimeInterval] = []

    @discardableResult
    mutating func reset() -> UUID? {
        defer { pending = nil; incident = nil; evaluated = false; lastTick = nil }
        return incident?.id
    }

    mutating func tick(at now: TimeInterval) -> Action {
        defer { lastTick = now }
        // A watchdog starved of CPU, a suspended process or system wake is
        // not evidence that the UI alone was blocked. Start a fresh probe.
        if let lastTick, now - lastTick > 2 {
            return .interrupted(reset())
        }
        guard let pending else {
            let token = UUID()
            self.pending = (token, now)
            evaluated = false
            return .ping(token)
        }
        guard !evaluated, now - pending.sentAt >= threshold else { return .none }
        evaluated = true
        captures.removeAll { now - $0 >= 3_600 }
        guard captures.count < 6, captures.last.map({ now - $0 >= 60 }) ?? true else { return .none }
        let incident = Incident(id: UUID(), startedAt: pending.sentAt)
        self.incident = incident
        captures.append(now)
        return .capture(incident)
    }

    mutating func acknowledge(token: UUID, at now: TimeInterval) -> Recovery? {
        guard let pending, pending.token == token else { return nil }
        defer { self.pending = nil; incident = nil; evaluated = false }
        return incident.map { Recovery(id: $0.id, duration: max(0, now - $0.startedAt)) }
    }
}

final class HarcHangCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
#endif
