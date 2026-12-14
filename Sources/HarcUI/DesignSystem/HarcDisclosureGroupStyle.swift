import SwiftUI

/// Keep native disclosure state and make the whole label a keyboard-accessible
/// button. The default macOS disclosure may only respond over the chevron.
struct HarcDisclosureGroupStyle: DisclosureGroupStyle {
    let identifier: String

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .accessibilityHidden(true)
                    configuration.label
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(identifier)
            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}
