import SwiftUI
import Foundation
import HarcStore
import HarcExport
import HarcClient
import HarcCore
import HarcPresenceUI
import HarcModels
import HarcSummarize
import AppKit

enum RecordingDetailSection: String, CaseIterable, Hashable {
    case notes = "Notes"
    case transcript = "Transcript"

    static func initial(isSearchHit: Bool, isSpeakerJump: Bool) -> Self {
        isSearchHit || isSpeakerJump ? .transcript : .notes
    }
}

struct RecordingDetailHeader: View {
    @Binding var section: RecordingDetailSection
    @Binding var showsSummary: Bool
    let hasRecordingID: Bool
    let canEditTranscript: Bool

    var body: some View {
        HStack(alignment: .center, spacing: HarcSpacing.md) {
            Picker("Recording content", selection: $section) {
                ForEach(RecordingDetailSection.allCases, id: \.self) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .tint(HarcTideStyle.cyan)
            .font(.harcLabel)
            .accessibilityIdentifier("harc.recording.sections")

            Spacer(minLength: 0)

            if section == .notes, hasRecordingID {
                Button {
                    showsSummary.toggle()
                } label: {
                    Label(showsSummary ? "Hide summary" : "Show summary",
                          systemImage: "sidebar.right")
                        .font(.harcLabel)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("harc.notes.summary.toggle")
                .help("Show or hide Harc’s summary and action items")
            } else if section == .transcript, canEditTranscript {
                Text("Click any line to edit")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("harc.transcript.editHint")
            }
        }
    }
}

// Detail-pane view code for `HarcWindowRootView`, split out of the main
// view file. Same type, same stored state — relocated into an extension to
// keep each file focused. Members it shares with the rest of the view are
// `internal` rather than `private`.

extension HarcWindowRootView {
    // MARK: - Detail

    @ViewBuilder
    var detail: some View {
        detailBody
            .safeAreaInset(edge: .top, spacing: 0) {
                if let mutationFailure {
                    mutationFailureBanner(mutationFailure)
                        .padding(.horizontal, HarcSpacing.lg)
                        .padding(.top, HarcSpacing.md)
                        .padding(.bottom, HarcSpacing.sm)
                }
            }
    }

    var detailBody: some View {
        libraryDetail
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    TideLibrarySearchField(text: $libraryVM.searchText, focusToken: librarySearchFocusToken)
                        .padding(.horizontal, HarcSpacing.sm)
                        .frame(width: 310, height: 30) // token-exempt: mock toolbar search width.
                        .background(HarcTideStyle.cardFill, in: RoundedRectangle(cornerRadius: HarcSpacing.sm))
                        .overlay {
                            RoundedRectangle(cornerRadius: HarcSpacing.sm)
                                .strokeBorder(HarcTideStyle.cardBorder, lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                }
            }
    }

    func mutationFailureBanner(_ failure: LibraryMutationFailure) -> some View {
        HStack(alignment: .top, spacing: HarcSpacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.harc(.failure))
            VStack(alignment: .leading, spacing: 2) {
                Text(failure.title)
                    .font(.harcCaption.weight(.semibold))
                Text(failure.message)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button {
                mutationFailure = nil
            } label: {
                Label("Dismiss", systemImage: "xmark")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Dismiss")
        }
        .padding(HarcSpacing.md)
        .background(Color.harc(.failure).opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.harc(.failure).opacity(0.25), lineWidth: 1)
        )
    }

    @ViewBuilder
    var libraryDetail: some View {
        switch selection {
        case .person(let id):
            PersonDetailView(
                personID: id,
                store: store,
                recordingForID: { libraryVM.recording(id: $0) },
                onSelectRecording: { recID, speaker, time in
                    voiceRequest = (recID, speaker, time)
                    bridge.requestedLibraryRecordingID = recID
                },
                onPersonDeleted: { selection = nil }
            )
            .id(id)
        case .session(let id):
            SessionDetailView(
                sessionID: id,
                store: store,
                onSelectRecording: { rec in
                    selection = .recording(wavPath: rec.wavPath)
                },
                onSummarize: onSummarizeSession,
                onDissolve: { session in
                    pendingDissolveSession = session
                }
            )
            .id(id)
        case .live:
            // The in-progress recording is a real destination now, not a
            // fallback for having nothing selected. If it stops while
            // selected, the selection handoff in the root view moves to the
            // finished file; this branch only renders while capture is live.
            if recordingState.isRecording {
                LiveTranscriptPane(
                    recordingState: recordingState,
                    audioLevel: { bridge.recordingMeters.audioActivityLevel },
                    lastUpdateAge: bridge.activeCaptureStatus?.transcriptAgeText(),
                    sttReady: bridge.sttReady
                )
            } else {
                ContentUnavailableView(
                    "Recording Finished",
                    systemImage: "waveform",
                    description: Text("The recording is being saved.")
                )
            }
        case .recording, .none:
            if let recording = selectedRecording {
                detailContent(recording: recording)
                    .inspector(isPresented: $inspectorOpen) {
                        // Keep editor drafts mounted after the first presentation.
                        if inspectorOpen || hasPresentedInspector {
                            inspectorContent(recording: recording)
                                .onAppear { hasPresentedInspector = true }
                        }
                    }
            } else if let day = selectedFilterDay, libraryVM.recordings.isEmpty {
                ContentUnavailableView {
                    Label("No recordings on \(formatFilterDay(day))", systemImage: "calendar")
                } actions: {
                    Button("Show all dates") { libraryVM.filter = .all }
                }
            } else {
                let firstUse = libraryVM.recordings.isEmpty
                let blocker = FirstCaptureGuideView.blocker(bridge: bridge)
                ContentUnavailableView {
                    Label(firstUse ? (blocker == nil ? "Ready for your first recording" : "Set up recording")
                                   : "Choose a recording", systemImage: "waveform")
                } description: {
                    Text(firstUse ? (blocker?.message ?? emptyStateSubtitle)
                         : "Pick a person or recording from the sidebar.")
                } actions: {
                    Button("First Capture Guide", systemImage: "sparkles") {
                        bridge.showsFirstCaptureGuide = true
                    }
                    .accessibilityIdentifier("harc.library.firstCapture")
                }
            }
        }
    }

    func detailContent(recording: Recording) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: HarcSpacing.md) {
                HStack(alignment: .top, spacing: HarcSpacing.lg) {
                    VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                        detailTitleRow(recording: recording)
                        HStack(spacing: HarcSpacing.xs) {
                            Text(recording.startedAt, format: .dateTime.weekday(.wide).month(.abbreviated).day().hour().minute())
                            let facts = conditionFacts(for: recording)
                            if !facts.isEmpty {
                                Text("·")
                                Text(facts.joined(separator: " · "))
                            }
                            if recording.originID != nil {
                                Text("·")
                                Label(libraryVM.originLabel(for: recording), systemImage: "record.circle")
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("harc.recording.origin")
                            }
                        }
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if playerModel.audioState == .ready {
                        let current = Text(formatTimestamp(seconds: Int(playerModel.currentTime)))
                            .font(HarcLibraryStyle.timecode)
                        let total = Text(" / " + formatTimestamp(seconds: Int(playerModel.duration)))
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                        Text("\(current)\(total)")
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                            .accessibilityIdentifier("harc.player.elapsed")
                    }
                }
                if recording.captureIntegrity.hasIssues || !recording.captureDiscontinuities.isEmpty {
                    Label("Some audio may be missing. Review capture interruptions before relying on this recording.", systemImage: "exclamationmark.triangle")
                        .font(.harcCaption)
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("harc.recording.captureIntegrityWarning")
                }

                WaveformPlayerView(
                    envelope: detailEnvelope,
                    audioURL: URL(fileURLWithPath: recording.wavPath),
                    tint: HarcLibraryStyle.waveform,
                    speakerSegments: detailDocument?.speakers ?? [],
                    speakerColors: detailSpeakerColors,
                    model: playerModel,
                    showsElapsed: false
                )

                RecordingDetailHeader(
                    section: $recordingDetailSection,
                    showsSummary: $showsRecordingSummary,
                    hasRecordingID: recording.id != nil,
                    canEditTranscript: recordingDetailSection == .transcript && !transcriptIsLoading
                        && detailDocument?.recordingID == recording.id && hasTranscriptContent
                )

                if transcriptFindVisible, recordingDetailSection == .transcript {
                    transcriptFindBar()
                        .frame(maxWidth: .infinity)
                }

                if let warning = detailDocument?.overlapWarning, !editorText.contains(warning) {
                    Label(warning, systemImage: "person.2.wave.2")
                        .font(.harcCaption)
                        .foregroundStyle(Color.harc(.attention))
                        .accessibilityIdentifier("harc.transcript.overlap-warning")
                }

                if recordingDetailSection == .transcript {
                    vocabularySuggestionBar
                }
            }
            // The header and transcript share the available detail width so
            // the document responds continuously as the split view or window
            // is resized.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HarcSpacing.xl)
            .padding(.top, HarcSpacing.lg)
            .padding(.bottom, HarcSpacing.md)

            ZStack(alignment: .topLeading) {
                // Keep the native editor's undo history and scroll position
                // when reading a summary or writing personal notes.
                transcriptWorkspace
                    .opacity(recordingDetailSection == .transcript ? 1 : 0)
                    .disabled(recordingDetailSection != .transcript)
                    .allowsHitTesting(recordingDetailSection == .transcript)
                    .accessibilityHidden(recordingDetailSection != .transcript)

                // Retain one recording-bound editor across section changes.
                // Rebuilding it on each visit can replace an unsaved draft
                // with the older value still arriving from the Library.
                if let recID = recording.id {
                    NotesCardView(
                        itemID: recID,
                        notes: recording.notesMarkdown,
                        expandsEditor: true,
                        isActive: recordingDetailSection == .notes,
                        summary: recordingDetailSection == .notes && showsRecordingSummary
                            ? recordingSummaryCard(recording: recording) : nil,
                        promptDraft: notesDraft,
                        onSave: { [store] text in
                            try await store.updateNotes(id: recID, markdown: text)
                        }
                    )
                    .id(recID)
                    .padding(.horizontal, HarcSpacing.xl)
                    .padding(.bottom, HarcSpacing.lg)
                    .opacity(recordingDetailSection == .notes ? 1 : 0)
                    .disabled(recordingDetailSection != .notes)
                    .allowsHitTesting(recordingDetailSection == .notes)
                    .accessibilityHidden(recordingDetailSection != .notes)
                } else if recordingDetailSection == .notes {
                    ContentUnavailableView(
                        "Notes will be available after saving",
                        systemImage: "note.text",
                        description: Text("Your recording is still being added to the Library.")
                    )
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("harc.recording.workspace")
        }
        .navigationTitle(LibraryRecordingPresentation.title(for: recording))
        .background(transcriptKeyboardShortcuts())
        // Reload transcript when the selection's recording row changes in the DB.
        // Two child tasks, not two awaits: `observeRecording` iterates a DB
        // observation stream that never finishes, so anything sequenced after
        // it is dead code — the summary/suggestions load silently never ran,
        // which starved the "N speakers to review" chip whenever the
        // inspector was closed.
        .task(id: recording) { await loadSpeakerMetadata(for: recording) }
        .task(id: recording.wavPath) { await loadEnvelope(for: recording) }
        .task(id: recording.wavPath) {
            // A restored selection can arrive before the observed library
            // rows. Its selection-change handler then has no document to
            // load; initialize when the actual detail first becomes available.
            if detailDocument == nil {
                loadTranscript()
                await loadResolvedLabels()
            }
            async let observation: Void = observeRecording(recording: recording)
            async let inspectorData: Void = loadInspectorSummaryData(for: recording)
            _ = await (observation, inspectorData)
        }
        .onChange(of: playerModel.audioState) { _, _ in seekToVoiceIfReady() }
        .onChange(of: transcriptSearchText) { _, _ in
            updateTranscriptSearch()
        }
        .onReceive(playerModel.$currentTime) { time in
            updatePlaybackHighlight(at: time)
        }
    }

    private var transcriptWorkspace: some View {
        transcriptReadingPane
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, HarcSpacing.xl)
    }

