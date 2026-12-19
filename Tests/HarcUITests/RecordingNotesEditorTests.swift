import AppKit
import Testing
@testable import HarcUI

@MainActor
struct RecordingNotesEditorTests {
    private func makeView(_ text: String) -> RecordingNotesTextView {
        let view = RecordingNotesTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
        view.isRichText = false
        view.allowsUndo = true
        view.string = text
        return view
    }

    @Test("Formatting updates the same draft on edit, undo and redo")
    func formattingUndo() throws {
        let original = "📌 Launch\nShip by Friday.\n\n[Agenda](https://example.org)"
        var draft = original
        let editor = RecordingNotesEditor()
        let view = makeView(original)
        editor.attach(to: view) { draft = $0 }
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        view.setSelectedRange((original as NSString).range(of: "Friday"))
        undo.beginUndoGrouping()
        editor.apply(.bold)
        undo.endUndoGrouping()
        let formatted = original.replacingOccurrences(of: "Friday", with: "**Friday**")
        #expect(view.string == formatted)
        #expect(draft == formatted)
        #expect(editor.activeFormats.contains(.bold))
        #expect(view.selectedRange() == (formatted as NSString).range(of: "Friday"))
        undo.undo()
        #expect(view.string == original)
        #expect(draft == original)
        undo.redo()
        #expect(view.string == formatted)
        #expect(draft == formatted)
    }

    @Test("Adding an action is undoable and isolated to one recording")
    func independentDrafts() throws {
        var first = "First"
        var second = "Second"
        let firstEditor = RecordingNotesEditor()
        let secondEditor = RecordingNotesEditor()
        let firstView = makeView(first)
        let secondView = makeView(second)
        firstEditor.attach(to: firstView) { first = $0 }
        secondEditor.attach(to: secondView) { second = $0 }
        let undo = try #require(firstView.undoManager)
        let other = try #require(secondView.undoManager)
        #expect(undo !== other)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        firstEditor.addTask("Check the banner")
        firstEditor.addTask("Check the banner")
        undo.endUndoGrouping()
        #expect(first == "First\n- [ ] Check the banner")
        #expect(firstEditor.tasks == ["Check the banner"])
        #expect(!other.canUndo)
        undo.undo()
        #expect(first == "First")
        #expect(firstEditor.tasks.isEmpty)
        undo.redo()
        #expect(firstEditor.tasks == ["Check the banner"])
        #expect(first == "First\n- [ ] Check the banner")
        secondView.isEditable = false
        secondEditor.addTask("Wrong recording")
        secondEditor.apply(.heading)
        #expect(second == "Second")
        #expect(!other.canUndo)
    }

    @Test("Markdown styling is visual only and keeps links and checkbox offsets intact")
    func stylingAndCheckboxes() throws {
        let text = "### Launch\n**Bold** and *italic* [plan](https://example.org)\n- [ ] Ship"
        let editor = RecordingNotesEditor()
        let view = makeView(text)
        var draft = text
        editor.attach(to: view) { draft = $0 }
        let storage = try #require(view.textStorage)
        func attribute(_ key: NSAttributedString.Key, _ word: String) -> Any? {
            let offset = (text as NSString).range(of: word).location
            return storage.attribute(key, at: offset, effectiveRange: nil)
        }
        let bold = try #require(attribute(.font, "Bold") as? NSFont)
        let italic = try #require(attribute(.font, "italic") as? NSFont)
        #expect(bold.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(italic.fontDescriptor.symbolicTraits.contains(.italic))
        #expect(attribute(.underlineStyle, "plan") != nil)
        #expect(view.string == text)
        #expect(!editor.toggleTask(at: (text as NSString).range(of: "plan").location))
        let checkbox = (text as NSString).range(of: "[ ]").location
        #expect(editor.toggleTask(at: checkbox))
        #expect(draft == text.replacingOccurrences(of: "[ ]", with: "[x]"))
        #expect(attribute(.strikethroughStyle, "Ship") != nil)
        #expect(editor.toggleTask(at: checkbox + 1))
        #expect(draft == text)
        #expect(attribute(.strikethroughStyle, "Ship") == nil)
    }

    @Test("Ordinary draft updates keep undo, external replacements invalidate it")
    func externalReload() throws {
        var updates: [String] = []
        let editor = RecordingNotesEditor()
        let view = makeView("Draft")
        editor.attach(to: view) { updates.append($0) }
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        view.setSelectedRange(NSRange(location: 0, length: 5))
        undo.beginUndoGrouping()
        editor.apply(.italic)
        undo.endUndoGrouping()
        editor.reloadIfNeeded("*Draft*")
        #expect(undo.canUndo)
        editor.reloadIfNeeded("A")
        #expect(!undo.canUndo)
        #expect(view.string == "A")
        #expect(NSMaxRange(view.selectedRange()) <= 1)
        #expect(updates == ["*Draft*"])
        #expect(editor.activeFormats.isEmpty)
    }
}
