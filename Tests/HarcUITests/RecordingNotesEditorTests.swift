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

    @Test("Live preview hides delimiters until the insertion point enters that span")
    func livePreview() throws {
        _ = NSApplication.shared
        let text = "# Launch\n## Next\n### Details\n📌 **Bold** and *later* [plan](https://example.org)\n#tag"
        let source = text as NSString
        let view = makeView(text)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let editor = RecordingNotesEditor()
        var changes = 0
        editor.attach(to: view) { _ in changes += 1 }
        let layout = try #require(view.layoutManager)
        let storage = try #require(view.textStorage)
        func hidden(_ marker: String) -> Bool {
            let index = source.range(of: marker).location
            let glyph = layout.glyphIndexForCharacter(at: index)
            return layout.propertyForGlyph(at: glyph).contains(.null)
        }
        func size(_ word: String) throws -> CGFloat {
            let font = storage.attribute(.font, at: source.range(of: word).location, effectiveRange: nil)
            return try #require(font as? NSFont).pointSize
        }
        #expect(try size("Launch") > size("Next"))
        #expect(try size("Next") > size("Details"))
        #expect(try size("Details") > size("#tag"))
        #expect(!hidden("#tag"))
        #expect(window.makeFirstResponder(view))
        view.setSelectedRange(NSRange(location: source.range(of: "Bold").location + 1, length: 0))
        #expect(hidden("# Launch"))
        #expect(!hidden("**Bold"))
        #expect(hidden("*later"))
        #expect(hidden("https"))
        view.setSelectedRange(source.range(of: "plan"))
        #expect(hidden("**Bold"))
        #expect(!hidden("https"))
        view.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(!hidden("# Launch"))
        #expect(hidden("https"))
        #expect(window.makeFirstResponder(nil))
        #expect(hidden("# Launch"))
        #expect(view.string == text)
        #expect(changes == 0)
        #expect(view.undoManager?.canUndo == false)
    }

    @Test("Typing and deleting Markdown updates the preview without changing source offsets")
    func typingPreview() throws {
        _ = NSApplication.shared
        let view = makeView("")
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let editor = RecordingNotesEditor()
        var draft = ""
        editor.attach(to: view) { draft = $0 }
        #expect(window.makeFirstResponder(view))
        let layout = try #require(view.layoutManager)
        func hidden(_ index: Int) -> Bool {
            layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: index)).contains(.null)
        }
        let phrase = "**First**"
        for character in phrase {
            view.insertText(String(character), replacementRange: view.selectedRange())
        }
        #expect(draft == phrase)
        #expect(hidden(0))
        view.deleteBackward(nil)
        #expect(draft == "**First*")
        #expect(!hidden(0))
        view.insertText("*\n- [ ] Next", replacementRange: view.selectedRange())
        #expect(hidden(0))
        let marker = (draft as NSString).range(of: "[ ]").location
        #expect(hidden(marker - 2))
        #expect(!hidden(marker))
        #expect(hidden(marker + 2))
        let box = layout.glyph(at: layout.glyphIndexForCharacter(at: marker))
        #expect(editor.toggleTask(at: marker))
        #expect(draft == "**First**\n- [x] Next")
        #expect(layout.glyph(at: layout.glyphIndexForCharacter(at: marker)) != box)
        view.setSelectedRange(NSRange(location: 0, length: draft.utf16.count))
        #expect(!hidden(0))
        #expect(!hidden(marker - 2))
        view.insertText("New", replacementRange: view.selectedRange())
        #expect(draft == "New")
        #expect(!hidden(0))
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
