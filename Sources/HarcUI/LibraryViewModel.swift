import Foundation
import Combine
import HarcStore
import HarcDomain

public enum LibraryFilter: Equatable, Sendable {
    case all
    case today
    case yesterday
    case thisWeek
    case pinned
    case day(Date)

    /// Whether a given recording matches this filter.
    public func matches(_ rec: Recording, now: Date = Date()) -> Bool {
        let cal = Calendar.current
        switch self {
        case .all:
            return true
        case .today:
            return cal.isDate(rec.startedAt, inSameDayAs: now)
        case .yesterday:
            guard let yesterday = cal.date(byAdding: .day, value: -1, to: now) else { return false }
            return cal.isDate(rec.startedAt, inSameDayAs: yesterday)
        case .thisWeek:
            return cal.isDate(rec.startedAt, equalTo: now, toGranularity: .weekOfYear)
        case .pinned:
            return rec.pinned
        case .day(let d):
            return cal.isDate(rec.startedAt, inSameDayAs: d)
        }
    }
}

/// Library-window view model. Debounces search queries and fetches results.
@MainActor
public final class LibraryViewModel: ObservableObject {
    @Published public private(set) var originDeviceLabels: [DeviceID: String] = [:]
    public var loadOriginDeviceLabels: (@MainActor () async throws -> [DeviceID: String])?

    /// Exact identity already loaded by the active runtime. Never infer local
    /// ownership from an audio path, a missing remote label, or the current role.
    public var localOriginDeviceID: DeviceID?

    public func originDeviceLabel(for deviceID: DeviceID) -> String {
        if deviceID == localOriginDeviceID { return "This Mac" }
        return knownOriginDeviceLabel(for: deviceID) ?? "Unknown device"
    }

    private func knownOriginDeviceLabel(for deviceID: DeviceID) -> String? {
        guard let label = originDeviceLabels[deviceID]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty else { return nil }
        return LibraryRecordingPresentation.deviceName(label)
    }

    public func originLabel(for recording: Recording) -> String {
        guard let deviceID = recording.originID?.deviceID else {
            return "Device not recorded"
        }
        if deviceID == localOriginDeviceID { return "Recorded on this Mac" }
        guard let label = knownOriginDeviceLabel(for: deviceID) else {
            return "Recording device unknown"
        }
        return "Recorded on \(label)"
    }

