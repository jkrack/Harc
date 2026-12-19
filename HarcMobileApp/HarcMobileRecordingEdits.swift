import CryptoKit
import Foundation
import HarcCore
import HarcClientStore
import HarcDomain
import Observation

@MainActor
protocol HarcMobileRecordingEditSyncing: AnyObject {
    var recordings: [LibraryRecordingSummary] { get }
    var conflicts: [VisibleLibraryConflict] { get }
    func recordingEditBinding() throws -> String
    func pendingMetadataOperationIDs() throws -> Set<OperationID>
    func hasPendingEdit(summary: LibraryRecordingSummary, kind: OfflineMetadataMutationKind) throws -> Bool
    func recordingDetail(canonicalID: CanonicalRecordingID) async throws -> LibraryRecordingDetail
    func submitMetadataMutationWithOperationID(summary: LibraryRecordingSummary,
        mutation: HarcMobileMetadataMutation, expectedBinding: String?,
        onQueued: (@MainActor (OperationID) async throws -> Void)?) async throws -> HarcMobileLibraryCoordinator.MetadataSubmission
    func mutationKind(for conflict: VisibleLibraryConflict) throws -> OfflineMetadataMutationKind?
    func acceptHostValue(for conflict: VisibleLibraryConflict) throws
}

extension HarcMobileLibraryCoordinator: HarcMobileRecordingEditSyncing {}

/// Phone-owned text survives navigation, offline operation and process restart.
/// Host revision and authority bindings are retained separately from local saving.
struct HarcMobileRecordingEdit: Codable, Equatable, Sendable {
    let reference: HarcMobileRecordingReference
    var notes = HarcMobileRecordingTextDraft()
    var pinned: Bool?
    var pinPending = false
    var pinOperation: OperationID?
    var pinSubmittedValue: Bool?
    var binding: String?

    var needsSync: Bool { notes.isDirty || notes.hasQueuedSubmission || pinPending }
}

actor HarcMobileRecordingEditFiles {
    let root: URL
    static let maximumNoteBytes = 256 * 1_024
    private static let maximumFileBytes = 2 * 1_024 * 1_024

    init(root: URL) { self.root = root }

    private func url(for reference: HarcMobileRecordingReference) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(reference))
        return root.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".json")
    }

    func loadAll() throws -> [HarcMobileRecordingEdit] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        try validateDirectory()
        let files = try FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            .filter { $0.pathExtension == "json" }
        var bytes = 0
        return try files.map { file in
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let length = info.fileSize ?? 0
            bytes += length
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  length <= Self.maximumFileBytes, bytes <= 32 * 1_024 * 1_024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // No mapped reads of completely protected files.
            let entry = try JSONDecoder().decode(HarcMobileRecordingEdit.self, from: Data(contentsOf: file))
            guard try url(for: entry.reference) == file,
                  entry.notes.text.utf8.count <= Self.maximumNoteBytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return entry
        }
    }

    private func validateDirectory() throws {
        // URL resource values can cache an earlier failed directory identity.
        // A retry must inspect the current filesystem, without following a link.
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func save(_ entry: HarcMobileRecordingEdit) throws {
        guard entry.notes.text.utf8.count <= Self.maximumNoteBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        if FileManager.default.fileExists(atPath: root.path) { try validateDirectory() }
        try DurableFileIO.createDirectory(at: root)
        try validateDirectory()
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path)
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var directory = root; try directory.setResourceValues(excluded)
        let file = try url(for: entry.reference)
        if FileManager.default.fileExists(atPath: file.path) {
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteUnknown) }
        }
        let data = try JSONEncoder().encode(entry)
        guard data.count <= Self.maximumFileBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        try DurableFileIO.synchronizeFileAndParent(at: file)
    }
}

@MainActor
@Observable
final class HarcMobileRecordingEdits {
    enum Status: Equatable {
        case saving, savedOnPhone, waitingForMac, synced, conflict, differentMac, saveFailed
        var label: String {
            switch self {
            case .saving: "Saving on iPhone…"
            case .savedOnPhone: "Saved on iPhone"
            case .waitingForMac: "Saved on iPhone · Waiting for Mac"
            case .synced: "Saved on iPhone · Synced with Mac"
            case .conflict: "Saved on iPhone · Review Mac changes"
            case .differentMac: "Saved on iPhone · Paired Mac changed"
            case .saveFailed: "Couldn’t save on iPhone. Keep this recording open and try again."
            }
        }
    }
    private(set) var entries: [HarcMobileRecordingReference: HarcMobileRecordingEdit] = [:]
    private(set) var statuses: [HarcMobileRecordingReference: Status] = [:]
    private(set) var restoreError = false
    private var saved: [HarcMobileRecordingReference: HarcMobileRecordingEdit] = [:]
    private var conflicts: [HarcMobileRecordingReference: LibraryRecordingDetail] = [:]
    private let files: HarcMobileRecordingEditFiles
    private var persistenceTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var syncRequested = false
    private var coordinator: (any HarcMobileRecordingEditSyncing)?
    private var foreground = false
    private(set) var isReady = false

