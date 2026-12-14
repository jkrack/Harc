import Foundation

public enum ExportError: Error, Sendable {
    case transcriptJSONUnreadable(path: String, underlying: String)
    case docxRenderFailed(underlying: String)
    case writeFailed(url: URL, underlying: String)
    case permissionDenied(url: URL)
    case diskFull
    case noWordTimings
    case recordingSource
}

extension ExportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .transcriptJSONUnreadable(let path, _):
            return "Couldn't read transcript JSON at \(path)."
        case .docxRenderFailed:
            return "Couldn't render DOCX. Try Markdown instead."
        case .writeFailed(let url, _):
            return "Couldn't write to \(url.path)."
        case .permissionDenied(let url):
            return "No permission to write to \(url.path)."
        case .diskFull:
            return "Not enough disk space for the export."
        case .recordingSource:
            return "This file belongs to your recording. Choose a different name or location for the exported copy."
        case .noWordTimings:
            return "This recording has no word timings — re-transcribe it to export subtitles."
        }
    }
}
