import HarcDomain
import HarcPresenceUI
import SwiftUI
import UIKit

struct HarcMobileSetupAndSyncView: View {
    @Environment(HarcMobileAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.harcNewRecording) private var newRecording

    @State private var showsReviewSample = false
    @State private var showsForgetConfirmation = false
    @State private var forgetNotice: String?
    @State private var localStorageBytes: Int64?

    var body: some View {
        NavigationStack {
            List {
                Group {
                if !model.rejectedCaptureMetadataFiles.isEmpty {
                    Section { rejectedCaptureMetadataWarning }
                }

                Section { macCard }

                Section("Sync") {
                    NavigationLink {
                        HarcMobileSendingToMacView(setupDestination: .existingSetup)
                    } label: {
                        Label {
                            if isPaired {
                                LabeledContent("Sending to Mac", value: sendingSummary)
                            } else {
                                Text("How sending works")
                            }
                        } icon: {
                            Image(systemName: "arrow.up")
                        }
                    }
                    .accessibilityIdentifier(
                        HarcMobileSyncAccessibilityID.hostStatusLink
                    )

                    if isPaired {
                        NavigationLink {
                            HarcMobileSendingToMacView(
                                initialSection: .macLibrary,
                                setupDestination: .existingSetup
                            )
                        } label: {
                            Label {
                                LabeledContent(
                                    "Mac Library",
                                    value: libraryUpdatedSummary
                                )
                            } icon: {
                                Image(systemName: "rectangle.stack")
                            }
                        }
                    }
                }

                Section("This iPhone") {
                    NavigationLink {
                        HarcMobileRecordingGuideView()
                    } label: {
                        Label("Recording guide", systemImage: "questionmark.circle")
                    }
                    .accessibilityIdentifier("harc.mobile.firstCapture.setupLink")

                    Button {
                        showsReviewSample = true
                    } label: {
                        Label("Try a sample", systemImage: "play.circle")
                    }
                    .accessibilityIdentifier(HarcMobileAccessibilityID.openReviewSampleToolbar)

                    NavigationLink {
                        HarcMobileLocalRecordingsView()
                    } label: {
                        Label {
                            if let localStorageBytes {
                                LabeledContent(
                                    "Recordings & storage",
                                    value: ByteCountFormatter.string(
                                        fromByteCount: localStorageBytes,
                                        countStyle: .file
                                    )
                                )
                            } else {
                                Text("Recordings & storage")
                            }
                        } icon: {
                            Image(systemName: "iphone")
                        }
                    }

                    NavigationLink {
                        HarcMobilePrivacyView()
                    } label: {
                        Label(
                            "Privacy & data",
                            systemImage: "hand.raised"
                        )
                    }
                }

                Section {
                    NavigationLink {
                        HarcMobileAdvancedView(
                            showsReviewSample: $showsReviewSample,
                            showsForgetConfirmation:
                                $showsForgetConfirmation
                        )
                    } label: {
                        Label("Advanced", systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text(
                        "Harc Remote can relay encrypted audio and keeps connection details. See Privacy & data."
                    )
                }
                }
                .listRowBackground(HarcTideStyle.cardFill)
            }
            .scrollContentBackground(.hidden)
            .background { HarcTideBackground() }
            .navigationTitle("Setup & Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .environment(\.harcNewRecording) {
            // Setup can be presented by the root or a Library status sheet.
            // Dismiss its actual presentation before returning to capture.
            dismiss()
            newRecording()
        }
        .accessibilityIdentifier(HarcMobileAccessibilityID.setupAndSync)
        .sheet(item: pairingWindow) { window in
            HarcMobilePairingFlowView(window: window)
                .onDisappear { model.pairingCoordinator?.cancelPairing(window) }
        }
        .sheet(isPresented: $showsReviewSample) {
            NavigationStack { HarcMobileReviewSampleView() }
        }
        .confirmationDialog(
            "Forget \(adoptedMacName)?",
            isPresented: $showsForgetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Forget \(adoptedMacName)", role: .destructive) {
                Task { forgetNotice = await model.pairingCoordinator?.forgetActiveHost() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This removes the saved pairing from this iPhone. Recordings stay here. Remove this iPhone on your Mac too if it should no longer be trusted."
            )
        }
        .alert("Forget Mac", isPresented: Binding(
            get: { forgetNotice != nil }, set: { if !$0 { forgetNotice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(forgetNotice ?? "")
        }
        .task(id: localStorageTaskID) {
            localStorageBytes = nil
            let urls = model.transferCoordinator?.localRecordings.map(
                \.masterFileURL
            ) ?? []
            localStorageBytes = await Task.detached {
                urls.reduce(into: Int64.zero) { total, url in
                    let values = try? url.resourceValues(
                        forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]
                    )
                    total += Int64(
                        values?.totalFileAllocatedSize
                            ?? values?.fileSize
                            ?? 0
                    )
                }
            }.value
        }
    }

    private var pairingWindow: Binding<HarcMobilePairingCoordinator.Window?> {
        let coordinator = model.pairingCoordinator
        let presented = coordinator?.window
        return Binding(
            get: { coordinator?.window },
            set: { if $0 == nil { coordinator?.cancelPairing(presented) } }
        )
    }

    @ViewBuilder
    private var macCard: some View {
        let status = model.hostHealthCoordinator?.status ?? .unpaired
        HarcMobileMacCard(
            name: adoptedMacName,
            status: status,
            checkNow: {
                Task { await model.hostHealthCoordinator?.refresh() }
            },
            pairOrChange: {
                model.pairingCoordinator?.beginReplacement()
            }
        )
    }

    private var adoptedMacName: String {
        model.hostHealthCoordinator?.hostDisplayName
            ?? model.pairingCoordinator?.pairedHostDisplayName
            ?? "Your Mac"
    }

    private var isPaired: Bool {
        model.pairingCoordinator?.pairedHostDisplayName != nil
    }

    private var sendingSummary: String {
        let count = syncStatus.pendingCount
        return count == 0 ? "None waiting" : "\(count) waiting"
    }

    private var libraryUpdatedSummary: String {
        guard let date = model.libraryCoordinator?.lastUpdatedAt else {
            return "Not updated"
        }
        return date.formatted(.relative(presentation: .numeric))
    }

    private var syncStatus: HarcMobileSyncStatusPresentation {
        let transfer = model.transferCoordinator
        return .make(
            host: .init(model.hostHealthCoordinator?.status ?? .unpaired),
            transfer: transfer.map { .init($0.state) } ?? .preparing,
            codecQualified:
                transfer?.isCodecQualifiedForTransfers ?? false,
            pendingCount: transfer.map {
                HarcMobileCaptureStatusPresentation.effectivePendingCount(
                    pendingCount: $0.pendingCount,
                    localRecordings: $0.localRecordings
                )
            } ?? 0
        )
    }

    private var localStorageTaskID: [UUID] {
        model.transferCoordinator?.localRecordings.map(\.id) ?? []
    }

    private var rejectedCaptureMetadataWarning: some View {
        Label(
            "Some saved audio needs recovery. Harc kept the files on this iPhone. You can keep recording.",
            systemImage: "exclamationmark.triangle"
        )
        .font(.footnote)
        .foregroundStyle(.orange)
    }
}

struct HarcMobileMacCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let name: String
    let status: HarcMobileHostHealthStatus
    let checkNow: () -> Void
    let pairOrChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                HarcMobileMacIcon()

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        statusLine
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }

            switch status {
            case .unpaired:
                Button("Pair a Mac", action: pairOrChange)
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
                    .frame(maxWidth: .infinity)
            case .pairingRepairRequired:
                Button("Repair", action: pairOrChange)
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
                    .frame(maxWidth: .infinity)
            case .checking:
                HStack {
                    ProgressView()
                    Text("Checking connection…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .connected, .unavailable:
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                layout {
                    Button("Check now", action: checkNow)
                        .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
                    Button("Change Mac", action: pairOrChange)
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 4)
    }

    private var title: String {
        switch status {
        case .unpaired:
            "Pair your Mac"
        case .pairingRepairRequired:
            "Pairing needs repair"
        default:
            name
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch status {
        case .unpaired:
            Text("Not paired")
        case .checking:
            Text("Checking")
        case .connected(let date):
            Text("Connected · checked \(Text(date, style: .relative))")
        case .unavailable(let date):
            Text("Unavailable · checked \(Text(date, style: .relative))")
        case .pairingRepairRequired:
            Text("Saved pairing needs attention")
        }
    }

    private var statusColor: Color {
        switch status {
        case .connected:
            .green
        case .checking:
            .blue
        case .unavailable, .pairingRepairRequired:
            .orange
        case .unpaired:
            .secondary
        }
    }
}

struct HarcMobileSendingToMacView: View {
    enum SectionTarget: Hashable {
        case status
        case macLibrary
    }

    enum SetupDestination {
        case existingSetup
        case sheet
    }

    @Environment(HarcMobileAppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let initialSection: SectionTarget
    let setupDestination: SetupDestination
    @State private var showsLibrarySetup = false

    init(
        initialSection: SectionTarget = .status,
        setupDestination: SetupDestination
    ) {
        self.initialSection = initialSection
        self.setupDestination = setupDestination
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        if presentation.pendingCount > 0 || localInventoryNeedsAttention {
                            Label(chipTitle, systemImage: chipSymbol)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                        Text(presentationTitle)
                            .font(.title3.weight(.bold))
                        Text(explanation)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(
                        HarcMobileSyncAccessibilityID.transferStatus
                    )
                }
                .id(SectionTarget.status)

                Section {
                    if localInventoryNeedsAttention {
                        Label(
                            "Couldn’t verify recordings on this iPhone",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.orange)
                        Text(localInventoryConcernDetail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("Try again") {
                            model.transferCoordinator?.refreshLocalRecordings()
                        }
                    } else {
                        ForEach(pendingRecordings) { recording in
                            HarcMobileSendingQueueRow(recording: recording)
                        }
                    }

                    if presentation.action == .retryTransfers, !localInventoryNeedsAttention {
                        Button("Send now") {
                            model.transferCoordinator?.retryPending()
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(model.captureCoordinator?.isRecording == true)
                        .accessibilityIdentifier(HarcMobileSyncAccessibilityID.retryTransfers)
                    }
                } header: {
                    if !pendingRecordings.isEmpty || localInventoryNeedsAttention { Text("Queue") }
                } footer: {
                    if !pendingRecordings.isEmpty {
                        Text("Each recording stays here until your Mac verifies its copy. Harc checks for eligible transfers when you return to the app.")
                    }
                }

                Section("Mac Library") {
                    HarcMobileLibraryRefreshStatusView(
                        state: model.libraryCoordinator?.state ?? .loadingCache,
                        hasRows: !(model.libraryCoordinator?.recordings.isEmpty ?? true),
                        refreshIsActive: model.libraryCoordinator?.isRefreshing ?? false,
                        refresh: { model.libraryCoordinator?.refresh() },
                        setup: openLibrarySetup
                    )
                    if let date = model.libraryCoordinator?.lastUpdatedAt {
                        LabeledContent("Last updated") {
                            Text(date, style: .relative)
                        }
                    }
                }
                .id(SectionTarget.macLibrary)
            }
            .onAppear {
                guard initialSection == .macLibrary else { return }
                Task { @MainActor in
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(SectionTarget.macLibrary) }
                }
            }
        }
        .sheet(isPresented: $showsLibrarySetup) {
            HarcMobileSetupAndSyncView()
        }
        .navigationTitle("Sending to Mac")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier(HarcMobileSyncAccessibilityID.detail)
    }

    private func openLibrarySetup() {
        switch setupDestination {
        case .existingSetup:
            dismiss()
        case .sheet:
            showsLibrarySetup = true
        }
    }

    private var presentation: HarcMobileSyncStatusPresentation {
        let transfer = model.transferCoordinator
        return .make(
            host: .init(model.hostHealthCoordinator?.status ?? .unpaired),
            transfer: transfer.map { .init($0.state) } ?? .preparing,
            codecQualified:
                transfer?.isCodecQualifiedForTransfers ?? false,
            pendingCount: transfer.map {
                HarcMobileCaptureStatusPresentation.effectivePendingCount(
                    pendingCount: $0.pendingCount,
                    localRecordings: $0.localRecordings
                )
            } ?? 0
        )
    }

    private var presentationTitle: String {
        if localInventoryNeedsAttention {
            return "Recording queue unavailable"
        }
        let count = presentation.pendingCount
        if count == 0 {
            return switch presentation.reason {
            case .unpaired: "Your Mac is optional"
            case .receiptVerified: "Audio verified on your Mac"
            case .securityBlocked: "Check your Mac pairing"
            case .preparing: "Checking recordings…"
            case .qualificationRequired: "Saved on this iPhone"
            default: "No recordings waiting to send"
            }
        }
        return "\(count) recording\(count == 1 ? "" : "s") waiting"
    }

    private var explanation: String {
        if localInventoryNeedsAttention {
            return "Harc couldn’t verify recordings stored on this iPhone. Try again before relying on this queue."
        }
        switch presentation.reason {
        case .receiptVerified:
            return "Audio delivery is complete. Open Library for transcript and summary progress."
        case .working:
            return "Harc is sending audio. Keep the recording here until your Mac verifies its copy."
        default:
            return presentation.detail.replacingOccurrences(of: "Host", with: "Mac")
        }
    }

    private var chipTitle: String {
        if localInventoryNeedsAttention { return "Needs attention" }
        return switch presentation.reason {
        case .working:
            "Sending"
        case .nothingPending, .receiptVerified:
            "Nothing waiting"
        case .securityBlocked, .retryNeeded:
            "Needs attention"
        default:
            "Paused"
        }
    }

    private var chipSymbol: String {
        if localInventoryNeedsAttention { return "exclamationmark.triangle.fill" }
        return switch presentation.reason {
        case .working:
            "arrow.up.circle.fill"
        case .nothingPending, .receiptVerified:
            "checkmark.circle.fill"
        case .securityBlocked, .retryNeeded:
            "exclamationmark.triangle.fill"
        default:
            "pause.circle.fill"
        }
    }

    private var pendingRecordings: [HarcMobileLocalRecording] {
        model.transferCoordinator?.localRecordings.filter {
            $0.transferState != .committed
        } ?? []
    }

    private var localInventoryNeedsAttention: Bool {
        model.transferCoordinator?.localRecordingsError != nil
            || presentation.pendingCount > pendingRecordings.count
    }

    private var localInventoryConcernDetail: String {
        if let error = model.transferCoordinator?.localRecordingsError {
            return error
        }
        return "A queued recording is not available in protected local storage."
    }

}

private struct HarcMobileSendingQueueRow: View {
    let recording: HarcMobileLocalRecording

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    "Recording "
                        + recording.startedAt.formatted(
                            date: .omitted,
                            time: .shortened
                        )
                )
                Text(
                    recording.startedAt.formatted(
                        .dateTime.month(.abbreviated).day()
                    )
                        + " · "
                        + Self.duration(recording.duration)
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(stateTitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var stateTitle: String {
        switch recording.transferState {
        case .localOnly:
            "Waiting"
        case .transferring:
            "Sending"
        case .retryNeeded:
            "Retry"
        case .securityBlocked:
            "Failed"
        case .committed:
            "Sent"
        }
    }

    private static func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct HarcMobileLocalRecordingsView: View {
    @Environment(HarcMobileAppModel.self) private var model
    var recoveredOnly = false

    var body: some View {
        List {
            if let transfer = model.transferCoordinator {
                if let error = transfer.localRecordingsError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                let rows = transfer.localRecordings.filter { !recoveredOnly || model.recoveredIDs.contains($0.id) }
                if rows.isEmpty {
                    ContentUnavailableView(
                        recoveredOnly ? "No recovered recordings on this iPhone" : "No recordings on this iPhone",
                        systemImage: "iphone"
                    )
                }
                ForEach(rows) { recording in
                    HarcMobileLocalRecordingRow(
                        recording: recording,
                        captureIsActive:
                            model.captureCoordinator?.isRecording
                                ?? false,
                        retryTransfer:
                            transfer.retry(recordingUUID:),
                        transferRetryIsAvailable:
                            transfer.isCodecQualifiedForTransfers
                    )
                }
            } else {
                ProgressView("Opening protected local recordings…")
            }
        }
        .scrollContentBackground(.hidden)
        .background { HarcTideBackground() }
        .modifier(HarcMobileLibraryActionPresentation())
        .navigationTitle(recoveredOnly ? "Recovered" : "On This iPhone")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier(HarcMobileAccessibilityID.localRecordings)
    }
}

private struct HarcMobileAdvancedView: View {
    @Environment(HarcMobileAppModel.self) private var model
    @Binding var showsReviewSample: Bool
    @Binding var showsForgetConfirmation: Bool
    @State private var cacheResult: String?

    var body: some View {
        List {
            Section("Connection") {
                LabeledContent(
                    "Transport",
                    value: "Pinned TLS, signed grant"
                )
                LabeledContent("Transfer format", value: transferFormat)
                LabeledContent("Device ID") {
                    Button {
                        UIPasteboard.general.string = deviceID?.description
                    } label: {
                        Text(truncatedDeviceID + "  Copy")
                            .font(.caption.monospaced())
                    }
                    .disabled(deviceID == nil)
                    .accessibilityLabel("Copy device ID")
                }
            }

            Section {
                Button("Clear downloaded audio") {
                    guard let library = model.libraryCoordinator else { return }
                    do {
                        try library.clearDownloadedAudio()
                        cacheResult = "Downloaded audio cleared. Recordings made on this iPhone are unchanged."
                    } catch {
                        cacheResult = "Couldn’t clear all downloaded audio. Unlock this iPhone and try again."
                    }
                }
                Button("Rebuild Library cache") {
                    guard let library = model.libraryCoordinator else { return }
                    do {
                        try library.resetLibraryCache()
                        cacheResult = "Saved Mac list cleared. Check Mac Library in Setup & Sync for refresh progress."
                    } catch {
                        cacheResult = "Couldn’t rebuild the Mac list. Unlock this iPhone and try again."
                    }
                }
                if let cacheResult { Text(cacheResult).font(.footnote) }
            } header: {
                Text("Mac Library cache")
            } footer: {
                Text(
                    "Clearing removes audio downloaded from your Mac. Rebuilding removes its saved list until the next refresh. Audio recorded here and your notes stay on this iPhone."
                )
            }
            .disabled(model.libraryCoordinator == nil)

            Section("Recovery") {
                if recoveryCount == 0 {
                    Text("No files need recovery.")
                } else {
                    Text("\(recoveryCount) files need attention. Their audio is still on this iPhone. Keep Harc installed and contact support.")
                }
                if !model.recoveredIDs.isEmpty {
                    NavigationLink("Review recovered recordings") {
                        HarcMobileLocalRecordingsView(recoveredOnly: true)
                    }
                }
            }
            Section("Practice") {
                Button("Open offline review sample") {
                    showsReviewSample = true
                }
                .accessibilityIdentifier(
                    HarcMobileAccessibilityID.openReviewSample
                )
            }

            if model.pairingCoordinator?.pairedHostDisplayName != nil {
                Section {
                    Button(
                        "Forget \(macName)",
                        role: .destructive
                    ) {
                        showsForgetConfirmation = true
                    }
                } footer: {
                    Text(
                        "Removes the pairing from this iPhone only. Recordings stay here. To fully revoke access, remove this iPhone on your Mac too."
                    )
                }
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var transferFormat: String {
        let qualified =
            model.transferCoordinator?.isCodecQualifiedForTransfers ?? false
        return qualified ? "Lossless · qualified" : "Lossless · not qualified"
    }

    private var deviceID: DeviceID? {
        guard case .ready(let deviceID, _) = model.readiness else {
            return nil
        }
        return deviceID
    }

    private var truncatedDeviceID: String {
        guard let deviceID else { return "Unavailable" }
        return String(deviceID.description.prefix(16)) + "…"
    }

    private var recoveryCount: Int {
        model.rejectedCaptureMetadataFiles.count
    }

    private var macName: String {
        model.hostHealthCoordinator?.hostDisplayName
            ?? model.pairingCoordinator?.pairedHostDisplayName
            ?? "Mac"
    }
}

private struct HarcMobilePairingFlowView: View {
    @Environment(HarcMobileAppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    let window: HarcMobilePairingCoordinator.Window
    @State private var isScanning = true
    @State private var cameraFailed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                progressStrip
                    .padding(.horizontal, 20)
                    .padding(.top, 12)

                Group {
                    if isScanning {
                        scanStep
                    } else if let coordinator = model.pairingCoordinator {
                        pairingStep(coordinator)
                    } else {
                        ProgressView("Preparing secure pairing…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.pairingCoordinator?.cancelPairing(window)
                    }
                }
            }
        }
    }

    private var currentStep: Int {
        if isScanning { return 1 }
        return switch model.pairingCoordinator?.state {
        case .compareWords:
            2
        case .awaitingHostApproval, .paired:
            3
        default:
            1
        }
    }

    private var progressStrip: some View {
        HStack(alignment: .top, spacing: 8) {
            stepLabel(1, "Scan code")
            stepLabel(2, "Compare words")
            stepLabel(3, "Approve on Mac")
        }
    }

    private func stepLabel(_ step: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Capsule()
                .fill(
                    step <= currentStep
                        ? Color.accentColor
                        : Color.secondary.opacity(0.2)
                )
                .frame(height: 4)
            Text("\(step) \(label)")
                .font(.caption2)
                .fontWeight(step == currentStep ? .semibold : .regular)
                .foregroundStyle(
                    step <= currentStep ? .primary : .secondary
                )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var scanStep: some View {
        VStack(spacing: 18) {
            VStack(spacing: 8) {
                Text("Scan the code on your Mac")
                    .font(.title2.weight(.bold))
                Text(
                    "On your Mac, open Harc Settings → Devices & Sync → Pair a Device."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            HarcPairingScannerView(
                onCode: { code in
                    guard isScanning else { return }
                    isScanning = false
                    Task {
                        await model.pairingCoordinator?.begin(
                            scannedURI: code, in: window
                        )
                    }
                },
                onFailure: { message in
                    guard isScanning else { return }
                    isScanning = false
                    cameraFailed = true
                    model.pairingCoordinator?.scannerFailed(message, in: window)
                }
            )
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 260)
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .accessibilityIdentifier(
                HarcMobileAccessibilityID.scanPairingCode
            )

            Text(
                "The camera scans a short-lived code. Harc tries your Mac over the local network first. If your Mac allows Harc Remote, Cloudflare can relay pairing and keep connection details."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(28)
    }

    @ViewBuilder
    private func pairingStep(
        _ coordinator: HarcMobilePairingCoordinator
    ) -> some View {
        switch coordinator.state {
        case .connecting:
            VStack(spacing: 16) {
                ProgressView()
                Text("Securely connecting to your Mac…")
                    .foregroundStyle(.secondary)
            }
        case .compareWords(let host, let phrase, let expiresAt):
            compareWordsStep(
                coordinator,
                host: host,
                phrase: phrase,
                expiresAt: expiresAt
            )
        case .awaitingHostApproval(let host, _):
            VStack(spacing: 22) {
                ProgressView()
                    .controlSize(.large)
                Text("Approve this iPhone on \(host)")
                    .font(.title2.weight(.bold))
                Text(
                    "Check the words on your Mac and choose “They match, approve” to finish."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
            .padding(28)
        case .failed(let message):
            ContentUnavailableView {
                Label(
                    "Pairing couldn't finish",
                    systemImage: "exclamationmark.triangle"
                )
            } description: {
                Text(message)
            } actions: {
                if cameraFailed, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("Open Settings") { openURL(url) }
                }
                Button("Try again") {
                    coordinator.resetFailure(in: window)
                    cameraFailed = false
                    isScanning = true
                }
                .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
            }
        case .unpaired, .paired:
            ProgressView("Preparing pairing…")
        }
    }

    private func compareWordsStep(
        _ coordinator: HarcMobilePairingCoordinator,
        host: String,
        phrase: String,
        expiresAt: Date
    ) -> some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                Text("Do these words match?")
                    .font(.title2.weight(.bold))
                Text(
                    "\(host) is showing four words. They should be exactly the same as these."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible()), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2),
                spacing: 8
            ) {
                ForEach(Array(securityWords.enumerated()), id: \.offset) {
                    _, word in
                    Text(word)
                        .font(.title3.weight(.semibold).monospaced())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(
                            .quaternary,
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Security words: \(phrase)")

            Text("Code expires \(expiresAt, style: .relative)")
                .font(.footnote)
                .foregroundStyle(.secondary)

            Button("They match") {
                Task { await coordinator.confirmWordsMatch(in: window) }
            }
            .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier(
                HarcMobileAccessibilityID.pairingWordsMatch
            )

            Button("They don't match", role: .destructive) {
                coordinator.wordsDoNotMatch(in: window)
            }
            .accessibilityIdentifier(
                HarcMobileAccessibilityID.pairingWordsMismatch
            )
        }
        .padding(28)
    }

    private var securityWords: [String] {
        guard case .compareWords(_, let phrase, _) =
            model.pairingCoordinator?.state else {
            return []
        }
        return phrase.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

/// Decorative host symbol; its tile must contain the rendered glyph at every text size.
struct HarcMobileMacIcon: View {
    var body: some View {
        Image(systemName: "macmini")
            .resizable()
            .scaledToFit()
            .padding(10)
            .frame(width: 44, height: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}
