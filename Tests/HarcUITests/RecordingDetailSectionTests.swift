import Testing
@testable import HarcUI

struct RecordingDetailSectionTests {
    @Test func recordingHasTwoSectionsWithNotesFirst() {
        #expect(RecordingDetailSection.allCases.map(\.rawValue) == ["Notes", "Transcript"])
        #expect(RecordingDetailSection.initial(isSearchHit: false, isSpeakerJump: false) == .notes)
    }

    @Test func targetedNavigationStillRevealsTranscript() {
        #expect(RecordingDetailSection.initial(isSearchHit: true, isSpeakerJump: false) == .transcript)
        #expect(RecordingDetailSection.initial(isSearchHit: false, isSpeakerJump: true) == .transcript)
    }
}
