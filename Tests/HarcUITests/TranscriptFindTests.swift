import Foundation
import Testing
@testable import HarcUI

@Suite("TranscriptFind")
struct TranscriptFindTests {
    @Test("Search hits prefer an exact phrase and fall back to a marked token")
    func revealMarkedTerm() {
        let text = "The café needs an estimate. The budget is final."
        #expect(TranscriptFind.searchTerm(in: text, query: "the cafe", snippet: "<mark>estimate</mark>") == "the cafe")
        #expect(TranscriptFind.searchTerm(in: text, query: "estimate budget", snippet: "<mark>bad</mark> <mark>budget</mark>") == "budget")
        #expect(TranscriptFind.searchTerm(in: text, query: "unknown", snippet: "<mark>unfinished") == nil)
        #expect(TranscriptFind.searchTerm(in: text, query: "title", snippet: "title only") == nil)
    }

    @Test("tracks multiple occurrences within one segment")
    func tracksMultipleOccurrencesWithinSegment() {
        let segmentID = UUID()

        let matches = TranscriptFind.matches(
            in: "Alex asked Alex to follow up with alex.",
            query: "alex",
            segmentID: segmentID
        )

        #expect(matches.map(\.segmentID) == [segmentID, segmentID, segmentID])
        #expect(matches.map(\.occurrenceIndex) == [0, 1, 2])
        #expect(matches.map(\.range.location) == [0, 11, 34])
    }

    @Test("flat transcript matches keep nil segment IDs")
    func flatTranscriptMatchesKeepNilSegmentIDs() {
        let matches = TranscriptFind.matches(in: "decision, Decision", query: "decision")

        #expect(matches.count == 2)
        #expect(matches.allSatisfy { $0.segmentID == nil })
        #expect(matches.map(\.occurrenceIndex) == [0, 1])
    }
}