    func refreshOriginDeviceLabels() async {
        guard let load = loadOriginDeviceLabels else { return }
        if let labels = try? await load() { originDeviceLabels = labels }
    }
    @Published public private(set) var isSearching = false
    @Published public var searchText: String = "" {
        didSet {
            // Match the debounced stream's duplicate check. Cosmetic edits
            // must not cancel a search that won't be scheduled again.
            guard searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            // Start immediately, including during debounce, so old rows and
            // "No results" cannot be attributed to the new query.
            searchTask?.cancel()
            isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !isSearching {
                applyCurrent()
                hits = []
                searchError = nil
            }
        }
    }
    @Published public private(set) var recordings: [Recording] = []
    /// Virtual day sessions, newest first, with member counts/durations.
    /// Rendered as peer rows inside the sidebar's day buckets; observation
    /// mirrors `recordings`.
    @Published public private(set) var sessions: [SessionOverview] = []
    @Published public private(set) var totalBytes: Int64 = 0
    /// Populated only when `searchText` is non-empty. BM25-ranked.
    @Published public private(set) var hits: [TranscriptHit] = []
    @Published public private(set) var searchError: String?
    @Published public var filter: LibraryFilter = .all {
        didSet { if oldValue != filter { applyCurrent() } }
    }
    @Published public private(set) var calendarMonth: Date = {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month], from: Date())
        return cal.date(from: comps) ?? Date()
    }()
    @Published public private(set) var daysWithRecordings: Set<Date> = []
    /// Set once the user navigates months themselves, so the automatic jump
    /// to the newest recording's month never fights their choice.
    private var hasUserChosenMonth = false

    public let store: RecordingStore
    private let sizes: LibraryFileSizes
    private(set) var accountingTask: Task<Void, Never>?
    private var pendingInventory: AsyncStream<Inventory>.Continuation?
    // A file or volume can change independently of the database row. Carry
    // invalidation with every snapshot so coalescing never loses a refresh.
    private var fileSizeGeneration: UInt64 = 0
    private struct Inventory: Sendable {
        let revision: UInt64
        let fileSizeGeneration: UInt64
        let rows: [Recording]
    }

    private var observationTask: Task<Void, Never>?
    private var sessionObservationTask: Task<Void, Never>?
    private(set) var searchTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private var fullList: [Recording] = []

    func recording(id: Int64) -> Recording? {
        fullList.first { $0.id == id }
    }

    /// Only build day counts when the calendar popover is visible.
    var recordingCountsByDay: [Date: Int] {
        let calendar = Calendar.current
        return fullList.reduce(into: [:]) { counts, recording in
            counts[calendar.startOfDay(for: recording.startedAt), default: 0] += 1
        }
    }

    /// Open a known recording even if the first database observation has
    /// not arrived or the user is looking at a different day.
    func revealRecording(id: Int64) async throws -> Recording {
        if recording(id: id) == nil {
            let revision = observedListRevision
            let list = try await fetchAllRecordings()
            try Task.checkCancellation()
            if revision == observedListRevision {
                guard list.contains(where: { $0.id == id }) else { throw StoreError.notFound }
                fullList = list
                applyCurrent()
            }
        }
        guard let result = recording(id: id) else { throw StoreError.notFound }
        searchText = ""
        if !filter.matches(result) { filter = .all }
        return result
    }
    /// The day overview describes the Library inventory, independently of
    /// the sidebar's date scope and search results. Zero-length rows count.
    public func recordings(on day: Date, calendar: Calendar = .current) -> [Recording] {
        fullList.filter { calendar.isDate($0.startedAt, inSameDayAs: day) }
    }

    private var observedListRevision: UInt64 = 0
    private let fetchAllRecordings: @Sendable () async throws -> [Recording]

    /// Embedder used to blend chunk-level vector hits into search. Nil keeps
    /// search purely lexical — which is also the behaviour when the library has
    /// never been indexed, since hybridSearch falls back on its own.
    public var searchEmbedder: (any TextEmbedder)?

    public convenience init(store: RecordingStore) {
        self.init(store: store, fetchAllRecordings: { try await store.fetchAll() })
    }

    init(store: RecordingStore,
         fileSize: @escaping @Sendable (String) -> Int64? = LibraryFileSizes.read,
         fetchAllRecordings: @escaping @Sendable () async throws -> [Recording]) {
        self.sizes = LibraryFileSizes(read: fileSize)
        self.store = store
        self.fetchAllRecordings = fetchAllRecordings
    }

    public func start() {
        guard observationTask == nil else { return }
        fileSizeGeneration &+= 1
        Task { [weak self] in
            await self?.refreshOriginDeviceLabels()
        }
        $searchText
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .removeDuplicates()
            .drop(while: { $0.isEmpty }) // The initial inventory arrives through observation.
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] value in
                self?.performSearch(value)
            }
            .store(in: &cancellables)

        observationTask = Task { [weak self, store] in
            for await list in store.observeAll(pinnedFirst: true) {
                guard !Task.isCancelled, let self else { return }
                self.publishObservedRecordings(list)
            }
        }

        sessionObservationTask = Task { [weak self, store] in
            for await list in store.observeSessionOverviews() {
                guard !Task.isCancelled, let self else { return }
                self.sessions = list
            }
        }

        // harc-mcp writes from its own process; GRDB's observation is blind
        // to those commits, so the agent bridge posts a distributed
        // notification after each write and we refetch here.
        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name(RecordingStore.externalChangeNotification))
            .sink { [weak self] _ in
                self?.refreshAfterExternalChange()
            }
            .store(in: &cancellables)

        Task { [weak self] in await self?.refreshDaysWithRecordings() }
    }

    /// Applies one complete snapshot emitted by the store observation.
    func publishObservedRecordings(_ list: [Recording], totalBytes: Int64? = nil) {
        observedListRevision &+= 1
        self.fullList = list
        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.recordings = self.apply(filter: self.filter, to: list)
        }
        // Search rank/snippets remain a query snapshot, but selected detail
        // source rows must follow same-path processing/sync replacements.
        if !hits.isEmpty { hits = Self.reconcileSearchHits(hits, with: list) }
        if let totalBytes { self.totalBytes = totalBytes }
        else { scheduleAccounting(list) }
        self.alignCalendarToNewestRecordingIfNeeded(list)
    }

    static func reconcileSearchHits(_ hits: [TranscriptHit], with recordings: [Recording]) -> [TranscriptHit] {
        guard !hits.isEmpty else { return [] }
        let byPath = Dictionary(recordings.map { ($0.wavPath, $0) }, uniquingKeysWith: { _, latest in latest })
        return hits.map { hit in
            var updated = hit
            updated.recording = byPath[hit.recording.wavPath] ?? hit.recording
            return updated
        }
    }

    /// Refetch everything the observations would have delivered had the
    /// write happened in-process.
    func refreshAfterExternalChange() {
        fileSizeGeneration &+= 1
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A search updates hits only. Keep accounting scoped to the
            // entire inventory even when a query is active.
            scheduleAccounting(fullList)
        }
        performSearch(searchText)
        Task { [weak self, store] in
            guard let self else { return }
            if let overviews = try? await store.sessionOverviews() {
                await MainActor.run { self.sessions = overviews }
            }
        }
    }

    public func stop() {
        observedListRevision &+= 1
        pendingInventory?.finish()
        pendingInventory = nil
        accountingTask?.cancel()
        accountingTask = nil
        observationTask?.cancel()
        observationTask = nil
        sessionObservationTask?.cancel()
        sessionObservationTask = nil
        searchTask?.cancel()
        cancellables.removeAll()
    }

    /// Open the calendar on the newest recording's month when the current
    /// month has none.
    ///
    /// The calendar starts on today, but a library whose most recent
    /// recording is weeks old then opens on a blank grid with no dots — the
    /// one view whose whole job is showing where the recordings are shows
    /// none of them. Only runs before the user navigates: once they pick a
    /// month, it's theirs.
    private func alignCalendarToNewestRecordingIfNeeded(_ list: [Recording]) {
        guard !hasUserChosenMonth, !list.isEmpty else { return }
        let cal = Calendar.current
        let newest = list
            .map { $0.startedAt }
            .max()
        guard let newest else { return }
        guard !cal.isDate(newest, equalTo: calendarMonth, toGranularity: .month) else { return }
        let comps = cal.dateComponents([.year, .month], from: newest)
        guard let month = cal.date(from: comps) else { return }
        calendarMonth = month
        Task { [weak self] in await self?.refreshDaysWithRecordings() }
    }

    /// Called when the date-scope popover is about to present. The grid now
    /// exists only while it is open, so "open on the month that has the
    /// recordings" has to happen at presentation time rather than at load.
    public func alignCalendarForPresentation() {
        alignCalendarToNewestRecordingIfNeeded(recordings.isEmpty ? fullList : recordings)
        Task { [weak self] in await self?.refreshDaysWithRecordings() }
    }

    public func advanceMonth(by delta: Int) {
        hasUserChosenMonth = true
        let cal = Calendar.current
        guard let next = cal.date(byAdding: .month, value: delta, to: calendarMonth) else { return }
        calendarMonth = next
        Task { [weak self] in await self?.refreshDaysWithRecordings() }
    }

    private func refreshDaysWithRecordings() async {
        do {
            let days = try await store.daysWithRecordings(inMonthContaining: calendarMonth)
            self.daysWithRecordings = days
        } catch {
            // Leave the previous set in place on error.
        }
    }

    private func performSearch(_ query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask = Task { [weak self, store] in
            guard let self else { return }
            defer {
                if !Task.isCancelled,
                   self.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                    self.isSearching = false
                }
            }
            do {
                if trimmed.isEmpty {
                    while !Task.isCancelled {
                        let revision = self.observedListRevision
                        let all = try await fetchAllRecordings()
                        // Store reads suspend. A newer
                        // observation must not be replaced by this older snapshot.
                        try Task.checkCancellation()
                        guard self.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        guard revision == self.observedListRevision else { continue }
                        self.publishObservedRecordings(all)
                        self.hits = []
                        self.searchError = nil
                        break
                    }
                } else {
                    // Hybrid when an embedder is configured: keyword and vector
                    // hits fused by rank. Falls back to keyword-only inside
                    // hybridSearch when nothing is indexed, so an un-indexed
                    // library behaves exactly as it always has.
                    let embedder = await MainActor.run { self.searchEmbedder }
                    let searchRevision = self.observedListRevision
                    let results: [TranscriptHit]
                    if let embedder {
                        results = try await store.hybridSearch(query: trimmed, embedder: embedder)
                    } else {
                        results = try await store.search(query: trimmed)
                    }
                    try Task.checkCancellation()
                    await MainActor.run {
                        guard !Task.isCancelled,
                              self.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                        self.hits = searchRevision == self.observedListRevision
                            ? results : Self.reconcileSearchHits(results, with: self.fullList)
                        self.searchError = nil
                        // `recordings` stays populated with the unfiltered list so
                        // the detail pane can still look up full Recording data
                        // by wavPath. The main view branches on searchText.isEmpty
                        // to pick which list to render.
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled,
                          self.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                    self.hits = []
                    self.searchError = Self.searchErrorMessage(from: error)
                }
            }
        }
    }

    private static func searchErrorMessage(from error: Error) -> String {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return "Search index unavailable." }
        return "Search index unavailable: \(message)"
    }

    /// At most one metadata pass and one pending replacement. Never queue
    /// an unbounded set of snapshots behind a slow or unavailable volume.
    private func scheduleAccounting(_ list: [Recording]) {
        if pendingInventory == nil {
            let (stream, continuation) = AsyncStream<Inventory>.makeStream(bufferingPolicy: .bufferingNewest(1))
            pendingInventory = continuation
            accountingTask = Task(priority: .utility) { [weak self, sizes] in
                for await inventory in stream {
                    guard !Task.isCancelled, self != nil else { return }
                    let bytes = await sizes.total(inventory.rows, generation: inventory.fileSizeGeneration)
                    guard !Task.isCancelled, let self else { return }
                    guard self.observedListRevision == inventory.revision,
                          self.fileSizeGeneration == inventory.fileSizeGeneration else { continue }
                    self.totalBytes = bytes
                }
            }
        }
        pendingInventory?.yield(Inventory(revision: observedListRevision,
            fileSizeGeneration: fileSizeGeneration, rows: list))
    }

    private func applyCurrent() {
        recordings = apply(filter: filter, to: fullList)
    }

    private func apply(filter: LibraryFilter, to list: [Recording]) -> [Recording] {
        list.filter { filter.matches($0) }
    }

    // MARK: Actions (pass-through to store)

    public func rename(id: Int64, title: String?) async throws {
        try await store.rename(id: id, title: title)
    }

    public func togglePin(id: Int64, currentlyPinned: Bool) async throws {
        try await store.setPinned(id: id, pinned: !currentlyPinned)
    }

    public func delete(id: Int64) async throws {
        try await store.softDelete(id: id)
    }

    public func delete(recording: Recording) async throws {
        try await RecordingDeletionService(store: store).delete(recording: recording)
    }

    // MARK: Sessions (pass-through to store)

    @discardableResult
    public func createSession(recordingIDs: [Int64], title: String?) async throws -> Int64 {
        try await store.createSession(recordingIDs: recordingIDs, title: title)
    }

    public func deleteSession(id: Int64) async throws {
        try await store.deleteSession(id: id)
    }

    public func renameSession(id: Int64, title: String?) async throws {
        try await store.updateSessionTitle(id: id, title: title)
    }

    /// Sessions passing the active date filter. Sessions carry a day key,
    /// not a timestamp — the filter is evaluated against that local day.
    public var filteredSessions: [SessionOverview] {
        sessions.filter { overview in
            guard let day = Self.dayDate(fromKey: overview.session.day) else { return false }
            switch filter {
            case .pinned:
                return false  // sessions have no pin
            case .all, .today, .yesterday, .thisWeek, .day:
                // Reuse the recording matcher by probing with noon of the
                // session's day (noon dodges DST-edge midnight ambiguity).
                let probe = day.addingTimeInterval(12 * 3600)
                let stand = Recording(wavPath: "", startedAt: probe)
                return filter.matches(stand)
            }
        }
    }

    /// Parse a `"YYYY-MM-DD"` session day key to local midnight.
    static func dayDate(fromKey key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var comps = DateComponents()
        comps.year = parts[0]
        comps.month = parts[1]
        comps.day = parts[2]
        return Calendar.current.date(from: comps)
    }
}

