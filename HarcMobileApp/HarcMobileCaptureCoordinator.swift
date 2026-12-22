import AVFoundation
import Foundation
import os
import HarcAudioMobile
import HarcDomain
import Observation
import UIKit

@MainActor
protocol HarcMobileCaptureEngine: AnyObject {
    var captureFormat: AVAudioFormat { get }
    func startCapture(input: HarcMobileCaptureInput, format: AVAudioFormat) throws
    func stopCapture()
}

extension AVAudioEngine: HarcMobileCaptureEngine {
    var captureFormat: AVAudioFormat { inputNode.outputFormat(forBus: 0) }

    func startCapture(input: HarcMobileCaptureInput, format: AVAudioFormat) throws {
        HarcMobileAudioTapInstaller.install(on: inputNode, format: format, captureInput: input)
        prepare()
        try start()
    }

    func stopCapture() {
        inputNode.removeTap(onBus: 0)
        stop()
    }
}

@MainActor
struct HarcMobileCaptureHardware {
    var requestPermission: () async -> Bool = {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { allowed in
                continuation.resume(returning: allowed)
            }
        }
    }
    var activate: (_ configuring: Bool) throws -> any HarcMobileCaptureEngine = { configuring in
        let session = AVAudioSession.sharedInstance()
        if configuring {
            try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        }
        try session.setActive(true)
        return AVAudioEngine()
    }
    var deactivate: () throws -> Void = {
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    var canStart: @MainActor () -> Bool = {
        UIApplication.shared.isProtectedDataAvailable && UIApplication.shared.applicationState == .active
    }
}

@MainActor
protocol HarcMobileCaptureActivity {
    func start(startedAt: Date, durableSeconds: @escaping () -> Double, stop: @escaping () -> Void)
    func finish()
}

extension HarcMobileLiveActivity: HarcMobileCaptureActivity {}

@MainActor
@Observable
final class HarcMobileCaptureCoordinator {
    enum State: Equatable {
        case idle
        case requestingPermission
        case starting
        case recording(startedAt: Date)
        case stopping
        case saved(recordingUUID: UUID)
        case storageExhausted(recordingUUID: UUID)
        case microphoneDenied
        case failed(String)
    }

    private(set) var state: State = .idle {
        didSet {
            if let event = HarcMobileHaptics.captureEvent(from: oldValue, to: state) {
                HarcMobileHaptics.emit(event)
            }
            switch state {
            case .requestingPermission, .starting, .recording, .stopping:
                onCaptureActivityChanged(true)
            default:
                onCaptureActivityChanged(false)
            }
        }
    }
    private let onCaptureActivityChanged: @MainActor (Bool) -> Void

    var durableAudioSeconds: Double { audioLevelMeter.durableAudioSeconds }

    var audioActivityLevel: Double {
        Double(audioLevelMeter.level)
    }

    private let producingDeviceID: DeviceID
    private let locations: HarcMobileCaptureLocations
    private let audioLevelMeter = HarcMobileAudioLevelMeter()
    private let liveActivity: any HarcMobileCaptureActivity
    private let hardware: HarcMobileCaptureHardware
    private let storageAttributes: any HarcMobileCaptureStorageAttributeApplying
    private let storageExhaustionAfterCanonicalBytesForTesting: UInt64?
    private let storage: HarcMobileStorageWorker
    private let onFinalized: @MainActor (HarcMobileFinalizedMaster) async throws -> Void
    private var captureID: UUID?
    private var observationID: UUID?
    private var engine: (any HarcMobileCaptureEngine)?
    private var pipeline: HarcMobileCapturePipeline?
    private var captureInput: HarcMobileCaptureInput?
    private var activeRoute: CaptureRouteDescriptor?
    private var isReconfiguring = false
    private var observers: [NSObjectProtocol] = []

