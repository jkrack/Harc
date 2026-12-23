import Foundation
import HarcDomain

/// This identity stays stable when a local recording reaches the Mac.
enum HarcMobileRecordingReference: Hashable, Codable, Sendable {
    case origin(OriginRecordingID)
    case canonical(CanonicalRecordingID)

    func resolve(
        local: [HarcMobileLocalRecording],
        host: [LibraryRecordingSummary],
        fallbackLocal: HarcMobileLocalRecording? = nil
    ) -> HarcMobileResolvedRecording {
        switch self {
        case .origin(let origin):
            let localRecording = local.first { $0.originID == origin }
                ?? fallbackLocal.flatMap { $0.originID == origin ? $0 : nil }
            let matches = host.filter { $0.originID == origin }
            // Ambiguous mappings must not enrich the local recording.
            return .init(local: localRecording, host: matches.count == 1 ? matches[0] : nil)
        case .canonical(let canonical):
            let hostRecording = host.first { $0.canonicalID == canonical }
            let localRecording = hostRecording?.originID.flatMap { origin in
                local.first { $0.originID == origin }
                    ?? fallbackLocal.flatMap { $0.originID == origin ? $0 : nil }
            }
            return .init(local: localRecording, host: hostRecording)
        }
    }
}

struct HarcMobileResolvedRecording: Equatable {
    let local: HarcMobileLocalRecording?
    let host: LibraryRecordingSummary?
}

/// Audio safety, processing and actual summary availability are independent.
struct HarcMobileRecordingDetailPresentation: Equatable {
    let localAudioMessage: String?
    let macAudioMessage: String
    let processingTitle: String
    let processingMessage: String
    let summaryPlaceholder: String?
    let warning: String?

    var processingSymbol: String {
        if processingTitle == "Connection needs attention" { return "lock.trianglebadge.exclamationmark" }
        if processingTitle.hasPrefix("Last known:") { return "clock" }
        if processingTitle.contains("needs") { return "exclamationmark.triangle" }
        if processingTitle == "Processing complete" { return "checkmark.circle" }
        return "desktopcomputer"
    }

    static func make(
        recording: HarcMobileResolvedRecording,
        hostHealth: HarcMobileHostHealthStatus,
        libraryIsOffline: Bool,
        summary: String?,
        partialRecording: Bool = false
    ) -> Self {
        let local = recording.local
        let host = recording.host
        let securityBlocked = local?.transferState == .securityBlocked
            || isPairingRepairRequired(hostHealth)
        let macMessage: String
        if local?.transferState == .committed {
            macMessage = "Mac receipt verified"
        } else if host?.canonicalAudio.availability == .available {
            macMessage = libraryIsOffline
                ? "Listed on your Mac at last sync" : "Listed on your Mac"
        } else if local?.canRetryDeniedUpload == true {
            macMessage = "Waiting for your retry"
        } else if securityBlocked {
            macMessage = "Sending blocked: pairing needs attention"
        } else {
            switch local?.transferState {
            case .transferring: macMessage = "Sending to your Mac"
            case .retryNeeded: macMessage = "Waiting to retry sending to your Mac"
            default: macMessage = "Not yet verified on your Mac"
            }
        }

        let title: String
        let message: String
        if local?.canRetryDeniedUpload == true {
            title = "Ready to retry"
            message = "Retry sending this recording to check for a receipt from your Mac."
        } else if securityBlocked {
            title = "Connection needs attention"
            message = "Review your Mac pairing in Setup & Sync before sending or updating this recording."
        } else if let host {
            let status: (String, String) = switch host.processing.state {
            case .pending:
                ("Waiting for processing", "Your Mac has not reported a transcript yet.")
            case .transcribing:
                ("Transcribing on your Mac", "Your Mac is preparing the transcript.")
            case .projecting:
                ("Preparing recording details", "Your Mac is preparing derived recording details.")
            case .ready:
                ("Processing complete", "Available results from your Mac appear below.")
            case .degraded:
                ("Some processing needs attention", "Some results may be incomplete. Review this recording on your Mac.")
            case .failedRecoverable:
                ("Processing needs another attempt", "Your Mac reported a processing failure. Audio safety is shown separately above.")
            }
            if libraryIsOffline {
                title = "Last known: " + status.0
                message = "Showing saved status. Reconnect to your Mac to check for updated results."
            } else {
                title = status.0
                message = status.1
            }
        } else {
            title = "Summaries need your Mac"
            switch hostHealth {
            case .unpaired:
                message = "Pair with your Mac in Setup & Sync to send this recording for processing."
            case .unavailable:
                message = "Reconnect to your Mac to send this recording and receive its transcript and summary when available."
            default:
                message = "After this recording reaches your Mac, available transcripts and summaries can appear here."
            }
        }
        let hasSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        return Self(
            localAudioMessage: local == nil ? nil : "Saved on this iPhone",
            macAudioMessage: macMessage,
            processingTitle: title,
            processingMessage: message,
            summaryPlaceholder: hasSummary ? nil : "No summary is available yet. Summaries require your Mac; processing status does not mean a summary has been generated.",
            warning: partialRecording
                ? "Recording stopped because storage ran out. Only the audio captured before storage was exhausted was saved."
                : nil
        )
    }

