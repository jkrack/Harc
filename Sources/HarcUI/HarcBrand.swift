import SwiftUI
import HarcPresenceUI

/// The desktop chrome's brand sliver: recording red, app-icon gradient, and
/// the menu-bar bars motif (which lives in MenuBarBarsIcon). Harc's broader
/// blue/violet presence palette is isolated in `HarcPresenceUI` and may only
/// render through `HarcPresenceBlob`.
///
/// Use the semantic status palette for feedback, and native system materials,
/// type and foreground styles for ordinary content.
public enum HarcBrand {
    /// Recording / "live" red. Drives the menu-bar dot, the recording-state pill,
    /// and any chrome that signals "we are recording right now."
    public static let live = HarcTideStyle.now
    /// Deeper coral for white text. The brighter presence color stays on indicators.
    public static let captureAction = Color(red: 0.74, green: 0.16, blue: 0.15)

    /// Static brand gradient. App icon, About panel only. Do not use as a
    /// control fill; interactive presence uses `HarcPresenceBlob`.
    public static let gradient = LinearGradient(
        colors: [
            Color(red: 0x70/255.0, green: 0xA3/255.0, blue: 0xFF/255.0),
            Color(red: 0x33/255.0, green: 0x5C/255.0, blue: 0xE0/255.0),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}
