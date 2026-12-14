import SwiftUI

/// The Settings sidebar's panes. Ordering here is the sidebar's order:
/// everyday configuration first, reference and troubleshooting last.
public enum SettingsPane: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case hostSync
    case recording
    case transcription
    case dictation
    case modes
    case ai
    case agents
    case about

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .hostSync: return "Devices & Sync"
        case .recording: return "Recording"
        case .transcription: return "Transcription"
        case .dictation: return "Dictation"
        case .modes: return "Writing Tools"
        case .ai: return "AI Models"
        case .agents: return "Agents"
        case .about: return "About"
        }
    }

    var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .hostSync: return "network"
        case .recording: return "record.circle"
        case .transcription: return "text.quote"
        case .dictation: return "mic"
        case .modes: return "sparkles"
        case .ai: return "brain"
        case .agents: return "point.3.connected.trianglepath.dotted"
        case .about: return "info.circle"
        }
    }

    var summary: String {
        switch self {
        case .general: return "Appearance and startup."
        case .hostSync: return "Choose this Mac’s role and manage trusted connections."
        case .recording: return "Capture controls, recording destinations, and what happens when you stop."
        case .transcription: return "Choose how audio becomes a transcript and keep the Library searchable."
        case .dictation: return "Choose how dictation starts, delivers text, and keeps local history."
        case .modes: return "Manage writing modes, app rules, and vocabulary."
        case .ai: return "Manage models and automatic summaries on this Mac."
        case .agents: return "Connect tools to your Harc Library with local MCP access."
        case .about: return "Version, updates, storage, and troubleshooting."
        }
    }
}

// MARK: - Search

/// One searchable setting. `keywords` carries the words a user is likely to
/// type that don't appear in the visible label — "diarization" for Speakers,
/// "quarantine" for the permission reset — so search finds settings by the
/// name the user knows them by, not only the name Harc prints.
struct SettingsSearchEntry: Identifiable, Hashable, Sendable {
    let target: SettingsTarget
    let pane: SettingsPane
    let label: String
    let keywords: [String]

    var id: SettingsTarget { target }

    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return false }
        if label.lowercased().contains(needle) { return true }
        if pane.title.lowercased().contains(needle) { return true }
        return keywords.contains { $0.lowercased().contains(needle) }
    }
}

