import HarcPresenceUI
import SwiftUI

struct RecordingNotesToolbar: View {
    let editor: RecordingNotesEditor

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tools(RecordingNoteFormat.allCases)
            HStack(spacing: HarcSpacing.xs) {
                tools([.bold, .italic])
                Menu {
                    ForEach([RecordingNoteFormat.heading, .bullet, .checklist, .link], id: \.self) { format in
                        Button(format.title, systemImage: format.symbol) { editor.apply(format) }
                            .disabled(editor.disabledFormats.contains(format))
                    }
                } label: {
                    Label("More formatting", systemImage: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .labelStyle(.iconOnly)
                .fixedSize()
            }
        }
    }

    private func tools(_ formats: [RecordingNoteFormat]) -> some View {
        HStack(spacing: HarcSpacing.xs) {
            ForEach(formats, id: \.self) { format in
                if format == .bullet {
                    Divider().frame(height: HarcSpacing.lg)
                }
                let active = editor.activeFormats.contains(format)
                Button {
                    editor.apply(format)
                } label: {
                    Image(systemName: format.symbol)
                        .font(.harcBody.weight(.medium))
                        .frame(width: HarcSpacing.xl, height: HarcSpacing.xl)
                        .contentShape(Rectangle())
                        .foregroundStyle(active ? HarcTideStyle.cyan : Color.secondary)
                        .background(active ? HarcTideStyle.selection : .clear,
                                    in: RoundedRectangle(cornerRadius: HarcSpacing.xs))
                }
                .buttonStyle(.plain)
                .disabled(editor.disabledFormats.contains(format))
                .accessibilityIdentifier("harc.notes.format.\(format)")
                .accessibilityLabel(format.title)
                .accessibilityAddTraits(active ? .isSelected : [])
                .help(format.help)
            }
        }
        .fixedSize()
    }
}

private extension RecordingNoteFormat {
    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .heading: "Heading"
        case .bullet: "Bulleted list"
        case .checklist: "Checklist"
        case .link: "Link"
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .heading: "textformat.size"
        case .bullet: "list.bullet"
        case .checklist: "checklist"
        case .link: "link"
        }
    }

    var help: String {
        switch self {
        case .bold: "Bold (⌘B)"
        case .italic: "Italic (⌘I)"
        case .link: "Insert link (⌘K)"
        default: title
        }
    }
}
