@preconcurrency import AVFoundation
import Foundation

/// Single-pass PCM source. The model needs one full window plus the start of
/// the following window to know its publication boundary. At EOF use the same
/// tail plan as a full-file request, including an almost coincident last pair.
enum DiarizationAudioReader {
    @discardableResult
    static func read(path: String, windowSize: Int,
        consume: (DiarizationWindowPlan.Window, ArraySlice<Float>) throws -> Void
    ) throws -> [Float] {
        let input = try Input(path: path)
        var samples: [Float] = []
        let step = max(1, windowSize / 2)
        var offset = 0
        var ownedStart = 0
        while true {
            try Task.checkCancellation()
            let block = try autoreleasepool { try input.next() }
            guard !block.isEmpty else { break }
            samples.append(contentsOf: block)
            while samples.count >= windowSize + step {
                try Task.checkCancellation()
                let upper = offset + step + (windowSize - step) / 2
                let window = DiarizationWindowPlan.Window(source: offset..<(offset + windowSize),
                    owned: ownedStart..<upper)
                try autoreleasepool { try consume(window, samples.prefix(windowSize)) }
                samples.removeFirst(step)
                offset += step
                ownedStart = upper
            }
        }
        let tail = DiarizationWindowPlan.windows(sampleCount: samples.count, windowSize: windowSize)
        for part in tail {
            try Task.checkCancellation()
            let window = DiarizationWindowPlan.Window(
                source: (offset + part.source.lowerBound)..<(offset + part.source.upperBound),
                owned: ownedStart..<(offset + part.owned.upperBound))
            try autoreleasepool { try consume(window, samples[part.source]) }
            ownedStart = window.owned.upperBound
        }
        // Only short clips require a second pass for exclusive speaker masks.
        return offset == 0 && samples.count < windowSize ? samples : []
    }

    /// AVAudioConverter invokes the input block synchronously. Neither the
    /// file cursor nor converter is shared across requests or escapes read().
    private final class Input: @unchecked Sendable {
        let file: AVAudioFile
        let length: AVAudioFramePosition
        let converter: AVAudioConverter?
        let target: AVAudioFormat
        var inputError: Error?
        var drained = false

        init(path: String) throws {
            do { file = try AVAudioFile(forReading: URL(fileURLWithPath: path)) }
            catch { throw DaemonError.audioLoadFailed("Cannot open audio for speaker analysis") }
            length = file.length
            guard length >= 0, let mono = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
            else { throw DaemonError.audioLoadFailed("Invalid audio format") }
            target = mono
            if file.processingFormat == target {
                converter = nil
            } else {
                guard let resampler = AVAudioConverter(from: file.processingFormat, to: target) else {
                    throw DaemonError.audioLoadFailed("Unsupported speaker analysis format")
                }
                resampler.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
                resampler.sampleRateConverterQuality = AVAudioQuality.max.rawValue
                converter = resampler
            }
        }

        private func readFrames(_ requested: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
            let remaining = length - file.framePosition
            guard remaining > 0 else { return nil }
            let count = min(max(1, requested), 32_768, AVAudioFrameCount(clamping: remaining))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                throw DaemonError.audioLoadFailed("Cannot allocate audio read buffer")
            }
            try file.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else {
                throw DaemonError.audioLoadFailed("Incomplete speaker analysis audio")
            }
            return buffer
        }

        func next() throws -> [Float] {
            guard !drained else { return [] }
            let buffer: AVAudioPCMBuffer
            if let converter {
                guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16_384) else {
                    throw DaemonError.audioLoadFailed("Cannot allocate speaker analysis buffer")
                }
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { [self] count, status in
                    do {
                        if let source = try readFrames(count) {
                            status.pointee = .haveData
                            return source
                        }
                    } catch { inputError = error }
                    status.pointee = .endOfStream
                    return nil
                }
                if let inputError { throw inputError }
                drained = status == .endOfStream
                guard status != .error, output.frameLength > 0 || (drained && file.framePosition == length) else {
                    throw DaemonError.audioLoadFailed("Incomplete speaker analysis conversion")
                }
                buffer = output
            } else {
                guard let source = try readFrames(16_384) else { return [] }
                buffer = source
            }
            guard let channel = buffer.floatChannelData?[0] else {
                throw DaemonError.audioLoadFailed("Missing speaker analysis channel")
            }
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
    }
}