/// Cache only between explicit refreshes. Retry unavailable sizes and prune
/// deleted or replaced rows on each observed snapshot.
private actor LibraryFileSizes {
    private struct Entry {
        let id: CanonicalRecordingID
        let revision: EntityRevision
        let updated: Date
        let bytes: Int64
    }
    private var cache: [String: Entry] = [:]
    private var cachedGeneration: UInt64?
    private let readSize: @Sendable (String) -> Int64?

    init(read: @escaping @Sendable (String) -> Int64?) { readSize = read }

    static func read(_ path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    }

    func total(_ rows: [Recording], generation: UInt64) -> Int64 {
        if cachedGeneration != generation {
            cache.removeAll()
            cachedGeneration = generation
        }
        var next: [String: Entry] = [:]
        var bytes: Int64 = 0
        for row in rows {
            guard !Task.isCancelled else { return 0 }
            let path = row.wavPath
            if let entry = cache[path], entry.id == row.canonicalID,
               entry.revision == row.revision, entry.updated == row.updatedAt {
                next[path] = entry
                bytes += entry.bytes
            } else if let size = autoreleasepool(invoking: { readSize(path) }) {
                next[path] = Entry(id: row.canonicalID, revision: row.revision, updated: row.updatedAt, bytes: size)
                bytes += size
            }
        }
        cache = next
        return bytes
    }
}

