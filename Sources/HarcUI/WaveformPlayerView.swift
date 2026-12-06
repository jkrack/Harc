import SwiftUI
import HarcPresenceUI
import HarcCore

/// Inline audio player for the library detail pane. Renders the recording's
/// amplitude envelope with a playhead, supports click-to-seek, and a
/// play/pause control. Wraps the same `TranscriptAudioPlayer` actor that
/// the full TranscriptEditor uses.
///
/// Loads the audio when `audioURL` becomes non-nil; reloads when the URL
/// changes (i.e., the user picks a different recording).
public struct WaveformPlayerView: View {
    let envelope: [Float]
    let audioURL: URL?
    let tint: Color
    let speakerSegments: [SpeakerSegment]
    let speakerColors: [Int: Color]
    let showsElapsed: Bool

    // Owned externally when the caller needs to drive it (the detail pane's
    // ⌘-click-to-seek and playback word highlight); self-owned otherwise.
    @ObservedObject var model: WaveformPlayerModel

    @State private var showsSpeakerTimeline = false
    @State private var isExpanded = false
    @State private var loadAttempt = 0
    @GestureState private var scrubTime: Double?

    private struct LoadRequest: Hashable {
        let url: URL?
        let attempt: Int
    }

    private var displayedTime: Double { scrubTime ?? model.currentTime }

    public init(
        envelope: [Float],
        audioURL: URL?,
        tint: Color = HarcTideStyle.ocean,
        speakerSegments: [SpeakerSegment] = [],
        speakerColors: [Int: Color] = [:],
        model: WaveformPlayerModel? = nil,
        showsElapsed: Bool = true
    ) {
        self.envelope = envelope
        self.audioURL = audioURL
        self.tint = tint
        self.speakerSegments = speakerSegments
        self.speakerColors = speakerColors
        self.showsElapsed = showsElapsed
        if let model {
            self._model = ObservedObject(wrappedValue: model)
        } else {
            // A private stable instance per view identity; harmless when an
            // external model is supplied because it is simply never used.
            self._model = ObservedObject(wrappedValue: WaveformPlayerModel.shared(for: audioURL))
        }
    }

