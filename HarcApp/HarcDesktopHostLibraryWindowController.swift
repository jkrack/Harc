import AppKit
import HarcDomain
import HarcClientStore
import HarcUI
import Observation
import SwiftUI

@MainActor
final class HarcDesktopHostLibraryWindowController: NSWindowController {
    init(coordinator: HarcMobileLibraryCoordinator) {
        let root = HarcDesktopHostLibraryView(coordinator: coordinator)
        let window = NSWindow(
            contentViewController: NSHostingController(rootView: root)
        )
        window.title = "Harc — Host Library"
        window.styleMask = [
            .titled,
            .closable,
            .miniaturizable,
            .resizable,
        ]
        window.setContentSize(NSSize(width: 1_120, height: 720))
        window.minSize = NSSize(width: 820, height: 560)
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }
}

private struct HarcDesktopLibraryRowModel: Identifiable {
    let summary: LibraryRecordingSummary
    let snippets: [String]

    var id: CanonicalRecordingID { summary.canonicalID }
}

/// Window-local drafts, scoped to the active Library and Host authority.
/// A row change must not put one recording’s edit into another or lose typing.
@MainActor
@Observable
final class HostLibraryEdits {
    var title = HarcMobileRecordingTextDraft()
    var tags = HarcMobileRecordingTextDraft()
    var notes = HarcMobileRecordingTextDraft()
    var saving = false
    var message: String?
    var editing = false

    var dirty: Bool { title.hasUnsavedChanges || tags.hasUnsavedChanges || notes.hasUnsavedChanges }
    func receive(_ detail: LibraryRecordingDetail, pending: Set<OperationID>) {
        title.receive(text: detail.summary.title ?? "", summary: detail.summary, pendingOperations: pending)
        tags.receive(text: detail.summary.tags.joined(separator: ", "), summary: detail.summary, pendingOperations: pending)
        notes.receive(text: detail.notesMarkdown ?? "", summary: detail.summary, pendingOperations: pending)
        title.reconcilePendingOperations(pending)
        tags.reconcilePendingOperations(pending)
        notes.reconcilePendingOperations(pending)
    }
}

@MainActor
final class HostLibraryDrafts {
    private var binding: String?
    private var entries: [CanonicalRecordingID: HostLibraryEdits] = [:]

    func edits(for id: CanonicalRecordingID, binding: String) -> HostLibraryEdits {
        if self.binding != binding {
            entries.removeAll()
            self.binding = binding
        }
        if let edits = entries[id] { return edits }
        // Do not retain the full text of recordings that have no pending work.
        entries = entries.filter { _, edits in
            edits.dirty || edits.saving || edits.title.hasQueuedSubmission ||
                edits.tags.hasQueuedSubmission || edits.notes.hasQueuedSubmission
        }
        let edits = HostLibraryEdits()
        entries[id] = edits
        return edits
    }
}

