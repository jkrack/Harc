import Foundation

struct TranscriptSearchMatch: Equatable, Sendable {
    let segmentID: UUID?
    let occurrenceIndex: Int
    let range: NSRange
}

enum TranscriptFind {
    @concurrent
    static func search(in text: String, query: String) async -> [TranscriptSearchMatch] {
        matches(in: text, query: query)
    }

    @concurrent
    static func resolveSearchTerm(in text: String, query: String, snippet: String) async -> String? {
        searchTerm(in: text, query: query, snippet: snippet)
    }

    /// Prefer the whole phrase. FTS also returns stems and disjoint tokens,
    /// for which the marked word is more useful than an unmatched query.
    static func searchTerm(in text: String, query: String, snippet: String) -> String? {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !phrase.isEmpty, text.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return phrase
        }
        var remainder = snippet[...]
        while let start = remainder.range(of: "<mark>") {
            remainder = remainder[start.upperBound...]
            guard let end = remainder.range(of: "</mark>") else { break }
            let term = String(remainder[..<end.lowerBound])
            if !term.isEmpty, text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return term
            }
            remainder = remainder[end.upperBound...]
        }
        return nil
    }

    static func matches(in text: String, query: String, segmentID: UUID? = nil) -> [TranscriptSearchMatch] {
        guard !query.isEmpty else { return [] }

        let source = text as NSString
        var searchRange = NSRange(location: 0, length: source.length)
        var matches: [TranscriptSearchMatch] = []

        while searchRange.length > 0 {
            if Task.isCancelled { return [] }
            let found = source.range(
                of: query,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchRange
            )
            guard found.location != NSNotFound else { break }
            matches.append(TranscriptSearchMatch(
                segmentID: segmentID,
                occurrenceIndex: matches.count,
                range: found
            ))
            let nextLocation = found.location + max(found.length, 1)
            searchRange = NSRange(location: nextLocation, length: max(0, source.length - nextLocation))
        }

        return matches
    }
}
