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
        case audioPath, language, wantTimestamps, diarize, vad
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.audioPath = try c.decode(String.self, forKey: .audioPath)
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "en"
        self.wantTimestamps = try c.decodeIfPresent(Bool.self, forKey: .wantTimestamps) ?? true
        self.diarize = try c.decodeIfPresent(Bool.self, forKey: .diarize) ?? true
        self.vad = try c.decodeIfPresent(Bool.self, forKey: .vad) ?? true
    }
}

public struct DiarizeRequest: Codable, Equatable, Sendable {
    public var audioPath: String

    public init(audioPath: String) {
        self.audioPath = audioPath
    }
}