private struct HarcDesktopHostLibraryView: View {
    @Bindable var coordinator: HarcMobileLibraryCoordinator
    @State private var selection: CanonicalRecordingID?
    @State private var searchText = ""
    @State private var cacheMessage: String?
    @State private var drafts = HostLibraryDrafts()

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                statusBanner
                if rows.isEmpty {
                    emptyView
                } else {
                    List(rows, selection: $selection) { row in
                        HarcDesktopHostLibraryRow(row: row)
                            .tag(row.id)
                    }
                    .listStyle(.sidebar)
                }
            }
            .navigationSplitViewColumnWidth(min: 280, ideal: 340)
        } detail: {
            if let summary = selectedSummary {
                HarcDesktopHostRecordingDetailView(
                    coordinator: coordinator,
                    summary: summary, drafts: drafts
                )
                .id(summary.canonicalID)
            } else {
                ContentUnavailableView(
                    "Host Library",
                    systemImage: "macmini",
                    description: Text(
                        "Select a Host recording. Your existing local recordings remain in On This Mac."
                    )
                )
            }
        }
        .searchable(
            text: $searchText,
            placement: .sidebar,
            prompt: "Titles, tags, and transcripts"
        )
        .task(id: searchText) {
            do {
                try await Task.sleep(for: .milliseconds(300))
                await coordinator.search(searchText)
            } catch {}
        }
        .onAppear {
            coordinator.refresh()
            selectFirstIfNeeded()
        }
        .onChange(of: rows.map(\.id)) { _, _ in
            selectFirstIfNeeded()
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Refresh Host Library", systemImage: "arrow.clockwise") {
                    coordinator.refresh()
                }
                .disabled(coordinator.isRefreshing)
                Menu("Library Cache", systemImage: "externaldrive") {
                    Button("Clear Downloaded Audio") {
                        do {
                            try coordinator.clearDownloadedAudio()
                            cacheMessage = "Downloaded Host audio was cleared."
                        } catch {
                            cacheMessage = error.localizedDescription
                        }
                    }
                    Button("Rebuild Host Library Cache") {
                        do {
                            try coordinator.resetLibraryCache()
                            selection = nil
                            cacheMessage = "Rebuilding the Host Library cache."
                        } catch {
                            cacheMessage = error.localizedDescription
                        }
                    }
                }
            }
        }
    }

    private var rows: [HarcDesktopLibraryRowModel] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return coordinator.recordings.map {
                HarcDesktopLibraryRowModel(summary: $0, snippets: [])
            }
        }
        return coordinator.searchResults.map {
            HarcDesktopLibraryRowModel(
                summary: $0.recording,
                snippets: $0.snippets
            )
        }
    }

    private var selectedSummary: LibraryRecordingSummary? {
        guard let selection else { return nil }
        return rows.first(where: { $0.id == selection })?.summary
    }

    @ViewBuilder
    private var statusBanner: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            switch coordinator.state {
            case .loadingCache:
                Label("Opening protected Host Library cache…", systemImage: "externaldrive")
            case .unpaired:
                Label("Pair this Mac with a Host to load its Library.", systemImage: "link.badge.plus")
            case .accessNotGranted:
                Label("This device grant does not include Host Library access.", systemImage: "lock")
                    .foregroundStyle(Color.harc(.attention))
            case .refreshing:
                Label("Refreshing from Host…", systemImage: "arrow.triangle.2.circlepath")
            case .cancelled:
                Label("Host Library refresh cancelled.", systemImage: "arrow.clockwise")
                    .foregroundStyle(.secondary)
            case .ready(let updated):
                if let updated {
                    Label(
                        "Host Library updated \(updated.formatted(.relative(presentation: .named)))",
                        systemImage: "checkmark.circle"
                    )
                    .foregroundStyle(.secondary)
                }
            case .offline(let message):
                Label(coordinator.recordings.isEmpty ? message : "Offline · Showing saved titles",
                      systemImage: "wifi.slash")
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color.harc(.attention))
            }
            if !searchText.isEmpty, !rows.isEmpty, let message = coordinator.searchMessage {
                Text(message)
                Button("Retry search") { Task { await coordinator.search(searchText) } }
                    .disabled(coordinator.isSearching)
            }
            if coordinator.pendingMutationCount > 0 {
                Text("Edits waiting to send · \(coordinator.pendingMutationCount)")
                .foregroundStyle(.secondary)
            }
            if !coordinator.conflicts.isEmpty {
                Text("Changes to review · \(coordinator.conflicts.count)")
                    .foregroundStyle(Color.harc(.attention))
            }
            if let cacheMessage {
                Text(cacheMessage).foregroundStyle(.secondary)
            }
        }
        .font(.harcCaption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, HarcSpacing.md)
        .padding(.vertical, HarcSpacing.sm)
        .background(.bar)
    }

    @ViewBuilder
    private var emptyView: some View {
        if coordinator.isRefreshing || coordinator.isSearching {
            Spacer()
            ProgressView(
                coordinator.isSearching ? "Searching Host…" : "Refreshing Host Library…"
            )
            Spacer()
        } else if !searchText.isEmpty, let message = coordinator.searchMessage {
            ContentUnavailableView {
                Label("Search unavailable", systemImage: "wifi.slash")
            } description: {
                Text(message)
            } actions: {
                Button("Try again") { Task { await coordinator.search(searchText) } }
            }
        } else if !searchText.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else {
            ContentUnavailableView(
                "No Host recordings",
                systemImage: "rectangle.stack",
                description: Text("The protected Host Library cache is empty.")
            )
        }
    }

    private func selectFirstIfNeeded() {
        if let selection, rows.contains(where: { $0.id == selection }) {
            return
        }
        selection = rows.first?.id
    }
}

