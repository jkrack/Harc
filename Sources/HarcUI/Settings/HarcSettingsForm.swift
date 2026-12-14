import SwiftUI
import HarcPresenceUI

/// Settings as a sidebar + detail split, the shape macOS System Settings
/// itself uses. It replaced a single 21-section scroll: the section count
/// had outgrown one page, related settings had drifted apart (transcription
/// knobs lived in three non-adjacent places), and a flat form has nowhere to
/// link to — cross-references had decayed into "the section below".
public struct HarcSettingsForm: View {
    private enum SidebarChoice: Hashable {
        case pane(SettingsPane)
        case search(SettingsSearchEntry)
    }
    @State private var selection = SettingsPane.general
    @EnvironmentObject private var bridge: HarcAppBridge
    @EnvironmentObject private var prefs: HarcPreferences
    @State private var query = ""
    @State private var highlight: SettingsTarget?
    @State private var navigationID = UUID()
    @State private var requestedControl: SettingsTarget?

    private var prerequisite: String? {
        if requestedControl == .repair, prefs.activeRuntimeRole == .host, !bridge.hostRuntimeReady {
            return "Repair tools are available once this Mac’s Host is running."
        }
        return requestedControl?.requirement(role: prefs.activeRuntimeRole, inserts: prefs.dictationInsertsAtCursor)
    }

    public init() {}

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 176, ideal: 196, max: 240)
        } detail: {
            detail
        }
        .frame(minWidth: 820, minHeight: 560)
        .background(HarcLibraryStyle.window)
        .tint(HarcLibraryStyle.accent)
        .onChange(of: bridge.requestedSettingsPane, initial: true) { _, requested in
            guard let requested else { return }
            let target: SettingsTarget?
            switch requested {
            case .hostSync where bridge.requestsReceiptInspection:
                target = .repair
            case .recording:
                target = bridge.destinationReady ? .microphone : .destination
            default:
                target = nil
            }
            bridge.requestsReceiptInspection = false
            navigate(to: requested, target: target)
            bridge.requestedSettingsPane = nil
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: Binding<SidebarChoice?>(
            get: { isSearching ? nil : .pane(selection) },
            set: { choice in
                switch choice {
                case .pane(let pane): navigate(to: pane)
                case .search(let entry): navigate(to: entry.pane, target: entry.target)
                case nil: break
                }
            }
        )) {
            if isSearching {
                searchResults
            } else {
                ForEach(SettingsPane.allCases) { pane in
                    Label(pane.title, systemImage: pane.symbolName)
                        .font(.harcBody)
                        .padding(.vertical, HarcSpacing.xs)
                        .foregroundStyle(.primary)
                        .listRowBackground(RoundedRectangle(cornerRadius: HarcSpacing.sm)
                            .fill(selection == pane ? HarcLibraryStyle.selection : Color.clear))
                        .background(TideSidebarSelectionStyle().allowsHitTesting(false))
                        .tag(SidebarChoice.pane(pane))
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(HarcLibraryStyle.sidebar)
        .searchable(text: $query, placement: .sidebar, prompt: "Search settings")
        .accessibilityIdentifier("harc.settings.sidebar")
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    @ViewBuilder
    private var searchResults: some View {
        let results = SettingsSearchIndex.results(
            for: query, microphoneNames: bridge.availableMicrophones.map(\.name) + [bridge.selectedMicrophoneName]
        )
        if results.isEmpty {
            Text("No settings match “\(query.trimmingCharacters(in: .whitespaces))”.")
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
                .padding(.vertical, HarcSpacing.xs)
        } else {
            // Grouped by pane so a hit reads as "Speakers — in Transcription",
            // which teaches where the setting lives instead of teleporting to
            // it with no context.
            ForEach(panesWithResults(results), id: \.self) { pane in
                Section(pane.title) {
                    ForEach(results.filter { $0.pane == pane }) { entry in
                        Label(entry.label, systemImage: pane.symbolName)
                            .tag(SidebarChoice.search(entry))
                    }
                }
            }
        }
    }

    private func panesWithResults(_ results: [SettingsSearchEntry]) -> [SettingsPane] {
        SettingsPane.allCases.filter { pane in results.contains { $0.pane == pane } }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        let pane = selection
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                Text(pane.title)
                    .font(HarcLibraryStyle.title)
                    .accessibilityIdentifier("harc.settings.heading")
                Text(pane.summary)
                    .font(.harcLabel)
                    .foregroundStyle(.secondary)
            }
            .padding(HarcSpacing.xl)
            Divider()
            if let prerequisite {
                Label(prerequisite, systemImage: "info.circle")
                    .font(.harcLabel)
                    .padding(HarcSpacing.md)
            }
            ScrollViewReader { reader in
                Form {
                    switch pane {
                    case .general:
                        GeneralSettingsView()
                    case .hostSync:
                        HostSyncSettingsView(revealAdvancedRepair: highlight == .repair)
                    case .recording:
                        RecordingSettingsView()
                    case .transcription:
                        TranscriptionSettingsView { navigate(to: .modes, target: .vocabulary) }
                    case .dictation:
                        DictationSettingsView { navigate(to: .modes, target: .modes) }
                    case .modes:
                        DictationModesSettingsView()
                        VocabularySettingsSection()
                    case .ai:
                        AIModelsSettingsView()
                    case .agents:
                        AgentsSettingsView()
                    case .about:
                        AboutSettingsView()
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .accessibilityIdentifier("harc.settings.form.\(pane.rawValue)")
                .environment(\.highlightedSetting, highlight)
                .task(id: navigationID) {
                    guard let highlight else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    reader.scrollTo(highlight, anchor: .center)
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    self.highlight = nil
                }
            }
        }
        .background(HarcLibraryStyle.window)
        .navigationTitle(pane.title)
    }

    private func navigate(to pane: SettingsPane, target: SettingsTarget? = nil) {
        query = ""
        selection = pane
        requestedControl = target
        if prerequisite != nil {
            highlight = target == .restore ? .delivery : .role
        } else {
            highlight = target
        }
        navigationID = UUID()
    }
}