    private func recordingSummaryCard(recording: Recording) -> SummaryCardView {
        SummaryCardView(
            recording: recording,
            store: store,
            activeSummarizerID: prefs.activeSummarizerID,
            hasTranscript: hasTranscriptContent,
            transcriptIsLoading: transcriptIsLoading,
            onOpenModels: { bridge.onOpenSettingsPane(.ai) },
            onClearSummary: { id in
                Task {
                    do {
                        try await store.clearSummary(id: id)
                        mutationFailure = nil
                    } catch {
                        reportMutationFailure(.clearSummary(recording.displayTitle), error: error)
                    }
                }
            }
        )
    }

    /// Length of the saved audio, or nil when the recording has none worth
    /// showing (no end time, or at most a second).
    private func recordedDuration(of recording: Recording) -> String? {
        guard let endedAt = recording.endedAt,
              endedAt.timeIntervalSince(recording.startedAt) > 1 else { return nil }
        return Self.formatDuration(from: recording.startedAt, to: endedAt)
    }

    private func conditionFacts(for recording: Recording) -> [String] {
        var facts: [String] = []
        if recordedDuration(of: recording) != nil, let endedAt = recording.endedAt {
            facts.append(Self.durationFact(endedAt.timeIntervalSince(recording.startedAt)))
        }
        let speakerCount = SpeakerReviewPresentation.trackCount(
            timeline: detailDocument?.speakers ?? [], fallbackIndices: speakerIndices(for: recording))
        if speakerCount > 0 {
            facts.append(Pluralize.count(speakerCount, "speaker track"))
        }
        if let actions = recording.actionItemsMarkdown {
            let count = RecordingNoteAction.parse(actions).filter(\.canAdd).count
            if count > 0 { facts.append(Pluralize.count(count, "action")) }
        }
        return facts
    }

