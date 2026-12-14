import SwiftUI
import HarcModels
import HarcSummarize

/// Models and what Harc does with them, in one pane.
///
/// These were two views in the old single-scroll Settings — a Models section
/// and a Summarization section — each rendering its own picker bound to the
/// same `activeSummarizerID`. Two controls for one value, a screen apart,
/// under two headers both reading "Summarization". They are one pane now, and
/// the active model is chosen in exactly one place: beside the row you
/// installed it from.
///
/// Models are downloaded on demand — nothing is installed by default, and
/// features that need one prompt the user via `ModelRequirementView`.
public struct AIModelsSettingsView: View {
    @EnvironmentObject private var prefs: HarcPreferences
    @EnvironmentObject private var modes: DictationModeStore
    @EnvironmentObject private var models: ModelManagerStore

    @State private var ramGB: Int = Self.physicalRAMGB()
    @State private var pendingRemoveID: String?
    /// Surfaced when `startDownload` throws before any state transition
    /// (low disk, another download running) — otherwise the click would
    /// visibly do nothing.
    @State private var downloadStartError: String?

    public init() {}

    public var body: some View {
        Group {
            Section {
                if let recommended = recommendation, isActiveSummarizerMissing {
                    Label("Recommended · \(recommended.displayName)", systemImage: "sparkles")
                        .font(.harcBody.weight(.medium))
                    Text("A good fit for this Mac’s memory. Download \(ByteCountFormatter.string(fromByteCount: recommended.totalBytes, countStyle: .file)) for local summaries and writing tools.")
                        .font(.harcLabel)
                } else if let active = ModelCatalog.descriptor(for: prefs.activeSummarizerID), !isActiveSummarizerMissing {
                    LabeledContent("Active model", value: active.displayName)
                }
                Text("Audio recording and speech recognition work independently of these optional models.")
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
                Picker("Performance", selection: $prefs.modelPerformanceMode) {
                    ForEach(HarcPreferences.ModelPerformanceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .settingsAnchor(.performance)
                Text(prefs.modelPerformanceMode.detail)
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
            } header: {
                Text("On-device AI")
            }

            Section {
                if let downloadStartError {
                    HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.harc(.attention))
                        Text(downloadStartError)
                            .font(.harcLabel)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button("Dismiss") { self.downloadStartError = nil }
                            .controlSize(.small)
                    }
                }
                ForEach(prioritizedModels) { d in
                    ModelRow(descriptor: d, ramGB: ramGB, active: d.id == prefs.activeSummarizerID,
                             onDownload: { download(d) },
                             onCancel:  { cancel(d) },
                             onRemove:  { pendingRemoveID = d.id })
                }
                activeSummarizerPicker
                    .settingsAnchor(.activeModel)
                if installedSummarizerCount >= 2, !extraInstalled.isEmpty {
                    reclaimSpaceCallout
                }
            } header: {
                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    Text("Summarizer")
                        .settingsAnchor(.downloads)
                }
            } footer: {
                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    Text("Larger models may take more time and memory.")
                    Text("Models download over HTTPS from Hugging Face, pinned to an exact version and checksum-verified before install. Downloads are the only time Harc's AI touches the network — inference is fully on-device.")
                }
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
            }

