import Foundation
import HarcCore

/// Read-only presentation. A saved name is never evidence of confirmation.
enum SpeakerReviewPresentation {
    static func assignmentTitle(_ name: String?, speakerIndex: Int) -> String {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty || trimmed == "Speaker \(speakerIndex + 1)" ? "Assign person…" : trimmed
    }

    static func statusText(_ isUserConfirmed: Bool?) -> String {
        switch isUserConfirmed {
        case true?: return "Confirmed"
        case false?: return "Auto-matched"
        case nil: return "Confirmation unknown"
        }
    }

    static func statusDetail(_ isUserConfirmed: Bool?) -> String {
        switch isUserConfirmed {
        case true?: return "You confirmed this identity."
        case false?: return "Harc matched this name automatically. You have not confirmed it."
        case nil: return "No confirmation record is available for this label. Choose a person to review it."
        }
    }

    /// The playback timeline may include a track with no attributed words.
    /// Labels and acoustic tracks are different inventories, not people counts.
    static func trackCount(timeline: [SpeakerSegment], fallbackIndices: [Int]) -> Int {
        if !timeline.isEmpty { return Set(timeline.map(\.speaker)).count }
        return Set(fallbackIndices).count
    }

    static func similarityText(_ score: Double) -> String {
        guard score.isFinite, (-1...1).contains(score) else { return "Voice similarity unavailable" }
        return "Voice similarity: \(String(format: "%.2f", score))"
    }
}
