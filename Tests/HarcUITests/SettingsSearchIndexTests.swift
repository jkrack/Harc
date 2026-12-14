import Foundation
import Testing
import HarcCore
@testable import HarcUI

struct SettingsSearchIndexTests {
    @Test("every pane is reachable by search")
    func everyPaneIsIndexed() {
        for pane in SettingsPane.allCases {
            let entries = SettingsSearchIndex.entries.filter { $0.pane == pane }
            #expect(
                !entries.isEmpty,
                "\(pane.title) has no search entries — it can only be found by scrolling the sidebar."
            )
        }
    }

    @Test("an empty or whitespace query matches nothing")
    func emptyQueryMatchesNothing() {
        #expect(SettingsSearchIndex.results(for: "").isEmpty)
        #expect(SettingsSearchIndex.results(for: "   ").isEmpty)
    }

    /// The point of the keyword lists: settings are findable by the name the
    /// user knows, not only the label Harc prints. "Diarization" appears
    /// nowhere in the visible label "Speakers".
    @Test(
        "settings are findable by the word a user would actually type",
        arguments: [
            ("diarization", SettingsPane.transcription),
            ("vad", SettingsPane.transcription),
            ("jargon", SettingsPane.modes),
            ("dictionary", SettingsPane.modes),
            ("dictation modes", SettingsPane.modes),
            ("push to talk", SettingsPane.dictation),
            ("gemma", SettingsPane.ai),
            ("hugging face", SettingsPane.ai),
            ("uninstall", SettingsPane.about),
            ("tcc", SettingsPane.about),
            ("zoom", SettingsPane.recording),
            ("login item", SettingsPane.general),
            ("last seen", SettingsPane.hostSync),
            ("grpc", SettingsPane.hostSync),
            ("missing recordings", SettingsPane.hostSync),
            ("receipts", SettingsPane.hostSync),
            ("moved library", SettingsPane.hostSync),
        ]
    )
    func findsByKeyword(query: String, expected: SettingsPane) {
        let panes = Set(SettingsSearchIndex.results(for: query).map(\.pane))
        #expect(
            panes.contains(expected),
            "\"\(query)\" should surface a setting in \(expected.title); matched \(panes.map(\.title))"
        )
    }

    @Test("matching ignores case and surrounding whitespace")
    func matchingIsCaseAndWhitespaceInsensitive() {
        let plain = SettingsSearchIndex.results(for: "vocabulary")
        let shouty = SettingsSearchIndex.results(for: "  VOCABULARY  ")
        #expect(!plain.isEmpty)
        #expect(plain.map(\.id) == shouty.map(\.id))
    }

    @Test("a pane's own name finds its settings")
    func paneTitleMatches() {
        for pane in SettingsPane.allCases {
            let panes = Set(SettingsSearchIndex.results(for: pane.title).map(\.pane))
            #expect(panes.contains(pane), "Searching \"\(pane.title)\" should reach that pane.")
        }
    }

    @Test("entry identifiers are unique")
    func entryIDsAreUnique() {
        let ids = SettingsSearchIndex.entries.map(\.id)
        #expect(ids.count == Set(ids).count, "Duplicate search entries render as duplicate sidebar rows.")
    }
}


@MainActor
struct SettingsExperienceTests {
    @Test("saved roles describe the next launch and do not alter a running Client")
    func launchRolesStayFrozen() throws {
        let suite = "Harc-Role-Fixture-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("client", forKey: "harc.runtimeRole")
        let client = HarcPreferences(defaults: defaults)
        client.runtimeRole = .standalone
        #expect(client.activeRuntimeRole == .client)
        #expect(client.runtimeRole == .standalone)
        let standalone = HarcPreferences(defaults: defaults)
        #expect(standalone.activeRuntimeRole == .standalone)
        standalone.runtimeRole = .host
        #expect(standalone.activeRuntimeRole == .standalone)
        #expect(HarcPreferences(defaults: defaults).activeRuntimeRole == .host)
    }

    @Test("a rejected login item reflects actual status and explains how to recover")
    func loginRegistrationFails() {
        let denied = LaunchAtLoginState(actual: .requiresApproval, requested: true)
        #expect(!denied.enabled)
        #expect(denied.message?.contains("Login Items") == true)
        let failed = LaunchAtLoginState(actual: .enabled, requested: false, registrationError: "Fixture error")
        #expect(failed.enabled)
        #expect(failed.message?.contains("Fixture error") == true)
        #expect(LaunchAtLoginState(actual: .notRegistered, requested: true).message != nil)
        #expect(LaunchAtLoginState(actual: .enabled).message == nil)
    }

    @Test("offline, waiting for audio transfer and pending processing stay distinct")
    func clientStatusHeadlines() {
        let now = Date()
        func headline(_ state: ClientHostConnectionState, recordings: ClientHostHealthSnapshot.Work,
                      processing: ClientHostHealthSnapshot.Work) -> String {
            let snapshot = ClientHostHealthSnapshot(
                trust: .adopted, route: .direct, session: .idle,
                recordings: recordings, processing: processing,
                speakers: .unknown, lastAuthenticatedAt: now
            )
            return HostSyncSettingsView.connectionTitle(state, snapshot: snapshot)
        }
        let offline = headline(.paired(lastContact: now, pending: 1), recordings: .pending(1), processing: .current)
        let sending = headline(.connected(lastContact: now, pending: 1), recordings: .pending(1), processing: .current)
        let processing = headline(.connected(lastContact: now, pending: 0), recordings: .current, processing: .pending(1))
        #expect(offline.contains("not currently connected"))
        #expect(sending.contains("waiting to send"))
        #expect(processing.contains("Processing pending"))
        #expect(Set([offline, sending, processing]).count == 3)
    }