            Section {
                Toggle("Automatically summarize after recording", isOn: $prefs.autoSummarizeEnabled)
                    .settingsAnchor(.autoSummary)
                    .disabled(isActiveSummarizerMissing)
                Toggle("Also when on battery", isOn: $prefs.autoSummarizeOnBatteryEnabled)
                    .disabled(!prefs.autoSummarizeEnabled || isActiveSummarizerMissing)
                    .padding(.leading, HarcSpacing.lg)
                Toggle("Include summary in exports and Copy for Prompt", isOn: $prefs.includeSummaryInPrompt)
                    .settingsAnchor(.includeSummary)
            } header: {
                Text("Behavior")
            } footer: {
                VStack(alignment: .leading, spacing: 2) {
                    if isActiveSummarizerMissing {
                        Text("Install a model to enable summaries. You can still record and transcribe.")
                            .foregroundStyle(Color.harc(.failure))
                    }
                    Text("Summarizers are multi-GB resident and use power. The battery toggle is off by default.")
                    Text("When enabled, Markdown, DOCX, and prompt exports prepend Summary and Action Items above the transcript.")
                }
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
            }
        }
        .alert(
            "Remove this model?",
            isPresented: Binding(
                get: { pendingRemoveID != nil },
                set: { if !$0 { pendingRemoveID = nil } }
            ),
            presenting: pendingRemoveID
        ) { id in
            Button("Remove", role: .destructive) {
                Task {
                    // If removing the currently-active summarizer, roll the
                    // pref over to the highest installed tier (or the default)
                    // BEFORE the remove lands — otherwise the picker would
                    // briefly show its segment selected-but-disabled.
                    if prefs.activeSummarizerID == id {
                        let installed = Set(
                            ModelCatalog.descriptors(for: .summarizer)
                                .filter { models.state(of: $0.id).isInstalled }
                                .map(\.id)
                        )
                        prefs.activeSummarizerID = ModelCatalog.fallbackSummarizerID(
                            installed: installed,
                            excluding: id
                        )
                    }
                    await models.remove(id)
                    pendingRemoveID = nil
                }
            }
            Button("Cancel", role: .cancel) { pendingRemoveID = nil }
        } message: { id in
            if let d = ModelCatalog.descriptor(for: id) {
                Text(removalNotice(for: d))
            }
        }
        .task {
            await models.bootstrap()
            ActiveSummarizerReconciler.reconcile(preferences: prefs, models: models)
        }
        .onChange(of: models.states) { _, _ in
            ActiveSummarizerReconciler.reconcile(preferences: prefs, models: models)
        }
        .onChange(of: prefs.activeSummarizerID) { _, _ in
            ActiveSummarizerReconciler.reconcile(preferences: prefs, models: models)
        }
    }

    // MARK: - Active summarizer

    private var activeSummarizerPicker: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            Text("Active model")
                .font(.harcCaption)
                .foregroundStyle(Color.secondary)
            Picker("Active model", selection: $prefs.activeSummarizerID) {
                ForEach(summarizers) { d in
                    Text(d.tierDisplayName).tag(d.id)
                        .disabled(!models.state(of: d.id).isInstalled)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
        .padding(.top, HarcSpacing.xs)
    }

    // MARK: - Reclaim space

    /// Shown when more than one summarizer is installed: each installed
    /// model except the active one, with a one-click (confirmed) Remove.
    /// Wording is careful not to call the extras unused — a dictation mode
    /// may pin a non-active model via its optional `modelID`.
    private var reclaimSpaceCallout: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: "internaldrive")
                    .foregroundStyle(Color.secondary)
                Text("You have \(installedSummarizerCount) models installed. Unless a dictation mode uses them, only the active one is needed.")
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
            }
            ForEach(extraInstalled) { d in
                HStack {
                    Text(d.tierDisplayName)
                        .font(.harcLabel)
                    Spacer()
                    Button("Remove · \(ByteCountFormatter.string(fromByteCount: d.totalBytes, countStyle: .file))",
                           role: .destructive) {
                        pendingRemoveID = d.id
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.top, HarcSpacing.xs)
    }

    private var installedSummarizerCount: Int {
        summarizers.filter { models.state(of: $0.id).isInstalled }.count
    }

    /// Installed summarizers other than the active one, largest first.
    private var extraInstalled: [ModelDescriptor] {
        summarizers
            .filter { models.state(of: $0.id).isInstalled && $0.id != prefs.activeSummarizerID }
            .sorted { $0.totalBytes > $1.totalBytes }
    }

    private var isActiveSummarizerMissing: Bool {
        !models.state(of: prefs.activeSummarizerID).isInstalled
    }

    private var recommendation: ModelDescriptor? {
        guard let model = WelcomeSetupModel.suggestedSummarizer(ramGB: ramGB),
              model.manifestVerified, model.recommendedRAMGB <= ramGB else { return nil }
        return model
    }

    private var prioritizedModels: [ModelDescriptor] {
        let first = isActiveSummarizerMissing ? recommendation?.id : prefs.activeSummarizerID
        return summarizers.filter { $0.id == first } + summarizers.filter { $0.id != first }
    }

    private func removalNotice(for model: ModelDescriptor) -> String {
        var notes = ["Removing \(model.displayName) frees \(ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file))."]
        if prefs.activeSummarizerID == model.id {
            notes.append(installedSummarizerCount > 1
                ? "Summaries and modes using the default will switch to another installed model."
                : "New summaries and writing modes using the default will need another download.")
        }
        let pinned = modes.modes.filter { $0.modelID == model.id && $0.postProcess == .llm }.map(\.name)
        if !pinned.isEmpty {
            notes.append("Choose another model for \(pinned.joined(separator: ", ")) to keep using these modes.")
        }
        notes.append("Your recordings and saved summaries stay in place.")
        return notes.joined(separator: " ")
    }

    // MARK: - Actions

    private func download(_ d: ModelDescriptor) {
        downloadStartError = nil
        Task {
            do {
                try await models.download(d.id)
            } catch {
                // `startDownload` throws BEFORE any state transition (low
                // disk, another download running) — without this the click
                // does visibly nothing. Post-start failures render inline
                // via the row's `.failed` state.
                downloadStartError = error.localizedDescription
            }
        }
    }

    private func cancel(_ d: ModelDescriptor) {
        Task { await models.cancel(d.id) }
    }

    // MARK: - Data

    private var summarizers: [ModelDescriptor] {
        ModelCatalog.descriptors(for: .summarizer)
    }

    private static func physicalRAMGB() -> Int {
        let bytes = ProcessInfo.processInfo.physicalMemory
        return max(1, Int(bytes / (1024 * 1024 * 1024)))
    }
}