    init(files: HarcMobileRecordingEditFiles) { self.files = files }

    func start(coordinator: any HarcMobileRecordingEditSyncing, foreground: Bool) async {
        self.coordinator = coordinator
        self.foreground = foreground
        guard foreground else { return }
        if !isReady {
            do {
                let loaded = try await files.loadAll()
                // Bootstrap and a foreground event may both await restoration.
                // Only the first completion can install its snapshot; later
                // completions must preserve any typing since the editor opened.
                if !isReady {
                    for entry in loaded {
                        entries[entry.reference] = entry; saved[entry.reference] = entry
                        statuses[entry.reference] = entry.needsSync ? .waitingForMac : (entry.binding == nil ? .savedOnPhone : .synced)
                    }
                    isReady = true; restoreError = false
                }
            } catch {
                if !isReady { restoreError = true }
                return
            }
        }
        persistPending()
        synchronize()
    }

    func setForeground(_ value: Bool) {
        foreground = value
        if !value { syncTask?.cancel() }
        else if let coordinator { Task { await start(coordinator: coordinator, foreground: true) } }
    }

    func macNotesForConflict(_ reference: HarcMobileRecordingReference) -> String? {
        conflicts[reference]?.notesMarkdown
    }

    func text(for reference: HarcMobileRecordingReference) -> String { entries[reference]?.notes.text ?? "" }
    func status(for reference: HarcMobileRecordingReference) -> Status { statuses[reference] ?? .savedOnPhone }
    func isPinned(_ reference: HarcMobileRecordingReference, hostValue: Bool = false) -> Bool {
        guard let entry = entries[reference], entry.pinPending else { return hostValue }
        return entry.pinned ?? hostValue
    }
    func hasUnpersistedText(_ reference: HarcMobileRecordingReference) -> Bool {
        entries[reference] != saved[reference]
    }

    func hasUnpersistedNoteText(_ reference: HarcMobileRecordingReference) -> Bool {
        (entries[reference]?.notes.text ?? "") != (saved[reference]?.notes.text ?? "")
    }

    func flushNotes() async {
        persistPending()
        await persistenceTask?.value
    }

    func editNotes(_ text: String, for reference: HarcMobileRecordingReference) {
        guard isReady, !restoreError else { return }
        guard text.utf8.count <= HarcMobileRecordingEditFiles.maximumNoteBytes else { return }
        var entry = entries[reference] ?? .init(reference: reference)
        entry.notes.text = text
        entries[reference] = entry; statuses[reference] = .saving
        persistPending(); synchronize()
    }

    enum AddActionResult { case added, overLimit, unavailable }

    /// Recheck the pairing at the tap, even if the action is still visible
    /// from a previous snapshot. Keep both versions of a conflict untouched.
    func addAction(_ action: RecordingNoteAction, for reference: HarcMobileRecordingReference,
                   expectedBinding: String) -> AddActionResult {
        guard action.canAdd, isReady, foreground, let coordinator,
              (try? coordinator.recordingEditBinding()) == expectedBinding,
              let entry = entries[reference], entry.binding == expectedBinding,
              status(for: reference) != .differentMac, status(for: reference) != .conflict,
              let edit = RecordingNotesMarkdown.addingTask(
                action.noteTask, done: action.done, to: entry.notes.text)
        else { return .unavailable }
        let updated = entry.notes.text + edit.replacement
        guard updated.utf8.count <= HarcMobileRecordingEditFiles.maximumNoteBytes else { return .overLimit }
        editNotes(updated, for: reference)
        return .added
    }

    @discardableResult
    func setPinned(_ value: Bool, for reference: HarcMobileRecordingReference) -> Bool {
        guard isReady, !restoreError else { return false }
        var entry = entries[reference] ?? .init(reference: reference)
        entry.pinned = value; entry.pinPending = true
        entries[reference] = entry; statuses[reference] = .saving
        persistPending(); synchronize()
        return true
    }