    @Test("uninstall guidance protects recordings and recovery sources")
    func safeUninstall() {
        let text = StorageSettingsSection.uninstallAdvice
        #expect(text.contains("Keep your recordings and Library"))
        #expect(text.contains("Recovery"))
        #expect(!text.contains("remove the folders"))
    }

    @Test("restart and permission reset respect preparation, capture, stop and delayed save")
    func mayRestartOnlyAfterSaving() {
        let state = RecordingState()
        let bridge = HarcAppBridge(recordingState: state, trayState: PostStopTrayState())
        #expect(RestartControls.mayRestart(bridge))
        state.markPreparing()
        #expect(!RestartControls.mayRestart(bridge))
        state.markStarted(at: Date())
        #expect(!RestartControls.mayRestart(bridge))
        state.markStopRequested()
        bridge.beginRecordingStop()
        state.markIdle()
        #expect(!RestartControls.mayRestart(bridge))
        bridge.endRecordingStop()
        bridge.canRestartSafely = { false }
        #expect(!RestartControls.mayRestart(bridge))
        bridge.canRestartSafely = { true }
        #expect(RestartControls.mayRestart(bridge))
    }

    @Test("first capture names the actual blocker without requiring speech or paste")
    func captureRequirements() {
        #expect(FirstCaptureBlocker.resolve(busy: false, destination: false, microphoneAccess: true, input: true) == .destination)
        #expect(FirstCaptureBlocker.resolve(busy: false, destination: true, microphoneAccess: false, input: true) == .microphoneAccess)
        #expect(FirstCaptureBlocker.resolve(busy: false, destination: true, microphoneAccess: true, input: false) == .microphone)
        #expect(FirstCaptureBlocker.resolve(busy: false, destination: true, microphoneAccess: true, input: true) == nil)
    }

    @Test("microphone aliases, vocabulary and role requirements identify precise destinations")
    func searchTargets() {
        #expect(SettingsSearchIndex.results(for: "microphone").first?.target == .microphone)
        #expect(SettingsSearchIndex.results(for: "podcast", microphoneNames: ["Podcast Studio"]).first?.target == .microphone)
        #expect(SettingsSearchIndex.results(for: "vocabulary").first?.target == .vocabulary)
        #expect(SettingsSearchIndex.results(for: "recovery").first?.target == .recover)
        #expect(Set(SettingsTarget.allCases) == Set(SettingsSearchIndex.entries.map(\.target)))
        #expect(SettingsTarget.repair.requirement(role: .client, inserts: false) != nil)
        #expect(SettingsTarget.repair.requirement(role: .host, inserts: false) == nil)
        #expect(SettingsTarget.restore.requirement(role: .standalone, inserts: false) != nil)
    }

    @Test("disabling post-processing does not trap a customized built-in")
    func disabledModeCanReset() throws {
        var mode = try #require(DictationMode.builtIn(id: "builtin.cleanup"))
        #expect(!mode.canReset)
        mode.postProcess = .none
        #expect(mode.canEdit)
        #expect(mode.canReset)
        let preview = DictationSettingsView.deliveryPreview(trigger: .toggle, inserts: false)
        #expect(preview.contains("Press again"))
        #expect(preview.contains("clipboard"))
        #expect(!preview.contains("cursor"))
    }

    @Test("the sample applies saved rules in order and then the unsaved replacement")
    func vocabularyPreview() {
        let vocabulary = Vocabulary(entries: [VocabularyEntry(from: "a", to: "b")])
        #expect(VocabularySettingsSection.preview("a", using: vocabulary, from: "b", to: "c") == "c")
        #expect(vocabulary.entries.count == 1)
    }

    @Test("a late response cannot replace a new selection, a retry or a deleted item")
    func rewriteOwnership() {
        var rewrite = DictationRewrite()
        let mode = DictationMode.builtIns[0]
        let a = rewrite.begin(entryID: "A", mode: mode)
        let b = rewrite.begin(entryID: "B", mode: mode)
        rewrite.finish(a, entryID: "A", output: .success("wrong"))
        #expect(rewrite.result == nil)
        #expect(rewrite.isRunning)
        rewrite.finish(b, entryID: "B", output: .failure(CocoaError(.fileReadUnknown)))
        #expect(rewrite.result == nil)
        #expect(rewrite.failure != nil)
        let retry = rewrite.begin(entryID: "B", mode: mode)
        rewrite.finish(b, entryID: "B", output: .success("stale"))
        #expect(rewrite.result == nil)
        rewrite.finish(retry, entryID: "B", output: .success("current"))
        #expect(rewrite.result == "current")
        let deleted = rewrite.begin(entryID: "B", mode: mode)
        rewrite = DictationRewrite()
        rewrite.finish(deleted, entryID: "B", output: .success("deleted"))
        #expect(rewrite.result == nil)
    }

    @Test("removing a practice thought requires the exact current item and preserves other thoughts")
    func practiceRemoval() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("thoughts.json")
        let store = QuickThoughtStore(fileURL: file)
        let original = store.newThought()
        try store.append("keep", to: original)
        let practice = store.newThought()
        try store.append("sample", to: practice)
        let before = try #require(store.thoughts.first { $0.id == practice })
        try store.append("edit", to: practice)
        #expect(!store.remove(before))
        let current = try #require(store.thoughts.first { $0.id == practice })
        #expect(store.remove(current))
        #expect(QuickThoughtStore(fileURL: file).thoughts.map(\.id) == [original])
    }
}