enum SettingsSearchIndex {
    static func results(for query: String, microphoneNames: [String] = []) -> [SettingsSearchEntry] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        return entries.filter { entry in
            entry.matches(query) || (entry.target == .microphone
                && microphoneNames.contains { $0.localizedCaseInsensitiveContains(needle) })
        }
    }

    static let entries: [SettingsSearchEntry] = [
        // General
        .init(target: .appearance, pane: .general, label: "Appearance",
              keywords: ["theme", "dark mode", "light", "system"]),
        .init(target: .login, pane: .general, label: "Launch at login",
              keywords: ["startup", "start", "boot", "login item"]),

        // Host & Sync
        .init(target: .role, pane: .hostSync, label: "This Mac’s role",
              keywords: ["standalone", "host", "client", "mode", "role"]),
        .init(target: .connection, pane: .hostSync, label: "Host connection",
              keywords: ["connected", "paired", "pairing", "online", "offline", "last seen", "authenticated"]),
        .init(target: .recover, pane: .hostSync, label: "Recover & Sync",
              keywords: ["recover", "recovery", "retry", "archive", "outbox", "missing recordings", "transfer"]),
        .init(target: .log, pane: .hostSync, label: "Developer Log",
              keywords: ["diagnostic", "debug", "grpc", "error", "troubleshoot", "copy log"]),
        .init(target: .repair, pane: .hostSync, label: "Advanced repair tools",
              keywords: ["repair", "receipts", "verify", "moved library", "rebind"]),
        .init(target: .remote, pane: .hostSync, label: "Harc Remote",
              keywords: ["relay", "vpn", "other networks", "cloudflare", "tunnel"]),

        // Recording
        .init(target: .microphone, pane: .recording, label: "Primary microphone",
              keywords: ["mic", "input", "source", "device", "headset"]),
        .init(target: .destination, pane: .recording, label: "Destination folder",
              keywords: ["save", "where", "location", "path", "documents", "output"]),
        .init(target: .recordHotkey, pane: .recording, label: "Recording hotkey",
              keywords: ["shortcut", "key", "toggle", "global"]),
        .init(target: .quickCapture, pane: .recording, label: "Quick Capture",
              keywords: ["quick", "sheet", "name", "title", "start", "island", "pill"]),
        .init(target: .systemAudio, pane: .recording, label: "Capture system audio",
              keywords: ["system audio", "screen", "call", "other side", "mic only",
                         "screencapturekit", "speakers"]),
        .init(target: .silence, pane: .recording, label: "Auto-stop when silent",
              keywords: ["silence", "timeout", "idle", "stop"]),
        .init(target: .preRoll, pane: .recording, label: "Capture before you press record",
              keywords: ["retroactive", "pre-roll", "preroll", "rewind", "buffer",
                         "before", "missed", "back in time", "always on"]),
        .init(target: .hardCap, pane: .recording, label: "Hard duration cap",
              keywords: ["maximum", "length", "limit", "cap"]),
        .init(target: .autoPaste, pane: .recording, label: "Auto-paste on stop",
              keywords: ["clipboard", "insert", "paste", "deny", "block", "excluded apps"]),
        .init(target: .postStop, pane: .recording, label: "Post-stop notification",
              keywords: ["notify", "banner", "alert"]),
        .init(target: .meetings, pane: .recording, label: "Meeting detection",
              keywords: ["zoom", "teams", "slack", "meet", "monitored apps", "auto start"]),

        // Transcription
        .init(target: .speakers, pane: .transcription, label: "Speakers",
              keywords: ["diarization", "diarize", "who", "labels", "speaker 1"]),
        .init(target: .vad, pane: .transcription, label: "Voice-activity detection",
              keywords: ["vad", "silence", "skip", "battery"]),
        .init(target: .duration, pane: .transcription, label: "Chunk duration",
              keywords: ["slice", "interval", "window", "60", "background"]),
        .init(target: .semantic, pane: .transcription, label: "Blend meaning into search",
              keywords: ["semantic", "vector", "embedding", "similarity", "hybrid", "search"]),
        .init(target: .index, pane: .transcription, label: "Search index",
              keywords: ["index", "reindex", "rebuild", "embeddings", "chunks", "search"]),
        .init(target: .reprocess, pane: .transcription, label: "Re-transcribe archive",
              keywords: ["reprocess", "redo", "again", "upgrade", "backfill", "old recordings", "model"]),

        // Dictation
        .init(target: .dictationHotkey, pane: .dictation, label: "Dictation hotkey",
              keywords: ["shortcut", "push to talk", "key"]),
        .init(target: .trigger, pane: .dictation, label: "Trigger style",
              keywords: ["push to talk", "toggle", "hold"]),
        .init(target: .delivery, pane: .dictation, label: "Dictated text",
              keywords: ["cursor", "insert", "clipboard", "copy"]),
        .init(target: .commands, pane: .dictation, label: "Spoken commands",
              keywords: ["new line", "new paragraph", "scratch that", "delete that", "inline", "commands", "voice editing"]),
        .init(target: .restore, pane: .dictation, label: "Restore clipboard after inserting",
              keywords: ["clipboard", "pasteboard", "restore"]),
        .init(target: .sounds, pane: .dictation, label: "Sounds",
              keywords: ["audio", "chime", "beep", "feedback"]),
        .init(target: .pill, pane: .dictation, label: "Keep the dictation pill on screen",
              keywords: ["hud", "pill", "overlay", "persistent"]),
        .init(target: .warm, pane: .dictation, label: "Keep dictation ready",
              keywords: ["warm", "fast", "latency", "preload", "memory"]),
        .init(target: .history, pane: .dictation, label: "Keep dictation history",
              keywords: ["history", "privacy", "log", "recent"]),

        // Writing Tools
        .init(target: .vocabulary, pane: .modes, label: "Vocabulary",
              keywords: ["dictionary", "replace", "spelling", "acronym", "jargon", "names", "corrections"]),
        .init(target: .modes, pane: .modes, label: "Dictation modes",
              keywords: ["clean-up", "email", "message", "answer", "prompt", "rewrite"]),
        .init(target: .rules, pane: .modes, label: "Per-app mode rules",
              keywords: ["activate", "apps", "automatic", "frontmost"]),

        // AI Models
        .init(target: .activeModel, pane: .ai, label: "Active summarizer",
              keywords: ["model", "gemma", "qwen", "tier", "summary"]),
        .init(target: .downloads, pane: .ai, label: "Download models",
              keywords: ["install", "remove", "disk", "gb", "hugging face"]),
        .init(target: .performance, pane: .ai, label: "Performance",
              keywords: ["speed", "quality", "tokens", "throughput"]),
        .init(target: .autoSummary, pane: .ai, label: "Automatically summarize after recording",
              keywords: ["auto", "summary", "battery"]),
        .init(target: .includeSummary, pane: .ai, label: "Include summary in exports",
              keywords: ["prompt", "copy", "export", "markdown", "docx"]),

        // Agents
        .init(target: .connectAgent, pane: .agents, label: "Connect an agent (MCP)",
              keywords: ["mcp", "claude", "model context protocol", "connect",
                         "chatgpt", "server", "bridge", "claude desktop", "claude code",
                         "desktop", "config", "json", "add to claude"]),
        .init(target: .agentAccess, pane: .agents, label: "What agents can read and write",
              keywords: ["tools", "search", "notes", "append", "write back",
                         "read-only", "transcript", "permissions"]),

        // About
        .init(target: .hangs, pane: .about, label: "Save local hang reports",
              keywords: ["hang", "freeze", "beachball", "slow", "diagnostics", "stack", "sample", "troubleshooting"]),
        .init(target: .updates, pane: .about, label: "Check for updates",
              keywords: ["sparkle", "version", "upgrade", "release"]),
        .init(target: .storage, pane: .about, label: "Storage",
              keywords: ["disk", "space", "uninstall", "size", "caches", "reveal"]),
        .init(target: .permissions, pane: .about, label: "Recording permissions",
              keywords: ["privacy", "microphone", "screen", "reset", "repair", "access", "tcc"]),
    ]
}


