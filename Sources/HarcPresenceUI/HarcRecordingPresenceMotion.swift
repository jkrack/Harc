import Foundation

/// Presentation only: audio activity changes the outline; the independent
/// cadence continues when an active capture is quiet. Neither is capture proof.
struct HarcRecordingPresenceMotion: Equatable, Sendable {
    static let pulsePeriod: TimeInterval = 1.6

    let time: TimeInterval
    let level: Double
    let isCompact: Bool

    init(time: TimeInterval, level: Double, diameter: Double) {
        self.time = time.isFinite ? time : 0
        self.level = level.isFinite ? min(max(level, 0), 1) : 0
        self.isCompact = diameter <= 68
    }

    static func forState(
        _ state: HarcPresenceState,
        time: TimeInterval,
        level: Double,
        diameter: Double,
        motionDisabled: Bool
    ) -> Self? {
        guard state.isRecording, !motionDisabled else { return nil }
        return Self(time: time, level: level, diameter: diameter)
    }

    var pulseProgress: Double {
        let remainder = time.truncatingRemainder(dividingBy: Self.pulsePeriod)
        return (remainder < 0 ? remainder + Self.pulsePeriod : remainder)
            / Self.pulsePeriod
    }

    var pulseScale: Double {
        1 + pulseProgress * (isCompact ? 0.34 : 0.22)
    }

    var pulseOpacity: Double {
        (1 - pulseProgress) * 0.36
    }

    func radius(baseRadius: Double, angle: Double) -> Double {
        let breath = sin(time * (.pi * 2 / Self.pulsePeriod)) * 0.028
        let voiceBoost = level * (isCompact ? 0.14 : 0.11)
        let lobes = (
            sin(angle * 3 + time * 3.4) * 0.038
                + cos(angle * 5 - time * 2.6) * 0.022
        ) * (0.35 + level * 1.15)
        // Keep the moving outline inside the existing frame and hit target.
        return baseRadius * min(max(1 + breath + voiceBoost + lobes, 0.88), 1.24)
    }
}
