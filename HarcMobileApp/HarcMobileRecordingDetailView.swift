import HarcClientStore
import HarcClientTransport
import HarcDomain
import HarcPresenceUI
import SwiftUI
import UIKit

private struct HarcNewRecordingActionKey: EnvironmentKey {
  static let defaultValue: @MainActor @Sendable () -> Void = {}
}

extension EnvironmentValues {
  var harcNewRecording: @MainActor @Sendable () -> Void {
    get { self[HarcNewRecordingActionKey.self] }
    set { self[HarcNewRecordingActionKey.self] = newValue }
  }
}

/// One stable surface, whether opened immediately after capture or from Library.
/// Local playback is never replaced when the matching Host projection arrives.
struct HarcMobileRecordingDetailView: View {
  @Environment(HarcMobileAppModel.self) private var model
  @Environment(\.harcNewRecording) private var newRecording
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.dismiss) private var dismiss
  let reference: HarcMobileRecordingReference
  private let initialLocal: HarcMobileLocalRecording?
  private let initialHost: LibraryRecordingSummary?
  enum Review { case metadata, notes }
  private let review: Review?
  private let match: HarcMobileLibraryCoordinator.SearchResult?
  private let searchQuery: String
  @State private var showSpeakers = false
  @State private var confirmsMetadataDismissal = false
  @State private var noteResolutionFailed = false
  @State private var cueApplied = false
  let storageExhausted: Bool
  private let done: (() -> Void)?
  private enum LeaveAction { case newRecording, done, back }
  @State private var pendingLeave: LeaveAction?
  @State private var confirmsDiscard = false
  @State private var announcedSummary = false
  @State private var announcedTranscript = false
  @State private var speakerDrafts: [UInt32: HarcMobileRecordingTextDraft] = [:]
  private enum DetailSection: String, CaseIterable {
    case notes = "Notes"
    case transcript = "Transcript"
  }
  @State private var selectedSection: DetailSection = .notes
  @State private var showsSummary = true
  @State private var detail: LibraryRecordingDetail?
  @State private var errorMessage: String?
  @State private var titleDraft = HarcMobileRecordingTextDraft()
  @State private var tagsDraft = HarcMobileRecordingTextDraft()
  @State private var notesDraft = HarcMobileRecordingTextDraft()
  @State private var newSpeakerIndex = ""
  @State private var speakerChoices: [HarcMobileSpeakerChoice] = []
  @State private var newSpeakerName = ""
  @State private var mutationMessage: String?
  @State private var isSavingMetadata = false
  @State private var localAudio: HarcMobileLocalRecordingAudioController?
  @State private var hostAudio: HarcMobileRecordingAudioController?
  @State private var retainedLocal: HarcMobileLocalRecording?
  @State private var showsMetadata = false
  @State private var notesFocused = false
  @State private var notesOverLimit = false
  @State private var composingNote = false
  @State private var notesHostBinding: String?
  @State private var showsExport = false
  @State private var pendingCopy: HarcMobilePromptCopy?
  @State private var copyUnavailable = false
  @State private var didCopyPrompt = false
  @State private var detailRequestGeneration = 0

  init(
    recording: HarcMobileLocalRecording, storageExhausted: Bool = false, done: (() -> Void)? = nil
  ) {
    reference = .origin(recording.originID)
    initialLocal = recording
    initialHost = nil
    review = nil
    match = nil
    searchQuery = ""
    self.storageExhausted = storageExhausted
    self.done = done
    _retainedLocal = State(initialValue: recording)
    _localAudio = State(
      initialValue: HarcMobileLocalRecordingAudioController(url: recording.masterFileURL))
  }

  init(coordinator: HarcMobileLibraryCoordinator, summary: LibraryRecordingSummary,
       match: HarcMobileLibraryCoordinator.SearchResult? = nil, searchQuery: String = "",
       review: Review? = nil) {
    reference =
      summary.originID.map(HarcMobileRecordingReference.origin)
      ?? .canonical(summary.canonicalID)
    initialLocal = nil
    initialHost = summary
    self.match = match
    self.review = review
    self.searchQuery = searchQuery
    _selectedSection = State(initialValue: match?.matchTimestamp != nil && review != .notes
      ? .transcript : .notes)
    storageExhausted = false
    done = nil
  }

  private var resolved: HarcMobileResolvedRecording {
    var host = model.libraryCoordinator?.recordings ?? []
    if let initialHost, !host.contains(where: { $0.canonicalID == initialHost.canonicalID }) {
      host.append(initialHost)
    }
    return reference.resolve(
      local: model.transferCoordinator?.localRecordings ?? [],
      host: host, fallbackLocal: retainedLocal ?? initialLocal)
  }

  private var localTranscriptOrigin: OriginRecordingID? {
    guard case .origin(let origin) = reference else { return nil }
    guard resolved.local?.originID == origin ||
      model.localTranscription?.hasPreview(for: origin) == true else { return nil }
    return origin
  }

  private var currentSummary: LibraryRecordingSummary? {
    if let detail, let host = resolved.host {
      return detail.summary.revision.rawValue >= host.revision.rawValue ? detail.summary : host
    }
    return detail?.summary ?? resolved.host
  }
  private var title: String {
    for candidate in [currentSummary?.title, currentSummary?.suggestedTitle] {
      if let candidate, !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return candidate
      }
    }
    return startedAt.map(HarcMobileUnifiedLibrary.fallbackTitle) ?? "Recording"
  }
  private var startedAt: Date? { resolved.local?.startedAt ?? currentSummary?.startedAt }
  private var recordingDuration: TimeInterval {
    resolved.local?.duration ?? Double(currentSummary?.canonicalAudio.totalFrames ?? 0) / 16_000
  }
  private var captureBusy: Bool {
    guard let state = model.captureCoordinator?.state else { return true }
    return !HarcMobilePostRecordingDecision.canStartNewRecording(state: state)
  }
  private var libraryIsOffline: Bool {
    if errorMessage != nil { return true }
    switch model.hostHealthCoordinator?.status {
    case .unpaired, .unavailable, .pairingRepairRequired, .none: return true
    default: break
    }
    guard let coordinator = model.libraryCoordinator else { return true }
    switch coordinator.state {
    case .offline, .failed, .cancelled, .unpaired: return true
    default: return false
    }
  }

  private var isPartial: Bool {
    storageExhausted || resolved.local?.finalizationReason == .storageExhausted
  }
  private var hasUnsavedEdits: Bool {
    titleDraft.hasUnsavedChanges || tagsDraft.hasUnsavedChanges
      || (model.recordingEdits?.hasUnpersistedNoteText(reference) == true)
      || speakerDrafts.values.contains(where: \.hasUnsavedChanges)
      || !newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var presentation: HarcMobileRecordingDetailPresentation {
    .make(
      recording: .init(local: resolved.local, host: currentSummary),
      hostHealth: model.hostHealthCoordinator?.status ?? .unpaired,
      libraryIsOffline: libraryIsOffline, summary: detail?.summaryMarkdown,
      partialRecording: isPartial)
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        detailList
          .onChange(of: notesFocused) { _, focused in
            if focused { proxy.scrollTo("notesEditor", anchor: .top) }
          }
      }
      if !notesFocused { newRecordingFooter }
    }
    .navigationTitle("Recording")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(done != nil || hasUnsavedEdits)
    .interactiveDismissDisabled(hasUnsavedEdits)
    .toolbar(.hidden, for: .tabBar)
    .background { HarcTideBackground() }
    .toolbar {
      if done != nil {
        ToolbarItem(placement: .topBarLeading) {
          Button("Done") { requestLeave(.done) }
            .accessibilityIdentifier("harc.mobile.detail.done")
        }
      } else if hasUnsavedEdits {
        ToolbarItem(placement: .topBarLeading) {
          Button("Back", systemImage: "chevron.left") { requestLeave(.back) }
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button(didCopyPrompt ? "Copied" : "Copy for Prompt") {
            Task {
              if let origin = localTranscriptOrigin {
                await model.localTranscription?.loadPreview(origin.recordingUUID)
              }
              guard scenePhase == .active else { return }
              pendingCopy = promptCopy
              copyUnavailable = pendingCopy == nil
            }
          }
          .disabled(!canCopyText)
          if resolved.local != nil {
            Button("Export audio…", systemImage: "square.and.arrow.up") {
              localAudio?.stop()
              showsExport = true
            }.disabled(captureBusy)
          }
          if currentSummary != nil {
            Button("Recording details", systemImage: "info.circle") { showsMetadata = true }
          }
          Button("Refresh", systemImage: "arrow.clockwise") { Task { await loadDetail() } }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Recording actions")
      }
    }
    .confirmationDialog(
      "Discard unsaved edits?", isPresented: $confirmsDiscard, titleVisibility: .visible
    ) {
      Button("Discard edits", role: .destructive) { performLeave() }
      Button("Keep editing", role: .cancel) { pendingLeave = nil }
    } message: {
      Text("Your recording is saved. Save your text changes before leaving to keep them.")
    }
    .onChange(of: mutationMessage) { _, message in
      if let message, UIAccessibility.isVoiceOverRunning {
        UIAccessibility.post(notification: .announcement, argument: message)
      }
    }
    .confirmationDialog(
      "Copy recording text?",
      isPresented: Binding(get: { pendingCopy != nil }, set: { if !$0 { pendingCopy = nil } }),
      titleVisibility: .visible, presenting: pendingCopy
    ) { copy in
      Button("Copy to this iPhone") { copyForPrompt(copy) }
      Button("Cancel", role: .cancel) {}
    } message: { copy in
      Text("Includes \(copy.sections). The text stays on this iPhone’s clipboard for five minutes. Pasting into another app shares it outside Harc.")
    }
    .alert("Text isn’t ready", isPresented: $copyUnavailable) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("Check the on-device transcript or refresh from your Mac, then try again.")
    }
    .sheet(isPresented: $showsMetadata) { metadataSheet }
    .sheet(isPresented: $showsExport) {
      if let local = resolved.local {
        HarcMobileLocalRecordingExportView(recording: local, title: title, isPresented: $showsExport)
      }
    }
    .refreshable { await loadDetail() }
    .task {
      preparePlayback()
      await localAudio?.prepare()
      applySearchCue()
    }
    .onChange(of: canSeek) { _, _ in applySearchCue() }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { pendingCopy = nil }
    }
    .task(id: scenePhase) {
      guard scenePhase == .active else { return }
      // Visible-only refresh with bounded backoff, including long processing.
      // Audio playback and edits are owned independently of these snapshots.
      var attempt = 0
      while !Task.isCancelled {
        await loadDetail()
        let delay = [2, 3, 5, 8, 13, 20, 30][min(attempt, 6)]
        attempt = min(attempt + 1, 6)
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      }
    }
    .onDisappear {
      detailRequestGeneration += 1
      localAudio?.stop()
      hostAudio?.stopAndRelease()
    }
  }

  private var detailList: some View {
    List {
      if review == .metadata, let detail, let coordinator = model.libraryCoordinator {
        metadataConflicts(detail, coordinator: coordinator)
      }
      Section {
        recordingHeader.listRowSeparator(.hidden)
        playbackControls
      }
      Section {
        HStack(spacing: 12) {
          sectionPicker
          if selectedSection == .notes {
            Button(showsSummary ? "Hide summary" : "Show summary",
                   systemImage: "rectangle.bottomthird.inset.filled") {
              showsSummary.toggle()
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .foregroundStyle(showsSummary ? HarcMobilePalette.actionText : Color.secondary)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("harc.mobile.detail.summary.toggle")
          }
        }
      }
      if currentSummary != nil,
         presentation.processingTitle != pendingTitle,
         (currentSummary?.processing.state != .ready || libraryIsOffline) {
        Section {
          Label(presentation.processingTitle, systemImage: presentation.processingSymbol)
            .font(.subheadline.weight(.medium))
          Text(presentation.processingMessage).font(.footnote).foregroundStyle(.secondary)
        }
      }
      if let detail, let coordinator = model.libraryCoordinator {
        hostContent(detail, coordinator: coordinator)
      } else if selectedSection == .transcript {
        if let origin = localTranscriptOrigin {
          HarcMobileLocalTranscriptSection(recordingID: origin.recordingUUID)
        } else {
          Section("Transcript") { pendingContent }
        }
      }
      // A Host snapshot can arrive mid-keystroke. Keep the native editor
      // in the same List section as the recording becomes available.
      if selectedSection == .notes {
        notesEditor
        if showsSummary { summaryAndActions }
      }
      if let errorMessage {
        Section {
          Label(errorMessage, systemImage: "wifi.slash")
            .font(.footnote).foregroundStyle(.secondary)
          Button("Refresh") { Task { await loadDetail() } }
        }
      }
    }
    .scrollContentBackground(.hidden)
    .transaction { transaction in
      if reduceMotion || dynamicTypeSize.isAccessibilitySize {
        transaction.animation = nil
        transaction.disablesAnimations = true
      }
    }
    .accessibilityIdentifier("harc.mobile.detail")
  }

  // Keep the primary action outside List's scrolling compositing surface.
  private var newRecordingFooter: some View {
    Button(action: { requestLeave(.newRecording) }) {
      HStack(spacing: 10) {
        if dynamicTypeSize.isAccessibilitySize {
          Text("New recording").font(.caption.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
        } else {
          Image(systemName: "mic.fill")
          Text("New recording")
        }
      }
      .font(done == nil ? .subheadline.weight(.semibold) : .headline)
      .multilineTextAlignment(.center)
      .padding(.horizontal, 16)
      .frame(maxWidth: .infinity, minHeight: 44)
      .foregroundStyle(done == nil ? HarcMobilePalette.actionText : HarcTideStyle.onAccent)
      .background(done == nil ? Color.clear : HarcMobilePalette.action, in: Capsule())
      .contentShape(Rectangle())
      .opacity(captureBusy ? 0.5 : 1)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("New recording")
    .disabled(captureBusy)
    .accessibilityIdentifier("harc.mobile.detail.newRecording")
    .padding(.horizontal, 20).padding(.vertical, 10)
    .background(.regularMaterial)
  }

  private var recordingHeader: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(title).font(.system(.title2, design: .rounded, weight: .bold))
        .accessibilityIdentifier("harc.mobile.detail.title")
        .accessibilityAddTraits(.isHeader)
      if let startedAt, title != HarcMobileUnifiedLibrary.fallbackTitle(startedAt: startedAt) {
        Text(startedAt.formatted(date: .abbreviated, time: .shortened))
          .font(.subheadline).foregroundStyle(.secondary)
      }
      if resolved.local != nil {
        Label("Saved on this iPhone", systemImage: "checkmark.shield.fill")
          .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
      }
      if currentSummary != nil || resolved.local?.transferState == .committed {
        Text(presentation.macAudioMessage).font(.caption).foregroundStyle(.secondary)
      }
      if isPartial {
        Label(
          "Recording stopped when storage ran out. Audio up to the last save is on this iPhone. Check free space before recording again.",
          systemImage: "exclamationmark.triangle"
        )
        .foregroundStyle(.primary)
      } else if detail?.captureNeedsReview == nil, let local = resolved.local,
        !local.discontinuities.isEmpty
      {
        Label(
          "This recording was interrupted. Review the audio before relying on it.",
          systemImage: "waveform.badge.exclamationmark"
        )
        .font(.footnote).foregroundStyle(.primary)
      }
      transferStatus
    }.padding(.vertical, 6)
  }

  @ViewBuilder private var transferStatus: some View {
    if let local = resolved.local, local.canRetryDeniedUpload {
      Text("Your Mac renewed access. This recording is still on your iPhone.").font(.footnote)
      Button("Retry sending this recording") { model.transferCoordinator?.retry(recordingUUID: local.id) }
        .disabled(model.transferCoordinator?.isCodecQualifiedForTransfers != true)
    } else if let local = resolved.local, currentSummary?.canonicalAudio.availability != .available {
      switch local.transferState {
      case .localOnly:
        if model.pairingCoordinator?.pairedHostDisplayName != nil {
          Text("Waiting to send to your Mac").font(.footnote).foregroundStyle(.secondary)
        }
      case .transferring:
        Label("Sending to your Mac…", systemImage: "arrow.up.circle")
          .font(.footnote).foregroundStyle(.secondary)
      case .committed:
        EmptyView() // Verified receipt appears once in the header.
      case .retryNeeded:
        Text("Saved here. Sending needs another try.").font(.footnote)
        Button("Retry sending") { model.transferCoordinator?.retry(recordingUUID: local.id) }
          .disabled(model.transferCoordinator?.isCodecQualifiedForTransfers != true)
      case .securityBlocked:
        Label(
          "Mac access needs review. Your audio remains on this iPhone.", systemImage: "lock.shield"
        )
        .font(.footnote).foregroundStyle(.primary)
      }
    }
  }

  private var pendingContent: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(pendingTitle, systemImage: selectedSection == .notes ? "sparkles" : "text.alignleft")
        .font(.headline)
      Text(pendingMessage).font(.subheadline).foregroundStyle(.secondary)
      if selectedSection == .notes, let origin = localTranscriptOrigin,
        model.localTranscription?.hasPreview(for: origin) == true {
        Button("Read on-device transcript") { selectedSection = .transcript }
          .accessibilityIdentifier("harc.mobile.detail.readLocalTranscript")
      }
      if localAudio != nil, !isPartial {
        Text("You can listen now or start another recording.")
          .font(.footnote).foregroundStyle(.secondary)
      }
    }.padding(.vertical, 12)
      .accessibilityIdentifier("harc.mobile.detail.pending")
  }

  private var pendingTitle: String {
    if currentSummary == nil || currentSummary?.processing.state == .ready {
      return selectedSection == .notes
        ? "Summary not available yet" : "Transcript not available yet"
    }
    return presentation.processingTitle
  }
  private var pendingMessage: String {
    if currentSummary?.processing.state == .ready, !libraryIsOffline {
      return selectedSection == .notes
        ? "A summary will appear here if one is generated on your Mac."
        : "No transcript is available from your Mac yet."
    }
    return presentation.processingMessage
  }

  private func preparePlayback() {
    if localAudio == nil, hostAudio == nil, let local = resolved.local {
      retainedLocal = local
      localAudio = HarcMobileLocalRecordingAudioController(url: local.masterFileURL)
    }
    if localAudio == nil, hostAudio == nil, let coordinator = model.libraryCoordinator,
      let summary = currentSummary, summary.canonicalAudio.availability == .available
    {
      hostAudio = HarcMobileRecordingAudioController(coordinator: coordinator, summary: summary)
      applySearchCue()
    }
  }

  private func applySearchCue() {
    guard !cueApplied, let timestamp = match?.matchTimestamp,
          timestamp.isFinite, timestamp >= 0 else { return }
    if let localAudio, localAudio.canSeek {
      localAudio.seek(to: timestamp)
    } else if let hostAudio {
      hostAudio.seek(to: timestamp)
    } else { return }
    cueApplied = true
  }

  private var playbackControls: some View {
    TimelineView(
      .animation(
        minimumInterval: reduceMotion ? 0.25 : 1.0 / 15,
        paused: scenePhase != .active)
    ) { _ in
      VStack(spacing: 16) {
        if !envelope.isEmpty, !dynamicTypeSize.isAccessibilitySize {
          HarcTideEnergyTrace(
            samples: envelope, playbackProgress: playbackTime / max(1, playbackDuration)
          )
          .frame(height: 72)
          .padding(10)
          .background(
            HarcTideStyle.deepBlue, in: RoundedRectangle(cornerRadius: HarcTideStyle.plotRadius)
          )
          .accessibilityLabel("Recorded audio energy")
        }
        HStack {
          Text(Duration.seconds(playbackTime), format: .time(pattern: .minuteSecond))
          Spacer()
          Text(Duration.seconds(playbackDuration), format: .time(pattern: .minuteSecond))
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        Slider(value: Binding(get: { playbackTime }, set: { value in seek(value) }), in: 0...max(1, playbackDuration))
          .disabled(!canSeek || captureBusy).accessibilityLabel("Playback position")
          .accessibilityValue("\(Int(playbackTime)) seconds of \(Int(playbackDuration)) seconds")
          .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: seek(playbackTime + 15)
            case .decrement: seek(playbackTime - 15)
            @unknown default: break
            }
          }
        HStack(spacing: dynamicTypeSize.isAccessibilitySize ? 12 : 32) {
          Button("Back 15 seconds", systemImage: "gobackward.15") { seek(playbackTime - 15) }
            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            .disabled(!canSeek)
          Button {
            Task {
              if let localAudio {
                await localAudio.playOrPause()
              } else {
                if let summary = currentSummary { hostAudio?.updateSummaryIfIdle(summary) }
                await hostAudio?.playOrPause()
              }
            }
          } label: {
            if dynamicTypeSize.isAccessibilitySize {
              Image(systemName: playbackSymbol)
                .font(.title.weight(.semibold))
                .frame(minWidth: 64, minHeight: 64)
                .padding(8)
            } else {
              Label(playbackLabel, systemImage: playbackSymbol)
                .font(.headline).padding(.horizontal, 16).padding(.vertical, 10)
            }
          }
          .buttonStyle(.borderedProminent).tint(HarcMobilePalette.action)
          .foregroundStyle(HarcTideStyle.onAccent)
          .accessibilityLabel(playbackLabel)
          .accessibilityIdentifier("harc.mobile.detail.play")
          .disabled(audioIsLoading || (localAudio == nil && hostAudio == nil))
          Button("Forward 15 seconds", systemImage: "goforward.15") { seek(playbackTime + 15) }
            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            .disabled(!canSeek)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .buttonStyle(.borderless).disabled(captureBusy)
        if audioIsLoading { ProgressView("Preparing audio…").font(.footnote) }
        if let audioFailure {
          VStack(alignment: .leading, spacing: 8) {
            Label("Audio couldn’t be played", systemImage: "exclamationmark.triangle")
              .font(.subheadline.weight(.medium))
            Text(
              localAudio != nil
                ? "The saved recording is still listed on this iPhone. Try again or export the audio."
                : "Your Mac’s receipt and processing status are separate from playback. Check that your Mac and its audio are available, then try again."
            )
            .font(.footnote).foregroundStyle(.secondary)
            DisclosureGroup("Playback details") {
              Text(audioFailure).font(.footnote).textSelection(.enabled)
            }
          }
        } else if localAudio == nil && hostAudio == nil {
          Text("Audio is not available for playback yet. Its last reported status is shown above.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if captureBusy {
          Text("Playback is paused while recording.").font(.caption).foregroundStyle(.secondary)
        }
      }.padding(.vertical, 8)
    }
  }
  private var playbackLabel: String {
    isPlaying ? "Pause" : (audioFailure == nil ? "Play" : "Try audio again")
  }
  private var playbackSymbol: String {
    isPlaying ? "pause.fill" : (audioFailure == nil ? "play.fill" : "arrow.clockwise")
  }
  private var playbackTime: TimeInterval {
    let time = localAudio?.currentTime ?? hostAudio?.currentTime ?? 0
    return time.isFinite ? min(playbackDuration, max(0, time)) : 0
  }
  private var playbackDuration: TimeInterval {
    let measured = localAudio?.duration ?? hostAudio?.duration ?? 0
    return measured.isFinite && measured > 0 ? measured : (recordingDuration.isFinite ? max(0, recordingDuration) : 0)
  }
  private var envelope: [Float] { localAudio?.envelope ?? hostAudio?.envelope ?? [] }
  private var canSeek: Bool { localAudio?.canSeek ?? hostAudio?.canSeek ?? false }
  private var isPlaying: Bool { localAudio?.state == .playing || hostAudio?.state == .playing }
  private var audioIsLoading: Bool {
    localAudio?.state == .loading || hostAudio?.state == .downloading
  }
  private var audioFailure: String? {
    if case .failed(let message) = localAudio?.state { return message }
    if case .failed(let message) = hostAudio?.state { return message }
    return nil
  }
  private func seek(_ time: TimeInterval) {
    if let localAudio { localAudio.seek(to: time) } else { hostAudio?.seek(to: time) }
  }

  @ViewBuilder
  private func hostContent(
    _ detail: LibraryRecordingDetail, coordinator: HarcMobileLibraryCoordinator
  ) -> some View {
    if detail.captureNeedsReview {
      Section("Capture quality") {
        Label(
          "Some audio may be missing. Review this recording before relying on it.",
          systemImage: "exclamationmark.triangle"
        )
        .accessibilityIdentifier("harc.mobile.captureIntegrityWarning")
      }
    }
    if !detail.discontinuities.isEmpty {
      Section("Capture interruptions") {
        ForEach(
          Array(detail.discontinuities.enumerated()),
          id: \.offset
        ) { _, discontinuity in
          VStack(alignment: .leading, spacing: 4) {
            Label(
              Self.discontinuityText(
                discontinuity.reason
              ),
              systemImage:
                "waveform.badge.exclamationmark"
            )
            Text(
              discontinuity.wallTime,
              format: .dateTime
                .month().day().hour().minute()
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if let routeChange = Self.routeChangeText(
              discontinuity
            ) {
              Text(routeChange)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    if isSavingMetadata || mutationMessage != nil {
      Section("Edit status") {
        if isSavingMetadata { ProgressView("Signing and sending…") }
        if let mutationMessage { Text(mutationMessage).font(.footnote).foregroundStyle(.secondary) }
      }
    }
    if review != .metadata {
      metadataConflicts(detail, coordinator: coordinator)
    }
    if selectedSection == .transcript, let match, let timestamp = match.matchTimestamp {
      Section("Search result · \(HarcMobileRecordingFormatting.duration(timestamp))") {
        if let snippet = match.snippets.first {
          Text(HarcMobileRecordingFormatting.highlighted(snippet, query: searchQuery))
            .textSelection(.enabled)
        }
        Button("Go to matching audio") {
          cueApplied = false
          applySearchCue()
        }
        .disabled(captureBusy || (localAudio == nil && hostAudio == nil))
      }
    }
    if selectedSection == .transcript, let transcript = detail.transcriptText,
      !transcript.isEmpty
    {
      Section("Transcript from your Mac") {
        Text(
          SpeakerTranscriptLabelProjector.project(
            transcript,
            labels: detail.speakerLabels
          )
        )
        .textSelection(.enabled)
      }
    }
    if selectedSection == .transcript, detail.transcriptText?.isEmpty != false {
      if let origin = localTranscriptOrigin {
        HarcMobileLocalTranscriptSection(recordingID: origin.recordingUUID)
      } else {
        pendingContent
      }
    }
    if selectedSection == .transcript, !detail.speakerLabels.isEmpty || !speakerChoices.isEmpty ||
        !newSpeakerName.isEmpty || speakerDrafts.values.contains(where: \.hasUnsavedChanges) {
      speakerEditor(detail, coordinator: coordinator)
    }
  }

  @ViewBuilder private var summaryAndActions: some View {
    if let summary = detail?.summaryMarkdown, !summary.isEmpty {
      Section {
        Text(summary).textSelection(.enabled)
      } header: {
        Label("Harc summary", systemImage: "sparkles")
      }
    } else {
      Section { pendingContent }
    }
    if let actions = detail?.actionItemsMarkdown, !actions.isEmpty {
      actionItems(actions)
    }
  }

  private func actionItems(_ markdown: String) -> some View {
    let rows = RecordingNoteAction.parse(markdown)
    let edits = model.recordingEdits
    let tasks = RecordingNotesMarkdown.tasks(in: edits?.text(for: reference) ?? "")
    return Section("Action items") {
      if rows.isEmpty {
        Text(markdown).textSelection(.enabled)
      } else {
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            if row.canAdd {
              Image(systemName: row.done ? "checkmark.square" : "square")
                .foregroundStyle(.secondary)
                .accessibilityLabel(row.done ? "Completed" : "Open")
            }
            Text(row.noteTask).textSelection(.enabled)
            if row.canAdd, let edits, let binding = notesHostBinding,
               edits.status(for: reference) != .differentMac, edits.status(for: reference) != .conflict {
              let copied = tasks.contains(row.noteTask)
              Spacer(minLength: 0)
              Button {
                guard !composingNote else { return }
                notesOverLimit = edits.addAction(row, for: reference, expectedBinding: binding) == .overLimit
              } label: {
                Image(systemName: copied ? "checkmark" : "plus")
                  .frame(minWidth: 44, minHeight: 44)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.borderless)
              .disabled(copied || composingNote)
              .accessibilityLabel(copied ? "Added to notes" : "Add to notes")
              .accessibilityValue(row.noteTask)
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private func speakerEditor(_ detail: LibraryRecordingDetail, coordinator: HarcMobileLibraryCoordinator) -> some View {
    Section {
      DisclosureGroup("Manage speakers", isExpanded: $showSpeakers) {
        Text("A display name labels this recording. Confirm a person only if you recognize their voice.")
          .font(.footnote).foregroundStyle(.secondary)
        if detail.speakerLabels.isEmpty {
          Text("No speaker labels are available yet.")
            .foregroundStyle(.secondary)
        } else {
          ForEach(
            detail.speakerLabels,
            id: \.speakerIndex
          ) { label in
            HarcMobileSpeakerLabelEditor(
              label: label,
              displayName: speakerBinding(label, summary: detail.summary),
              profiles: coordinator.recognitionPack?.profiles ?? [],
              isSaving: isSavingMetadata,
              onSave: { displayName in
                submitMetadata(
                  .setSpeakerLabel(
                    index: label.speakerIndex,
                    displayName: displayName
                  ), expectedSummary: speakerDrafts[label.speakerIndex]?.baselineSummary
                )
              },
              onAssign: { personID in
                submitMetadata(
                  .assignSpeakerIdentity(
                    index: label.speakerIndex,
                    personID: personID
                  )
                )
              }
            )

          }
        }
        let missingDraftIndexes = speakerDrafts.keys.filter { index in
          !detail.speakerLabels.contains { $0.speakerIndex == index }
            && speakerDrafts[index]?.hasUnsavedChanges == true
        }.sorted()
        ForEach(missingDraftIndexes, id: \.self) { index in
          VStack(alignment: .leading, spacing: 8) {
            Text(
              "\(HarcMobileRecordingFormatting.speaker(index)) is no longer listed on your Mac. Your unsaved name is kept here."
            )
            .font(.footnote).foregroundStyle(.secondary)
            TextField(
              "\(HarcMobileRecordingFormatting.speaker(index)) name",
              text: Binding(
                get: { speakerDrafts[index]?.text ?? "" },
                set: { speakerDrafts[index]?.text = $0 }
              ))
            Button("Save speaker name") {
              let name =
                speakerDrafts[index]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
              submitMetadata(
                .setSpeakerLabel(index: index, displayName: name.isEmpty ? nil : name),
                expectedSummary: speakerDrafts[index]?.baselineSummary)
            }.disabled(isSavingMetadata)
          }
        }
        if !speakerChoices.isEmpty || !newSpeakerName.isEmpty {
          Picker("Voice", selection: $newSpeakerIndex) {
            Text("Choose a speaker").tag("")
            ForEach(speakerChoices) { choice in
              Text(HarcMobileRecordingFormatting.speaker(choice.id)).tag(String(choice.id))
            }
          }
          let choice = speakerChoices.first { String($0.id) == newSpeakerIndex }
          if let choice, !choice.example.isEmpty {
            Text(choice.example).font(.callout).foregroundStyle(.secondary)
          }
          TextField("Speaker display name", text: $newSpeakerName)
          Button("Add speaker label") {
            guard let choice else { return }
            let name = newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines)
            submitMetadata(.setSpeakerLabel(index: choice.id, displayName: name), addingSpeaker: true)
          }
          .disabled(choice == nil || newSpeakerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingMetadata)
        }
      }
    }
  }

  @ViewBuilder
  private func metadataConflicts(_ detail: LibraryRecordingDetail, coordinator: HarcMobileLibraryCoordinator) -> some View {
    let visibleConflicts = coordinator.conflicts.filter {
      $0.canonicalRecordingID == detail.summary.canonicalID
        && (try? coordinator.mutationKind(for: $0)) != .setNotes
    }
    if !visibleConflicts.isEmpty {
      Section("Edit conflicts") {
        ForEach(visibleConflicts, id: \.conflictID) { conflict in
          VStack(alignment: .leading, spacing: 6) {
            if let values = try? coordinator.conflictValues(for: conflict, detail: detail) {
              Text(values.field).font(.headline)
              Text("On this iPhone").font(.subheadline.weight(.medium))
              Text(values.local).textSelection(.enabled)
              Text("On your Mac").font(.subheadline.weight(.medium))
              Text(values.host).textSelection(.enabled)
              Text("Select and copy any text you need before replacing your change.")
                .font(.footnote).foregroundStyle(.secondary)
              Button("Use Mac value") { acceptHostConflict(conflict, reviewed: detail) }
                .disabled(isSavingMetadata)
            } else {
              Text("Reconnect to your Mac and refresh to compare this change.")
              Button("Refresh recording") { Task { await loadDetail() } }
            }
          }
        }
      }
    }
  }

  @ViewBuilder private var sectionPicker: some View {
    if dynamicTypeSize.isAccessibilitySize {
      Menu {
        ForEach(DetailSection.allCases, id: \.self) { section in
          Button(section.rawValue) { selectedSection = section }
        }
      } label: {
        Label(selectedSection.rawValue, systemImage: "chevron.up.chevron.down")
          .font(.headline).frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 8)
      }
      .accessibilityLabel("View \(selectedSection.rawValue)")
      .accessibilityIdentifier("harc.mobile.detail.sections")
    } else {
      Picker("Sections", selection: $selectedSection) {
        ForEach(DetailSection.allCases, id: \.self) { section in
          Text(section.rawValue).tag(section)
        }
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("harc.mobile.detail.sections")
    }
  }

  private func requestLeave(_ action: LeaveAction) {
    pendingLeave = action
    Task {
      await model.recordingEdits?.flushNotes()
      if hasUnsavedEdits { confirmsDiscard = true } else { performLeave() }
    }
  }
  private func performLeave() {
    let action = pendingLeave
    pendingLeave = nil
    switch action {
    case .newRecording: newRecording()
    case .done: done?()
    case .back: dismiss()
    case .none: break
    }
  }
  private func speakerBinding(_ label: SpeakerLabel, summary: LibraryRecordingSummary) -> Binding<
    String
  > {
    Binding(
      get: { speakerDrafts[label.speakerIndex]?.text ?? label.displayName },
      set: { value in
        var draft = speakerDrafts[label.speakerIndex] ?? HarcMobileRecordingTextDraft()
        draft.receive(text: label.displayName, summary: summary)
        draft.text = value
        speakerDrafts[label.speakerIndex] = draft
      })
  }

  private var availableNotes: String? {
    guard model.recordingEdits?.status(for: reference) != .differentMac else { return nil }
    return model.recordingEdits?.entries[reference]?.notes.text ?? detail?.notesMarkdown
  }

  private var canCopyText: Bool {
    if let origin = localTranscriptOrigin, model.localTranscription?.hasPreview(for: origin) == true {
      return true
    }
    return [detail?.summaryMarkdown, detail?.actionItemsMarkdown, detail?.transcriptText, availableNotes]
      .contains { $0?.isEmpty == false }
  }

  private var promptCopy: HarcMobilePromptCopy? {
    var localText: String?
    if let origin = localTranscriptOrigin,
       case .ready(let transcript) = model.localTranscription?.states[origin.recordingUUID] {
      localText = transcript.text
    }
    return HarcMobilePromptCopy(title: title, detail: detail, notes: availableNotes, localText: localText)
  }

  private func copyForPrompt(_ copy: HarcMobilePromptCopy) {
    guard scenePhase == .active else { return }
    UIPasteboard.general.setItems(
      [["public.utf8-plain-text": copy.text]],
      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(300)])
    didCopyPrompt = true
    Task {
      try? await Task.sleep(for: .seconds(2))
      didCopyPrompt = false
    }
  }

  private var dirtyMetadata: Bool {
    titleDraft.hasUnsavedChanges || tagsDraft.hasUnsavedChanges
  }

  private var metadataSheet: some View {
    NavigationStack {
      Form {
        if detail == nil {
          Section("Saved information") {
            LabeledContent("Title", value: title)
            LabeledContent("Tags", value: currentSummary?.tags.joined(separator: ", ") ?? "")
            Text("Connect to your Mac to load the latest version before editing.")
              .font(.footnote)
            Button("Try again") { Task { await loadDetail() } }
          }
        } else {
          Section("Title") {
            TextField("Title", text: $titleDraft.text)
            Button("Save title") {
              submitMetadata(.setTitle(titleDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : titleDraft.text))
            }.disabled(isSavingMetadata || !titleDraft.hasUnsavedChanges)
          }
          Section("Tags") {
            TextField("Tags separated by commas", text: $tagsDraft.text)
            Button("Save tags") {
              submitMetadata(.replaceTags(tagsDraft.text.split(separator: ",").map(String.init)))
            }.disabled(isSavingMetadata || !tagsDraft.hasUnsavedChanges)
          }
          if isSavingMetadata { ProgressView("Saving changes…") }
          if let mutationMessage { Text(mutationMessage).font(.footnote) }
        }
      }
      .navigationTitle("Recording details")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            if dirtyMetadata { confirmsMetadataDismissal = true }
            else { showsMetadata = false }
          }.disabled(isSavingMetadata)
        }
      }
      .confirmationDialog("Keep editing?", isPresented: $confirmsMetadataDismissal, titleVisibility: .visible) {
        Button("Discard unsaved changes", role: .destructive) {
          titleDraft.discardUnsavedChanges()
          tagsDraft.discardUnsavedChanges()
          showsMetadata = false
        }
        Button("Keep editing", role: .cancel) {}
      }
    }
    .interactiveDismissDisabled(dirtyMetadata || isSavingMetadata)
  }

  private func acceptHostConflict(_ conflict: VisibleLibraryConflict, reviewed: LibraryRecordingDetail) {
    guard let coordinator = model.libraryCoordinator, !isSavingMetadata else { return }
    let titleAtAcceptance = titleDraft.text
    let tagsAtAcceptance = tagsDraft.text
    let notesAtAcceptance = notesDraft.text
    let speakersAtAcceptance = speakerDrafts.mapValues(\.text)
    isSavingMetadata = true
    Task {
      defer { isSavingMetadata = false }
      do {
        let binding = try coordinator.recordingEditBinding()
        let kind = try coordinator.mutationKind(for: conflict)
        let speakerIndex = try coordinator.conflictingSpeakerIndex(for: conflict)
        let fresh = try await coordinator.recordingDetail(
          canonicalID: conflict.canonicalRecordingID)
        guard try coordinator.recordingEditBinding() == binding,
              fresh.summary.revision == reviewed.summary.revision,
              fresh.summary.canonicalID == reviewed.summary.canonicalID,
              let shown = try coordinator.conflictValues(for: conflict, detail: reviewed),
              let latest = try coordinator.conflictValues(for: conflict, detail: fresh),
              shown.host == latest.host, shown.local == latest.local else {
          mutationMessage = "Your Mac changed again. Review both versions before choosing."
          await loadDetail()
          return
        }
        try coordinator.acceptHostValue(for: conflict)
        switch kind {
        case .setTitle:
          titleDraft.acceptHostValue(
            submittedEditorText: titleAtAcceptance, summary: fresh.summary,
            serverText: fresh.summary.title ?? "")
        case .setTags:
          tagsDraft.acceptHostValue(
            submittedEditorText: tagsAtAcceptance, summary: fresh.summary,
            serverText: fresh.summary.tags.joined(separator: ", "))
        case .setNotes:
          notesDraft.acceptHostValue(
            submittedEditorText: notesAtAcceptance, summary: fresh.summary,
            serverText: fresh.notesMarkdown ?? "")
        case .setSpeakerLabel:
          if let index = speakerIndex, let submitted = speakersAtAcceptance[index] {
            speakerDrafts[index]?.acceptHostValue(
              submittedEditorText: submitted, summary: fresh.summary,
              serverText: fresh.speakerLabels.first { $0.speakerIndex == index }?.displayName ?? "")
          }
        default: break
        }
        mutationMessage =
          "Conflicting edit dismissed using your Mac’s value. Any newer typing is kept."
        await loadDetail()
      } catch {
        mutationMessage = "Couldn’t resolve this edit with your Mac. Your text is unchanged."
      }
    }
  }

  private func submitMetadata(
    _ mutation: HarcMobileMetadataMutation, expectedSummary: LibraryRecordingSummary? = nil,
    addingSpeaker: Bool = false
  ) {
    guard let coordinator = model.libraryCoordinator,
      let current = detail?.summary,
      !isSavingMetadata
    else {
      mutationMessage = "Wait for the current save or reconnect to your Mac, then try again."
      return
    }
    let alreadyQueued: Bool
    switch mutation {
    case .setTitle: alreadyQueued = titleDraft.hasQueuedSubmission
    case .replaceTags: alreadyQueued = tagsDraft.hasQueuedSubmission
    case .setNotesMarkdown: alreadyQueued = notesDraft.hasQueuedSubmission
    case .setSpeakerLabel(let index, _):
      alreadyQueued = speakerDrafts[index]?.hasQueuedSubmission == true
    default: alreadyQueued = false
    }
    guard !alreadyQueued else {
      mutationMessage =
        "Your previous edit is waiting for your Mac. Your newer typing is kept here; save it after that edit syncs or its conflict is resolved."
      return
    }
    let baseline: LibraryRecordingSummary
    let submittedText: String?
    switch mutation {
    case .setTitle:
      baseline = titleDraft.baselineSummary ?? current
      submittedText = titleDraft.text
    case .replaceTags:
      baseline = tagsDraft.baselineSummary ?? current
      submittedText = tagsDraft.text
    case .setNotesMarkdown:
      baseline = notesDraft.baselineSummary ?? current
      submittedText = notesDraft.text
    case .setSpeakerLabel(let index, _):
      baseline = expectedSummary ?? current
      submittedText = speakerDrafts[index]?.text
    default:
      baseline = expectedSummary ?? current
      submittedText = nil
    }
    let expectedServerText: String?
    switch mutation {
    case .setTitle(let value), .setNotesMarkdown(let value): expectedServerText = value ?? ""
    case .replaceTags(let values):
      expectedServerText = Array(
        Set(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
          .filter { !$0.isEmpty }
      ).sorted().joined(separator: ", ")
    case .setSpeakerLabel(_, let value): expectedServerText = value ?? ""
    default: expectedServerText = nil
    }
    let submittedSpeakerIndex = newSpeakerIndex
    let submittedSpeakerName = newSpeakerName
    isSavingMetadata = true
    mutationMessage = nil
    Task {
      defer { isSavingMetadata = false }
      do {
        let submission = try await coordinator.submitMetadataMutationWithOperationID(
          summary: baseline,
          mutation: mutation
        )
        let outcome = submission.outcome
        if addingSpeaker, outcome == .applied || outcome == .queuedOffline,
          newSpeakerIndex == submittedSpeakerIndex, newSpeakerName == submittedSpeakerName
        {
          newSpeakerIndex = ""
          newSpeakerName = ""
        }
        switch outcome {
        case .applied:
          mutationMessage = "Saved on your Mac."
          if let submittedText,
            let saved = try? await coordinator.recordingDetail(canonicalID: baseline.canonicalID)
          {
            switch mutation {
            case .setTitle:
              titleDraft.acceptSaved(
                submitted: submittedText, summary: saved.summary,
                serverText: saved.summary.title ?? "", expectedServerText: expectedServerText)
            case .replaceTags:
              tagsDraft.acceptSaved(
                submitted: submittedText, summary: saved.summary,
                serverText: saved.summary.tags.joined(separator: ", "),
                expectedServerText: expectedServerText)
            case .setNotesMarkdown:
              notesDraft.acceptSaved(
                submitted: submittedText, summary: saved.summary,
                serverText: saved.notesMarkdown ?? "", expectedServerText: expectedServerText)
            case .setSpeakerLabel(let index, _):
              speakerDrafts[index]?.acceptSaved(
                submitted: submittedText, summary: saved.summary,
                serverText: saved.speakerLabels.first { $0.speakerIndex == index }?.displayName
                  ?? "", expectedServerText: expectedServerText)
            default: break
            }
          }
          await loadDetail()
        case .queuedOffline:
          if let submittedText {
            switch mutation {
            case .setTitle(let value):
              titleDraft.markQueued(
                submitted: submittedText, expectedServerText: value ?? "",
                operationID: submission.operationID)
            case .replaceTags(let values):
              let normalized = Array(
                Set(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                  .filter { !$0.isEmpty }
              ).sorted().joined(separator: ", ")
              tagsDraft.markQueued(
                submitted: submittedText, expectedServerText: normalized,
                operationID: submission.operationID)
            case .setNotesMarkdown(let value):
              notesDraft.markQueued(
                submitted: submittedText, expectedServerText: value ?? "",
                operationID: submission.operationID)
            case .setSpeakerLabel(let index, let value):
              speakerDrafts[index]?.markQueued(
                submitted: submittedText, expectedServerText: value ?? "",
                operationID: submission.operationID)
            default: break
            }
          }
          mutationMessage =
            "Saved on this iPhone. Harc will retry when your Mac is online."
        case .conflict:
          mutationMessage =
            "Your Mac has a newer version. Review the changes in Library."
        }
      } catch {
        mutationMessage = HarcTransportErrorDiagnostic.describe(error).userFacingMessage
      }
    }
  }

  @ViewBuilder private var notesEditor: some View {
    Section {
      if let edits = model.recordingEdits, edits.isReady {
        HarcMobileNotesEditor(
          text: Binding(get: { edits.text(for: reference) },
                        set: { edits.editNotes($0, for: reference) }),
          focused: $notesFocused, overLimit: $notesOverLimit, composing: $composingNote
        )
        .id("notesEditor")
        .onDisappear {
          notesFocused = false
          composingNote = false
        }
        if notesOverLimit {
          Label("These notes are full. Shorten the text before adding more.", systemImage: "exclamationmark.triangle")
            .font(.footnote)
        }
        Text(edits.status(for: reference).label)
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("harc.mobile.detail.notes.status")
        if edits.status(for: reference) == .saveFailed {
          Button("Try saving again") { edits.retrySaving() }
        }
        if edits.status(for: reference) == .differentMac {
          Text("These notes belong to your previous Mac pairing. They remain saved on this iPhone.").font(.footnote)
        }
        if edits.status(for: reference) == .conflict {
          Text("Compare both versions. Select and copy any text you want to keep before replacing a version.")
            .font(.footnote)
          Text("On this iPhone").font(.headline)
          Text(edits.text(for: reference)).textSelection(.enabled)
          Text("On your Mac").font(.headline)
          Text(edits.macNotesForConflict(reference) ?? "No notes on Mac")
            .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
          Button("Keep iPhone notes") {
            noteResolutionFailed = !edits.resolveNotes(reference, useMac: false)
          }
          Button("Use Mac notes", role: .destructive) {
            noteResolutionFailed = !edits.resolveNotes(reference, useMac: true)
          }
          if noteResolutionFailed {
            Text("Couldn’t resolve these notes. Reconnect to your Mac and try again.")
              .font(.footnote)
          }
        }
      } else if model.recordingEdits?.restoreError == true {
        Text("Couldn’t open saved notes. Your existing notes have been kept.")
      } else {
        ProgressView("Opening notes…")
      }
    } header: { Text("Notes") } footer: {
      Text("Saves on this iPhone as you type. Syncs when your Mac is available.")
    }
  }

  private func loadDetail() async {
    detailRequestGeneration += 1
    let generation = detailRequestGeneration
    if case .origin(let origin) = reference {
      model.transferCoordinator?.refreshLocalRecording(origin)
    }
    model.libraryCoordinator?.refresh()
    guard let coordinator = model.libraryCoordinator, let summary = resolved.host else { return }
    do {
      let binding = try coordinator.recordingEditBinding()
      let loaded = try await coordinator.recordingDetail(canonicalID: summary.canonicalID)
      guard !Task.isCancelled, generation == detailRequestGeneration,
        try coordinator.recordingEditBinding() == binding,
        loaded.summary.canonicalID == summary.canonicalID,
        loaded.summary.originID == summary.originID
      else { return }
      if let previous = detail,
        loaded.summary.revision.rawValue < previous.summary.revision.rawValue
      {
        return
      }
      let pending = try? coordinator.pendingMetadataOperationIDs()
      titleDraft.receive(
        text: loaded.summary.title ?? "", summary: loaded.summary, pendingOperations: pending)
      tagsDraft.receive(
        text: loaded.summary.tags.joined(separator: ", "), summary: loaded.summary,
        pendingOperations: pending)
      let observed = model.recordingEdits?.observe(loaded, reference: reference, expectedBinding: binding)
      notesHostBinding = observed == true ? binding : nil
      model.recordingEdits?.synchronize()
      for label in loaded.speakerLabels {
        var draft = speakerDrafts[label.speakerIndex] ?? HarcMobileRecordingTextDraft()
        draft.receive(text: label.displayName, summary: loaded.summary, pendingOperations: pending)
        speakerDrafts[label.speakerIndex] = draft
      }
      let presentSpeakerIndexes = Set(loaded.speakerLabels.map(\.speakerIndex))
      for index in Array(speakerDrafts.keys) where !presentSpeakerIndexes.contains(index) {
        speakerDrafts[index]?.receive(text: "", summary: loaded.summary, pendingOperations: pending)
      }
      // A later Mac edit can overtake our acknowledged value before this GET.
      // Only exact durable operation completion clears a pending marker; retain
      // the original baseline so any newer local edit takes the conflict path.
      if let pending {
        titleDraft.reconcilePendingOperations(pending)
        tagsDraft.reconcilePendingOperations(pending)
        notesDraft.reconcilePendingOperations(pending)
        for index in Array(speakerDrafts.keys) {
          speakerDrafts[index]?.reconcilePendingOperations(pending)
        }
      }
      if UIAccessibility.isVoiceOverRunning {
        if !announcedSummary, loaded.summaryMarkdown?.isEmpty == false {
          UIAccessibility.post(notification: .announcement, argument: "Summary ready")
          announcedSummary = true
          announcedTranscript = loaded.transcriptText?.isEmpty == false
        } else if !announcedTranscript, loaded.transcriptText?.isEmpty == false {
          UIAccessibility.post(notification: .announcement, argument: "Transcript ready")
          announcedTranscript = true
        }
      }
      if loaded.transcriptText != detail?.transcriptText || loaded.speakerLabels != detail?.speakerLabels {
        speakerChoices = HarcMobileSpeakerChoice.choices(in: loaded.transcriptText, excluding: loaded.speakerLabels)
      }
      detail = loaded
      hostAudio?.updateSummaryIfIdle(loaded.summary)
      errorMessage = nil
      preparePlayback()
    } catch {
      guard !Task.isCancelled, generation == detailRequestGeneration else { return }
      errorMessage = "Couldn’t refresh recording text from your Mac. Your saved audio is unchanged."
    }
  }

  private static func discontinuityText(
    _ reason: CaptureDiscontinuityReason
  ) -> String {
    switch reason {
    case .interruptionBegan: "Audio interruption began"
    case .interruptionEnded: "Audio interruption ended"
    case .routeChanged: "Microphone route changed"
    case .engineConfigurationChanged: "Audio configuration changed"
    case .mediaServicesLost: "iOS audio services were lost"
    case .mediaServicesReset: "iOS audio services reset"
    case .writerFailure: "Local audio writer failed"
    case .bufferOverrun: "Audio buffer overrun"
    case .recovery: "Durable recording recovery"
    }
  }

  private static func routeChangeText(
    _ discontinuity: CaptureDiscontinuity
  ) -> String? {
    let oldName =
      discontinuity.oldRoute?.name
      ?? discontinuity.oldRoute?.identifier
    let newName =
      discontinuity.newRoute?.name
      ?? discontinuity.newRoute?.identifier
    return switch (oldName, newName) {
    case (.some(let old), .some(let new)):
      "\(old) → \(new)"
    case (.some(let old), .none):
      "Previous route: \(old)"
    case (.none, .some(let new)):
      "New route: \(new)"
    case (.none, .none):
      nil
    }
  }

}