// MARK: - Row

private struct ModelRow: View {
    let descriptor: ModelDescriptor
    let ramGB: Int
    let active: Bool
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onRemove: () -> Void

    @EnvironmentObject private var models: ModelManagerStore

    var body: some View {
        HStack(alignment: .top, spacing: HarcSpacing.md) {
            VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                HStack(spacing: HarcSpacing.sm) {
                    Text(descriptor.displayName)
                        .font(.harcBody)
                        .fontWeight(.medium)
                    statusChip
                }
                DisclosureGroup("Details") {
                    Text("This Mac has \(ramGB) GB memory. Recommended memory is \(descriptor.recommendedRAMGB) GB.")
                        .font(.harcCaption)
                    Text(descriptor.summary)
                        .font(.harcLabel)
                        .foregroundStyle(Color.secondary)
                    // Provenance: link to the exact pinned revision so anyone can
                    // inspect precisely what will be downloaded.
                    Link(destination: descriptor.sourceURL) {
                        HStack(spacing: HarcSpacing.xs) {
                            Text(descriptor.repoID)
                            Image(systemName: "arrow.up.forward.square")
                        }
                        .font(.harcMono)
                        .foregroundStyle(Color.secondary)
                    }
                    .help("View this model at its pinned version on Hugging Face")
                }
                .font(.harcCaption)
                if ramGB < descriptor.recommendedRAMGB {
                    HStack(spacing: HarcSpacing.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(ramGB < descriptor.minRAMGB ? "Needs more memory than this Mac has." : "May run slowly on this Mac.")
                    }
                    .font(.harcCaption)
                    .foregroundStyle(Color.harc(.attention))
                }
                if case .failed(let reason) = state {
                    Text(reason)
                        .font(.harcLabel)
                        .foregroundStyle(Color.harc(.failure))
                }
                if case .downloading(let progress) = state {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 260)
                }
            }
            Spacer(minLength: 8)
            actionButton
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private var state: ModelInstallState {
        models.state(of: descriptor.id)
    }

    @ViewBuilder
    private var statusChip: some View {
        if !descriptor.manifestVerified {
            chip("Manifest pending", color: Color.harc(.attention))
        } else {
            switch state {
            case .installed:
                chip("\(active ? "Active" : "Installed") · \(sizeText)\(measuredSpeedSuffix)", color: Color.harc(.ready))
            case .downloading:
                chip("Downloading · \(sizeText)", color: Color.accentColor)
            case .verifying:
                chip("Verifying", color: Color.accentColor)
            case .failed:
                chip("Failed", color: Color.harc(.failure))
            case .absent:
                chip("Not installed · \(sizeText)", color: .secondary)
            }
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        if !descriptor.manifestVerified {
            Button("Download") { onDownload() }
                .controlSize(.small)
                .disabled(true)
                .help("Manifest hasn't been verified yet. Downloads are blocked until the manifest-refresh script runs.")
        } else {
            switch state {
            case .installed:
                Button("Remove", role: .destructive, action: onRemove)
                    .controlSize(.small)
            case .downloading, .verifying:
                Button("Cancel", action: onCancel)
                    .controlSize(.small)
            case .failed:
                Button("Retry", action: onDownload)
                    .controlSize(.small)
            case .absent:
                Button("Download") { onDownload() }
                    .controlSize(.small)
                    .disabled(ramGB < descriptor.minRAMGB)
            }
        }
    }

    private var sizeText: String {
        ByteCountFormatter.string(fromByteCount: descriptor.totalBytes, countStyle: .file)
    }

    /// " · ~27 tok/s on this Mac" once a summarization has measured this
    /// model here; empty until then (static row copy carries the estimate).
    private var measuredSpeedSuffix: String {
        guard let tps = MeasuredModelSpeed.tokensPerSecond(for: descriptor.id) else { return "" }
        return " · ~\(Int(tps.rounded())) tok/s"
    }

    private func chip(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.harcMono.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, HarcSpacing.sm)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(color.opacity(0.12))
            )
    }
}
