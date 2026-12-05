import SwiftUI
import KeyboardShortcuts

/// Dictation behaviour: hotkey, trigger style, insertion, sounds, keep-warm,
/// and history. Writing Tools holds modes and vocabulary.
public struct DictationSettingsView: View {
    @EnvironmentObject private var prefs: HarcPreferences
    private let openWritingTools: (() -> Void)?

    public init(openWritingTools: (() -> Void)? = nil) {
        self.openWritingTools = openWritingTools
    }

    public var body: some View {
        if let openWritingTools {
            Section {
                Button("Manage Modes and Vocabulary", action: openWritingTools)
            } header: {
                Text("Writing Tools")
            }
        }

        Section {
            KeyboardShortcuts.Recorder("Dictation hotkey", name: .pushToTalkDictation)
            Picker("Trigger", selection: $prefs.dictationTriggerStyle) {
                ForEach(HarcPreferences.DictationTriggerStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
            Picker("Dictated text", selection: $prefs.dictationInsertsAtCursor) {
                Text("Insert at the cursor").tag(true)
                Text("Copy to the clipboard").tag(false)
            }
            if prefs.dictationInsertsAtCursor {
                Toggle(isOn: $prefs.restoreClipboardAfterInsert) {
                    SettingsControlLabel("Restore clipboard after inserting", detail: "Put your previous clipboard contents back after insertion.")
                }
            }
        } header: {
            Text("Shortcut & delivery")
        } footer: {
            Text(prefs.dictationTriggerStyle == .pushToTalk
                 ? "Hold the shortcut to dictate. Release it to finish."
                 : "Press the shortcut to start dictating, then press it again to finish.")
                .font(.harcCaption)
                .foregroundStyle(.secondary)
        }

        Section {
            Toggle("Sounds", isOn: $prefs.dictationSoundsEnabled)
            Toggle(isOn: $prefs.persistentDictationHUD) {
                SettingsControlLabel("Keep the dictation pill on screen", detail: "Show idle controls. Hover to start dictation or change modes.")
            }
            Toggle(isOn: $prefs.dictationInlineCommandsEnabled) {
                SettingsControlLabel("Spoken commands", detail: "Say “new line”, “new paragraph”, or “scratch that” as a short sentence.")
            }
            .help("Commands inside ordinary sentences are left alone.")
        } header: {
            Text("Controls & feedback")
        }

        Section {
            Toggle(isOn: $prefs.keepDictationWarm) {
                SettingsControlLabel("Keep dictation ready", detail: "Keep the speech model in memory for a faster start.")
            }
            if prefs.keepDictationWarm {
                Picker("Keep the model loaded", selection: $prefs.keepDictationWarmWindow) {
                    ForEach(HarcPreferences.DictationKeepWarmWindow.allCases) { window in
                        Text(window.displayName).tag(window)
                    }
                }
            }
        } header: {
            Text("Performance")
        }

        Section {
            Toggle(isOn: $prefs.dictationHistoryEnabled) {
                SettingsControlLabel("Keep dictation history", detail: "Save your last \(DictationHistoryStore.maxEntries) dictations on this Mac. Turn off to stop saving new history.")
            }
        } header: {
            Text("Privacy")
        }

        if let openWritingTools {
            Section {
                Button("Manage Modes and Vocabulary", action: openWritingTools)
            } header: {
                Text("Writing Tools")
            }
        }
    }
}