    init(
        producingDeviceID: DeviceID,
        locations: HarcMobileCaptureLocations,
        storageExhaustionAfterCanonicalBytesForTesting: UInt64? = nil,
        hardware: HarcMobileCaptureHardware = HarcMobileCaptureHardware(),
        liveActivity: any HarcMobileCaptureActivity = HarcMobileLiveActivity(),
        storageAttributes: any HarcMobileCaptureStorageAttributeApplying =
            FoundationHarcMobileCaptureStorageAttributes(),
        storage: HarcMobileStorageWorker = HarcMobileStorageWorker(),
        onCaptureActivityChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        onFinalized: @escaping @MainActor (
            HarcMobileFinalizedMaster
        ) async throws -> Void
    ) {
        self.storage = storage
        self.hardware = hardware
        self.liveActivity = liveActivity
        self.storageAttributes = storageAttributes
        self.onCaptureActivityChanged = onCaptureActivityChanged
        self.producingDeviceID = producingDeviceID
        self.locations = locations
        self.storageExhaustionAfterCanonicalBytesForTesting =
            storageExhaustionAfterCanonicalBytesForTesting
        self.onFinalized = onFinalized
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return state == .stopping
    }

    var startedAt: Date? {
        if case .recording(let date) = state { return date }
        return nil
    }

    private struct CaptureFormat: @unchecked Sendable {
        let value: AVAudioFormat
    }