    public var body: some View {
        VStack(spacing: HarcSpacing.sm) {
            switch model.audioState {
            case .idle, .loading:
                HStack(spacing: HarcSpacing.sm) {
                    if audioURL != nil { ProgressView().controlSize(.small) }
                    Text(audioURL == nil ? "No audio available" : "Loading audio…")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .accessibilityIdentifier(audioURL == nil ? "harc.player.empty" : "harc.player.loading")
            case .unavailable, .failed:
                HStack(spacing: HarcSpacing.sm) {
                    Image(systemName: "exclamationmark.circle")
                    Text(model.audioState == .unavailable ? "Audio file unavailable" : "Couldn’t open this audio")
                        .font(.harcCaption)
                    Spacer()
                    if audioURL != nil {
                        Button("Retry") { loadAttempt += 1 }
                            .accessibilityIdentifier("harc.player.retry")
                    }
                }
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("harc.player.unavailable")
            case .ready:
                if hasLevels || showsSpeakerTimeline {
                    Group {
                        if showsSpeakerTimeline {
                            speakerTimeline
                        } else {
                            waveform
                        }
                    }
                    .frame(height: isExpanded ? HarcLibraryStyle.expandedWaveformHeight : HarcLibraryStyle.waveformHeight)
                }
                if !speakerSegments.isEmpty {
                    speakerLane
                        .frame(height: 24) // token-exempt: generous speaker-strip seek target.
                }
                HStack(spacing: HarcSpacing.sm) {
                    playButton
                    if showsElapsed {
                        Text(formatRange(current: displayedTime, total: model.duration))
                            .accessibilityIdentifier("harc.player.elapsed")
                    }
                    if !hasLevels, speakerSegments.isEmpty {
                        Text(model.duration < 1 ? "Less than a second of audio"
                             : model.duration <= 1 ? "1 second of audio" : "Audio ready to play")
                            .font(.harcCaption)
                    }
                    Spacer()
                    if hasLevels || !speakerSegments.isEmpty {
                        modeButton("Energy", selected: !showsSpeakerTimeline) {
                            showsSpeakerTimeline = false
                        }
                        if !speakerSegments.isEmpty {
                            modeButton("Speakers", selected: showsSpeakerTimeline) {
                                showsSpeakerTimeline = true
                            }
                        }
                        Button {
                            isExpanded.toggle()
                        } label: {
                            Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        }
                        .buttonStyle(.borderless)
                        .help(isExpanded ? "Collapse waveform" : "Expand waveform")
                        .accessibilityLabel(isExpanded ? "Collapse waveform" : "Expand waveform")
                        .accessibilityIdentifier("harc.player.expand")
                    }
                }
                .font(.harcMono)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, HarcSpacing.md)
        .padding(.vertical, HarcSpacing.md)
        .background(HarcLibraryStyle.surface, in: RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius)
                .strokeBorder(HarcLibraryStyle.border, lineWidth: 1)
        }
        .task(id: LoadRequest(url: audioURL, attempt: loadAttempt)) {
            showsSpeakerTimeline = false
            isExpanded = false
            guard let audioURL else {
                await model.unload()
                return
            }
            await model.load(url: audioURL)
        }
        .onDisappear {
            Task { await model.pause() }
        }
    }

    // MARK: - Sub-views

    /// Duration alone is not an energy envelope. Subsecond audio stays playable
    /// in the compact row without a chart of repeated zero-second ticks.
    private var hasLevels: Bool {
        envelope.count > 1 && model.duration > 1
    }

    private var playButton: some View {
        Button {
            Task { await model.toggle() }
        } label: {
            Label(model.isPlaying ? "Pause" : "Play",
                  systemImage: model.isPlaying ? "pause.fill" : "play.fill")
                .font(.harcLabel.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, HarcSpacing.md)
                .frame(height: 32) // token-exempt: compact, labeled playback control.
                .background(Capsule().fill(HarcLibraryStyle.playControl))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.isPlaying ? "Pause recording" : "Play recording")
        .accessibilityIdentifier("harc.player.playPause")
        .help(model.isPlaying ? "Pause recording" : "Play recording")
        .disabled(model.audioState != .ready)
    }

    private var waveform: some View {
        seekable(inset: HarcTideStyle.curveInset,
                 identifier: envelope.count > 1 ? "harc.player.waveform.ready" : "harc.player.waveform.loading") {
            Canvas { ctx, size in
                drawEnvelope(ctx: ctx, size: size)
                drawPlayhead(ctx: ctx, size: size)
            }
        }
    }

    /// Preview continuously, then commit one seek on release. Seeking preserves
    /// the current play/pause state instead of unexpectedly starting paused audio.
    private func seekable<Content: View>(
        inset: CGFloat = 0, identifier: String, label: String = "Playback position",
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        GeometryReader { geo in
            content()
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($scrubTime) { value, preview, _ in
                        guard model.duration > 0 else { return }
                        preview = PlaybackSeekPosition.seconds(
                            x: value.location.x, width: geo.size.width,
                            inset: inset, duration: model.duration)
                    }
                    .onEnded { value in
                        guard model.duration > 0 else { return }
                        let target = PlaybackSeekPosition.seconds(
                            x: value.location.x, width: geo.size.width,
                            inset: inset, duration: model.duration)
                        let wasPlaying = model.isPlaying
                        Task {
                            await model.seek(to: target, andPlay: wasPlaying)
                        }
                    })
        }
        .help("Click or drag to seek")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(formatRange(current: displayedTime, total: model.duration))
        .accessibilityHint("Adjust to seek backward or forward by ten seconds")
        .accessibilityAdjustableAction { direction in
            let delta: Double = direction == .increment ? 10 : -10
            let target = min(model.duration, max(0, model.currentTime + delta))
            let wasPlaying = model.isPlaying
            Task { await model.seek(to: target, andPlay: wasPlaying) }
        }
    }

