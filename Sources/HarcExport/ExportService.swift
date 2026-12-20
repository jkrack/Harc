import Foundation
import HarcStore
import HarcCore

public enum ExportFormat: Sendable {
    case markdown
    case docx
    case prompt
    case srt
    case vtt

    public var filenameExtension: String {
        switch self {
        case .markdown: return "md"
        case .docx:     return "docx"
        case .prompt:   return "md"
        case .srt:      return "srt"
        case .vtt:      return "vtt"
        }
    }
}

/// Thin façade over renderers + filesystem. UI calls these; renderers stay
/// pure and testable.
public enum ExportService {
    /// Reserve the adjacent <stem>.md for the Library’s regenerated document.
    public static func defaultDestination(for recording: Recording, format: ExportFormat) -> URL {
        let wav = URL(fileURLWithPath: recording.wavPath)
        let stem = wav.deletingPathExtension().lastPathComponent
        let folder = wav.deletingLastPathComponent()
        switch format {
        case .markdown:
            return folder.appendingPathComponent("\(stem).export.md")
        case .docx, .srt, .vtt:
            return folder.appendingPathComponent("\(stem).\(format.filenameExtension)")
        case .prompt:
            return folder.appendingPathComponent("\(stem).prompt.md")
        }
    }

    /// Check the path even if the Library has not projected the file yet.
    /// Compare filesystem identities too, to cover hard links and volume aliases.
    static func validateDestination(_ url: URL, for recording: Recording) throws {
        guard url.isFileURL else { throw ExportError.permissionDenied(url: url) }
        let wav = URL(fileURLWithPath: recording.wavPath)
        let sources = [wav, OKFProjection.markdownURL(for: recording)]
            + [recording.txtPath, recording.jsonPath].compactMap { $0.map { URL(fileURLWithPath: $0) } }
        // Finder aliases are regular bookmark files, distinct from POSIX links.
        // Inspect their targets without mounting volumes or showing new dialogs.
        let target: URL
        if (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true {
            guard let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) else {
                throw ExportError.recordingSource
            }
            target = resolved
        } else {
            target = url
        }
        let destination = target.resolvingSymlinksInPath().standardizedFileURL.path
        let identifier = try? target.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        for source in sources {
            let path = source.resolvingSymlinksInPath().standardizedFileURL.path
            if destination.caseInsensitiveCompare(path) == .orderedSame {
                throw ExportError.recordingSource
            }
            if let identifier,
               let sourceID = try? source.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
               identifier.isEqual(sourceID) {
                throw ExportError.recordingSource
            }
        }
    }

    /// Render + write to `url`. Atomic write.
    public static func write(
        recording: Recording,
        format: ExportFormat,
        to url: URL,
        includeSummary: Bool = true,
        visibleTranscript: String? = nil
    ) throws {
        let data: Data
        switch format {
        case .markdown:
            data = Data(markdownString(for: recording, includeSummary: includeSummary, visibleTranscript: visibleTranscript).utf8)
        case .docx:
            let input = ExportInputBuilder.documentInput(from: recording, visibleTranscript: visibleTranscript)
            let summary = includeSummary ? PromptSummaryBlock.make(from: recording) : nil
            data = try DocxExporter.render(input, summary: summary)
        case .prompt:
            data = Data(ExportService.promptString(for: recording, includeSummary: includeSummary, visibleTranscript: visibleTranscript).utf8)
        case .srt, .vtt:
            // Subtitles need the raw word timings, not collapsed segments.
            guard let transcript = ExportInputBuilder.loadTranscript(from: recording),
                  !transcript.words.isEmpty else {
                throw ExportError.noWordTimings
            }
            let cues = SubtitleExporter.makeCues(
                words: transcript.words, speakers: transcript.speakers,
                notices: UntranscribedAudioMarker.parse(in: transcript.joinedText),
                overlapRanges: transcript.overlapRanges
            )
            let rendered = format == .srt
                ? SubtitleExporter.srt(cues: cues, speakerNames: recording.speakerNames)
                : SubtitleExporter.vtt(cues: cues, speakerNames: recording.speakerNames)
            data = Data(rendered.utf8)
        }
        try validateDestination(url, for: recording)
        do {
            try data.write(to: url, options: .atomic)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain {
                switch error.code {
                case NSFileWriteOutOfSpaceError:
                    throw ExportError.diskFull
                case NSFileWriteNoPermissionError:
                    throw ExportError.permissionDenied(url: url)
                default:
                    break
                }
            }
            throw ExportError.writeFailed(url: url, underlying: error.localizedDescription)
        }
    }

    /// Render Markdown only, return the string. Retained for a future
    /// "Copy Markdown" UI action (deliberately not wired in v1 per the
    /// Copy-for-Prompt spec §8 — all current Copy actions use
    /// `promptString` or plain-text segment join).
    public static func markdownString(
        for recording: Recording,
        includeSummary: Bool = true,
        visibleTranscript: String? = nil
    ) -> String {
        let input = ExportInputBuilder.documentInput(from: recording, visibleTranscript: visibleTranscript)
        let body = MarkdownExporter.render(input)
        guard includeSummary, let summary = PromptSummaryBlock.make(from: recording) else {
            return body
        }
        return compose(header: "", context: renderSummaryBlock(summary), body: body)
    }

    /// Only explicit Copy for Prompt supplies personal notes. File exports,
    /// the post-stop tray and automatic paste retain their existing payload.
    public static func promptString(
        for recording: Recording,
        includeSummary: Bool = true,
        visibleTranscript: String? = nil,
        notesMarkdown: String? = nil
    ) -> String {
        let input = ExportInputBuilder.documentInput(from: recording, visibleTranscript: visibleTranscript)
        let summary = includeSummary ? PromptSummaryBlock.make(from: recording) : nil
        let header = PromptFrontMatter.render(input, summary: summary)
        let body = MarkdownExporter.render(input)
        var sections: [String] = []
        if let summary { sections.append(renderSummaryBlock(summary)) }
        if let notesMarkdown, !notesMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("## Notes\n" + notesMarkdown)
        }
        return compose(header: header, context: sections.joined(separator: "\n\n"), body: body)
    }

    private static func renderSummaryBlock(_ s: PromptSummaryBlock) -> String {
        """
        ## Summary
        \(s.summaryMarkdown)

        ## Action Items
        \(s.actionItemsMarkdown)
        """
    }

    /// Joins the three composed pieces. Inserts `## Transcript\n` between the
    /// context and the body only when both are present — today's
    /// transcript-only prompt output stays byte-identical (no new headings).
    private static func compose(header: String, context: String, body: String) -> String {
        switch (body.isEmpty, context.isEmpty) {
        case (true, true):
            return header.isEmpty ? "" : header + "\n"
        case (true, false):
            return [header, context].filter { !$0.isEmpty }.joined(separator: "\n\n")
        case (false, true):
            return [header, body].filter { !$0.isEmpty }.joined(separator: "\n\n")
        case (false, false):
            return [header, context, "## Transcript\n" + body]
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        }
    }
}