    func retrySaving() { persistPending(); synchronize() }

    /// Explicit conflict choice. Keeping the phone text authorizes a new edit
    /// against the displayed Mac revision, without losing subsequent typing.
    @discardableResult
    func resolveNotes(_ reference: HarcMobileRecordingReference, useMac: Bool) -> Bool {
        guard foreground, let host = conflicts[reference], var entry = entries[reference],
              let coordinator, statuses[reference] == .conflict else { return false }
        do {
            guard entry.binding == (try coordinator.recordingEditBinding()) else { return false }
            for conflict in coordinator.conflicts where conflict.canonicalRecordingID == host.summary.canonicalID {
                if try coordinator.mutationKind(for: conflict) == .setNotes {
                    try coordinator.acceptHostValue(for: conflict)
                }
            }
        } catch { return false }
        conflicts.removeValue(forKey: reference)
        let local = entry.notes.text
        entry.notes = .init(text: host.notesMarkdown ?? "")
        entry.notes.receive(text: host.notesMarkdown ?? "", summary: host.summary)
        if !useMac { entry.notes.text = local }
        entries[reference] = entry
        statuses[reference] = .saving
        persistPending(); synchronize()
        return true
    }

    @discardableResult
    func observe(_ detail: LibraryRecordingDetail, reference: HarcMobileRecordingReference,
                 expectedBinding binding: String) -> Bool {
        guard isReady, foreground, let coordinator else { return false }
        do {
            guard try coordinator.recordingEditBinding() == binding,
                  reference.resolve(local: [], host: [detail.summary]).host != nil else { return false }
            var entry = entries[reference] ?? .init(reference: reference)
            guard entry.binding == nil || entry.binding == binding else {
                statuses[reference] = .differentMac; return false
            }
            entry.binding = binding
            entries[reference] = entry
            let hostText = detail.notesMarkdown ?? ""
            guard entry.notes.bindLocalDraft(to: detail.summary, hostText: hostText) else {
                conflicts[reference] = detail; statuses[reference] = .conflict; persistPending(); return true
            }
            if try coordinator.conflicts.contains(where: {
                guard $0.canonicalRecordingID == detail.summary.canonicalID else { return false }
                return try coordinator.mutationKind(for: $0) == .setNotes
            }) {
                conflicts[reference] = detail; statuses[reference] = .conflict; persistPending(); return true
            }
            let pending = try coordinator.pendingMetadataOperationIDs()
            entry.notes.receive(text: hostText, summary: detail.summary, pendingOperations: pending)
            entry.notes.reconcilePendingOperations(pending)
            if !entry.pinPending { entry.pinned = detail.summary.pinned }
            entries[reference] = entry
            persistPending()
            return true
        } catch { return false } // Protected cache access may be suspended.
    }

    private func persistPending() {
        guard isReady, persistenceTask == nil else { return }
        persistenceTask = Task { [weak self] in
            guard let self else { return }
            var didWrite = false
            defer {
                persistenceTask = nil
                if didWrite { synchronize() }
            }
            while let entry = entries.values.first(where: { saved[$0.reference] != $0 }) {
                do {
                    try await files.save(entry)
                    saved[entry.reference] = entry
                    didWrite = true
                    if entries[entry.reference] == entry, statuses[entry.reference] != .conflict, statuses[entry.reference] != .differentMac {
                        statuses[entry.reference] = entry.needsSync ? .waitingForMac : (entry.binding == nil ? .savedOnPhone : .synced)
                    }
                } catch {
                    statuses[entry.reference] = .saveFailed
                    return
                }
            }
        }
    }