private struct HarcDesktopHostLibraryRow: View {
    let row: HarcDesktopLibraryRowModel

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            HStack {
                Text(
                    row.summary.title
                        ?? row.summary.suggestedTitle
                        ?? "Untitled Recording"
                )
                .font(.harcTitle)
                .lineLimit(2)
                if row.summary.pinned {
                    Image(systemName: "pin.fill").foregroundStyle(.tint)
                }
            }
            Text(
                row.summary.startedAt,
                format: .dateTime.month().day().year().hour().minute()
            )
            .font(.harcCaption)
            .foregroundStyle(.secondary)
            HStack(spacing: HarcSpacing.sm) {
                Text(row.summary.processing.state.libraryStatus)
                if !row.summary.tags.isEmpty {
                    Text(row.summary.tags.prefix(3).joined(separator: " · "))
                        .lineLimit(1)
                }
            }
            .font(.harcCaption)
            .foregroundStyle(.secondary)
            if let snippet = row.snippets.first, !snippet.isEmpty {
                Text(
                    snippet.replacingOccurrences(of: "<mark>", with: "")
                        .replacingOccurrences(of: "</mark>", with: "")
                )
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
            }
        }
        .padding(.vertical, 3)
    }
}

private extension RecordingProcessingState {
    var libraryStatus: String {
        switch self {
        case .pending: "Waiting to process"
        case .transcribing: "Transcribing"
        case .projecting: "Updating Library"
        case .ready: "Ready"
        case .degraded: "Needs review"
        case .failedRecoverable: "Processing will retry"
        }
    }
}

private struct HarcDesktopHostRecordingDetailView: View {
    @Bindable var coordinator: HarcMobileLibraryCoordinator
    let summary: LibraryRecordingSummary

    @State private var detail: LibraryRecordingDetail?
    @State private var errorMessage: String?
    let drafts: HostLibraryDrafts
    @State private var edits = HostLibraryEdits()
    @State private var access = HarcMobileLibraryCoordinator.RecordingAccess()
    @State private var binding: String?
    @State private var section = 0
    @State private var currentLoad = UUID()
    @State private var audioController: HarcMobileRecordingAudioController

    init(
        coordinator: HarcMobileLibraryCoordinator,
        summary: LibraryRecordingSummary, drafts: HostLibraryDrafts
    ) {
        self.drafts = drafts
        self.coordinator = coordinator
        self.summary = summary
        _audioController = State(
            initialValue: HarcMobileRecordingAudioController(
                coordinator: coordinator,
                summary: summary
            )
        )
    }

