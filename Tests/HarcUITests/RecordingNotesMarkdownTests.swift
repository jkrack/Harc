import Foundation
import Testing
@testable import HarcUI

struct RecordingNotesMarkdownTests {
    private typealias Notes = RecordingNotesMarkdown

    private func apply(
        _ format: RecordingNoteFormat, _ text: String, _ selection: NSRange
    ) throws -> (String, NSRange) {
        let edit = try #require(Notes.edit(format, in: text, selection: selection))
        let updated = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect(Range(edit.selection, in: updated) != nil)
        return (updated, edit.selection)
    }

    @Test func boldPreservesUTF16SelectionAndUnrelatedMarkdown() throws {
        let text = "📌 **Prior**\nAsk Zoë 👩🏽‍💻 today.\n[Plan](https://example.org)"
        let selection = (text as NSString).range(of: "Zoë 👩🏽‍💻")
        let (bold, inner) = try apply(.bold, text, selection)
        #expect(bold == "📌 **Prior**\nAsk **Zoë 👩🏽‍💻** today.\n[Plan](https://example.org)")
        #expect((bold as NSString).substring(with: inner) == "Zoë 👩🏽‍💻")
        #expect(Notes.active(in: bold, selection: inner) == [.bold])
        let (original, restored) = try apply(.bold, bold, inner)
        #expect(original == text)
        #expect(restored == selection)
    }

    @Test func italicAndBoldToggleIndependently() throws {
        let text = "- [ ] **Send it**"
        let selection = (text as NSString).range(of: "Send it")
        let (both, inner) = try apply(.italic, text, selection)
        #expect(both == "- [ ] ***Send it***")
        #expect(Notes.active(in: both, selection: inner) == [.bold, .italic, .checklist])
        let (italic, _) = try apply(.bold, both, inner)
        #expect(italic == "- [ ] *Send it*")
        let caret = NSRange(location: 9, length: 0)
        #expect(Notes.active(in: italic, selection: caret) == [.italic, .checklist])
        let (plain, position) = try apply(.italic, italic, caret)
        #expect(plain == "- [ ] Send it")
        #expect(position == NSRange(location: 8, length: 0))
    }

    @Test func changingPartOfAnEmphasizedRunLeavesOtherWordsAlone() throws {
        let text = "📌 **Ship by Friday**."
        let friday = (text as NSString).range(of: "Friday")
        let (italic, selected) = try apply(.italic, text, friday)
        #expect(italic == "📌 **Ship by** ***Friday***.")
        #expect((italic as NSString).substring(with: selected) == "Friday")
        #expect(Notes.active(in: italic, selection: selected) == [.bold, .italic])
        #expect(Notes.active(in: italic, selection: (italic as NSString).range(of: "Ship")) == [.bold])
        let (plain, restored) = try apply(.bold, text, friday)
        #expect(plain == "📌 **Ship by** Friday.")
        #expect((plain as NSString).substring(with: restored) == "Friday")
        #expect(Notes.active(in: plain, selection: restored).isEmpty)
    }

    @Test func splittingAMiddleRunPreservesWhitespaceAndSelection() throws {
        let text = "***Ask  Zoë 👩🏽‍💻\ttoday***"
        let selection = (text as NSString).range(of: "Zoë 👩🏽‍💻")
        let (result, inner) = try apply(.bold, text, selection)
        #expect(result == "***Ask***  *Zoë 👩🏽‍💻*\t***today***")
        #expect((result as NSString).substring(with: inner) == "Zoë 👩🏽‍💻")
        #expect(Notes.active(in: result, selection: inner) == [.italic])
    }

    @Test func adjacentDelimitersCannotAccidentallyChangeOtherLetters() throws {
        let text = "**Friday**"
        let day = (text as NSString).range(of: "day")
        #expect(!Notes.supports(.italic, in: text, selection: day))
        #expect(Notes.edit(.italic, in: text, selection: day) == nil)
        #expect(Notes.supports(.bold, in: text, selection: day))
        let (result, _) = try apply(.bold, text, day)
        #expect(result == "**Fri**day")
        let mixed = "Send **Friday** update"
        for part in ["Send **Friday", "Friday** update", mixed] {
            let range = (mixed as NSString).range(of: part)
            #expect(!Notes.supports(.bold, in: mixed, selection: range))
            #expect(Notes.edit(.italic, in: mixed, selection: range) == nil)
        }
        #expect(Notes.edit(.bold, in: text, selection: NSRange(location: 1, length: 0)) == nil)
    }

