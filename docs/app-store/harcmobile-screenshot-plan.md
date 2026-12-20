# HarcMobile App Store screenshot plan

## English (US) iPhone draft · December 19, 2026

App Store Connect reported all five images **COMPLETE** in `APP_IPHONE_67`.
Order, sizes, source checksums and dimensions matched the five top-level PNGs
in `.context/Harc-iPhone-0.14.30-87/` in the original capture workspace.
Keep the files there. Exclude alternates and previews.

These are Release simulator captures of HarcMobile 0.14.30 (87) from
`9f627fc7` on iPhone 15 Pro Max, iOS 26.2. All five are 1290 × 2796 portrait
PNGs without alpha. The hashes below identify the local source files.

| Screen | Visible content | Bytes | SHA-256 |
| --- | --- | ---: | --- |
| `01-record` | Record with Settings and “Tap to record” | 2469740 | `75187bc5085e7a12e631416731fb5c4867a9325f06fe2231c5d0c4ac90161179` |
| `02-recording` | Recording indicator, elapsed time, “Stop and save” and saved duration | 2478020 | `9f42a041774a4ab3bbc7d961aef8bd245713d9df10699ac1154e7387530bf03b` |
| `03-review-sample` | Bundled sample scrolled to status, summary, transcript and metadata | 428561 | `e69f19e214c9da1a5acba57b42c3b382a161ec6e86a4f443cddd3a8904eeb59e` |
| `04-library` | Local recording detail with waveform, Play, demo notes and the Transcript tab | 820445 | `d47ad900fb1b4f0039d4553fcb2dad18f0ce1732cff5baeb9292829cc7945535` |
| `05-privacy-host` | Privacy & Data with local storage, Mac pairing and optional relay disclosure | 465311 | `e6fa8b25d8f10b9726738bb33d3371412b25ef6d34222857cc44a4926d611b08` |

For 04, the [Library row](../../HarcMobileApp/HarcMobileRootView.swift) opens
[recording detail](../../HarcMobileApp/HarcMobileRecordingDetailView.swift).
It can play the local master and show notes without a Mac. The Transcript tab
alone does not prove transcription succeeded. Neither 03 nor 04 demonstrates
Host transfer, search or processing.

An initial Library lookup ran before the demo recording existed. It passed
after setup. A later detail run supplied 03 and 04. The checked-in screenshot
UI test covers 01, 03 and 05. Follow the [reviewer path](../operations/app-store-release-readiness.md#reviewer-accessible-path)
for the sample and its privacy link. For 02 and 04, capture an active recording
and reopen a saved, non-sensitive demo with notes in Library.

## Public candidate checklist

The draft has no selected build. Simulator captures cannot qualify physical
recording or the public binary.

- Verify each image against the selected build, including the final name, icon,
  controls and privacy text. Recapture changed surfaces. Preserve the original
  build identity of retained files. Never relabel old captures as a new build.
- Check [Apple’s screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/)
  and the display sets required by the iPhone-only record before upload.
- Use native portrait captures, a consistent appearance and a clean status bar.
  Keep uncaptioned originals. Exclude notifications, personal data, device
  names, IP addresses, pairing codes and credentials.
- Verify the processed order, content, sizes and checksums before submission.

## Evidence naming

Use names that preserve order and build identity:

```text
harcmobile-<version>-<build>-01-record-1290x2796.png
harcmobile-<version>-<build>-02-recording-1290x2796.png
harcmobile-<version>-<build>-03-review-sample-1290x2796.png
harcmobile-<version>-<build>-04-library-1290x2796.png
harcmobile-<version>-<build>-05-privacy-host-1290x2796.png
```

Set `SCREENSHOTS_DIR` to the directory containing the five files and run the screenshot-aware release
preflight. It checks the current source version/build in every filename, exact
1290 by 2796 dimensions, absence of an alpha channel, and prints a SHA-256 for
each retained image:

```bash
./scripts/preflight-harcmobile-app-store.sh \
  --screenshots-dir "$SCREENSHOTS_DIR"
```