    var body: some View {
        Group {
            if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: HarcSpacing.lg) {
                        header(detail)
                        conflicts
                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle")
                        }
                        Picker("Recording content", selection: $section) {
                            Text("Transcript").tag(0)
                            Text("Summary & Actions").tag(1)
                            Text("My Notes").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        switch section {
                        case 0 where !access.transcript, 1 where !access.transcript:
                            Label("This pairing doesn’t include transcripts or summaries.", systemImage: "lock")
                        case 1:
                            textSection("Summary", detail.summaryMarkdown)
                            textSection("Action Items", detail.actionItemsMarkdown)
                        case 2: textSection("Notes", detail.notesMarkdown)
                        default:
                            textSection("Transcript", detail.transcriptText.map {
                                SpeakerTranscriptLabelProjector.project($0, labels: detail.speakerLabels)
                            })
                        }
                        DisclosureGroup("Recording Details") {
                            LabeledContent("Processing", value: detail.summary.processing.state.libraryStatus)
                            LabeledContent("Library update", value: detail.summary.projection.state.rawValue)
                            LabeledContent("Revision", value: String(detail.summary.revision.rawValue))
                        }
                    }
                    .padding(HarcSpacing.xl)
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Couldn’t open recording", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") { Task { await loadDetail() } }
                }
            } else {
                ProgressView("Loading from Host…")
            }
        }
        .navigationTitle(summary.title ?? summary.suggestedTitle ?? "Recording")
        .task(id: summary.canonicalID) { await loadDetail() }
        .onDisappear { audioController.stopAndRelease() }
    }

    private func header(_ detail: LibraryRecordingDetail) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.md) {
                Text(detail.summary.title ?? detail.summary.suggestedTitle ?? "Untitled recording")
                    .font(.harcTitle).textSelection(.enabled)
                Text(detail.summary.startedAt.formatted() + " · " + detail.summary.processing.state.libraryStatus)
                    .foregroundStyle(.secondary)
                if !access.audio {
                    Label("Audio playback isn’t included in this pairing.", systemImage: "lock")
                } else if detail.summary.canonicalAudio.availability == .available && coordinator.audioPolicy.allowsDownload {
                    Button {
                        Task { await audioController.playOrPause() }
                    } label: {
                        audioPlaybackLabel
                    }
                    .disabled(audioController.state == .downloading)
                    if audioController.canSeek {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Slider(value: Binding(get: { audioController.currentTime },
                                                  set: { audioController.seek(to: $0) }),
                                   in: 0...max(1, audioController.duration))
                                .accessibilityLabel("Playback position")
                        }
                    }
                } else {
                    Text(coordinator.audioPolicy.allowsDownload ? "Audio unavailable" : "Audio downloads are off in Devices & Sync")
                        .font(.harcCaption)
                }
                if access.edit {
                    DisclosureGroup("Edit recording", isExpanded: Binding(
                        get: { edits.editing }, set: { edits.editing = $0 }
                    )) {
                        metadataEditor(detail)
                    }
                } else {
                    Label("Read-only access · Editing isn’t included in this pairing.", systemImage: "lock")
                }
                if edits.saving { ProgressView("Saving changes…") }
                if let message = edits.message { Text(message).font(.harcBody) }
                if edits.dirty { Text("Unsaved changes · Kept while this window stays open").font(.harcCaption) }
                if case .failed(let message) = audioController.state {
                    Text(message).font(.harcCaption).foregroundStyle(Color.harc(.failure))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text("Host recording")
                Spacer()
                Button("Refresh") { Task { await loadDetail() } }
                    .disabled(edits.saving)
            }
        }
    }

    private func metadataEditor(_ detail: LibraryRecordingDetail) -> some View {
        @Bindable var edits = self.edits
        return GroupBox {
            VStack(alignment: .leading, spacing: HarcSpacing.md) {
                TextField("Title", text: $edits.title.text)
                HStack {
                    Button("Save Title") {
                        let trimmed = edits.title.text.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        )
                        submitMetadata(.setTitle(trimmed.isEmpty ? nil : edits.title.text))
                    }
                    Spacer()
                    Button(detail.summary.pinned ? "Unpin" : "Pin") {
                        submitMetadata(.setPinned(!detail.summary.pinned))
                    }
                }
                TextField("Tags separated by commas", text: $edits.tags.text)
                Button("Replace Tags") {
                    submitMetadata(
                        .replaceTags(
                            edits.tags.text.split(separator: ",").map(String.init)
                        )
                    )
                }
                if !detail.speakerLabels.isEmpty {
                    Divider()
                    Text("Speaker identities")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    ForEach(detail.speakerLabels, id: \.speakerIndex) { label in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Speaker \(UInt64(label.speakerIndex) + 1)")
                                    .font(.harcCaption)
                                    .foregroundStyle(.secondary)
                                Text(label.displayName)
                                Text(HarcSpeakerIdentityPresentation.statusText(label))
                                    .font(.harcCaption)
                                    .foregroundStyle(label.isUserConfirmed == false ? Color.orange : Color.secondary)
                                    .accessibilityIdentifier("harc.host.speaker.\(label.speakerIndex).identityStatus")
                            }
                            Spacer()
                            Menu(label.personID == nil ? "Link Person" : "Change Person") {
                                if label.personID != nil {
                                    Button("Remove Host identity", role: .destructive) {
                                        submitMetadata(
                                            .assignSpeakerIdentity(
                                                index: label.speakerIndex,
                                                personID: nil
                                            )
                                        )
                                    }
                                    Divider()
                                }
                                ForEach(coordinator.recognitionPack?.profiles ?? []) { profile in
                                    Button(profile.displayName) {
                                        submitMetadata(
                                            .assignSpeakerIdentity(
                                                index: label.speakerIndex,
                                                personID: profile.id
                                            )
                                        )
                                    }
                                }
                            }
                            .disabled(
                                edits.saving
                                    || !access.confirmSpeaker
                                    || coordinator.recognitionPack?.profiles.isEmpty != false
                            )
                        }
                    }
                }
                Text("Notes").font(.harcCaption).foregroundStyle(.secondary)
                TextEditor(text: $edits.notes.text)
                    .font(.harcBody)
                    .frame(minHeight: 100)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(.separator, lineWidth: 1)
                    }
                Button("Save Notes") {
                    let trimmed = edits.notes.text.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )
                    submitMetadata(
                        .setNotesMarkdown(trimmed.isEmpty ? nil : edits.notes.text)
                    )
                }
                .disabled(edits.saving)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Edit on Host")
        }
        .disabled(edits.saving)
    }

    @ViewBuilder
    private var conflicts: some View {
        let visible = coordinator.conflicts.filter {
            $0.canonicalRecordingID == summary.canonicalID
        }
        if !visible.isEmpty {
            GroupBox("Edit Conflicts") {
                VStack(alignment: .leading, spacing: HarcSpacing.md) {
                    ForEach(visible, id: \.conflictID) { conflict in
                        if let values = try? coordinator.conflictValues(for: conflict, detail: detail) {
                            Text(values.field).font(.harcTitle)
                            Text("Your submitted change").font(.harcCaption)
                            Text(values.local).textSelection(.enabled)
                            Text("On the paired Mac").font(.harcCaption)
                            Text(values.host).textSelection(.enabled)
                            HStack {
                                Button("Copy my change") { FrontmostAppPaster.copyOnly(values.local) }
                                Button("Use paired Mac value") { accept(conflict) }
                                    .disabled(edits.saving)
                            }
                        } else {
                            Text("Refresh to compare this change before choosing a version.")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func textSection(_ title: String, _ text: String?) -> some View {
        if let text, !text.isEmpty {
            GroupBox(title) {
                Text(text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("No \(title.lowercased()) available yet.").foregroundStyle(.secondary)
        }
    }

    private func accept(_ conflict: VisibleLibraryConflict) {
        do {
            guard let detail, binding == (try coordinator.recordingEditBinding()),
                  let values = try coordinator.conflictValues(for: conflict, detail: detail),
                  detail.summary.revision.rawValue >= conflict.currentRevision.rawValue else {
                edits.message = "Refresh to compare the latest versions."
                return
            }
            let kind = try coordinator.mutationKind(for: conflict)
            try coordinator.acceptHostValue(for: conflict)
            func resolve(_ draft: inout HarcMobileRecordingTextDraft, server: String) {
                // Preserve typing that followed this operation, including a new draft on re-open.
                if draft.queuedOperationID == conflict.operationID, !draft.hasUnsavedChanges {
                    draft.acceptHostValue(submittedEditorText: draft.text, summary: detail.summary, serverText: server)
                } else if draft.queuedOperationID == conflict.operationID {
                    draft.acceptHostValue(submittedEditorText: values.local, summary: detail.summary, serverText: server)
                } else if !draft.isDirty && !draft.hasQueuedSubmission {
                    draft.receive(text: server, summary: detail.summary)
                }
            }
            switch kind {
            case .setTitle: resolve(&edits.title, server: detail.summary.title ?? "")
            case .setTags: resolve(&edits.tags, server: detail.summary.tags.joined(separator: ", "))
            case .setNotes: resolve(&edits.notes, server: detail.notesMarkdown ?? "")
            default: break
            }
            edits.message = "Using the paired Mac’s value. Newer typing is kept."
        } catch {
            edits.message = "Couldn’t resolve the change. Refresh and try again."
        }
    }

    private func submitMetadata(_ mutation: HarcMobileMetadataMutation) {
        guard let current = detail?.summary, let binding, !edits.saving else { return }
        let target = edits
        typealias Field = ReferenceWritableKeyPath<HostLibraryEdits, HarcMobileRecordingTextDraft>
        let field: Field?
        let expected: String?
        switch mutation {
        case .setTitle(let value): field = \.title; expected = value ?? ""
        case .replaceTags(let tags):
            field = \.tags
            expected = Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }).sorted().joined(separator: ", ")
        case .setNotesMarkdown(let value): field = \.notes; expected = value ?? ""
        default: field = nil; expected = nil
        }
        let draft = field.map { target[keyPath: $0] }
        let base = draft?.baselineSummary ?? current
        if draft?.hasQueuedSubmission == true {
            edits.message = "This change is waiting to sync. Refresh before sending another."
            return
        }
        target.saving = true
        target.message = nil
        Task {
            defer { target.saving = false }
            do {
                let submission = try await coordinator.submitMetadataMutationWithOperationID(
                    summary: base, mutation: mutation, expectedBinding: binding,
                    onQueued: { operation in
                        if let field, let draft {
                            target[keyPath: field].markQueued(
                                submitted: draft.text, expectedServerText: expected, operationID: operation
                            )
                        }
                    }
                )
                guard binding == (try coordinator.recordingEditBinding()) else { return }
                switch submission.outcome {
                case .applied:
                    target.message = "Saved on your paired Mac."
                    await loadDetail()
                case .queuedOffline:
                    target.message = "Saved on this Mac. Harc will retry when your paired Mac is available."
                case .conflict:
                    target.message = "This recording changed. Compare the two versions below."
                    await loadDetail()
                }
            } catch {
                target.message = "Couldn’t confirm this change. Your draft is still here. Refresh before retrying."
            }
        }
    }

    private func loadDetail() async {
        let load = UUID()
        currentLoad = load
        do {
            let currentBinding = try coordinator.recordingEditBinding()
            let permissions = try coordinator.recordingAccess(for: summary)
            let loaded = try await coordinator.recordingDetail(
                canonicalID: summary.canonicalID, includeTranscript: permissions.transcript
            )
            guard currentLoad == load, !Task.isCancelled,
                  currentBinding == (try coordinator.recordingEditBinding()) else { return }
            let pending = try coordinator.pendingMetadataOperationIDs()
            let target = drafts.edits(for: summary.canonicalID, binding: currentBinding)
            target.receive(loaded, pending: pending)
            edits = target
            access = permissions
            binding = currentBinding
            detail = loaded
            audioController.updateSummaryIfIdle(loaded.summary)
            errorMessage = nil
        } catch {
            guard currentLoad == load, !Task.isCancelled else { return }
            errorMessage = "Check the connection and your Library access, then try again."
        }
    }

    @ViewBuilder
    private var audioPlaybackLabel: some View {
        switch audioController.state {
        case .idle:
            Label("Download and play", systemImage: "play.fill")
        case .downloading:
            HStack { ProgressView(); Text("Downloading verified audio…") }
        case .playing:
            Label("Pause", systemImage: "pause.fill")
        case .paused:
            Label("Resume", systemImage: "play.fill")
        case .failed:
            Label("Try Audio Again", systemImage: "arrow.clockwise")
        }
    }
}