/// Typed anchors keep localization independent of search navigation.
enum SettingsTarget: Hashable, CaseIterable, Sendable {
    case appearance, login, role, connection, recover, log
    case repair, remote, microphone, destination, recordHotkey, quickCapture
    case systemAudio, silence, preRoll, hardCap, autoPaste, postStop
    case meetings, speakers, vad, duration, semantic, index
    case reprocess, dictationHotkey, trigger, delivery, commands, restore
    case sounds, pill, warm, history, vocabulary, modes
    case rules, activeModel, downloads, performance, autoSummary, includeSummary
    case connectAgent, agentAccess, hangs, updates, storage, permissions

    func requirement(role: HarcPreferences.RuntimeRole, inserts: Bool) -> String? {
        switch self {
        case .connection, .recover, .log:
            role == .client ? nil : "Available in Client mode. Choose Client in Devices & Sync, then restart Harc."
        case .repair:
            role == .host ? nil : "Available in Host mode. Choose Host in Devices & Sync, then restart Harc."
        case .remote:
            role == .standalone ? "Harc Remote requires Host or Client mode." : nil
        case .restore:
            inserts ? nil : "Choose Insert at the cursor to restore your clipboard after insertion."
        default:
            nil
        }
    }
}

extension EnvironmentValues {
    @Entry var highlightedSetting: SettingsTarget? = nil
}

private struct SettingsHighlight: ViewModifier {
    let target: SettingsTarget
    @Environment(\.highlightedSetting) private var highlighted

    func body(content: Content) -> some View {
        content.background {
            if highlighted == target {
                RoundedRectangle(cornerRadius: HarcSpacing.sm)
                    .fill(Color.accentColor.opacity(0.12))
                    .padding(-HarcSpacing.xs)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func settingsAnchor(_ target: SettingsTarget) -> some View {
        modifier(SettingsHighlight(target: target)).id(target)
    }
}
