import AVFAudio
import HarcDomain
import HarcPresenceUI
import Observation
import SwiftUI
import UIKit

struct HarcMobileRootView: View {
    private enum RootTab: Hashable {
        case record
        case library
        case search
    }

    @Environment(HarcMobileAppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selectedTab: RootTab = .record
    @State private var showsSyncStatus = false
    @State private var showsSetupAndSync = false
    @State private var captureAccessoryStartedAt: Date?
    @State private var libraryQuery = ""
    @State private var libraryDay: Date?
    @State private var projectionDate = Date.now
    @State private var libraryProjector = HarcMobileLibraryProjector()
    @State private var unifiedLibraryGroups: [HarcMobileUnifiedLibraryGroup] = []
    @State private var presentedRecording: HarcMobileLocalRecording?
    @State private var presentedRecordingWasPartial = false

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab(value: RootTab.record) {
                NavigationStack {
                    recordingView
                        .toolbar(.hidden, for: .navigationBar)
                }
            } label: {
                HarcMobileRecordTabLabel(
                    startedAt: model.captureCoordinator?.startedAt
                )
            }

            Tab(
                "Library",
                systemImage: "rectangle.stack",
                value: RootTab.library
            ) {
                NavigationStack {
                    libraryView
                        .navigationTitle("Library")
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                hostPill
                            }
                        }
                }
            }

            Tab(value: RootTab.search, role: .search) {
                NavigationStack {
                    librarySearchTab
                        .navigationTitle("Search")
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) { hostPill }
                        }
                }
                .accessibilityIdentifier(HarcMobileAccessibilityID.searchTab)
            }
        }
        .tint(recordTabTint)
        .accessibilityIdentifier(HarcMobileAccessibilityID.root)
        .harcMobileCaptureAccessory(isEnabled: showsCaptureAccessory) {
            if showsCaptureAccessory, let outcome = captureOutcome {
                Button {
                    presentFinishedRecording(model.captureCoordinator?.state, requested: true)
                    if presentedRecording == nil { selectedTab = .record }
                } label: {
                    Label(outcome, systemImage: "chevron.right.circle")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("harc.mobile.capture.outcome")
            } else if showsCaptureAccessory,
                      let coordinator = model.captureCoordinator,
                      let startedAt = captureAccessoryStartedAt {
                HarcMobileCaptureAccessory(
                    startedAt: startedAt,
                    title: captureAccessoryTitle(startedAt: startedAt),
                    isStopping: coordinator.state == .stopping,
                    openRecording: { selectedTab = .record },
                    stop: { coordinator.stop() }
                )
            }
        }
        .onChange(
            of: model.captureCoordinator?.state,
            initial: true
        ) { _, state in
            switch state {
            case .recording(let startedAt):
                captureAccessoryStartedAt = startedAt
            case .stopping:
                break
            default:
                captureAccessoryStartedAt = nil
            }
            if selectedTab == .record { presentFinishedRecording(state) }
        }
        .onChange(of: model.libraryCoordinator?.lastUpdatedAt) { _, _ in
            model.recordingEdits?.synchronize()
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .record { presentFinishedRecording(model.captureCoordinator?.state) }
        }
        .environment(\.harcNewRecording, startNewRecording)
        .fullScreenCover(item: $presentedRecording, onDismiss: {
            switch model.captureCoordinator?.state {
            case .saved, .storageExhausted:
                model.captureCoordinator?.resetTerminalState()
            default: break
            }
        }) { recording in
            NavigationStack {
                HarcMobileRecordingDetailView(recording: recording, storageExhausted: presentedRecordingWasPartial,
                                             done: { presentedRecording = nil })
            }
            .environment(\.harcNewRecording, startNewRecording)
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.protectedDataDidBecomeAvailableNotification
            )
        ) { _ in
            Task { await model.retryAfterProtectedDataBecomesAvailable() }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.protectedDataWillBecomeUnavailableNotification
            )
        ) { _ in
            model.protectedDataWillBecomeUnavailable()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.didBecomeActiveNotification
            )
        ) { _ in
            model.applicationDidBecomeActive()
            if model.captureCoordinator?.state == .microphoneDenied,
               AVAudioApplication.shared.recordPermission == .granted {
                model.captureCoordinator?.resetTerminalState()
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.willResignActiveNotification
            )
        ) { _ in
            model.applicationWillResignActive()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.didEnterBackgroundNotification
            )
        ) { _ in
            if let coordinator = model.pairingCoordinator {
                coordinator.cancelPairing(coordinator.window)
            }
            model.applicationWillResignActive()
        }
        .sheet(isPresented: $showsSetupAndSync) {
            HarcMobileSetupAndSyncView()
        }
        .sheet(isPresented: $showsSyncStatus) {
            NavigationStack {
                HarcMobileSendingToMacView(setupDestination: .sheet)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsSyncStatus = false }
                        }
                    }
            }
        }
    }

    private func startNewRecording() {
        guard let capture = model.captureCoordinator,
              HarcMobilePostRecordingDecision.canStartNewRecording(state: capture.state) else { return }
        presentedRecording = nil
        showsSyncStatus = false
        showsSetupAndSync = false
        selectedTab = .record
        capture.resetTerminalState()
        Task { await capture.start() }
    }

    private var captureOutcome: String? {
        switch model.captureCoordinator?.state {
        case .saved: "Saved · Open"
        case .storageExhausted: "Part saved · Open"
        case .failed: "Recording issue · Review"
        default: nil
        }
    }

    private func presentFinishedRecording(
        _ state: HarcMobileCaptureCoordinator.State?, requested: Bool = false
    ) {
        guard presentedRecording == nil, let state,
              let id = HarcMobilePostRecordingDecision.autoOpenSavedRecording(
                state: state, isRecordTab: requested || selectedTab == .record
              ) else { return }
        if case .storageExhausted = state { presentedRecordingWasPartial = true }
        else { presentedRecordingWasPartial = false }
        presentedRecording = model.transferCoordinator?.localRecordings.first { $0.id == id }
    }

    private var hostPillPresentation: HarcMobileHostPillPresentation {
#if DEBUG
        // Synthetic display only: no adoption, credentials, network or health
        // coordinator mutation. Require a freshly reset isolated test root.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--harc-ui-test-long-host-name"),
           let rootID = try? HarcMobileUITestConfiguration.rootID(arguments: arguments),
           (try? HarcMobileUITestConfiguration.shouldResetRoot(
               arguments: arguments, rootID: rootID
           )) == true {
            return .make(
                status: .unavailable(lastAttemptedAt: Date(timeIntervalSinceReferenceDate: 100)),
                hostName: "Fixture Mac mini — Design and Accessibility Review Workstation"
            )
        }
#endif
        return .make(
            status: model.hostHealthCoordinator?.status ?? .unpaired,
            hostName: adoptedHostName
        )
    }

    private var hostPill: some View {
        HarcMobileHostPill(
            presentation: hostPillPresentation,
            compact: true
        ) {
            showsSetupAndSync = true
        }
    }

    private var rejectedCaptureMetadataWarning: some View {
        Label(
            "Some saved audio needs recovery. Harc kept the files on this iPhone. You can keep recording.",
            systemImage: "exclamationmark.triangle"
        )
        .font(.footnote)
        .foregroundStyle(.orange)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var showsCaptureAccessory: Bool {
        guard selectedTab != .record,
              let state = model.captureCoordinator?.state else {
            return false
        }
        switch state {
        case .recording, .stopping, .saved, .storageExhausted, .failed:
            return true
        default:
            return false
        }
    }

    private func captureAccessoryTitle(startedAt: Date) -> String {
        "Recording " + startedAt.formatted(
            date: .omitted,
            time: .shortened
        )
    }

    private var librarySearchTab: some View {
        List {
            Section {
                if let coordinator = model.libraryCoordinator {
                    if libraryQuery.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ).isEmpty {
                        ContentUnavailableView(
                            "Find a moment",
                            systemImage: "magnifyingglass",
                            description: Text(
                                model.pairingCoordinator?.pairedHostDisplayName == nil
                                    ? "Search recording titles on this iPhone."
                                    : "Search titles on this iPhone and titles, tags and transcripts on your Mac."
                            )
                        )
                        .listRowBackground(HarcTideStyle.cardFill)
                    } else {
                        librarySearchView(coordinator)
                    }
                } else {
                    ProgressView("Opening your saved Library…")
                }
            } footer: {
                Text(
                    "Recordings only on this iPhone are matched by title until they reach your Mac."
                )
            }
        }
        .scrollContentBackground(.hidden)
        .background { HarcTideBackground() }
        .modifier(HarcMobileLibraryActionPresentation())
        .searchable(
            text: $libraryQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search meetings and transcripts"
        )
        .task(id: libraryQuery) {
            do {
                try await Task.sleep(for: .milliseconds(300))
                await model.libraryCoordinator?.search(libraryQuery)
            } catch {}
        }
    }

    private var libraryView: some View {
        let allGroups = unifiedLibraryGroups
        return List {
            if !allGroups.isEmpty {
                libraryTimeline(groups: allGroups).listRowBackground(Color.clear)
                libraryDayPicker(groups: allGroups).listRowBackground(Color.clear)
            }
            if !model.rejectedCaptureMetadataFiles.isEmpty {
                Section { rejectedCaptureMetadataWarning }
            }
            if let attention = libraryAttention {
                Section { libraryAttentionRow(attention) }
            }

            if let error = model.transferCoordinator?.localRecordingsError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }

            if allGroups.isEmpty {
                Section {
                    Button("Go to Record", systemImage: "mic") { selectedTab = .record }
                    unifiedLibraryEmptyState.listRowBackground(HarcTideStyle.cardFill)
                }
            } else {
                let groups = allGroups.filter { libraryDay == nil || $0.day == libraryDay }
                let pinned = groups.flatMap(\.recordings).filter(isPinned)
                if !pinned.isEmpty {
                    Section("Pinned") { ForEach(pinned) { unifiedLibraryRow($0) } }
                }
                ForEach(groups) { group in
                    let unpinned = group.recordings.filter { !isPinned($0) }
                    if !unpinned.isEmpty { Section(group.title) {
                        ForEach(unpinned) { recording in
                            unifiedLibraryRow(recording)
                        }
                    } }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background { HarcTideBackground() }
        .modifier(HarcMobileLibraryActionPresentation())
        .accessibilityIdentifier("harc.mobile.library.local")
        .tabBarMinimizeBehavior(.onScrollDown)
        .refreshable {
            model.transferCoordinator?.refreshLocalRecordings()
            model.libraryCoordinator?.refresh()
        }
        .onAppear { projectionDate = .now }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            projectionDate = .now
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            projectionDate = .now
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            projectionDate = .now
            libraryDay = nil
        }
        .task(id: libraryRevision) {
            let revision = libraryRevision
            guard let groups = try? await libraryProjector.groups(
                for: revision,
                local: model.transferCoordinator?.localRecordings ?? [],
                host: model.libraryCoordinator?.recordings ?? []
            ), !Task.isCancelled, libraryRevision == revision else { return }
            unifiedLibraryGroups = groups
            if let selected = libraryDay, !groups.contains(where: { $0.day == selected }) {
                libraryDay = nil
            }
        }
    }

    @ViewBuilder
    private func libraryAttentionRow(_ attention: HarcMobileLibraryAttention) -> some View {
        NavigationLink {
            if case .conflicts = attention {
                conflictList
            } else {
                HarcMobileSendingToMacView(
                    initialSection: attention == .offlineCache ? .macLibrary : .status,
                    setupDestination: .sheet
                )
            }
        } label: {
            Label(
                attention == .offlineCache ? "Showing saved recordings"
                    : attention.title(macName: adoptedHostName ?? "your Mac"),
                systemImage: attention == .offlineCache ? "wifi.slash"
                    : (attention.isSecurityBlocked ? "lock.trianglebadge.exclamationmark" : "arrow.up.circle")
            )
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier(HarcMobileAccessibilityID.libraryAttention)
        if attention == .offlineCache {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 20))
            layout {
                Button { model.libraryCoordinator?.refresh() } label: {
                    Text("Refresh Library").frame(minHeight: 44)
                }
                .accessibilityIdentifier("harc.mobile.library.refresh-action")
                Button { showsSetupAndSync = true } label: {
                    Text("Setup & Sync").frame(minHeight: 44)
                }
                .accessibilityIdentifier("harc.mobile.library.refresh-setup")
            }
            .buttonStyle(.borderless)
            .tint(HarcMobilePalette.actionText)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        }
    }

    private func libraryTimeline(groups: [HarcMobileUnifiedLibraryGroup]) -> some View {
        let day = libraryDay ?? Date.now
        let start = Calendar.current.startOfDay(for: day)
        let recordings = groups.first { $0.day == start }?.recordings ?? []
        return VStack(alignment: .leading, spacing: 8) {
            let summaryLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout())
            summaryLayout {
                Text(Calendar.current.isDateInToday(day) ? "Today" : day.formatted(date: .abbreviated, time: .omitted))
                    .font(.system(.headline, design: .rounded))
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                Text(recordings.count == 1 ? "1 recording" : "\(recordings.count) recordings")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !recordings.isEmpty {
                HarcTideDayTimeline(intervals: recordings.map {
                    DateInterval(start: $0.startedAt,
                                 duration: libraryDuration($0))
                }, day: day)
                .frame(height: 64)
                .accessibilityIdentifier("harc.mobile.library.day.timeline")
            }
        }
        .padding(14)
        .background(HarcTideStyle.cardFill, in: RoundedRectangle(cornerRadius: HarcTideStyle.plotRadius))
    }

    private func libraryDayPicker(groups: [HarcMobileUnifiedLibraryGroup]) -> some View {
        let days = groups.map(\.day)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button("All dates") { libraryDay = nil }
                    .buttonStyle(.borderedProminent)
                    .tint(libraryDay == nil ? HarcMobilePalette.action : Color(uiColor: .tertiarySystemFill))
                    .foregroundStyle(libraryDay == nil ? HarcTideStyle.onAccent : Color.primary)
                    .accessibilityAddTraits(libraryDay == nil ? .isSelected : [])
                ForEach(days, id: \.self) { day in
                    Button { libraryDay = day } label: {
                        VStack(spacing: 4) {
                            Text(day, format: .dateTime.weekday(.abbreviated))
                                .font(.caption)
                            Text(day, format: .dateTime.month(.abbreviated).day())
                                .font(.system(.headline, design: .rounded))
                        }
                        .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(libraryDay == day ? HarcMobilePalette.action : .secondary)
                    .foregroundStyle(.primary)
                    .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
                    .accessibilityAddTraits(libraryDay == day ? .isSelected : [])
                }
            }
        }
    }

    private func libraryDuration(_ item: HarcMobileUnifiedLibraryItem) -> TimeInterval {
        switch item {
        case .local(let recording): max(0, recording.duration)
        case .host(let recording): Double(recording.canonicalAudio.totalFrames ?? 0) / 16_000
        }
    }

    private func isPinned(_ item: HarcMobileUnifiedLibraryItem) -> Bool {
        switch item {
        case .local(let local): model.recordingEdits?.isPinned(.origin(local.originID)) ?? false
        case .host(let host): model.recordingEdits?.isPinned(host.originID.map(HarcMobileRecordingReference.origin) ?? .canonical(host.canonicalID), hostValue: host.pinned) ?? host.pinned
        }
    }

    private var libraryRevision: HarcMobileLibraryProjector.Revision {
        .init(
            local: model.transferCoordinator?.localRevision,
            host: model.libraryCoordinator?.recordingsRevision,
            calendar: .current, now: projectionDate
        )
    }

    private var libraryAttention: HarcMobileLibraryAttention? {
        let transfer = model.transferCoordinator
        let securityBlocked = transfer?.localRecordings.contains {
            $0.transferState == .securityBlocked
        } == true || {
            guard let state = transfer?.state else { return false }
            if case .securityBlocked = state { return true }
            return false
        }()
        let offline: Bool = {
            guard let coordinator = model.libraryCoordinator,
                  !coordinator.recordings.isEmpty else { return false }
            return switch coordinator.state {
            case .offline, .failed, .cancelled: true
            default: false
            }
        }()
        return HarcMobileLibraryAttention.make(
            securityBlocked: securityBlocked,
            conflictCount: conflictingRecordings.count,
            pendingCount: model.pairingCoordinator?.pairedHostDisplayName == nil ? 0 : syncStatus.pendingCount,
            libraryIsOffline: offline
        )
    }

    /// One row per affected recording, including unsubmitted local note conflicts.
    private var conflictingRecordings: [LibraryRecordingSummary] {
        guard let coordinator = model.libraryCoordinator else { return [] }
        var seen = Set<CanonicalRecordingID>()
        var rows = coordinator.conflicts.map(\.currentValue)
        rows += coordinator.recordings.filter { recording in
            let reference = recording.originID.map(HarcMobileRecordingReference.origin)
                ?? .canonical(recording.canonicalID)
            return model.recordingEdits?.status(for: reference) == .conflict
        }
        return rows.filter { seen.insert($0.canonicalID).inserted }
    }

    private var conflictList: some View {
        List {
            if let coordinator = model.libraryCoordinator {
                ForEach(conflictingRecordings, id: \.canonicalID) { recording in
                    let reference = recording.originID.map(HarcMobileRecordingReference.origin)
                        ?? .canonical(recording.canonicalID)
                    let hasNotes = model.recordingEdits?.status(for: reference) == .conflict
                        || coordinator.conflicts.contains {
                            $0.canonicalRecordingID == recording.canonicalID
                                && (try? coordinator.mutationKind(for: $0)) == .setNotes
                        }
                    NavigationLink {
                        HarcMobileRecordingDetailView(coordinator: coordinator, summary: recording,
                            review: hasNotes ? .notes : .metadata)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(HarcMobileUnifiedLibrary.title(recording))
                            Text(hasNotes ? "Review notes" : "Review recording changes")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Review conflicts")
        .overlay {
            if conflictingRecordings.isEmpty {
                ContentUnavailableView("No conflicts to review", systemImage: "checkmark.circle")
            }
        }
    }

    private var libraryRefreshStatus: some View {
        HarcMobileLibraryRefreshStatusView(
            state: model.libraryCoordinator?.state ?? .loadingCache,
            hasRows: !(model.libraryCoordinator?.recordings.isEmpty ?? true),
            refreshIsActive: model.libraryCoordinator?.isRefreshing ?? false,
            refresh: { model.libraryCoordinator?.refresh() },
            setup: { showsSetupAndSync = true }
        )
    }

    @ViewBuilder
    private var unifiedLibraryEmptyState: some View {
        if model.transferCoordinator == nil {
            ProgressView("Opening protected recordings…")
        } else {
            libraryRefreshStatus
        }
    }

    @ViewBuilder
    private func unifiedLibraryRow(
        _ item: HarcMobileUnifiedLibraryItem
    ) -> some View {
        switch item {
        case .local(let recording):
            if let transfer = model.transferCoordinator {
                HarcMobileLocalRecordingRow(
                    recording: recording,
                    captureIsActive:
                        model.captureCoordinator?.isRecording ?? false,
                    retryTransfer: transfer.retry(recordingUUID:),
                    transferRetryIsAvailable:
                        transfer.isCodecQualifiedForTransfers
                )
            }
        case .host(let recording):
            if let coordinator = model.libraryCoordinator {
                NavigationLink {
                    HarcMobileRecordingDetailView(
                        coordinator: coordinator,
                        summary: recording
                    )
                } label: {
                    HarcMobileHostRecordingRow(
                        recording: recording,
                        summary: nil
                    )
                }
                .modifier(hostActions(for: recording))
            }
        }
    }

    private func hostActions(for recording: LibraryRecordingSummary) -> HarcMobileLibraryRecordingActions {
        let local = recording.originID.flatMap { origin in
            model.transferCoordinator?.localRecordings.first { $0.originID == origin }
        }
        return HarcMobileLibraryRecordingActions(
            reference: recording.originID.map(HarcMobileRecordingReference.origin) ?? .canonical(recording.canonicalID),
            host: recording, local: local
        )
    }

    private var syncStatus: HarcMobileSyncStatusPresentation {
        let transfer = model.transferCoordinator
        return .make(
            host: .init(model.hostHealthCoordinator?.status ?? .unpaired),
            transfer: transfer.map { .init($0.state) } ?? .preparing,
            codecQualified: transfer?.isCodecQualifiedForTransfers ?? false,
            pendingCount: transfer.map {
                HarcMobileCaptureStatusPresentation.effectivePendingCount(
                    pendingCount: $0.pendingCount,
                    localRecordings: $0.localRecordings
                )
            } ?? 0
        )
    }

    @ViewBuilder
    private func librarySearchView(
        _ coordinator: HarcMobileLibraryCoordinator
    ) -> some View {
        // Suppress the phone row only when its Mac twin is actually shown.
        let hostOrigins = Set(coordinator.searchResults.compactMap(\.recording.originID))
        let localMatches = HarcMobileUnifiedLibrary.localTitleMatches(
            model.transferCoordinator?.localRecordings ?? [],
            query: libraryQuery,
            excludingHostOrigins: hostOrigins
        )
        if let message = coordinator.searchMessage {
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "wifi.slash").font(.footnote)
                if model.pairingCoordinator?.pairedHostDisplayName != nil {
                    Button("Retry Mac search") { Task { await coordinator.search(libraryQuery) } }
                }
            }
        }
        if coordinator.isSearching,
           coordinator.searchResults.isEmpty,
           localMatches.isEmpty {
            ProgressView("Searching your Mac…")
        } else if coordinator.searchResults.isEmpty, localMatches.isEmpty {
            if coordinator.searchMessage == nil {
                ContentUnavailableView.search(text: libraryQuery)
            } else {
                Text("No matches on this iPhone").foregroundStyle(.secondary)
            }
        } else {
            Group {
                ForEach(coordinator.searchResults) { result in
                    NavigationLink {
                        HarcMobileRecordingDetailView(
                            coordinator: coordinator,
                            summary: result.recording, match: result, searchQuery: libraryQuery
                        )
                    } label: {
                        HarcMobileLibrarySearchRow(
                            result: result,
                            query: libraryQuery
                        )
                    }
                    .modifier(hostActions(for: result.recording))
                }
                ForEach(localMatches) { recording in
                    if let transfer = model.transferCoordinator {
                        HarcMobileLocalRecordingRow(
                            recording: recording,
                            captureIsActive:
                                model.captureCoordinator?.isRecording
                                    ?? false,
                            retryTransfer:
                                transfer.retry(recordingUUID:),
                            transferRetryIsAvailable:
                                transfer.isCodecQualifiedForTransfers,
                            highlightQuery: libraryQuery
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var recordingView: some View {
        switch model.readiness {
        case .starting:
            ProgressView("Preparing protected local recording…")
        case .ready(_, let recovered):
            readyRecordingView(recovered: recovered)
        case .protectedDataUnavailable:
            ContentUnavailableView(
                "Unlock iPhone to recover recordings",
                systemImage: "lock.fill",
                description: Text("Harc can open your saved recordings after you unlock this iPhone.")
            )
        case .keyLoss:
            ContentUnavailableView(
                "Device identity needs repair",
                systemImage: "key.slash",
                description: Text("The security key for this iPhone is missing. Keep Harc installed to preserve your recordings. Contact support before resetting this iPhone.")
            )
        case .failed(let message):
            ContentUnavailableView(
                "Local recording unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text(message)
            )
        }
    }

    @ViewBuilder
    private func readyRecordingView(recovered: Int) -> some View {
        if let coordinator = model.captureCoordinator {
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 0) {
                        recordHeader(captureState: coordinator.state)

                        if case .recording(let startedAt) = coordinator.state {
                            HarcMobileElapsedTime(
                                startedAt: startedAt,
                                presentation: .hero
                            )
                            .padding(.top, 24)
                        } else if !coordinator.isRecording {
                            HarcMobileHomeSyncPill(
                                presentation: homeSyncPresentation,
                                action: { showsSyncStatus = true }
                            )
                            .padding(.top, 16)
                        }

                        Spacer(minLength: 32)

                        HarcMobileCaptureHeroView(
                            pairedMac: model.pairingCoordinator?.pairedHostDisplayName,
                            state: coordinator.state,
                            audioLevel: { coordinator.audioActivityLevel },
                            start: { Task { await coordinator.start() } },
                            stop: { coordinator.stop() },
                            reset: { coordinator.resetTerminalState() }
                        )

                        if coordinator.isRecording {
                            recordingDurability(coordinator)
                                .padding(.top, 18)
                        }

                        if recovered > 0, !coordinator.isRecording {
                            NavigationLink {
                                HarcMobileLocalRecordingsView(recoveredOnly: true)
                            } label: {
                                Label {
                                    Text("Review \(recovered) recovered recording\(recovered == 1 ? "" : "s")")
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                } icon: {
                                    Image(systemName: "checkmark.shield")
                                        .foregroundStyle(HarcMobilePalette.success)
                                }
                                .font(.footnote.weight(.medium))
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("harc.mobile.recovered")
                            .padding(.top, 12)
                        }

                        Spacer(minLength: 32)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 16)
                    .frame(
                        minHeight: max(0, geometry.size.height),
                        alignment: .top
                    )
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background { HarcTideBackground() }
            .refreshable {
                model.transferCoordinator?.refreshLocalRecordings()
                model.libraryCoordinator?.refresh()
                await model.hostHealthCoordinator?.refresh()
            }
        } else {
            ProgressView("Preparing recorder…")
        }
    }

    @ViewBuilder
    private func recordHeader(
        captureState: HarcMobileCaptureCoordinator.State
    ) -> some View {
        if case .recording = captureState {
            HarcMobileRecordingIndicator()
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
        } else if captureState == .stopping {
            Label("Saving recording", systemImage: "lock.shield")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
        } else {
            HStack(spacing: 16) {
                Text("Record")
                    .font(.system(.title, design: .rounded, weight: .bold))
                Spacer(minLength: 8)
                Button {
                    showsSetupAndSync = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(
                            .thinMaterial,
                            in: RoundedRectangle(cornerRadius: 16)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(.primary.opacity(0.08), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityHint("Opens Setup and Sync.")
                .accessibilityIdentifier(HarcMobileAccessibilityID.hostHealth)
            }
        }
    }

    private var homeSyncPresentation: HarcMobileHomeSyncPresentation {
        guard let transfer = model.transferCoordinator else {
            return .make(status: syncStatus, localPendingCount: 0)
        }
        let localPendingCount = transfer.localRecordings.count {
            $0.transferState != .committed
        }
        return .make(
            status: syncStatus,
            localPendingCount:
                transfer.localRecordingsError == nil ? localPendingCount : nil
        )
    }

    private func recordingDurability(
        _ coordinator: HarcMobileCaptureCoordinator
    ) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let seconds = Int(coordinator.durableAudioSeconds)
            Label(
                seconds > 0
                    ? "\(seconds / 60):\(String(format: "%02d", seconds % 60)) saved on this iPhone"
                    : "Preparing first save",
                systemImage: "lock.shield"
            )
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("This is the amount of audio saved so far. The timer shows elapsed time.")
    }

    private var adoptedHostName: String? {
        model.hostHealthCoordinator?.hostDisplayName
            ?? model.pairingCoordinator?.pairedHostDisplayName
    }

    private var recordTabTint: Color {
        if selectedTab == .record,
           model.captureCoordinator?.startedAt != nil {
            return HarcMobilePalette.coral
        }
        return HarcMobilePalette.action
    }

}

private extension View {
    @ViewBuilder
    func harcMobileCaptureAccessory<Accessory: View>(
        isEnabled: Bool,
        @ViewBuilder content: () -> Accessory
    ) -> some View {
        if #available(iOS 26.1, *) {
            tabViewBottomAccessory(isEnabled: isEnabled, content: content)
        } else {
            // Keep the tab hierarchy stable on 26.0 while capture changes.
            // Explicit accessory visibility was added in 26.1.
            tabViewBottomAccessory(content: content)
        }
    }
}

private struct HarcMobileCaptureAccessory: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    let startedAt: Date
    let title: String
    let isStopping: Bool
    let openRecording: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: openRecording) {
                HStack(spacing: 10) {
                    HarcMobileLiveDot()
                    HarcMobileElapsedTime(startedAt: startedAt)
                        .foregroundStyle(.primary)
                    if placement != .inline {
                        Text(title)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open active recording")
            .accessibilityIdentifier(
                HarcMobileAccessibilityID.recordingBanner
            )

            Button(action: stop) {
                Image(systemName: "stop.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(HarcMobilePalette.stopFill, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isStopping)
            .accessibilityLabel("Stop recording")
            .accessibilityIdentifier(
                HarcMobileAccessibilityID.recordingAccessoryStop
            )
        }
        .padding(.leading, placement == .inline ? 8 : 12)
        .padding(.trailing, 4)
    }
}

private struct HarcMobileLiveDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(
            .animation(minimumInterval: 1 / 24, paused: reduceMotion)
        ) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * 3.5
            let pulse = reduceMotion ? 0 : ((sin(phase) + 1) / 2)
            Circle()
                .fill(HarcMobilePalette.coral)
                .frame(width: 9, height: 9)
                .scaleEffect(0.9 + (pulse * 0.3))
                .opacity(0.75 + (pulse * 0.25))
        }
        .accessibilityHidden(true)
    }
}

struct HarcMobileLocalRecordingRow: View {
    let recording: HarcMobileLocalRecording
    let highlightQuery: String?

    init(recording: HarcMobileLocalRecording, captureIsActive: Bool,
         retryTransfer: @escaping (UUID) -> Void, transferRetryIsAvailable: Bool,
         highlightQuery: String? = nil) {
        self.recording = recording
        self.highlightQuery = highlightQuery
    }

    var body: some View {
        NavigationLink {
            HarcMobileRecordingDetailView(recording: recording)
        } label: {
            HarcMobileLocalRecordingLabel(recording: recording, highlightQuery: highlightQuery)
        }
        .modifier(HarcMobileLibraryRecordingActions(reference: .origin(recording.originID), host: nil, local: recording))
        .accessibilityIdentifier("harc.mobile.local.recording.\(recording.id)")
    }
}

private struct HarcMobileLocalRecordingLabel: View {
    @Environment(HarcMobileAppModel.self) private var model
    let recording: HarcMobileLocalRecording
    let highlightQuery: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                if model.recordingEdits?.isPinned(.origin(recording.originID)) == true {
                    Image(systemName: "pin.fill").foregroundStyle(HarcMobilePalette.action).accessibilityLabel("Pinned")
                }
                Spacer(minLength: 6)
                Text("iPhone")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.secondary.opacity(0.12), in: Capsule())
            }
            Text(
                recording.startedAt.formatted(date: .omitted, time: .shortened)
                    + " · " + HarcMobileRecordingFormatting.duration(
                        recording.duration
                    )
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            Text(transcriptStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 3)
    }

    private var transcriptStatus: String {
        switch model.localTranscription?.states[recording.id] {
        case .ready, .available: "Transcript on this iPhone"
        case .queued: "Transcription queued"
        case .transcribing: "Transcribing on this iPhone…"
        case .needsModel: "Download speech model to transcribe"
        case .unavailable: "On-device speech unavailable"
        case .failed: "Transcription needs another try"
        case nil: "Audio saved"
        }
    }

    private var title: AttributedString {
        let rawTitle = HarcMobileUnifiedLibrary.localTitle(recording)
        guard let highlightQuery, !highlightQuery.isEmpty else {
            return AttributedString(rawTitle)
        }
        return HarcMobileRecordingFormatting.highlighted(
            rawTitle,
            query: highlightQuery
        )
    }
}

struct HarcMobileLocalRecordingExportView: View {
    let recording: HarcMobileLocalRecording
    let title: String
    @Binding var isPresented: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
              VStack(alignment: .leading, spacing: 20) {
                Text(title).font(.headline)
                Label(
                    "Export outside Harc",
                    systemImage: "shield.lefthalf.filled"
                )
                .font(.title2.weight(.semibold))
                Text(HarcMobileLocalRecording.exportDisclosure)
                    .accessibilityIdentifier(
                        HarcMobileAccessibilityID.exportDisclosure
                    )
                ShareLink(item: recording.masterFileURL) {
                    Label(
                        "Choose Export Destination",
                        systemImage: "square.and.arrow.up"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(HarcMobileAccessibilityID.exportShare)
              }
              .padding()
            }
            .navigationTitle("Export Recording")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isPresented = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct HarcMobileHostRecordingRow: View {
    @Environment(HarcMobileAppModel.self) private var model
    let recording: LibraryRecordingSummary
    let summary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(HarcMobileUnifiedLibrary.title(recording))
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 6)
                if model.recordingEdits?.isPinned(recording.originID.map(HarcMobileRecordingReference.origin) ?? .canonical(recording.canonicalID), hostValue: recording.pinned) ?? recording.pinned {
                    Image(systemName: "pin.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Pinned")
                }
            }
            Text("Mac Library · " + hostMetadata)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if isProcessing {
                Text("Transcribing on your Mac…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 3)
    }

    private var hostMetadata: String {
        var components = [
            recording.startedAt.formatted(date: .omitted, time: .shortened)
        ]
        if let endedAt = recording.endedAt {
            components.append(
                HarcMobileRecordingFormatting.duration(
                    endedAt.timeIntervalSince(recording.startedAt)
                )
            )
        }
        return components.joined(separator: " · ")
    }

    private var isProcessing: Bool {
        switch recording.processing.state {
        case .pending, .transcribing, .projecting: true
        case .ready, .degraded, .failedRecoverable: false
        }
    }
}

private struct HarcMobileLibrarySearchRow: View {
    let result: HarcMobileLibraryCoordinator.SearchResult
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HarcMobileHostRecordingRow(
                recording: result.recording,
                summary: nil
            )
            if let matchContext {
                Text(matchContext)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let snippet = result.snippets.first, !snippet.isEmpty {
                Text(HarcMobileRecordingFormatting.highlighted(
                    snippet,
                    query: query
                ))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var matchContext: String? {
        guard let timestamp = result.matchTimestamp else { return nil }
        let speaker = result.matchSpeakerIndex.map { HarcMobileRecordingFormatting.speaker($0) }
            ?? "Transcript"
        return "\(speaker) at \(HarcMobileRecordingFormatting.duration(timestamp))"
    }
}

enum HarcMobileRecordingFormatting {
    static func speaker(_ index: UInt32) -> String {
        "Speaker \(UInt64(index) + 1)"
    }

    static func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    static func highlighted(_ markedText: String, query: String) -> AttributedString {
        let clean = markedText
            .replacingOccurrences(of: "<mark>", with: "")
            .replacingOccurrences(of: "</mark>", with: "")
        var value = AttributedString(clean)
        if let range = value.range(
            of: query,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) {
            value[range].backgroundColor = .yellow.opacity(0.45)
            value[range].foregroundColor = .primary
        }
        return value
    }

    static func discontinuityText(
        _ reason: CaptureDiscontinuityReason
    ) -> String {
        switch reason {
        case .interruptionBegan:
            "Recording ended after an audio interruption"
        case .interruptionEnded:
            "Recording contains an interruption boundary"
        case .routeChanged:
            "Recording ended after the microphone route changed"
        case .engineConfigurationChanged:
            "Recording ended after the audio configuration changed"
        case .mediaServicesLost:
            "Recording ended when iOS audio services became unavailable"
        case .mediaServicesReset:
            "Recording ended after iOS reset audio services"
        case .writerFailure:
            "Recording ended after a local writer failure"
        case .bufferOverrun:
            "Recording contains a visible audio gap"
        case .recovery:
            "Recording was recovered through its last durable frame"
        }
    }
}

struct HarcMobileSpeakerLabelEditor: View {
    let label: SpeakerLabel
    let profiles: [SpeakerIdentityProfile]
    let isSaving: Bool
    let onSave: (String?) -> Void
    let onAssign: (PersonID?) -> Void

    @Binding private var displayName: String

    init(
        label: SpeakerLabel,
        displayName: Binding<String>,
        profiles: [SpeakerIdentityProfile],
        isSaving: Bool,
        onSave: @escaping (String?) -> Void,
        onAssign: @escaping (PersonID?) -> Void
    ) {
        self.label = label
        self.profiles = profiles
        self.isSaving = isSaving
        self.onSave = onSave
        self.onAssign = onAssign
        _displayName = displayName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(HarcMobileRecordingFormatting.speaker(label.speakerIndex))
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Display name", text: $displayName)
            if !profiles.isEmpty {
                Menu {
                    if label.personID != nil {
                        Button("Remove person link", role: .destructive) {
                            onAssign(nil)
                        }
                        Divider()
                    }
                    ForEach(profiles) { profile in
                        Button(profile.displayName) {
                            onAssign(profile.id)
                        }
                    }
                } label: {
                    Label(
                        label.personID == nil
                            ? "Confirm person for recognition"
                            : "Linked person: \(label.displayName)",
                        systemImage: label.personID == nil
                            ? "person.crop.circle.badge.plus"
                            : "person.crop.circle.badge.checkmark"
                    )
                }
            }
            HStack {
                Button("Save") {
                    let trimmed = displayName.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )
                    onSave(trimmed.isEmpty ? nil : trimmed)
                }
                Button("Remove", role: .destructive) {
                    onSave(nil)
                }
            }
            .disabled(isSaving)
        }
    }
}
