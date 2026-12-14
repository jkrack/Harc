import AppKit
import SwiftUI

/// What a status color is allowed to mean.
///
/// Warning was yellow in four files and orange in three; purple meant
/// pinned, indigo meant transforming, green meant ready — all chosen at the
/// call site. Five meanings, five colors, defined once. `NativeStatusCallout`
/// already speaks intent; this makes intent the only way a status color is
/// ever produced.
public enum HarcStatusIntent {
    /// Working as intended; requires nothing.
    case ready
    /// Busy on the user's behalf — progress, not a problem.
    case working
    /// Needs the user, not urgently — degraded, waiting, recoverable.
    case attention
    /// Broken until acted on.
    case failure
    /// Capture is live. Deliberately the brand red: the one state that
    /// justifies saturation.
    case live
}

public extension Color {
    static func harc(_ intent: HarcStatusIntent) -> Color {
        switch intent {
        case .ready: return .harcReady
        case .working: return .accentColor
        case .attention: return .harcAttention
        case .failure: return .harcFailure
        case .live: return HarcBrand.live
        }
    }
}

private extension Color {
    // These intents also appear in small text on standard window surfaces.
    // Resolve against each window’s own appearance, including Increase Contrast.
    static let harcReady = statusInk(light: 0x12603C, dark: 0x6AE4A1)
    static let harcAttention = statusInk(light: 0x824100, dark: 0xFFC06A)
    static let harcFailure = statusInk(light: 0xA3262B, dark: 0xFF9494)

    static func statusInk(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255,
                alpha: 1
            )
        })
    }
}