    /// Called on Library refresh as well as editing. Only one signed mutation
    /// per field is outstanding; later typing is independently saved on iPhone.
    func synchronize() {
        guard isReady, foreground, let coordinator else { return }
        guard syncTask == nil else { syncRequested = true; return }
        syncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                syncTask = nil
                if syncRequested { syncRequested = false; synchronize() }
            }
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            for reference in Array(entries.keys) {
                guard foreground, !Task.isCancelled, let entry = entries[reference], entry.needsSync, saved[reference] == entry,
                      statuses[reference] != .differentMac,
                      let summary = reference.resolve(local: [], host: coordinator.recordings).host else { continue }
                do {
                    let binding = try coordinator.recordingEditBinding()
                    let detail = try await coordinator.recordingDetail(canonicalID: summary.canonicalID)
                    guard foreground, !Task.isCancelled else { return }
                    guard observe(detail, reference: reference, expectedBinding: binding) else { continue }
                    guard var current = entries[reference], statuses[reference] != .conflict,
                          statuses[reference] != .differentMac else { continue }
                    // A changed Mac value is never silently overwritten by autosave.
                    let hostText = detail.notesMarkdown ?? ""
                    if current.notes.isDirty, !current.notes.hasQueuedSubmission,
                       current.notes.baselineText != hostText {
                        conflicts[reference] = detail; statuses[reference] = .conflict; continue
                    }
                    if current.notes.isDirty, !current.notes.hasQueuedSubmission {
                        guard try !coordinator.hasPendingEdit(summary: summary, kind: .setNotes) else { continue }
                        let submitted = current.notes.text
                        let normalized = submitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : submitted
                        // Same field, unchanged value: other metadata edits may safely advance its baseline.
                        current.notes = .init(text: hostText)
                        current.notes.receive(text: hostText, summary: detail.summary)
                        current.notes.text = submitted
                        entries[reference] = current
                        let outcome = try await coordinator.submitMetadataMutationWithOperationID(
                            summary: detail.summary, mutation: .setNotesMarkdown(normalized.isEmpty ? nil : normalized),
                            expectedBinding: binding, onQueued: { [weak self] operation in
                                guard let self, var latest = entries[reference] else { return }
                                latest.notes.markQueued(submitted: submitted, expectedServerText: normalized, operationID: operation)
                                entries[reference] = latest
                                do { try await files.save(latest); saved[reference] = latest }
                                catch { statuses[reference] = .saveFailed; throw error }
                            })
                        if outcome.outcome == .conflict {
                            let fresh = try await coordinator.recordingDetail(canonicalID: summary.canonicalID)
                            guard try coordinator.recordingEditBinding() == binding else { continue }
                            conflicts[reference] = fresh; statuses[reference] = .conflict
                        }
                        // A successful save is confirmed by exact operation settlement and a fresh GET.
                        if outcome.outcome == .applied {
                            let fresh = try await coordinator.recordingDetail(canonicalID: summary.canonicalID)
                            guard observe(fresh, reference: reference, expectedBinding: binding) else { continue }
                        }
                    } else if current.pinPending, !current.notes.hasQueuedSubmission {
                        // Both fields use the recording revision. Wait for the
                        // notes operation to settle before signing a pin edit.
                        guard try !coordinator.hasPendingEdit(summary: summary, kind: .setPinned) else { continue }
                        if let op = current.pinOperation,
                           try coordinator.pendingMetadataOperationIDs().contains(op) { continue }
                        let value = current.pinned ?? detail.summary.pinned
                        if detail.summary.pinned == value {
                            // Acknowledgement can precede Library-cache refresh.
                            // Retain the phone override until the row can render
                            // the same confirmed value from its cached summary.
                            if summary.pinned == value {
                                current.pinPending = false; current.pinOperation = nil
                                current.pinSubmittedValue = nil; entries[reference] = current
                            }
                        } else if current.pinOperation != nil, current.pinSubmittedValue == value {
                            // This exact intent settled, then another Mac edit
                            // overtook it. Never renew the old intent over that edit.
                            current.pinned = detail.summary.pinned
                            current.pinPending = false; current.pinOperation = nil
                            current.pinSubmittedValue = nil; entries[reference] = current
                        } else {
                            let result = try await coordinator.submitMetadataMutationWithOperationID(
                                summary: detail.summary, mutation: .setPinned(value), expectedBinding: binding, onQueued: { [weak self] op in
                                    guard let self, var latest = entries[reference] else { return }
                                    latest.pinOperation = op; latest.pinSubmittedValue = value
                                    entries[reference] = latest
                                    do { try await files.save(latest); saved[reference] = latest }
                                    catch { statuses[reference] = .saveFailed; throw error }
                                })
                            if result.outcome == .applied, var latest = entries[reference], latest.pinned == value,
                               coordinator.recordings.first(where: { $0.canonicalID == summary.canonicalID })?.pinned == value {
                                latest.pinPending = false; latest.pinOperation = nil
                                latest.pinSubmittedValue = nil; entries[reference] = latest
                            } else if result.outcome == .conflict { statuses[reference] = .waitingForMac }
                        }
                    }
                    persistPending()
                    if let latest = entries[reference], !latest.needsSync { statuses[reference] = .synced }
                } catch {
                    if statuses[reference] != .saveFailed { statuses[reference] = .waitingForMac }
                }
            }
        }
    }
}
