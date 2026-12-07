#if os(macOS)
import Darwin
import Foundation

struct HarcHangReport: Codable, Sendable {
    var schemaVersion = 1
    let id: UUID
    let detectedAt: Date
    let observedStallSeconds: TimeInterval
    let lastResponsiveContext: HarcHangContext
    let contextAgeSeconds: TimeInterval?
    var appVersion = String((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown").prefix(100))
    var appBuild = String((Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown").prefix(100))
    var sourceRevision = String((Bundle.main.object(forInfoDictionaryKey: "HarcBuildSHA") as? String ?? "unknown").prefix(100))
    var osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    var physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
    var residentMemoryBytes = ModelRuntimeLog.residentMemoryBytes()
    var thermalState = ProcessInfo.processInfo.thermalState.rawValue
    var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    var samplerStatus = "pending"
    var recoveredAfterSeconds: TimeInterval?
    var endReason: String?
}

/// A private, bounded diagnostic directory, entirely separate from recordings,
/// Library data, recovery journals and Client sync/export surfaces.
final class HarcHangReportStore: @unchecked Sendable {
    let directory: URL
    static let maximumReports = 10
    static let maximumSampleBytes = 2 * 1_024 * 1_024
    static let maximumTotalBytes = 20 * 1_024 * 1_024
    typealias Sampler = @Sendable (URL, HarcHangCancellation) throws -> String
    private let sampler: Sampler

    init(directory: URL, sampler: @escaping Sampler = HarcHangReportStore.sampleSelf) {
        self.directory = directory
        self.sampler = sampler
    }

    func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var info = stat()
        guard lstat(directory.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard chmod(directory.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
    }

    func capture(_ initial: HarcHangReport, cancellation: HarcHangCancellation) throws {
        try prepareDirectory()
        try prune(reservingReport: true)
        guard !cancellation.isCancelled else { return }
        var report = initial
        try write(report)
        do {
            report.samplerStatus = try sampler(sampleURL(report.id), cancellation)
        } catch {
            // The JSON remains useful when macOS policy denies sampling. Do
            // not prompt, elevate, weaken hardened runtime, or retry in a loop.
            report.samplerStatus = "launch-failed"
        }
        if try capSample(report.id) { report.samplerStatus = "size-limit" }
        try write(report)
        try prune()
    }

    func end(id: UUID, duration: TimeInterval?, reason: String) throws {
        let url = jsonURL(id)
        guard isOwnedRegularFile(url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 65_536), data.count < 65_536 else { return }
        var report = try decoder.decode(HarcHangReport.self, from: data)
        guard report.id == id, report.schemaVersion == 1 else { return }
        report.recoveredAfterSeconds = duration
        report.endReason = reason
        try write(report)
    }

    /// Delete only recognized regular diagnostic files. Unrelated files and
    /// symbolic links are never traversed or used as cleanup targets.
    func prune(reservingReport: Bool = false) throws {
        try prepareDirectory()
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )
        var groups: [UUID: [(URL, stat)]] = [:]
        for file in files {
            let name = file.lastPathComponent
            let suffix = name.hasSuffix(".sample.txt") ? ".sample.txt" : ".json"
            guard name.hasPrefix("hang-"), name.hasSuffix(suffix),
                  let id = UUID(uuidString: String(name.dropFirst(5).dropLast(suffix.count))) else { continue }
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1 else { continue }
            groups[id, default: []].append((file, info))
        }
        func modified(_ files: [(URL, stat)]) -> Double {
            files.map { Double($0.1.st_mtimespec.tv_sec) + Double($0.1.st_mtimespec.tv_nsec) / 1e9 }.max() ?? 0
        }
        let sorted = groups.values.sorted { modified($0) > modified($1) }
        var bytes: Int64 = 0
        let countLimit = Self.maximumReports - (reservingReport ? 1 : 0)
        let byteLimit = Self.maximumTotalBytes - (reservingReport ? Self.maximumSampleBytes + 65_536 : 0)
        for (index, group) in sorted.enumerated() {
            let size = group.reduce(Int64(0)) { $0 + $1.1.st_size }
            if index >= countLimit || bytes + size > byteLimit {
                for (url, _) in group { try FileManager.default.removeItem(at: url) }
            } else {
                bytes += size
            }
        }
    }

    private func write(_ report: HarcHangReport) throws {
        let url = jsonURL(report.id)
        var info = stat()
        let exists = lstat(url.path, &info)
        if (exists == 0 && !isOwnedRegularFile(url)) || (exists != 0 && errno != ENOENT) {
            throw CocoaError(.fileWriteNoPermission)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func capSample(_ id: UUID) throws -> Bool {
        let url = sampleURL(id)
        guard isOwnedRegularFile(url) else { return false }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        if try handle.seekToEnd() > Self.maximumSampleBytes {
            try handle.truncate(atOffset: UInt64(Self.maximumSampleBytes))
            return true
        }
        return false
    }

    private func jsonURL(_ id: UUID) -> URL { directory.appending(path: "hang-\(id.uuidString).json") }
    private func sampleURL(_ id: UUID) -> URL { directory.appending(path: "hang-\(id.uuidString).sample.txt") }

    private func isOwnedRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == getuid() && info.st_nlink == 1
    }

    /// The only sampled PID is this Harc process. The sampler is an Apple
    /// executable, with no shell, administrator request or debugger entitlement.
    /// A dedicated reports queue owns launch, bounded waiting and child cleanup.
    static func sampleSelf(to url: URL, cancellation: HarcHangCancellation) throws -> String {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), "3", "10", "-file", "/dev/stdout"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard !cancellation.isCancelled else { return "cancelled" }
        try process.run()
        let deadline = HarcHangMonitor.uptime() + 8
        var stoppedFor: String?
        while process.isRunning {
            var info = stat()
            let oversized = fstat(fd, &info) == 0 && info.st_size > Self.maximumSampleBytes
            if cancellation.isCancelled || HarcHangMonitor.uptime() >= deadline || oversized {
                stoppedFor = cancellation.isCancelled ? "cancelled" : (oversized ? "size-limit" : "timed-out")
                process.terminate()
                let grace = HarcHangMonitor.uptime() + 0.5
                while process.isRunning, HarcHangMonitor.uptime() < grace { Thread.sleep(forTimeInterval: 0.025) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // No waitUntilExit: even an uninterruptible child cannot block the
        // watchdog or recording lifecycle. Foundation reaps its owned process.
        return stoppedFor ?? (process.terminationStatus == 0 ? "captured" : "unavailable-exit-\(process.terminationStatus)")
    }
}
#endif
