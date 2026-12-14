import SwiftUI
import HarcStore
import HarcExport
import AVFoundation

public struct PersonDetailView: View {
    let personID: Int64
    let recordingForID: (Int64) -> Recording?
    let onSelectRecording: (Int64, Int, Int?) -> Void
    var onPersonDeleted: (() -> Void)?

    @StateObject private var viewModel: PersonDetailViewModel

    @State private var selectedSlots: Set<String> = []
    @State private var showingMergeSheet = false
    @State private var showingSplitSheet = false
    @State private var selectedEvidence: Set<Data> = []
    @State private var showingEvidenceSplitSheet = false
    @State private var showingDeleteConfirm = false
    @State private var nameDraft = ""
    @State private var thresholdDraft: Double?
    @State private var playingSuggestion: PendingSuggestion?
    @State private var sampleUnavailable: String?
    @FocusState private var nameFocused: Bool

    public init(
        personID: Int64,
        store: RecordingStore,
        recordingForID: @escaping (Int64) -> Recording? = { _ in nil },
        onSelectRecording: @escaping (Int64, Int, Int?) -> Void,
        onPersonDeleted: (() -> Void)? = nil
    ) {
        self.personID = personID
        self.recordingForID = recordingForID
        self.onSelectRecording = onSelectRecording
        self.onPersonDeleted = onPersonDeleted
        _viewModel = StateObject(wrappedValue: PersonDetailViewModel(store: store))
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HarcSpacing.lg) {
                header
                if let stats = viewModel.stats { statsLine(stats) }
                suggestionsSection
                utterancesSection
                confirmedVoiceSamplesSection
                DisclosureGroup("Recognition settings and voice prints") {
                    voicePrintsSection
                    thresholdSection
                }
            }
            .padding(HarcSpacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: personID) {
            await viewModel.load(personID: personID)
            if !nameFocused { nameDraft = viewModel.person?.displayName ?? "" }
        }
        .task(id: playingSuggestion) {
            guard let suggestion = playingSuggestion else { return }
            await playExample(suggestion)
        }
        .onDisappear { playingSuggestion = nil }
        .sheet(isPresented: $showingMergeSheet) {
            MergePersonPicker(allPeople: viewModel.allPeopleForMerge,
                              sourceName: viewModel.person?.displayName ?? "This person",
                              recordingCount: viewModel.stats?.recordingCount ?? 0) { targetID in
                Task { if await viewModel.merge(into: targetID) { onPersonDeleted?() } }
                showingMergeSheet = false
            }
        }
        .alert(viewModel.mutationFailure?.title ?? "Could not update speaker", isPresented: Binding(
            get: { viewModel.mutationFailure != nil },
            set: { if !$0 { viewModel.mutationFailure = nil } }
        ), presenting: viewModel.mutationFailure) { _ in
            Button("OK", role: .cancel) { viewModel.mutationFailure = nil }
        } message: { failure in
            Text(failure.message)
        }
    }

    private func saveName() {
        guard let person = viewModel.person else { return }
        let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            nameDraft = person.displayName
            return
        }
        guard name != person.displayName else { return }
        nameDraft = name
        Task { await viewModel.rename(to: name) }
    }

    private var header: some View {
        HStack(spacing: HarcSpacing.md) {
            PersonAvatar(displayName: viewModel.person?.displayName ?? "?", size: 44)
            TextField("Name", text: $nameDraft)
                .textFieldStyle(.plain)
                .font(.harcTitle)
                .fontWeight(.semibold)
                .focused($nameFocused)
                .disabled(viewModel.person == nil)
                .onSubmit { saveName() }
                .onChange(of: nameFocused) { _, focused in
                    if !focused { saveName() }
                }
            Spacer()
            Button("Merge…") { showingMergeSheet = true }
                .disabled(viewModel.allPeopleForMerge.isEmpty)
            Button(role: .destructive) { showingDeleteConfirm = true } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .alert("Delete \(viewModel.person?.displayName ?? "")?", isPresented: $showingDeleteConfirm) {
            Button("Delete", role: .destructive) {
                Task {
                    if await viewModel.deleteWithFeedback() { onPersonDeleted?() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the person and their voice links across \(Pluralize.count(viewModel.stats?.recordingCount ?? 0, "recording")). Recordings and their audio stay in the Library. Labels saved on individual recordings may remain.")
        }
    }

    @ViewBuilder
    private func statsLine(_ stats: PersonStats) -> some View {
        HStack(spacing: HarcSpacing.sm) {
            Text("\(stats.recordingCount) \(stats.recordingCount == 1 ? "recording" : "recordings")")
            Text("\u{00B7}").foregroundStyle(.secondary)
            Text(formatMs(stats.totalSpeakingMs)).foregroundStyle(.secondary)
            if let last = stats.lastSeen {
                Text("\u{00B7}").foregroundStyle(.secondary)
                Text("last seen \(last, style: .date)").foregroundStyle(.secondary)
            }
        }
        .font(.harcLabel)
    }

    // MARK: - Suggestions

    @ViewBuilder
    private var suggestionsSection: some View {
        if !viewModel.pendingSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Text("Suggested matches (\(viewModel.pendingSuggestions.count))").font(.harcTitle)
                Text("Review each voice before confirming. Confirming links this speaker to the person and can help recognize them in future recordings.")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(viewModel.pendingSuggestions) { s in
                    let recording = recordingForID(s.recordingID)
                    VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                        if let recording {
                            Text(LibraryRecordingPresentation.title(for: recording))
                                .font(.harcLabel.weight(.semibold))
                            Text(recording.startedAt, format: .dateTime.month().day().year().hour().minute())
                                .font(.harcCaption)
                        } else {
                            Text("Recording unavailable")
                        }
                        Text("Speaker \(s.speakerIndex + 1) · \(SpeakerReviewPresentation.similarityText(s.score))")
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                            .help("Higher scores mean more similar voices. The score does not establish identity.")
                        if sampleUnavailable == s.id {
                            Text("No clear sample is available. Open the recording to review the voice.")
                                .font(.harcCaption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack { reviewActions(s) }
                            VStack(alignment: .leading) { reviewActions(s) }
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, HarcSpacing.xs)
                    Divider()
                }
            }
        }
    }

    @ViewBuilder
    private func reviewActions(_ suggestion: PendingSuggestion) -> some View {
        let unavailable = recordingForID(suggestion.recordingID) == nil
        HStack(spacing: HarcSpacing.sm) {
            Button(playingSuggestion == suggestion ? "Stop sample" : "Play sample") {
                sampleUnavailable = nil
                playingSuggestion = playingSuggestion == suggestion ? nil : suggestion
            }
            Button("Open recording") {
                playingSuggestion = nil
                onSelectRecording(suggestion.recordingID, suggestion.speakerIndex, nil)
            }
        }
        .disabled(unavailable)
        HStack(spacing: HarcSpacing.sm) {
            Button("Confirm") {
                playingSuggestion = nil
                Task { await viewModel.confirm(suggestion) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(unavailable)
            Button("Dismiss") {
                playingSuggestion = nil
                Task { await viewModel.dismiss(suggestion) }
            }
        }
    }

    /// Use the media boundary itself to stop the sample even if the UI is busy.
    /// Neither a listen nor a seek changes enrollment or confirms the match.
    private func playExample(_ suggestion: PendingSuggestion) async {
        defer {
            if !Task.isCancelled, playingSuggestion == suggestion { playingSuggestion = nil }
        }
        guard let recording = recordingForID(suggestion.recordingID) else { return }
        let excerpt = await Task.detached(priority: .userInitiated) { () -> Range<Int>? in
            guard let transcript = ExportInputBuilder.loadTranscript(from: recording) else { return nil }
            return SpeakerReviewPresentation.sampleRange(speaker: suggestion.speakerIndex,
                timeline: transcript.speakers, overlaps: transcript.overlapRanges)
        }.value
        guard !Task.isCancelled else { return }
        guard let excerpt, recordingForID(suggestion.recordingID) == recording else {
            sampleUnavailable = suggestion.id
            return
        }
        let item = AVPlayerItem(url: URL(fileURLWithPath: recording.wavPath))
        let start = CMTime(value: Int64(excerpt.lowerBound), timescale: 1_000)
        item.forwardPlaybackEndTime = CMTime(value: Int64(excerpt.upperBound), timescale: 1_000)
        let player = AVPlayer(playerItem: item)
        defer { player.pause() }
        let ready = await player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        guard !Task.isCancelled else { return }
        guard ready, item.status != .failed, recordingForID(suggestion.recordingID) == recording else {
            sampleUnavailable = suggestion.id
            return
        }
        player.play()
        try? await Task.sleep(for: .milliseconds(excerpt.count + 250))
        if !Task.isCancelled, item.status == .failed { sampleUnavailable = suggestion.id }
    }

    // MARK: - Utterances

    @ViewBuilder
    private var utterancesSection: some View {
        if !viewModel.utterances.isEmpty {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Text("Recent utterances").font(.harcTitle)
                ForEach(viewModel.utterances) { u in
                    Button {
                        onSelectRecording(u.recordingID, u.speakerIndex, u.startMs)
                    } label: {
                        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                            HStack(spacing: HarcSpacing.sm) {
                                Text(u.recordingTitle)
                                    .font(.harcLabel.weight(.semibold))
                                Text("\u{00B7}").foregroundStyle(.secondary)
                                Text(formatTimestamp(u.startMs))
                                    .font(.harcMono)
                                    .foregroundStyle(.secondary)
                            }
                            Text(u.snippet)
                                .font(.harcBody)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, HarcSpacing.xs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    Divider()
                }
            }
        } else if viewModel.person != nil && viewModel.stats?.recordingCount == 0 {
            Text("No recordings yet. The next time this voice appears in a recording, link it from Recording Details to start building \(viewModel.person?.displayName ?? "this person")'s history.")
                .font(.harcBody)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Voice prints

    @ViewBuilder
    private var confirmedVoiceSamplesSection: some View {
        if !viewModel.enrolledEvidence.isEmpty {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack {
                    Text("Confirmed voice samples").font(.harcTitle)
                    Spacer()
                    Button("Split…") { showingEvidenceSplitSheet = true }
                        .disabled(selectedEvidence.isEmpty)
                }
                ForEach(viewModel.enrolledEvidence) { evidence in
                    Toggle(isOn: Binding(
                        get: { selectedEvidence.contains(evidence.id) },
                        set: { if $0 { selectedEvidence.insert(evidence.id) } else { selectedEvidence.remove(evidence.id) } }
                    )) {
                        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                            Text(evidence.recordingTitle).font(.harcBody)
                            Text("\(evidence.snapshot.speechDurationMs / 1000)s of voice").font(.harcCaption)
                        }
                    }
                }
            }
            .sheet(isPresented: $showingEvidenceSplitSheet) {
                SplitNameSheet(count: selectedEvidence.count) { name in
                    let ids = selectedEvidence
                    Task { await viewModel.splitEvidence(ids: ids, newName: name) }
                    selectedEvidence.removeAll()
                    showingEvidenceSplitSheet = false
                }
            }
        }
    }

    @ViewBuilder
    private var voicePrintsSection: some View {
        if !viewModel.embeddings.isEmpty {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack {
                    Text("Voice prints (\(viewModel.embeddings.count))").font(.harcTitle)
                    Spacer()
                    Button("Split\u{2026}") { showingSplitSheet = true }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(selectedSlots.isEmpty)
                }
                ForEach(viewModel.embeddings, id: \.slotKey) { e in
                    HStack(spacing: HarcSpacing.sm) {
                        Toggle("", isOn: Binding(
                            get: { selectedSlots.contains(e.slotKey) },
                            set: { isOn in
                                if isOn { selectedSlots.insert(e.slotKey) }
                                else { selectedSlots.remove(e.slotKey) }
                            }
                        ))
                        .labelsHidden()
                        .accessibilityLabel("Select Speaker \(e.speakerIndex + 1) from \(recordingForID(e.recordingID)?.displayTitle ?? "unavailable recording")")
                        Text("\(recordingForID(e.recordingID)?.displayTitle ?? "Recording unavailable") · Speaker \(e.speakerIndex + 1)")
                        Spacer()
                        Text("\(e.totalMs / 1000)s of voice")
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, HarcSpacing.xs)
                    Divider()
                }
            }
            .sheet(isPresented: $showingSplitSheet) {
                SplitNameSheet(count: selectedSlots.count) { newName in
                    let slots = selectedSlots.compactMap { key -> (Int64, Int)? in
                        let parts = key.split(separator: "-")
                        guard parts.count == 2, let r = Int64(parts[0]), let s = Int(parts[1]) else { return nil }
                        return (r, s)
                    }
                    Task {
                        if await viewModel.split(slots: slots, newName: newName) {
                            selectedSlots.removeAll()
                        }
                    }
                    showingSplitSheet = false
                }
            }
        }
    }

    // MARK: - Threshold

    @ViewBuilder
    private var thresholdSection: some View {
        if let person = viewModel.person {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                Text("Match threshold").font(.harcTitle)
                HStack {
                    Slider(value: Binding(
                        get: { thresholdDraft ?? person.matchThreshold ?? 0.65 },
                        set: { thresholdDraft = $0 }
                    ), in: 0.50...0.95)
                    .accessibilityLabel("Match threshold")
                    Text(String(format: "%.2f", thresholdDraft ?? person.matchThreshold ?? 0.65))
                        .font(.harcMono)
                        .frame(minWidth: 40)
                    if let proposed = thresholdDraft {
                        Button("Apply") {
                            Task {
                                await viewModel.updateThreshold(proposed)
                                if viewModel.mutationFailure == nil, thresholdDraft == proposed { thresholdDraft = nil }
                            }
                        }
                        Button("Cancel") { thresholdDraft = nil }
                    } else if person.matchThreshold != nil {
                        Button("Reset") {
                            Task { await viewModel.updateThreshold(nil) }
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("Higher threshold = fewer false matches, more missed matches.")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Helpers

    private func formatMs(_ ms: Int) -> String {
        let total = ms / 1000
        let h = total / 3600
        let m = (total / 60) % 60
        if h > 0 { return "\(h)h \(m)m total" }
        return "\(m)m total"
    }

    private func formatTimestamp(_ ms: Int) -> String {
        let s = ms / 1000
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - SpeakerEmbeddingRow slot key

private extension RecordingStore.SpeakerEmbeddingRow {
    var slotKey: String { "\(recordingID)-\(speakerIndex)" }
}

// MARK: - MergePersonPicker

struct MergePersonPicker: View {
    let allPeople: [Person]
    let sourceName: String
    let recordingCount: Int
    let onSelect: (Int64) -> Void
    @State private var selected: Int64?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            Text("Merge into\u{2026}").font(.harcTitle)
            if allPeople.isEmpty {
                Text("No other people exist yet.").foregroundStyle(.secondary)
            } else {
                Picker("Merge into", selection: $selected) {
                    Text("Select\u{2026}").tag(Int64?.none)
                    ForEach(allPeople) { p in
                        Text(p.displayName).tag(Int64?.some(p.id))
                    }
                }
                .labelsHidden()
                if let target = allPeople.first(where: { $0.id == selected }) {
                    Text("Move the voice links for \(sourceName) across \(Pluralize.count(recordingCount, "recording")) to \(target.displayName). The two people will become one. Audio stays unchanged.")
                        .font(.harcBody)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Merge") {
                    if let id = selected { onSelect(id) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil)
            }
        }
        .padding(HarcSpacing.xl)
        .frame(width: 320)
    }
}

// MARK: - SplitNameSheet

struct SplitNameSheet: View {
    let count: Int
    let onSubmit: (String) -> Void
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            Text("New person name").font(.harcTitle)
            Text("Move \(Pluralize.count(count, "selected voice sample")) to a new person. Other samples stay with the current person.")
                .font(.harcBody)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Split") { onSubmit(name.trimmingCharacters(in: .whitespaces)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(HarcSpacing.xl)
        .frame(width: 320)
    }
}
