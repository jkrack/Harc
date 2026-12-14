import Foundation

public enum IPCRequest: Codable, Equatable, Sendable {
    case transcribe(TranscribeRequest)
    case diarize(DiarizeRequest)
    case status
    case keepAlive
    case releaseSpeechModels
    case shutdown

    private enum CodingKeys: String, CodingKey { case type, payload }
    private enum Kind: String, Codable {
        case transcribe, diarize, status, keepAlive, releaseSpeechModels, shutdown
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .transcribe:
            self = .transcribe(try c.decode(TranscribeRequest.self, forKey: .payload))
        case .diarize:
            self = .diarize(try c.decode(DiarizeRequest.self, forKey: .payload))
        case .status:
            self = .status
        case .keepAlive:
            self = .keepAlive
        case .releaseSpeechModels:
            self = .releaseSpeechModels
        case .shutdown:
            self = .shutdown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .transcribe(let r):
            try c.encode(Kind.transcribe, forKey: .type)
            try c.encode(r, forKey: .payload)
        case .diarize(let r):
            try c.encode(Kind.diarize, forKey: .type)
            try c.encode(r, forKey: .payload)
        case .status:
            try c.encode(Kind.status, forKey: .type)
        case .keepAlive:
            try c.encode(Kind.keepAlive, forKey: .type)
        case .releaseSpeechModels:
            try c.encode(Kind.releaseSpeechModels, forKey: .type)
        case .shutdown:
            try c.encode(Kind.shutdown, forKey: .type)
        }
    }
}

public struct TranscribeRequest: Codable, Equatable, Sendable {
    public var audioPath: String
    public var language: String
    public var wantTimestamps: Bool
    public var diarize: Bool
    public var vad: Bool
    /// Optional so ordinary requests keep their original encoding.
    public var preview: Bool?
    public var cancelOnDisconnect: Bool?

    public init(
        audioPath: String,
        language: String = "en",
        wantTimestamps: Bool = true,
        diarize: Bool = true,
        vad: Bool = true
    ) {
        self.audioPath = audioPath
        self.language = language
        self.wantTimestamps = wantTimestamps
        self.diarize = diarize
        self.vad = vad
    }

    private enum CodingKeys: String, CodingKey {
        case audioPath, language, wantTimestamps, diarize, vad, preview, cancelOnDisconnect
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.audioPath = try c.decode(String.self, forKey: .audioPath)
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.wantTimestamps = try c.decodeIfPresent(Bool.self, forKey: .wantTimestamps) ?? true
        self.diarize = try c.decodeIfPresent(Bool.self, forKey: .diarize) ?? true
        cancelOnDisconnect = try c.decodeIfPresent(Bool.self, forKey: .cancelOnDisconnect)
        preview = try c.decodeIfPresent(Bool.self, forKey: .preview)
        self.vad = try c.decodeIfPresent(Bool.self, forKey: .vad) ?? true
    }
}

public struct DiarizeRequest: Codable, Equatable, Sendable {
    public var cancelOnDisconnect: Bool?
    public var audioPath: String

    public init(audioPath: String) {
        self.audioPath = audioPath
    }
}

extension IPCRequest {
    /// Legacy clients half-close after sending. Only opted-in clients
    /// reserve EOF as a cancellation signal until they receive a response.
    package var monitorsDisconnect: Bool {
        switch self {
        case .transcribe(let r): r.preview == true || r.cancelOnDisconnect == true
        case .diarize(let r): r.cancelOnDisconnect == true
        default: false
        }
    }

    package var isPreview: Bool {
        if case .transcribe(let request) = self { return request.preview == true }
        return false
    }
}