/// A recording's title is independent of its transcript editor. Keep edits
/// until their own write succeeds, including after a selection change.
@MainActor
final class RecordingTitleEdits: ObservableObject {
    private struct Draft {
        let version = UUID()
        let text: String
        var failure: String?
    }

    @Published private var drafts: [Int64: Draft] = [:]
    private var writes: [Int64: (version: UUID, task: Task<Void, Never>)] = [:]

    func title(for recording: Recording) -> String {
        recording.id.flatMap { drafts[$0]?.text } ?? recording.title ?? ""
    }

    func edit(_ text: String, for recording: Recording) {
        guard let id = recording.id else { return }
        drafts[id] = Draft(text: text)
    }

    func failure(for id: Int64) -> String? { drafts[id]?.failure }

    @discardableResult
    func commit(id: Int64, save: @escaping @MainActor (Int64, String?) async throws -> Void,
                onFailure: @escaping @MainActor () -> Void = {}) -> Task<Void, Never>? {
        guard let draft = drafts[id] else { return nil }
        let previous = writes[id]
        if previous?.version == draft.version { return previous?.task }
        let trimmed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        drafts[id]?.failure = nil
        let task = Task {
            await previous?.task.value
            defer {
                if writes[id]?.version == draft.version { writes[id] = nil }
            }
            do {
                try await save(id, trimmed.isEmpty ? nil : trimmed)
                if drafts[id]?.version == draft.version { drafts[id] = nil }
            } catch {
                guard drafts[id]?.version == draft.version else { return }
                drafts[id]?.failure = error.localizedDescription
                onFailure()
            }
        }
        writes[id] = (draft.version, task)
        return task
    }
}