    private static func isPairingRepairRequired(_ health: HarcMobileHostHealthStatus) -> Bool {
        if case .pairingRepairRequired = health { return true }
        return false
    }
}

enum HarcMobilePostRecordingDecision {
    /// Both finalization outcomes open the recording; partial saves retain their warning.
    static func autoOpenSavedRecording(
        state: HarcMobileCaptureCoordinator.State,
        isRecordTab: Bool
    ) -> UUID? {
        guard isRecordTab else { return nil }
        switch state {
        case .saved(let id), .storageExhausted(let id): return id
        default: return nil
        }
    }

    static func canStartNewRecording(state: HarcMobileCaptureCoordinator.State) -> Bool {
        switch state {
        case .idle, .saved, .storageExhausted, .microphoneDenied, .failed: true
        case .requestingPermission, .starting, .recording, .stopping: false
        }
    }
}

/// Snapshot the exact copy at confirmation time. A late model or Mac reply
/// must not silently add more text to a previously reviewed clipboard action.
struct HarcMobilePromptCopy: Equatable, Sendable {
    let text: String
    let sections: String

    init?(title: String, detail: LibraryRecordingDetail?, notes: String?, localText: String?) {
        var headings = ["Title"]
        var values = ["# " + title]
        func add(_ heading: String, _ text: String?) {
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            headings.append(heading)
            values.append("## " + heading + "\n" + text)
        }
        add("Summary", detail?.summaryMarkdown)
        add("Action items", detail?.actionItemsMarkdown)
        add("Notes", notes)
        if let detail, let transcript = detail.transcriptText, !transcript.isEmpty {
            add("Transcript", SpeakerTranscriptLabelProjector.project(transcript, labels: detail.speakerLabels))
        } else {
            add("On-device transcript", localText)
        }
        guard headings.count > 1 else { return nil }
        self.text = values.joined(separator: "\n\n")
        self.sections = headings.joined(separator: ", ")
    }
}

/// Harc projects unlabeled turns as "Speaker 1: …". The prefix supplies a
/// picker suggestion only. Host admission still validates the submitted ID.
struct HarcMobileSpeakerChoice: Identifiable, Equatable, Sendable {
    let id: UInt32
    let example: String

    static func choices(in transcript: String?, excluding labels: [SpeakerLabel]) -> [Self] {
        guard let transcript else { return [] }
        var seen = Set(labels.map(\.speakerIndex))
        var choices: [Self] = []
        transcript.enumerateLines { line, _ in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("Speaker "), let colon = text.firstIndex(of: ":"),
                  let number = UInt32(text[..<colon].dropFirst("Speaker ".count)), number > 0,
                  seen.insert(number - 1).inserted else { return }
            let excerpt = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            choices.append(Self(id: number - 1, example: String(excerpt.prefix(100))))
        }
        return choices.sorted { $0.id < $1.id }
    }
}
