import AppKit
import SwiftUI

/// Shared Mac surfaces from the reviewed Library concept, also used by
/// Settings and Quick Thoughts. Capture lifecycle colors stay in HarcPresenceUI.
enum HarcLibraryStyle {
    static let window = adaptive(0xffffff, dark: .windowBackgroundColor)
    static let sidebar = adaptive(0xfafbfc, dark: .controlBackgroundColor)
    static let surface = adaptive(0xfcfdfe, dark: .controlBackgroundColor)
    static let border = adaptive(0xe6edf4, dark: .separatorColor)
    static let selection = adaptive(0xeef5fc, dark: .selectedContentBackgroundColor.withAlphaComponent(0.18))
    static let accent = adaptive(0x137ce9, dark: .controlAccentColor)
    static let playControl = adaptive(0x1263f6, dark: .systemBlue)
    static let waveform = adaptive(0x0876d2, dark: .systemCyan)
    static let played = adaptive(0x1263f6, dark: .white)
    static let playhead = adaptive(0xe2603a, dark: .systemOrange)

    // token-exempt: reviewed Library concept display roles and card geometry.
    static let title = Font.system(size: 21, weight: .bold)
    static let timecode = Font.system(size: 22, weight: .bold)
    static let cardRadius: CGFloat = 12
    static let waveformHeight: CGFloat = 76
    static let expandedWaveformHeight: CGFloat = 150

    private static func adaptive(_ rgb: UInt32, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua { return dark }
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 0xff) / 255,
                           green: CGFloat((rgb >> 8) & 0xff) / 255,
                           blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
        })
    }
}
