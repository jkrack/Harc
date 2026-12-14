import SwiftUI

/// Compact confirmation capsule for a `harc://dictate` link. Rendered in the
/// non-activating HUD panel, so clicking Start never steals focus from the
/// app the user intends to dictate into. The mic stays closed until Start.
struct DictationDeepLinkConfirmView: View {
    let request: DictationDeepLinkRequest
    let onStart: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: HarcSpacing.md) {
            Image(systemName: "mic.badge.plus")
                .font(.harcBody)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(prompt)
                    .font(.harcBody.weight(.medium))
                Text(detail)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
            Button("Start", action: onStart)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.harcCaption.weight(.semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss dictation request")
            .help("Dismiss")
        }
        .padding(.horizontal, HarcSpacing.lg)
        .padding(.vertical, 9)
        .glassEffect()
    }

    private var prompt: String {
        if let mode = request.mode {
            return "Start dictation in \(mode.name)?"
        }
        return "Start dictation?"
    }

    private var detail: String {
        let requester = request.requesterName ?? "another app"
        if request.requesterBundleID == nil {
            return "Requested by \(requester). Text will be copied to your clipboard."
        }
        return "Requested by \(requester). Text won’t be pasted into that app."
    }
}
