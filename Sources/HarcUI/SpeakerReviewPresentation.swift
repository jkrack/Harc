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

    /// A short excerpt for listening only. A missing overlap assessment
    /// cannot establish a clean sample. The full recording stays available.
    static func sampleRange(speaker: Int, timeline: [SpeakerSegment],
                            overlaps: [SpeechOverlapRange]?) -> Range<Int>? {
        guard speaker >= 0, let overlaps else { return nil }
        // Bound work even on multi-hour, densely diarized recordings.
        let candidates = timeline.lazy.filter { turn in
            turn.speaker == speaker && turn.startMs >= 0 && turn.endMs > turn.startMs
                && turn.endMs - turn.startMs >= 1_000
        }.prefix(12)
        for turn in candidates {
            let start = turn.startMs
            let end = start + min(turn.endMs - start, 5_000)
            guard !overlaps.contains(where: { $0.startMs < end && $0.endMs > start }),
                  !timeline.contains(where: { $0.speaker != speaker && $0.startMs < end && $0.endMs > start })
            else { continue }
            return start..<end
        }
        return nil
    }

    static func similarityText(_ score: Double) -> String {
        guard score.isFinite, (-1...1).contains(score) else { return "Voice similarity unavailable" }
        return "Voice similarity: \(String(format: "%.2f", score))"
    }
}
