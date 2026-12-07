import Foundation
import HarcStore

/// Display-only fallbacks. Opening the Library never renames a recording.
enum LibraryRecordingPresentation {
    static func title(for recording: Recording, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        if let title = recording.title?.harcTrimmedNonEmpty { return title }
        if let suggestion = recording.suggestedTitle?.harcTrimmedNonEmpty { return suggestion }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        let duration = recording.endedAt?.timeIntervalSince(recording.startedAt)
        formatter.timeStyle = duration.map { $0 <= 60 } == true ? .medium : .short
        formatter.dateStyle = .none
        return "Recording at \(formatter.string(from: recording.startedAt))"
    }

    static func deviceName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasSuffix(".local") else { return trimmed }
        let components = trimmed.dropLast(6).split(separator: "-")
        // Opaque Bonjour names are route identifiers, not useful display names.
        guard components.count > 1 else {
            return "Device " + trimmed.dropLast(6).suffix(4).uppercased()
        }
        return components.map { component in
            switch component.lowercased() {
            case "macbook": return "MacBook"
            case "imac": return "iMac"
            case "iphone": return "iPhone"
            case "ipad": return "iPad"
            default: return component.prefix(1).uppercased() + component.dropFirst()
            }
        }.joined(separator: " ")
    }
}
