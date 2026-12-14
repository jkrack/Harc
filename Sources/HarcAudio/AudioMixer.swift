import Foundation
@preconcurrency import AVFoundation
@preconcurrency import AVFAudio

/// Resamples incoming mic and system-audio buffers to 16 kHz mono Float32,
/// then sums aligned chunks. Not Sendable — hold on a single actor.
public final class AudioMixer {
    public static let targetSampleRate: Double = 16000
    public static let targetFormat: AVAudioFormat = {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioMixer.targetSampleRate,
            channels: 1,
            interleaved: false
        )!
    }()

    /// Per-channel gain applied to the mic before summing with system audio.
    /// Parakeet transcribes the mixed stream as a single source, so the louder
    /// signal wins acoustic attention. MacBook built-in mics capture the user
    /// noticeably quieter than the system-audio playback of a meeting/video,
    /// and on an equal-gain sum the user's voice gets masked and dropped from
    /// the transcript. 2× tilts the mix toward the mic without pushing typical
    /// speech into the hard clip ceiling.
    public static let micGain: Float = 2.0

    private var micConverter: AVAudioConverter?
    private var micInputFormat: AVAudioFormat?
    private var micFrameCarry: Double = 0
    private var systemConverter: AVAudioConverter?
    private var systemInputFormat: AVAudioFormat?
    private var systemFrameCarry: Double = 0

    public init() {}

    public func processMic(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        try convert(
            buffer,
            converter: &micConverter,
            inputFormat: &micInputFormat,
            frameCarry: &micFrameCarry,
            label: "mic"
        )
    }

    public func processSystem(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        try convert(
            buffer,
            converter: &systemConverter,
            inputFormat: &systemInputFormat,
            frameCarry: &systemFrameCarry,
            label: "system"
        )
    }

    /// Sample-wise sum of two mono 16 kHz buffers, clamped to [-1, 1].
    /// Applies `micGain` to mic samples before summing, biasing the mix toward
    /// the user's voice.
    ///
    /// When lengths differ, writes `max(mic, sys)` frames and zero-pads the
    /// shorter input — dropping the longer buffer's tail (the original
    /// `min(...)` behaviour) discarded mic frames every tick whenever system
    /// audio delivered smaller buffers, which attenuated the mic in the WAV.
    public func sum(mic: AVAudioPCMBuffer, system: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        guard mic.format == AudioMixer.targetFormat,
              system.format == AudioMixer.targetFormat
        else {
            throw AudioError.conversionFailed("sum: both inputs must be in target format")
        }
        let micFrames = Int(mic.frameLength)
        let sysFrames = Int(system.frameLength)
        let total = AVAudioFrameCount(max(micFrames, sysFrames))
        guard let out = AVAudioPCMBuffer(pcmFormat: AudioMixer.targetFormat, frameCapacity: total) else {
            throw AudioError.conversionFailed("sum: allocation failed")
        }
        out.frameLength = total
        let m = mic.floatChannelData![0]
        let s = system.floatChannelData![0]
        let o = out.floatChannelData![0]
        for i in 0..<Int(total) {
            let mv = i < micFrames ? m[i] * AudioMixer.micGain : 0
            let sv = i < sysFrames ? s[i] : 0
            var v = mv + sv
            if v > 1.0 { v = 1.0 } else if v < -1.0 { v = -1.0 }
            o[i] = v
        }
        return out
    }

    // Number of extra input frames appended to warm up the sinc filter so that
    // the first output sample is stable when using .pre priming.
    private static let primeExtension = 64

    private func convert(
        _ buffer: AVAudioPCMBuffer,
        converter: inout AVAudioConverter?,
        inputFormat: inout AVAudioFormat?,
        frameCarry: inout Double,
        label: String
    ) throws -> AVAudioPCMBuffer {
        if converter == nil || inputFormat != buffer.format {
            guard let c = AVAudioConverter(from: buffer.format, to: AudioMixer.targetFormat) else {
                throw AudioError.conversionFailed("\(label): no converter for \(buffer.format)")
            }
            // .pre fills the filter delay with the first input sample instead of
            // zeros, eliminating the sinc ramp-up at the start of each chunk.
            c.primeMethod = .pre
            converter = c
            inputFormat = buffer.format
            frameCarry = 0
        }

        let inputFrames = Int(buffer.frameLength)
        guard inputFrames > 0 else {
            guard let empty = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: 1) else {
                throw AudioError.conversionFailed("\(label): empty buffer allocation failed")
            }
            return empty
        }
        // Repeat a complete native-format frame for converter priming. Int16,
        // Float32 and interleaved channels retain their original geometry.
        let extraInput = AudioMixer.primeExtension
        let extended = try PCMBufferCopy.copy(
            buffer, repeatingLastFrame: AVAudioFrameCount(extraInput)
        )

        // Expected output frame count from the original (unextended) input.
        // The fractional remainder is carried to the next buffer instead of
        // truncated: flooring per buffer discarded ~0.33 samples per 4096-frame
        // 48 kHz mic buffer (~0.9 s per hour), and since the mic cursor drives
        // the WAV timeline, the loss showed up as progressive mic/system-audio
        // desync and word-timestamp drift against the waveform player.
        // Carry the numerator remainder. This stays exact for integral
        // device rates and UInt32 buffer lengths. Carrying rounded thirds
        // after division made 3 × 4,096 frames at 48 kHz produce 4,095
        // samples, leaving the last one stranded when capture stopped.
        let scaledFrames = Double(inputFrames) * AudioMixer.targetSampleRate + frameCarry
        let expectedOutput = AVAudioFrameCount(scaledFrames / buffer.format.sampleRate)
        frameCarry = scaledFrames - Double(expectedOutput) * buffer.format.sampleRate
        let capacity = expectedOutput + AVAudioFrameCount(extraInput) + 4

        guard let out = AVAudioPCMBuffer(pcmFormat: AudioMixer.targetFormat, frameCapacity: capacity) else {
            throw AudioError.conversionFailed("\(label): output allocation failed")
        }

        var error: NSError?
        // Use a reference-type box so Swift 6 doesn't flag the closure's mutation
        // as a captured-var concurrency hazard. The inputBlock runs synchronously
        // inside convert(); there's no actual concurrency, but the API types the
        // closure as @Sendable.
        let delivered = DeliveredFlag()
        // Reset so the converter doesn't stay latched in .endOfStream from the
        // previous call's input-block returning nil. Without this, only the first
        // convert() on a cached converter produces output; every subsequent call
        // returns 0 frames.
        converter!.reset()
        let status = converter!.convert(to: out, error: &error) { _, outStatus in
            if delivered.value {
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            delivered.value = true
            return extended
        }

        if status == .error {
            throw AudioError.conversionFailed("\(label): \(error?.localizedDescription ?? "converter failed")")
        }
        guard out.frameLength >= expectedOutput else {
            throw AudioError.conversionFailed("\(label): converter returned fewer frames than required")
        }

        // Trim only the extra priming frames; never silently accept a short conversion.
        out.frameLength = expectedOutput
        return out
    }
}

/// Ref-type box so AudioMixer's synchronous-but-@Sendable inputBlock can toggle a flag
/// without triggering Swift 6's captured-var concurrency diagnostic.
private final class DeliveredFlag: @unchecked Sendable {
    var value = false
}