    private var transcriptReadingPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            transcriptEditorBody
        }
    }

    private var detailSpeakerColors: [Int: Color] {
        resolvedSpeakerLabels.mapValues { Color(nsColor: TranscriptDetailEditor.speakerColor(for: $0)) }
    }

    /// Title as an editable field — the rename affordance the Library never
    /// had (the view-model API existed with no caller; the retired editor
    /// window was the only place a title could be changed).
    func detailTitleRow(recording: Recording) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.sm) {
            // The suggested title as the placeholder, not "Untitled": the
            // window title bar and sidebar row already show the suggestion
            // via displayTitle, and a field that says "Untitled" under a
            // titled window reads as two surfaces disagreeing about the
            // recording's name.
            // A time-based display fallback identifies an unnamed recording
            // without storing an automatic rename.
            TextField("Recording title", text: Binding(
                get: { titleEdits.title(for: recording) },
                set: { titleEdits.edit($0, for: recording) }
            ), prompt: Text(LibraryRecordingPresentation.title(for: recording))
                        .foregroundStyle(.primary))
                .accessibilityIdentifier("harc.recording.title")
                .textFieldStyle(.plain)
                .font(HarcLibraryStyle.title)
                .help("Name this recording")
                .focused($titleFocused)
                .onSubmit { commitTitle(id: recording.id) }
                .onChange(of: titleFocused) { _, focused in
                    if !focused { commitTitle(id: recording.id) }
                }
            Spacer(minLength: 8)
            if let id = recording.id, let error = titleEdits.failure(for: id) {
                Button("Title not saved · Retry") { commitTitle(id: id) }
                    .font(.harcCaption)
                    .help(error)
            } else if let error = editorSaveError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.harcCaption)
                    .foregroundStyle(Color.harc(.attention))
                    .lineLimit(1)
                    .help(error)
            } else if editorDirty {
                Text("Editing…")
                    .font(.harcCaption)
                    .foregroundStyle(.tertiary)
            } else if lastAutosaveAt != nil {
                // The quiet "Saved" — no button, no dirty dot, no
                // save-on-close alert. The document regenerates after every
                // edit; the UI just says so.
                Text("Saved")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var hasTranscriptContent: Bool {
        editorText.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil
    }

    var transcriptEditorBody: some View {
        Group {
            if transcriptIsLoading {
                ProgressView("Loading transcript…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("harc.transcript.loading")
            } else if let err = transcriptLoadError, editorText.isEmpty {
                EmptyStateView(
                    icon: "doc.text.magnifyingglass",
                    title: "No transcript available",
                    subtitle: err
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !editorDirty, lastAutosaveAt == nil,
                      detailDocument?.initialText.isEmpty != false, !hasTranscriptContent {
                EmptyStateView(
                    icon: "doc.text.magnifyingglass",
                    title: "No transcript available",
                    subtitle: "Transcribe this recording to make the transcript searchable and editable."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TranscriptDetailEditor(
                    text: Binding(
                        get: { editorText },
                        set: { [generation = transcriptLoadGeneration] text in
                            guard generation == transcriptLoadGeneration, editorText != text else { return }
                            editorText = text
                            editorTextDidChange()
                        }
                    ),
                    highlightRange: editorHighlight,
                    onCommandClick: { offset in seekToWord(atCharOffset: offset) },
                    timestampForOffset: { offset in
                        // Dirty edits shift offsets under the index —
                        // no stamp beats a wrong stamp.
                        guard !editorDirty else { return nil }
                        return detailDocument?.wordIndex.wordAt(charOffset: offset)?.word.startMs
                    }
                )
                .disabled(bridge.transcriptEditingSuspended)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // AppKit rulers may otherwise draw outside the frame
                // SwiftUI assigns during split-view relayout, producing
                // a full-height hairline through the header.
                .clipped()
            }
        }
    }

    // MARK: - Editing lifecycle

    func editorTextDidChange() {
        guard let doc = detailDocument, let key = editorKey else { return }
        // Undo back to the loaded text must supersede an earlier in-flight
        // save too. Every actual binding mutation gets its own revision.
        editorDirty = true
        editorRevision = UUID()
        editorSaveError = nil
        editorHighlight = nil
        updateTranscriptSearch()
        speakerBoundaries = []
        let edit = TranscriptSaveCoordinator.Edit(
            key: key, generation: transcriptLoadGeneration, revision: editorRevision,
            document: doc, previous: lastSavedEditorText ?? doc.initialText, text: editorText
        )
        bridge.transcriptSaves.stage(edit, commit: { [store] id, text in
            try await store.updateTranscriptText(id: id, text: text)
        }) { saved, result in
            guard editorKey == saved.key, transcriptLoadGeneration == saved.generation,
                  editorRevision == saved.revision else { return }
            switch result {
            case .success(let receipt):
                detailDocument = receipt.document
                speakerBoundaries = receipt.boundaries
                editorDirty = false
                editorSaveError = nil
                lastSavedEditorText = saved.text
                lastAutosaveAt = Date()
                offerVocabularyCorrections(receipt.corrections)
            case .failure(let error):
                editorSaveError = "Couldn't save: \(error.localizedDescription)"
            }
        }
    }

    func saveDetailNow() {
        guard let key = editorKey, editorDirty else { return }
        // A previously failed draft may have been restored in a new view.
        if editorSaveError != nil { editorTextDidChange() }
        bridge.transcriptSaves.flush(key)
    }

    func offerVocabularyCorrections(_ corrections: [VocabularyCorrectionDetector.Candidate]) {
        let existing = Set(prefs.vocabulary.entries.map { $0.from.lowercased() })
        let fresh = corrections
            .filter { !existing.contains($0.from.lowercased()) }
            .filter { !dismissedVocabPairs.contains($0) }
        guard !fresh.isEmpty else { return }
        var merged = vocabCandidates
        for candidate in fresh where !merged.contains(candidate) {
            merged.append(candidate)
        }
        vocabCandidates = merged
    }

    func addVocabularyCandidate(_ candidate: VocabularyCorrectionDetector.Candidate) {
        var vocab = prefs.vocabulary
        vocab.entries.append(VocabularyEntry(from: candidate.from, to: candidate.to))
        prefs.vocabulary = vocab
        vocabCandidates.removeAll { $0 == candidate }
    }

    func dismissVocabularyCandidate(_ candidate: VocabularyCorrectionDetector.Candidate) {
        dismissedVocabPairs.insert(candidate)
        vocabCandidates.removeAll { $0 == candidate }
    }

    @ViewBuilder
    var vocabularySuggestionBar: some View {
        if let candidate = vocabCandidates.first {
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: "character.book.closed")
                    .foregroundStyle(.secondary)
                Text("Always replace \u{201C}\(candidate.from)\u{201D} with \u{201C}\(candidate.to)\u{201D} in future transcripts?")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Add to Vocabulary") { addVocabularyCandidate(candidate) }
                    .buttonStyle(.link)
                    .font(.harcCaption)
                Button("This recording only") { dismissVocabularyCandidate(candidate) }
                    .buttonStyle(.link)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
    }

    func flushPendingDetailEdits(previousSelection: LibrarySelection?) {
        guard case .recording = previousSelection else { return }
        commitTitle(id: titleOwner)
        saveDetailNow()
    }

    func commitTitle(id: Int64?) {
        guard let id else { return }
        titleEdits.commit(id: id, save: { id, title in
            try await libraryVM.rename(id: id, title: title)
        }, onFailure: {
            if titleOwner != id { showNotice("A recording title couldn’t be saved. Reopen it to retry.") }
        })
    }

    func seekToVoiceIfReady() {
        guard let target = voiceSeekTime, selectedRecording?.wavPath == target.path,
              playerModel.isReady(for: URL(fileURLWithPath: target.path)) else { return }
        voiceSeekTime = nil
        Task {
            guard selectedRecording?.wavPath == target.path else { return }
            await playerModel.seek(to: Double(target.milliseconds) / 1_000, andPlay: false)
        }
    }

    // MARK: - Seek + playback highlight

    func seekToWord(atCharOffset offset: Int) {
        guard let doc = detailDocument, !editorDirty,
              let entry = doc.wordIndex.wordForPlayback(atCharOffset: offset, text: editorText) else { return }
        let wasPlaying = playerModel.isPlaying
        Task {
            await playerModel.seek(to: Double(entry.word.startMs) / 1000.0, andPlay: wasPlaying)
        }
    }

    func updatePlaybackHighlight(at time: Double) {
        guard playerModel.isPlaying, !editorDirty, transcriptSearchQuery.isEmpty,
              let doc = detailDocument, !doc.wordIndex.entries.isEmpty else { return }
        let entry = doc.wordIndex.wordAt(timeMs: Int(time * 1000))
        if entry?.range != editorHighlight {
            editorHighlight = entry?.range
        }
    }

    /// Speakers as content, not chips. "1 speaker" and "3 files" were
    /// bordered buttons tinted like tags; the file count was a storage
    /// implementation detail promoted to an affordance — the user did not
    /// create three files, Harc did (the inspector still lists them). Named
    /// avatars carry the real information and click through to renaming.
    func inspectorSummaryChips(for recording: Recording) -> some View {
        HStack(spacing: HarcSpacing.sm) {
            if !inspectorPendingSuggestions.isEmpty {
                Button {
                    inspectorOpen = true
                } label: {
                    Label(
                        Pluralize.count(inspectorPendingSuggestions.count, "speaker") + " to review",
                        systemImage: "person.crop.circle.badge.questionmark"
                    )
                    .font(.harcCaption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(Color.harc(.attention))
            }
            ForEach(speakerIndices(for: recording), id: \.self) { index in
                let name = resolvedSpeakerLabels[index] ?? "Speaker \(index + 1)"
                Button {
                    inspectorOpen = true
                } label: {
                    HStack(spacing: HarcSpacing.xs) {
                        PersonAvatar(displayName: name, size: 18)
                        Text(name)
                            .font(.harcCaption)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .help("Review speakers in Recording Details")
            }
            Spacer(minLength: 0)
        }
    }


    @ViewBuilder
    // MARK: - Find (flat text — the editor applies the highlight)

    func transcriptFindBar() -> some View {
        HStack(spacing: HarcSpacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.secondary)
            TextField("Find in transcript", text: $transcriptSearchText)
                .textFieldStyle(.roundedBorder)
                .focused($transcriptSearchFocused)
                .onSubmit { jumpToNextTranscriptMatch() }
            Text(transcriptSearchStatus)
                .font(.harcCaption.monospacedDigit())
                .foregroundStyle(Color.secondary)
                .frame(minWidth: 58, alignment: .trailing)
            Button {
                jumpToPreviousTranscriptMatch()
            } label: {
                Label("Previous match", systemImage: "chevron.up")
            }
            .labelStyle(.iconOnly)
            .disabled(transcriptSearchMatches.isEmpty)
            .help("Previous match")
            Button {
                jumpToNextTranscriptMatch()
            } label: {
                Label("Next match", systemImage: "chevron.down")
            }
            .labelStyle(.iconOnly)
            .disabled(transcriptSearchMatches.isEmpty)
            .help("Next match")
            Divider()
                .frame(height: 18)
            Button {
                jumpToSpeakerBoundary(forward: false)
            } label: {
                Label("Previous speaker", systemImage: "person.fill.turn.up.left")
            }
            .labelStyle(.iconOnly)
            .disabled(speakerBoundaries.isEmpty)
            .help("Previous speaker change (⌘↑)")
            Button {
                jumpToSpeakerBoundary(forward: true)
            } label: {
                Label("Next speaker", systemImage: "person.fill.turn.down.right")
            }
            .labelStyle(.iconOnly)
            .disabled(speakerBoundaries.isEmpty)
            .help("Next speaker change (⌘↓)")
            Button {
                transcriptSearchText = ""
                transcriptFindVisible = false
                editorHighlight = nil
            } label: {
                Label("Close find", systemImage: "xmark.circle.fill")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Close find")
        }
        .padding(HarcSpacing.md)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    func transcriptKeyboardShortcuts() -> some View {
        HStack {
            Button("Find in transcript") {
                recordingDetailSection = .transcript
                transcriptFindVisible = true
                transcriptSearchFocused = true
            }
            .keyboardShortcut("f", modifiers: [.command])
            Button("Save transcript now") {
                saveDetailNow()
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(recordingDetailSection != .transcript)
            Button("Next speaker") {
                jumpToSpeakerBoundary(forward: true)
            }
            .keyboardShortcut(.downArrow, modifiers: [.command])
            .disabled(recordingDetailSection != .transcript)
            Button("Previous speaker") {
                jumpToSpeakerBoundary(forward: false)
            }
            .keyboardShortcut(.upArrow, modifiers: [.command])
            .disabled(recordingDetailSection != .transcript)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    var transcriptSearchQuery: String {
        transcriptSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Status, both buttons and the highlight share a single search result.
    /// A delayed search cannot replace results for a new query or document.
    func updateTranscriptSearch() {
        transcriptSearchTask?.cancel()
        transcriptSearchMatches = []
        transcriptSearchIndex = 0
        let query = transcriptSearchQuery
        guard !query.isEmpty else {
            editorHighlight = nil
            return
        }
        let generation = transcriptLoadGeneration
        let revision = editorRevision
        transcriptSearchTask = Task { [text = editorText] in
            let matches = await TranscriptFind.search(in: text, query: query)
            guard !Task.isCancelled, generation == transcriptLoadGeneration,
                  revision == editorRevision, query == transcriptSearchQuery else { return }
            transcriptSearchMatches = matches
            syncFindHighlight()
        }
    }

    var transcriptSearchStatus: String {
        let matches = transcriptSearchMatches
        guard !transcriptSearchQuery.isEmpty else { return "" }
        guard !matches.isEmpty else { return "0/0" }
        return "\(min(transcriptSearchIndex + 1, matches.count))/\(matches.count)"
    }

    var activeTranscriptMatch: TranscriptSearchMatch? {
        let matches = transcriptSearchMatches
        guard !matches.isEmpty else { return nil }
        return matches[min(transcriptSearchIndex, matches.count - 1)]
    }

    func syncFindHighlight() {
        editorHighlight = activeTranscriptMatch?.range
    }

    func jumpToNextTranscriptMatch() {
        let matches = transcriptSearchMatches
        guard !matches.isEmpty else { return }
        transcriptSearchIndex = (transcriptSearchIndex + 1) % matches.count
        syncFindHighlight()
    }

    func jumpToPreviousTranscriptMatch() {
        let matches = transcriptSearchMatches
        guard !matches.isEmpty else { return }
        transcriptSearchIndex = (transcriptSearchIndex - 1 + matches.count) % matches.count
        syncFindHighlight()
    }

    func jumpToSpeakerBoundary(forward: Bool) {
        guard !speakerBoundaries.isEmpty else { return }
        let current = editorHighlight?.location ?? 0
        let target: Int?
        if forward {
            target = speakerBoundaries.first { $0 > current }
        } else {
            target = speakerBoundaries.last { $0 < current }
        }
        guard let target else { return }
        // Highlight the turn's leading line briefly-ish (until the next
        // navigation) so the jump is visible; length to end of "Name:".
        let ns = editorText as NSString
        var contentsEnd = 0
        ns.getLineStart(nil, end: nil, contentsEnd: &contentsEnd,
                        for: NSRange(location: target, length: 0))
        editorHighlight = NSRange(location: target, length: max(1, min(contentsEnd - target, 60)))
    }


    func formatTimestamp(seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds / 60) % 60
        let s = seconds % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

}
