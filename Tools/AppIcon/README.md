# Harc app icon

`hummingbird.svg` is the unmodified 800 × 560 viewBox artwork from
[CloudArchiTech](https://cloudarchitech.com/portfolio/hummingbird.svg),
[pinned at 94c5457](https://github.com/jkrack/cloudarchitech-com/blob/94c5457cc58a35fc34972a5cca2237f7648ea5ea/public/portfolio/hummingbird.svg).
SHA-256 is `d826d77168c9eb0efdf1226561210d74a6f46d21cdc3486aa3aa90674f35fe57`.

From the repository root on macOS with Xcode, run
`swift Tools/AppIcon/export.swift` offline. The script checks the source hash
and uses AppKit and ImageIO to write sRGB PNGs. To check a clean checkout,
run `git diff --exit-code -- HarcApp/Assets.xcassets HarcMobileApp/Assets.xcassets docs/images/app-icon.png`
after export. Native rasterization and PNG encoding may vary across OS versions.

The iPhone square is opaque for system masking. The Mac tile has transparent
margins, and its largest export also supplies the README. The two Mac template
sets use the bird alone so the system can tint its silhouette.