    @Test func emptyInlineSelectionAndLinkTargetAreReplaceable() throws {
        let cursor = NSRange(location: 0, length: 0)
        let (bold, selected) = try apply(.bold, "", cursor)
        #expect(bold == "**bold text**")
        #expect((bold as NSString).substring(with: selected) == "bold text")
        let (linked, url) = try apply(.link, "📌 Plan", NSRange(location: 3, length: 4))
        #expect(linked == "📌 [Plan](https://)")
        #expect((linked as NSString).substring(with: url) == "https://")
        #expect(Notes.active(in: linked, selection: url) == [.link])
        let (revisited, target) = try apply(.link, linked, (linked as NSString).range(of: "Plan"))
        #expect(revisited == linked)
        #expect(target == url)
        #expect(Notes.edit(.bold, in: linked, selection: target) == nil)
        #expect(Notes.edit(.link, in: linked, selection: (linked as NSString).range(of: "📌 [Plan")) == nil)
        let (styled, _) = try apply(.bold, linked, (linked as NSString).range(of: "Plan"))
        #expect(styled == "📌 [**Plan**](https://)")
    }

    @Test func convertingMixedLinesKeepsExistingCheckmarksAndBlankLines() throws {
        let text = "- [x] Ready\n\n- Next\nFinal"
        let full = NSRange(location: 0, length: text.utf16.count)
        let (checked, selection) = try apply(.checklist, text, full)
        #expect(checked == "- [x] Ready\n\n- [ ] Next\n- [ ] Final")
        #expect(Notes.active(in: checked, selection: selection) == [.checklist])
    }

    @Test func inlineCommandsPreserveParagraphsAndListMarkers() {
        for text in ["first\r\n- [x] second", "  - [x] second", "### Title", "- item"] {
            let full = NSRange(location: 0, length: text.utf16.count)
            for format in [RecordingNoteFormat.bold, .italic, .link] {
                #expect(!Notes.supports(format, in: text, selection: full))
                #expect(Notes.edit(format, in: text, selection: full) == nil)
            }
            #expect(Notes.supports(.checklist, in: text, selection: full))
        }
    }

    @Test func lineFormatsPreserveIndentationEndingsAndFollowingLine() throws {
        let text = "👋\r\n  Plan\r\n  Review\r\nLeave me alone"
        let selection = (text as NSString).range(of: "Plan\r\n  Review\r\n")
        let (list, selected) = try apply(.bullet, text, selection)
        #expect(list == "👋\r\n  - Plan\r\n  - Review\r\nLeave me alone")
        let (checks, checkedSelection) = try apply(.checklist, list, selected)
        #expect(checks == "👋\r\n  - [ ] Plan\r\n  - [ ] Review\r\nLeave me alone")
        let (restored, originalSelection) = try apply(.checklist, checks, checkedSelection)
        #expect(restored == text)
        #expect(originalSelection == selection)
    }

    @Test func headingNestsInNotesAndCanStartOnAnEmptyFinalLine() throws {
        let text = "abc\n"
        let (heading, caret) = try apply(.heading, text, NSRange(location: 4, length: 0))
        #expect(heading == "abc\n### ")
        #expect(caret == NSRange(location: 8, length: 0))
        #expect(Notes.active(in: heading, selection: caret) == [.heading])
        let (original, _) = try apply(.heading, heading, caret)
        #expect(original == text)
    }

    @Test func addingAnActionAppendsOnlyOneIndependentTask() throws {
        let text = "📌 Ship now\n- [ ] Ship now please\n"
        let tasks = Notes.tasks(in: text + "  - [x] Maya: Ship now (today)  ")
        #expect(tasks == ["Ship now please", "Maya: Ship now (today)"])
        let edit = try #require(Notes.addingTask("Ship now", to: text))
        #expect(edit.range == NSRange(location: text.utf16.count, length: 0))
        #expect(edit.replacement == "- [ ] Ship now")
        let added = text + edit.replacement
        #expect(edit.selection == NSRange(location: added.utf16.count, length: 0))
        #expect(Notes.addingTask("Ship now", to: added) == nil)
        #expect(Notes.containsTask("Ship now", in: "  - [X] Ship now  \r\n"))
        #expect(Notes.addingTask("Ship now", to: "Other\r\n  -\t [X]\tShip now  \r\n") == nil)
        #expect(Notes.tasks(in: "-  [ ]  Ready\n- [x]\tShip\n- Ordinary [ ] list") == ["Ready", "Ship"])
        #expect(Notes.addingTask("Ship now", to: "- [x] Ship now") == nil)
        #expect(Notes.addingTask("Sent plan", done: true, to: "")?.replacement == "- [x] Sent plan")
        #expect(Notes.addingTask("Ship now", to: "Notes")?.replacement == "\n- [ ] Ship now")
        #expect(Notes.addingTask("  \n ", to: "") == nil)
    }

    @Test func invalidSelectionsNeverSplitSurrogatePairsOrOverrunTheDraft() {
        #expect(Notes.edit(.bold, in: "e\u{301}", selection: NSRange(location: 0, length: 1)) == nil)
        for selection in [
            NSRange(location: 1, length: 0), NSRange(location: 0, length: 1),
            NSRange(location: NSNotFound, length: 0), NSRange(location: 2, length: Int.max),
        ] {
            #expect(Notes.edit(.bold, in: "📌", selection: selection) == nil)
            #expect(Notes.active(in: "📌", selection: selection).isEmpty)
        }
    }
}