    func start() async {
        guard state == .idle || isTerminalState else { return }
        let trace = OSSignposter(subsystem: "com.harc.Harc", category: "Recording")
        let interval = trace.beginInterval("Start recording", id: trace.makeSignpostID())
        defer { trace.endInterval("Start recording", interval) }
        let id = UUID()
        captureID = id
        audioLevelMeter.reset()
        HarcMobilePlaybackSession.shared.beginCapture()
        state = .requestingPermission
        let granted = await hardware.requestPermission()
        trace.emitEvent("Permission returned")
        await HarcMobilePlaybackSession.waitForPlaybackTeardown()
        guard captureID == id else { return }
        guard granted else {
            captureID = nil
            HarcMobilePlaybackSession.shared.endCapture()
            state = .microphoneDenied
            return
        }

        state = .starting
        var candidatePipeline: HarcMobileCapturePipeline?
        do {
            try Task.checkCancellation()
            guard hardware.canStart() else { throw CocoaError(.fileWriteNoPermission) }
            let engine = try hardware.activate(true)
            let format = engine.captureFormat
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw HarcMobileAudioConversionError.unsupportedInputFormat
            }
            let startedAt = Date()
            let startedMonotonic = DispatchTime.now().uptimeNanoseconds
            let capacity = Self.handoffFrameCapacity(inputSampleRate: format.sampleRate)
            let completion: HarcMobileCapturePipeline.Completion = { [weak self] result in
                Task { @MainActor [weak self] in
                    await self?.pipelineCompleted(result, id: id)
                }
            }
            // AVAudioFormat is immutable here. Only the format snapshot crosses
            // queues, never an audio engine, node, or session.
            let snapshot = CaptureFormat(value: format)
            let pipeline = try await storage.perform {
                [locations, producingDeviceID, audioLevelMeter, storageAttributes,
                 storageExhaustionAfterCanonicalBytesForTesting] in
                try HarcMobileCapturePipeline(
                    locations: locations, producingDeviceID: producingDeviceID,
                    inputFormat: snapshot.value, tapFrameCapacity: capacity,
                    captureStartedAt: startedAt,
                    captureStartedMonotonicNanoseconds: startedMonotonic,
                    levelMeter: audioLevelMeter, storageAttributes: storageAttributes,
                    storageExhaustionAfterCanonicalBytesForTesting:
                        storageExhaustionAfterCanonicalBytesForTesting,
                    completion: completion
                )
            }
            candidatePipeline = pipeline
            try Task.checkCancellation()
            guard captureID == id, hardware.canStart() else { throw CocoaError(.fileWriteNoPermission) }
            guard engine.captureFormat == format else {
                throw HarcMobileAudioConversionError.unsupportedInputFormat
            }
            let captureInput = pipeline.initialInput
            // Installing the tap precedes a throwing engine start. Own both
            // resources before that call so the catch path can undo both.
            self.engine = engine
            try engine.startCapture(input: captureInput, format: format)
            self.pipeline = pipeline
            self.captureInput = captureInput
            activeRoute = Self.routeDescriptor(
                AVAudioSession.sharedInstance().currentRoute,
                sampleRate: format.sampleRate,
                channelCount: UInt32(format.channelCount)
            )
            pipeline.start()
            installObservers()
            state = .recording(startedAt: startedAt)
            liveActivity.start(
                startedAt: startedAt,
                durableSeconds: { [weak self] in self?.durableAudioSeconds ?? 0 },
                stop: { [weak self] in
                    guard self?.captureID == id else { return }
                    self?.stop()
                }
            )
        } catch {
            captureID = nil
            teardownEngine()
            captureInput = nil
            if let candidatePipeline {
                try? await storage.perform { candidatePipeline.abandonBeforeStart() }
            }
            try? hardware.deactivate()
            HarcMobilePlaybackSession.shared.endCapture()
            state = .failed(error.localizedDescription)
        }
    }

    func stop() {
        finishCapture(reason: .userStopped, discontinuity: nil)
    }

    /// A writer admitted before a lock or background transition must not
    /// arm the microphone after a quick return to the foreground. An ongoing
    /// recording keeps its background entitlement and its own completion.
    func invalidatePendingStart() {
        if state == .starting { captureID = nil }
    }

    func resetTerminalState() {
        guard isTerminalState else { return }
        state = .idle
    }

    private var isTerminalState: Bool {
        switch state {
        case .saved, .storageExhausted, .microphoneDenied, .failed: true
        default: false
        }
    }

    private func finishCapture(
        reason: HarcMobileCaptureFinalizationReason,
        discontinuity: HarcMobileTerminalCaptureDiscontinuity?
    ) {
        guard case .recording = state, let pipeline else { return }
        retireCapturePath()
        pipeline.requestFinish(reason: reason, discontinuity: discontinuity)
    }

    /// User Stop and spontaneous writer termination converge here. Stop
    /// accepting callbacks synchronously, before registration can suspend.
    private func retireCapturePath() {
        guard case .recording = state else { return }
        OSSignposter(subsystem: "com.harc.Harc", category: "Recording").emitEvent("Stop accepting audio")
        state = .stopping
        removeObservers()
        liveActivity.finish()
        teardownEngine()
        activeRoute = nil
        captureInput = nil
        isReconfiguring = false
    }

    private func pipelineCompleted(
        _ result: Result<HarcMobileFinalizedMaster, any Error>,
        id: UUID
    ) async {
        guard captureID == id, pipeline != nil else { return }
        retireCapturePath()
        captureID = nil
        defer { HarcMobilePlaybackSession.shared.endCapture() }
        audioLevelMeter.reset()
        pipeline = nil
        do {
            let deactivate = hardware.deactivate
            switch result {
            case .success(let master):
                try await Self.persistBeforeDeactivating(
                    master, persist: onFinalized, deactivate: deactivate
                )
                state = Self.terminalState(
                    recordingUUID: master.originRecordingID.recordingUUID,
                    finalizationReason: master.finalizationReason
                )
            case .failure(let error):
                try deactivate()
                state = .failed(error.localizedDescription)
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    static func persistBeforeDeactivating(
        _ master: HarcMobileFinalizedMaster,
        persist: @MainActor (HarcMobileFinalizedMaster) async throws -> Void,
        deactivate: () throws -> Void
    ) async throws {
        let trace = OSSignposter(subsystem: "com.harc.Harc", category: "Recording")
        let interval = trace.beginInterval("Register recording", id: trace.makeSignpostID())
        defer { trace.endInterval("Register recording", interval) }
        // Audio-session teardown must never prevent durable outbox registration.
        // A failed store insert is recovered from finalized metadata on launch.
        do {
            try await persist(master)
            trace.emitEvent("Outbox registered")
        } catch {
            try? deactivate()
            throw error
        }
        try deactivate()
    }

    static func terminalState(
        recordingUUID: UUID,
        finalizationReason: HarcMobileCaptureFinalizationReason
    ) -> State {
        switch finalizationReason {
        case .storageExhausted:
            .storageExhausted(recordingUUID: recordingUUID)
        case .writerFailure:
            .failed("Recording stopped early. Audio through the last save is in your Library.")
        default:
            .saved(recordingUUID: recordingUUID)
        }
    }

    private func teardownEngine() {
        guard let engine else { return }
        engine.stopCapture()
        self.engine = nil
    }

    private func installObservers() {
        removeObservers()
        // A queued notification from a previous engine must also be
        // ignored after a successful route replacement in this capture.
        let generation = UUID()
        observationID = generation
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let typeValue = notification.userInfo?[
                    AVAudioSessionInterruptionTypeKey
                ] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: typeValue)
                        == .began else { return }
                Task { @MainActor [weak self] in
                    guard self?.observationID == generation else { return }
                    self?.finishCapture(
                        reason: .systemEnded,
                        discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                            reason: .interruptionBegan,
                            oldRoute: self?.activeRoute
                        )
                    )
                }
            },
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let previousRoute = (
                    notification.userInfo?[
                        AVAudioSessionRouteChangePreviousRouteKey
                    ] as? AVAudioSessionRouteDescription
                ).flatMap { Self.routeDescriptor($0) }
                Task { @MainActor [weak self] in
                    guard self?.observationID == generation else { return }
                    let current = AVAudioSession.sharedInstance()
                    let currentRoute = Self.routeDescriptor(
                        current.currentRoute,
                        sampleRate: current.sampleRate,
                        channelCount: UInt32(
                            current.inputNumberOfChannels
                        )
                    )
                    guard let self,
                          Self.capturePathRequiresRebuild(
                              activeRoute: self.activeRoute,
                              currentRoute: currentRoute
                          ) else { return }
                    await self.rebuildCapturePath(
                        discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                            reason: .routeChanged,
                            oldRoute: previousRoute ?? self.activeRoute,
                            newRoute: currentRoute
                        )
                    )
                }
            },
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereLostNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard self?.observationID == generation else { return }
                    self?.finishCapture(
                        reason: .systemEnded,
                        discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                            reason: .mediaServicesLost,
                            oldRoute: self?.activeRoute
                        )
                    )
                }
            },
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard self?.observationID == generation else { return }
                    let session = AVAudioSession.sharedInstance()
                    self?.finishCapture(
                        reason: .systemEnded,
                        discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                            reason: .mediaServicesReset,
                            oldRoute: self?.activeRoute,
                            newRoute: Self.routeDescriptor(
                                session.currentRoute,
                                sampleRate: session.sampleRate,
                                channelCount: UInt32(
                                    session.inputNumberOfChannels
                                )
                            )
                        )
                    )
                }
            },
            center.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard self?.observationID == generation else { return }
                    let session = AVAudioSession.sharedInstance()
                    await self?.rebuildCapturePath(
                        discontinuity: HarcMobileTerminalCaptureDiscontinuity(
                            reason: .engineConfigurationChanged,
                            oldRoute: self?.activeRoute,
                            newRoute: Self.routeDescriptor(
                                session.currentRoute,
                                sampleRate: session.sampleRate,
                                channelCount: UInt32(
                                    session.inputNumberOfChannels
                                )
                            )
                        )
                    )
                }
            },
        ]
    }

    /// Rebuilds the hardware engine and converter while the same durable
    /// master remains open. The old tap is removed before the writer drains
    /// its generation; the replacement tap cannot offer frames until the
    /// writer has finalized the old converter and recorded the discontinuity.
    private func rebuildCapturePath(
        discontinuity: HarcMobileTerminalCaptureDiscontinuity
    ) async {
        guard case .recording = state,
              !isReconfiguring,
              let pipeline,
              let captureInput else { return }
        isReconfiguring = true
        removeObservers()
        teardownEngine()
        var replacementPrepared = false
        do {
            let replacementEngine = try hardware.activate(false)
            let format = replacementEngine.captureFormat
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw HarcMobileAudioConversionError.unsupportedInputFormat
            }
            let replacement = try await pipeline.prepareReplacementInput(
                replacing: captureInput,
                inputFormat: format,
                tapFrameCapacity: Self.handoffFrameCapacity(
                    inputSampleRate: format.sampleRate
                ),
                discontinuity: discontinuity
            )
            replacementPrepared = true
            guard self.pipeline === pipeline, case .recording = state else { return }
            guard replacementEngine.captureFormat == format else {
                throw HarcMobileAudioConversionError.unsupportedInputFormat
            }
            self.engine = replacementEngine
            self.captureInput = replacement
            try replacementEngine.startCapture(input: replacement, format: format)
            activeRoute = Self.routeDescriptor(
                AVAudioSession.sharedInstance().currentRoute,
                sampleRate: format.sampleRate,
                channelCount: UInt32(format.channelCount)
            )
            isReconfiguring = false
            installObservers()
        } catch {
            guard self.pipeline === pipeline, case .recording = state else { return }
            isReconfiguring = false
            finishCapture(
                reason: .systemEnded,
                discontinuity: replacementPrepared ? nil : discontinuity
            )
        }
    }

    nonisolated private static func routeDescriptor(
        _ route: AVAudioSessionRouteDescription,
        sampleRate: Double? = nil,
        channelCount: UInt32? = nil
    ) -> CaptureRouteDescriptor? {
        let input = route.inputs.first
        return try? CaptureRouteDescriptor(
            identifier: input?.uid,
            name: input?.portName,
            sampleRateHz: sampleRate.flatMap { $0 > 0 ? $0 : nil },
            channelCount: channelCount.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    private func removeObservers() {
        observationID = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    /// iOS may deliver route-sized input buffers that exceed the tap's
    /// requested buffer size. Preallocate enough room for one second at the
    /// active hardware rate so the real-time callback can keep its bounded,
    /// allocation-free contract instead of rejecting every oversized slice.
    nonisolated static func handoffFrameCapacity(
        inputSampleRate: Double,
        requestedTapFrames: AVAudioFrameCount = 4_096
    ) -> AVAudioFrameCount {
        guard inputSampleRate.isFinite, inputSampleRate > 0 else {
            return requestedTapFrames
        }
        let boundedHardwareFrames = min(
            max(inputSampleRate.rounded(.up), Double(requestedTapFrames)),
            192_000
        )
        return AVAudioFrameCount(boundedHardwareFrames)
    }

    /// Activating an audio session can enqueue a stale route notification even
    /// though the effective input and format are unchanged. Rebuilding for
    /// that notification creates a false discontinuity at frame zero.
    nonisolated static func capturePathRequiresRebuild(
        activeRoute: CaptureRouteDescriptor?,
        currentRoute: CaptureRouteDescriptor?
    ) -> Bool {
        guard let activeRoute, let currentRoute else { return true }
        return activeRoute != currentRoute
    }
}

/// Installs the Core Audio callback outside the capture coordinator's
/// `@MainActor` isolation. AVAudioEngine invokes tap blocks on a real-time
/// audio queue; allowing the closure to inherit the coordinator's executor
/// causes Swift's runtime isolation check to trap when a route rebuild begins
/// delivering audio.
private enum HarcMobileAudioTapInstaller {
    nonisolated static func install(
        on node: AVAudioNode,
        format: AVAudioFormat,
        captureInput: HarcMobileCaptureInput
    ) {
        node.installTap(
            onBus: 0,
            bufferSize: 4_096,
            format: format
        ) { [captureInput] buffer, time in
            captureInput.offer(buffer, hostTime: time.hostTime)
        }
    }
}