    private func modeButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.harcCaption.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.primary.opacity(selected ? 0.13 : 0.035), in: Capsule())
            .buttonStyle(.plain)
    }

    private var speakerTimeline: some View {
        seekable(identifier: "harc.player.speakers", label: "Speaker turns playback position") {
            Canvas { context, size in
                guard model.duration > 0 else { return }
                let speakers = Array(Set(speakerSegments.map(\.speaker))).sorted()
                let rowSpacing = HarcSpacing.xs
                let rowHeight = min(20, max(1, (size.height - CGFloat(max(0, speakers.count - 1)) * rowSpacing) / CGFloat(max(1, speakers.count))))
                let totalHeight = CGFloat(speakers.count) * rowHeight
                    + CGFloat(max(0, speakers.count - 1)) * rowSpacing
                let top = max(0, (size.height - totalHeight) / 2)
                for segment in speakerSegments {
                    let left = CGFloat(max(0, Double(segment.startMs) / 1000 / model.duration)) * size.width
                    let right = CGFloat(min(1, Double(segment.endMs) / 1000 / model.duration)) * size.width
                    guard right > left else { continue }
                    guard let row = speakers.firstIndex(of: segment.speaker) else { continue }
                    let rect = CGRect(x: left, y: top + CGFloat(row) * (rowHeight + rowSpacing),
                                      width: max(2, right - left), height: rowHeight)
                    context.fill(Path(roundedRect: rect, cornerRadius: 5),
                                 with: .color(speakerColor(segment.speaker).opacity(0.8)))
                }
            }
            .overlay {
                speakerPlayhead
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var speakerLane: some View {
        seekable(identifier: "harc.player.speakerStrip", label: "Speaker timeline playback position") {
            Canvas { context, size in
                guard model.duration > 0 else { return }
                for segment in speakerSegments {
                    let left = CGFloat(max(0, Double(segment.startMs) / 1000 / model.duration)) * size.width
                    let right = CGFloat(min(1, Double(segment.endMs) / 1000 / model.duration)) * size.width
                    guard right > left else { continue }
                    context.fill(Path(CGRect(x: left, y: 0, width: max(2, right - left), height: size.height)),
                                 with: .color(speakerColor(segment.speaker)))
                }
            }
            .frame(height: 7) // token-exempt: preserve the thin speaker visualization.
            .clipShape(Capsule())
            .frame(maxHeight: .infinity)
            .overlay {
                speakerPlayhead
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Both speaker surfaces share the same full-width time axis and scrub
    /// preview. Drawing inside their bounds keeps the marker visible at either
    /// endpoint, while the decorative overlay never steals seek or AX actions.
    private var speakerPlayhead: some View {
        Canvas { context, size in
            guard let position = PlaybackSeekPosition.x(
                seconds: displayedTime, width: size.width, duration: model.duration),
                  size.height > 0 else { return }
            // token-exempt: data marker stroke and cap dimensions, not layout spacing.
            let stroke: CGFloat = min(4, size.width)
            let x = min(size.width - stroke / 2, max(stroke / 2, position))
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: size.height))
            // Dark outline plus white core stays legible over every speaker
            // color and in both appearances, unlike a single one-pixel line.
            context.stroke(line, with: .color(HarcTideStyle.navy), lineWidth: stroke)
            context.stroke(line, with: .color(HarcTideStyle.played), lineWidth: min(2, stroke))
            let radius = min(5, size.width / 2, size.height / 2)
            let capX = min(size.width - radius, max(radius, position))
            drawPositionDot(in: context, at: CGPoint(x: capX, y: radius), radius: radius)
        }
    }

    private func speakerColor(_ index: Int) -> Color {
        if let color = speakerColors[index] { return color }
        let colors: [Color] = [HarcTideStyle.cyan, .purple, .orange, .teal, .green, .pink]
        return colors[abs(index) % colors.count]
    }

    // MARK: - Drawing

    private func drawEnvelope(ctx: GraphicsContext, size: CGSize) {
        guard envelope.count > 1 else { return }
        let baseline = size.height - 8
        let trace = HarcTideCurve(samples: envelope, size: size,
                                  baseline: baseline, amplitude: baseline - 6,
                                  horizontalInset: HarcTideStyle.curveInset).path
        var p = trace
        p.addLine(to: CGPoint(x: size.width, y: baseline))
        p.addLine(to: CGPoint(x: 0, y: baseline))
        p.closeSubpath()
        ctx.fill(p, with: .linearGradient(
            Gradient(colors: [tint.opacity(0.35), .clear]),
            startPoint: .zero,
            endPoint: CGPoint(x: 0, y: baseline)
        ))
        ctx.stroke(trace, with: .color(tint), lineWidth: 2)
        if model.duration > 0 {
            var played = ctx
            let width = HarcTideStyle.curveInset + max(0, size.width - 2 * HarcTideStyle.curveInset)
                * min(1, max(0, displayedTime / model.duration))
            played.clip(to: Path(CGRect(x: 0, y: 0, width: width, height: size.height)))
            played.stroke(trace, with: .color(HarcLibraryStyle.played), lineWidth: 2)
        }
    }

    private func drawPlayhead(ctx: GraphicsContext, size: CGSize) {
        guard model.duration > 0 else { return }
        let fraction = min(1, max(0, displayedTime / model.duration))
        let x = HarcTideStyle.curveInset + CGFloat(fraction) * max(0, size.width - 2 * HarcTideStyle.curveInset)
        var p = Path()
        p.move(to: CGPoint(x: x, y: 0))
        p.addLine(to: CGPoint(x: x, y: size.height))
        ctx.stroke(p, with: .color(HarcLibraryStyle.playhead.opacity(0.5)), lineWidth: 1)
        let curve = HarcTideCurve(samples: envelope, size: size,
                                  baseline: size.height - 8, amplitude: size.height - 14,
                                  horizontalInset: HarcTideStyle.curveInset)
        drawPositionDot(in: ctx, at: curve.point(at: fraction), radius: 7)
    }

    private func drawPositionDot(in context: GraphicsContext, at point: CGPoint, radius: CGFloat) {
        let circle = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius,
                                          width: radius * 2, height: radius * 2))
        context.fill(circle, with: .color(HarcLibraryStyle.playhead))
        context.stroke(circle, with: .color(.white), lineWidth: 2)
    }

    private func formatRange(current: Double, total: Double) -> String {
        "\(formatTime(current)) / \(formatTime(total))"
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
