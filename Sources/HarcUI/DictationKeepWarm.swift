import Foundation

/// Keeps the STT daemon's speech model resident so the first dictation after
/// a break isn't slowed by a cold load. The daemon idle-stops 30 minutes
/// after its last work request; an explicit keep-alive renews that clock.
/// Ordinary status polling deliberately does not retain the models.
///
/// Deliberately never launches the daemon — it only pings when the daemon is
/// already up (`isDaemonRunning`). If the daemon isn't running there's
/// nothing to keep warm, and dictation's own `ensureRunning()` handles the
/// launch on first use.
///
/// An optional `activeWindow` bounds how long after the last dictation
/// (`noteActivity()`) pings continue — SuperWhisper's "model active duration"
/// analog. nil = ping for as long as the loop is enabled.
@MainActor
public final class DictationKeepWarmController {
    /// Well under the daemon's 30-minute idle timeout.
    nonisolated public static let defaultInterval: TimeInterval = 10 * 60

    private let interval: TimeInterval
    private let isDaemonRunning: () async -> Bool
    private let ping: () async -> Void
    private let release: () async -> Void
    private let now: () -> Date
    private var task: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    /// Seconds after `lastActivity` to keep pinging; nil = unbounded.
    private var activeWindow: TimeInterval?
    private var lastActivity: Date
    /// Total pings sent — exposed for tests.
    public private(set) var pingCount = 0
    private var releasedForInactivity = false

    public init(
        interval: TimeInterval = DictationKeepWarmController.defaultInterval,
        activeWindow: TimeInterval? = nil,
        isDaemonRunning: @escaping () async -> Bool,
        ping: @escaping () async -> Void,
        release: @escaping () async -> Void = {},
        now: @escaping () -> Date = { Date() }
    ) {
        self.interval = interval
        self.activeWindow = activeWindow
        self.isDaemonRunning = isDaemonRunning
        self.ping = ping
        self.release = release
        self.now = now
        self.lastActivity = now()
    }

    public var isRunning: Bool { task != nil }

    /// Start or stop the ping loop to match the preference.
    public func setEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
            releaseIfNeeded()
        }
    }

    /// Update how long after the last dictation pings continue.
    public func setActiveWindow(_ window: TimeInterval?) {
        activeWindow = window
        if isRunning, !withinActiveWindow { releaseIfNeeded() }
    }

    /// Record a dictation — re-opens the active window.
    public func noteActivity() {
        releaseTask?.cancel()
        releaseTask = nil
        lastActivity = now()
        releasedForInactivity = false
        if isRunning {
            task?.cancel()
            task = nil
            start()
        }
    }

    /// True when the active window (if any) still covers this moment.
    public var withinActiveWindow: Bool {
        guard let activeWindow else { return true }
        return now().timeIntervalSince(lastActivity) <= activeWindow
    }

    private func start() {
        guard task == nil else { return }
        releaseTask?.cancel()
        releaseTask = nil
        lastActivity = now()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Past the active window: release retained Apple models once.
                // The loop stays alive so noteActivity() can resume warming.
                guard self.withinActiveWindow else {
                    self.releaseIfNeeded()
                    try? await Task.sleep(for: .seconds(self.interval))
                    continue
                }
                // Only ping a daemon that's already up — never launch one.
                if await self.isDaemonRunning() {
                    await self.ping()
                    guard !Task.isCancelled else { return }
                    self.pingCount += 1
                    self.releasedForInactivity = false
                }
                try? await Task.sleep(for: .seconds(self.interval))
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    private func releaseIfNeeded() {
        guard !releasedForInactivity else { return }
        releasedForInactivity = true
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.release()
        }
    }
}
