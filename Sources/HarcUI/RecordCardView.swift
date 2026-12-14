import SwiftUI
import KeyboardShortcuts
import HarcPresenceUI

/// The permanent record panel at the top of the Library sidebar — design
/// 3e's four states in one card. This replaced the toolbar Record control:
/// capture is the app's primary action, and the sidebar's top is the one
/// place it can hold state (timer, envelope, banked pre-roll) instead of
/// being a button that mutates.
///
/// The primary button keeps the `harc.library.capture.recordButton`
/// identifier in every state, so the record→stop UI-test loop drives it
/// unchanged.
struct RecordCardView: View {
    @ObservedObject var bridge: HarcAppBridge
    @ObservedObject var recordingState: RecordingState
    @ObservedObject var postProcessing: RecordingPostProcessingState
    @ObservedObject private var meters: RecordingMeterState

    private let showsTimer: Bool
    @State private var clearedBuffer = false

    init(bridge: HarcAppBridge, recordingState: RecordingState, postProcessing: RecordingPostProcessingState,
         showsTimer: Bool = true) {
        self.showsTimer = showsTimer
        self.bridge = bridge
        self.recordingState = recordingState
        self.postProcessing = postProcessing
        self.meters = bridge.recordingMeters
    }

    var body: some View {
        Group {
            if isFinishing {
                finishingCard
            } else if recordingState.isRecording || recordingState.isPreparing {
                recordingCard
            } else {
                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    idleCard
                    if isIdentifying {
                        Text("Identifying speakers…").font(.harcCaption).foregroundStyle(.secondary)
                    }
                    if let banked = bankedText {
                        HStack {
                            Text(clearedBuffer ? "Buffered audio cleared" : "\(banked) in memory")
                            Spacer()
                            Button("Clear") {
                                bridge.onClearPreRoll()
                                clearedBuffer = true
                            }
                            .accessibilityLabel("Clear buffered audio")
                        }
                        .font(.harcCaption)
                    } else if clearedBuffer {
                        Text("Buffered audio cleared").font(.harcCaption)
                    }
                }
                .task(id: clearedBuffer) {
                    guard clearedBuffer else { return }
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { clearedBuffer = false }
                }
            }
        }
        .padding(.horizontal, HarcSpacing.md)
        .padding(.top, HarcSpacing.md)
        .padding(.bottom, HarcSpacing.xs)
    }

    private var isFinishing: Bool {
        bridge.recordingStopInFlight || recordingState.isStopping
    }

    private var isIdentifying: Bool {
        if case .identifying = postProcessing.current?.phase { return true }
        return false
    }

    // MARK: - Idle (+ retroactive armed)

    private var idleCard: some View {
        HStack(spacing: 0) {
            Button {
                if bridge.captureInputState.canCapture && bridge.destinationReady {
                    bridge.onStartRecording()
                } else {
                    bridge.onFixCapture()
                }
            } label: {
                HStack(spacing: HarcSpacing.sm) {
                    HarcPresenceBlob(
                        state: bridge.captureInputState.canCapture && bridge.destinationReady
                            ? .ready
                            : .attention,
                        size: .compact
                    )
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(recordTitle)
                            .font(.harcBody.weight(.semibold))
                            .foregroundStyle(Color.primary)
                        Text(bridge.captureInputState.canCapture ? bridge.selectedMicrophoneName : bridge.captureReadinessText)
                            .font(.harcCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
                .padding(.leading, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(bridge.recordingStopInFlight)
            .accessibilityIdentifier("harc.library.capture.recordButton")
            .help(recordHelp)

            MicrophonePickerControl(bridge: bridge)
                .padding(.trailing, 8)
            if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecording) {
                Text(String(describing: shortcut))
                    .font(.harcMono)
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.055))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(bridge.selectedMicrophoneAvailable
                    ? Color.primary.opacity(0.10) : Color.harc(.attention).opacity(0.65), lineWidth: 1)
        }
    }

    private var bankedText: String? {
        guard case .listening(let seconds)? = bridge.preRollStatus, seconds >= 1 else { return nil }
        return MenuBarPanelView.formatBanked(seconds)
    }

    private var recordTitle: String {
        if !bridge.captureInputState.permissionGranted { return "Allow microphone" }
        if !bridge.captureInputState.micAvailable { return "Choose microphone" }
        return bridge.destinationReady ? "Record" : "Choose folder"
    }

    private var recordHelp: String {
        guard bridge.captureInputState.canCapture && bridge.destinationReady else { return recordTitle }
        if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecording) {
            return "Start recording (\(shortcut))"
        }
        return "Start recording"
    }

    // MARK: - Recording

    private var recordingCard: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            HStack(spacing: HarcSpacing.sm) {
                HarcPresenceBlob(
                    state: microphoneIsSilent
                        ? .recordingAttention
                        : .recording,
                    size: .mini,
                    showsSymbol: false,
                    audioLevel: { meters.audioActivityLevel }
                )
                .accessibilityHidden(true)
                Text(recordingState.isPreparing ? "Starting…" : (bridge.activeCaptureTitle ?? "Recording"))
                    .font(.harcBody.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if showsTimer, let startedAt = recordingState.recordingStartedAt {
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        Text(recordingState.elapsedText(at: context.date))
                            .font(.system(size: 17, weight: .semibold))
                            .monospacedDigit()
                    }
                }
            }
            HStack(spacing: HarcSpacing.xs) {
                Image(systemName: "mic.fill")
                    .font(.harcCaption)
                    .foregroundStyle(microphoneIsSilent ? Color.harc(.attention) : .secondary)
                Text(bridge.activeMicrophoneName ?? bridge.selectedMicrophoneName)
                    .font(.harcCaption)
                    .foregroundStyle(microphoneIsSilent ? Color.harc(.attention) : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if microphoneIsSilent {
                    Button("Stop & Change Mic…") {
                        bridge.onStopAndChooseMicrophone()
                    }
                    .font(.harcCaption.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.harc(.attention))
                    .help("Save this recording, then choose another microphone")
                }
            }
            LiveWaveformView(
                history: meters.microphoneAmplitudeHistory,
                size: .pill,
                isActive: true,
                tint: microphoneIsSilent ? Color.harc(.attention) : HarcBrand.live
            )
            .frame(height: 24)
            .frame(maxWidth: .infinity)
            HStack(spacing: HarcSpacing.sm) {
                Button {
                    bridge.onStopRecording()
                } label: {
                    Text(recordingState.isPreparing ? "Starting…" : "Stop and save")
                        .font(.harcBody.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(HarcBrand.captureAction, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .disabled(recordingState.isPreparing)
                .accessibilityIdentifier("harc.library.capture.recordButton")
                Button {
                    bridge.onDiscardRecording()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 40, height: 30)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .disabled(recordingState.isPreparing)
                .accessibilityLabel("Discard recording")
                .help("Discard (10s undo)")
            }
        }
        .padding(HarcSpacing.md)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(HarcBrand.live.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(HarcBrand.live.opacity(0.5), lineWidth: 1)
                )
        )
    }

    private var microphoneIsSilent: Bool {
        let history = meters.microphoneAmplitudeHistory
        guard history.count >= 24 else { return false }
        return history.suffix(24).allSatisfy { $0 < 0.02 }
    }

    // MARK: - Finishing

    private var finishingCard: some View {
        HStack(spacing: HarcSpacing.sm) {
            HarcPresenceBlob(
                state: .saving,
                size: .compact,
                showsSymbol: false
            )
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Saving…").font(.harcBody)
                if let elapsed = recordingState.finishingElapsedText {
                    Text(elapsed).font(.harcMono)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(HarcSpacing.md)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .accessibilityIdentifier("harc.library.capture.recordButton")
    }

}
