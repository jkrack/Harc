import Foundation
import Combine

/// Observable state for the library's import banner. One import runs at a
/// time; additional picked/dropped files wait in `queuedCount`.
@MainActor
public final class MediaImportState: ObservableObject {
    public struct Job: Equatable {
        public var filename: String
        public var phaseText: String
        public var fraction: Double

        public init(filename: String, phaseText: String, fraction: Double) {
            self.filename = filename
            self.phaseText = phaseText
            self.fraction = fraction
        }
    }

    public struct Outcome: Identifiable, Equatable {
        public let id = UUID()
        public let filename: String
        public let detail: String
        public let retrySource: URL?
        public let imported: Bool
    }

    @Published public private(set) var outcomes: [Outcome] = []
    private var currentSource: URL?

    public func begin(source: URL, queued: Int) {
        begin(filename: source.lastPathComponent, queued: queued)
        currentSource = source
    }

    public func skip(source: URL, message: String, canRetry: Bool = true) {
        outcomes.append(Outcome(filename: source.lastPathComponent, detail: "Skipped · " + message,
                                retrySource: canRetry ? source : nil, imported: false))
    }

    public func dismissOutcomes() {
        outcomes.removeAll()
        dismissError()
        dismissCompleted()
    }

    public func clearOutcome(id: UUID) {
        outcomes.removeAll { $0.id == id }
    }

    @Published public private(set) var current: Job?
    @Published public private(set) var queuedCount: Int = 0
    /// Most recent failure, shown until dismissed or the next import starts.
    @Published public private(set) var lastError: String?
    /// Filename of the most recently completed import — drives a brief
    /// "Imported <file>" confirmation in the banner.
    @Published public private(set) var lastCompletedFilename: String?

    public init() {}

    public var isActive: Bool { current != nil || queuedCount > 0 }

    public func begin(filename: String, queued: Int) {
        currentSource = nil
        lastError = nil
        lastCompletedFilename = nil
        current = Job(filename: filename, phaseText: "Preparing", fraction: 0)
        queuedCount = queued
    }

    public func update(phaseText: String, fraction: Double) {
        guard var job = current else { return }
        job.phaseText = phaseText
        job.fraction = min(1, max(job.fraction, fraction))
        current = job
    }

    public func finish() {
        if let current {
            outcomes.append(Outcome(filename: current.filename, detail: "Imported", retrySource: nil, imported: true))
        }
        currentSource = nil
        lastCompletedFilename = current?.filename
        current = nil
    }

    public func fail(message: String, canRetry: Bool = true) {
        outcomes.append(Outcome(filename: current?.filename ?? "Import", detail: message,
                                retrySource: canRetry ? currentSource : nil, imported: false))
        currentSource = nil
        lastError = message
        current = nil
    }

    public func allDone() {
        queuedCount = 0
    }

    /// The user cancelled the batch — clear everything without an error or
    /// a completion banner.
    public func cancelAll() {
        if let current {
            outcomes.append(Outcome(filename: current.filename, detail: "Cancelled",
                                    retrySource: currentSource, imported: false))
        }
        currentSource = nil
        current = nil
        queuedCount = 0
        lastError = nil
        lastCompletedFilename = nil
    }

    public func dismissError() {
        lastError = nil
    }

    public func dismissCompleted() {
        lastCompletedFilename = nil
    }
}
