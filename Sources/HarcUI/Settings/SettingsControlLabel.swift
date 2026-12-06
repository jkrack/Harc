import SwiftUI

/// A setting's explanation stays with its control, including in VoiceOver.
struct SettingsControlLabel: View {
    let title: String
    let detail: String

    init(_ title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            Text(title).font(.harcBody)
            Text(detail)
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
