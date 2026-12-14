import Foundation
import HarcCore

/// Accumulates ChunkResults and produces a finalized SessionTranscript.
/// Word timings and speaker segments are already rebased to session-global time
/// when ChunkResult is constructed (chunker-side chunks carry their startMs).
public final class TranscriptAssembler {
    private var chunks: [ChunkResult] = []
    private var stitched: [ChunkResult] = []
    private var joinedText = ""
    private var wordCount = 0
    public private(set) var currentEndMs = 0

    public init() {}

    public func add(_ chunk: ChunkResult) {
        // Keep equal-start ordering stable. In the ordinary append path,
        // process just the new seam. Late retries invalidate the suffix:
        // trimming one seam can change the predecessor at the next seam.
        let position = chunks.lastIndex { $0.startMs <= chunk.startMs }.map { $0 + 1 } ?? 0
        chunks.insert(chunk, at: position)
        currentEndMs = max(currentEndMs, chunk.endMs)
        if position < stitched.count {
            stitched.removeSubrange(position...)
            joinedText = ""
            wordCount = 0
            for item in stitched { appendText(item.text) }
        }
    }

    private func appendText(_ text: String) {
        guard !text.isEmpty else { return }
        if !joinedText.isEmpty { joinedText += " " }
        joinedText += text
        wordCount += text.split(separator: " ").count
    }

    private func updateStitching() {
        let first = stitched.count
        guard first < chunks.count else { return }
        Self.appendStitched(chunks[first...], to: &stitched)
        for item in stitched[first...] { appendText(item.text) }
    }

    public var currentJoinedText: String {
        updateStitching()
        return joinedText
    }

    var currentWordCount: Int {
        updateStitching()
        return wordCount
    }

    // MARK: - Overlap stitching

    /// When the chunker extends slices past their nominal boundary, adjacent
    /// chunks both transcribe the shared seconds — the boundary word arrives
    /// whole in each instead of split ("…rn." artifacts). This removes the
    /// duplicate: find the longest common word run between a chunk's tail
    /// and its successor's head, keep the predecessor's version (it had a
    /// full chunk of left context), and drop the matched prefix from the
    /// successor. No match (silence at the boundary, wildly different
    /// recognitions) falls back to the plain hard join.
    ///
    /// Stitching operates on the chunk's plain `text` split by whitespace —
    /// NEVER by joining `Word` entries, which are SentencePiece token-level
    /// and reassemble into garbled words (the live-preview lesson).
    static func stitchAdjacent(_ ordered: [ChunkResult]) -> [ChunkResult] {
        var out: [ChunkResult] = []
        appendStitched(ordered[...], to: &out)
        return out
    }

    private static func appendStitched(_ ordered: ArraySlice<ChunkResult>, to out: inout [ChunkResult]) {
        for next in ordered {
            guard let prev = out.last else {
                out.append(next)
                continue
            }
            let overlapMs = prev.endMs - next.startMs
            guard overlapMs > 0, !prev.text.isEmpty, !next.text.isEmpty else {
                out.append(next)
                continue
            }
            guard let droppedWordCount = overlapPrefixLength(
                previousTail: prev.text, nextHead: next.text
            ) else {
                out.append(next)
                continue
            }
            let nextWords = next.text.split(separator: " ", omittingEmptySubsequences: true)
            let trimmedText = nextWords.dropFirst(droppedWordCount).joined(separator: " ")
            // Match timed words to the exact duplicate text prefix. A fixed
            // overlap-time cutoff can remove new speech or leave a token fragment.
            let display = Word.displayWords(from: next.words)
            func normalizedWord(_ text: String) -> String {
                text.lowercased().filter { $0.isLetter || $0.isNumber }
            }
            guard next.words.isEmpty || (display.count >= droppedWordCount &&
                zip(display.prefix(droppedWordCount), nextWords.prefix(droppedWordCount))
                    .allSatisfy { normalizedWord($0.0.text) == normalizedWord(String($0.1)) }) else {
                // Uncertain alignment: retain the successor intact rather than
                // deleting unrelated timed speech to force a cleaner seam.
                out.append(next)
                continue
            }
            let pieces = next.words.contains { $0.text.first?.isWhitespace == true }
            let trimmedWords = display.dropFirst(droppedWordCount).map {
                Word(text: (pieces ? " " : "") + $0.text, startMs: $0.startMs, endMs: $0.endMs, speakerAttribution: $0.speakerAttribution)
            }
            out.append(ChunkResult(
                startMs: next.startMs,
                endMs: next.endMs,
                text: trimmedText,
                words: trimmedWords,
                speakers: next.speakers,
                processingMs: next.processingMs
            ))
        }
    }

    /// How many leading whitespace-words of `nextHead` duplicate the end of
    /// `previousTail` — nil when no confident match exists. Compares a
    /// bounded window from each side, normalized (lowercased, punctuation
    /// stripped), and requires a run of at least two words so a lone "the"
    /// can't stitch two unrelated sentences.
    static func overlapPrefixLength(
        previousTail: String,
        nextHead: String,
        window: Int = 16
    ) -> Int? {
        func normalize(_ s: Substring) -> String {
            String(s).lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let tail = previousTail.split(separator: " ", omittingEmptySubsequences: true)
            .suffix(window).map(normalize)
        let headWords = nextHead.split(separator: " ", omittingEmptySubsequences: true)
        let head = headWords.prefix(window).map(normalize)
        guard tail.count >= 2, head.count >= 2 else { return nil }

        var best = 0
        for k in stride(from: min(head.count, tail.count), through: 2, by: -1) {
            let candidate = Array(head.prefix(k))
            for start in 0...(tail.count - k) where Array(tail[start..<start + k]) == candidate {
                best = k
                break
            }
            if best > 0 { break }
        }
        return best >= 2 ? best : nil
    }

    public func finalize(
        startedAt: Date,
        endedAt: Date,
        audioPath: String
    ) -> SessionTranscript {
        let joined = currentJoinedText

        // Rebase per-chunk word/speaker timings into session-global time.
        var allWords: [Word] = []
        var allSpeakers: [SpeakerSegment] = []
        let chunks = stitched
        for chunk in chunks {
            let offset = chunk.startMs
            for w in chunk.words {
                allWords.append(Word(text: w.text, startMs: w.startMs + offset, endMs: w.endMs + offset, speakerAttribution: w.speakerAttribution))
            }
            for s in chunk.speakers {
                allSpeakers.append(SpeakerSegment(
                    speaker: s.speaker,
                    startMs: s.startMs + offset,
                    endMs: s.endMs + offset
                ))
            }
        }

        return SessionTranscript(
            startedAt: startedAt,
            endedAt: endedAt,
            audioPath: audioPath,
            joinedText: joined,
            words: allWords,
            speakers: allSpeakers,
            chunks: chunks
        )
    }
}
