import Testing
import HarcCore
@testable import HarcUI

@Suite("Speaker review presentation")
struct SpeakerReviewPresentationTests {
    @Test("the displayed timeline count includes tracks without attributed words")
    func countsTracksSeparatelyFromLabels() {
        let timeline = (0..<8).map { SpeakerSegment(speaker: $0, startMs: $0 * 500, endMs: ($0 + 1) * 500) }
        #expect(SpeakerReviewPresentation.trackCount(timeline: timeline, fallbackIndices: [0, 1, 2, 4, 5, 6, 7]) == 8)
        #expect(SpeakerReviewPresentation.trackCount(timeline: timeline + timeline, fallbackIndices: []) == 8)
        #expect(SpeakerReviewPresentation.trackCount(timeline: [], fallbackIndices: [0, 1, 1]) == 2)
    }

    @Test func unnamedSlotsHaveOneIdentityLabel() {
        #expect(SpeakerReviewPresentation.assignmentTitle(nil, speakerIndex: 0) == "Assign person…")
        #expect(SpeakerReviewPresentation.assignmentTitle("Speaker 1", speakerIndex: 0) == "Assign person…")
        #expect(SpeakerReviewPresentation.assignmentTitle("  Alice  ", speakerIndex: 0) == "Alice")
        #expect(SpeakerReviewPresentation.assignmentTitle("Speaker 2", speakerIndex: 0) == "Speaker 2")
    }

    @Test func provenanceIsNeverInferredFromAName() {
        #expect(SpeakerReviewPresentation.statusText(true) == "Confirmed")
        #expect(SpeakerReviewPresentation.statusText(false) == "Auto-matched")
        #expect(SpeakerReviewPresentation.statusText(nil) == "Confirmation unknown")
    }

    @Test("Speaker samples avoid other voices and unassessed or overlapping turns")
    func sampleRange() throws {
        let timeline = [
            SpeakerSegment(speaker: 0, startMs: 0, endMs: 1_500),
            SpeakerSegment(speaker: 0, startMs: 2_000, endMs: 3_500),
            SpeakerSegment(speaker: 1, startMs: 3_000, endMs: 3_200),
            SpeakerSegment(speaker: 0, startMs: 4_000, endMs: 12_000)
        ]
        let overlaps = try [SpeechOverlapRange(startMs: 50, endMs: 100)]
        #expect(SpeakerReviewPresentation.sampleRange(speaker: 0, timeline: timeline, overlaps: overlaps) == 4_000..<9_000)
        #expect(SpeakerReviewPresentation.sampleRange(speaker: 0, timeline: timeline, overlaps: nil) == nil)
        #expect(SpeakerReviewPresentation.sampleRange(speaker: 1, timeline: timeline, overlaps: []) == nil)
        #expect(SpeakerReviewPresentation.sampleRange(speaker: 0, timeline: timeline, overlaps: []) == 0..<1_500)
    }

    @Test func evidenceIsSimilarityNotConfidence() {
        #expect(SpeakerReviewPresentation.similarityText(0.82) == "Voice similarity: 0.82")
        for score in [Double.nan, .infinity, -.infinity, 1.01, -1.01] {
            #expect(SpeakerReviewPresentation.similarityText(score) == "Voice similarity unavailable")
        }
    }
}
