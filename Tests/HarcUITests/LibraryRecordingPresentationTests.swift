import Foundation
import HarcStore
import Testing
@testable import HarcUI

@Suite("Library recording identity")
struct LibraryRecordingPresentationTests {
    @Test("unnamed recordings remain distinguishable without changing stored titles")
    func fallbackIdentity() {
        let first = Recording(wavPath: "/synthetic/one.wav", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let second = Recording(wavPath: "/synthetic/two.wav", startedAt: first.startedAt.addingTimeInterval(3600))
        let locale = Locale(identifier: "en_US")
        let firstTitle = LibraryRecordingPresentation.title(for: first, locale: locale)
        #expect(firstTitle.hasPrefix("Recording at "))
        #expect(firstTitle != LibraryRecordingPresentation.title(for: second, locale: locale))
        #expect(first.title == nil)
        #expect(first.suggestedTitle == nil)
    }

    @Test("human titles take precedence over suggestions; suggestions precede fallback")
    func titlePrecedence() {
        var recording = Recording(wavPath: "/synthetic/one.wav", startedAt: Date())
        recording.title = "My title"
        recording.suggestedTitle = "Topic suggestion"
        #expect(LibraryRecordingPresentation.title(for: recording) == "My title")
        recording.title = " \n"
        #expect(LibraryRecordingPresentation.title(for: recording) == "Topic suggestion")
    }

    @Test("short recordings within one minute have distinct fallback labels")
    func shortRecordingIdentity() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = Recording(wavPath: "/synthetic/one.wav", startedAt: start, endedAt: start.addingTimeInterval(10))
        let second = Recording(wavPath: "/synthetic/two.wav", startedAt: start.addingTimeInterval(15), endedAt: start.addingTimeInterval(25))
        let locale = Locale(identifier: "en_US")
        #expect(LibraryRecordingPresentation.title(for: first, locale: locale) != LibraryRecordingPresentation.title(for: second, locale: locale))
    }
}
