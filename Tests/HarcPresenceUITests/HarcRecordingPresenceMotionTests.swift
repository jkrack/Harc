import Foundation
import Testing
@testable import HarcPresenceUI

@Suite("Recording presence motion")
struct HarcRecordingPresenceMotionTests {
    @Test("Quiet capture keeps its pulse without pretending there is audio")
    func quietPulse() {
        let start = HarcRecordingPresenceMotion(time: 0, level: 0, diameter: 24)
        let middle = HarcRecordingPresenceMotion(time: 0.8, level: 0, diameter: 24)
        let next = HarcRecordingPresenceMotion(time: 1.6, level: 0, diameter: 24)
        #expect(middle.level == 0)
        #expect(middle.pulseScale > start.pulseScale)
        #expect(middle.pulseOpacity < start.pulseOpacity)
        #expect(next.pulseScale == start.pulseScale)
        #expect(next.pulseOpacity == start.pulseOpacity)
    }

    @Test("Speech visibly expands every size while the outline stays in its frame")
    func speechResponseAndBounds() {
        for diameter in [24.0, 44, 68, 194] {
            let base = diameter * 0.4
            for step in 0 ..< 96 {
                let time = Double(step) / 24
                let quiet = HarcRecordingPresenceMotion(time: time, level: 0, diameter: diameter)
                let speaking = HarcRecordingPresenceMotion(time: time, level: 1, diameter: diameter)
                for point in 0 ..< 36 {
                    let angle = Double(point) / 36 * .pi * 2
                    let quietRadius = quiet.radius(baseRadius: base, angle: angle)
                    let speechRadius = speaking.radius(baseRadius: base, angle: angle)
                    #expect(speechRadius - quietRadius > base * 0.035)
                    #expect(speechRadius <= diameter / 2)
                    #expect(quietRadius > 0)
                }
            }
        }
    }

    @Test("Only active recording states animate; snapshots and Reduce Motion stay static")
    func motionEligibility() {
        for state in HarcPresenceState.allCases {
            let motion = HarcRecordingPresenceMotion.forState(
                state, time: 0.8, level: 1, diameter: 44, motionDisabled: false
            )
            #expect((motion != nil) == (state == .recording || state == .recordingAttention))
            #expect(HarcRecordingPresenceMotion.forState(
                state, time: 0.8, level: 1, diameter: 44, motionDisabled: true
            ) == nil)
        }
    }

    @Test("Invalid meter input cannot poison the outline or its next audio frame")
    func invalidLevels() {
        for level in [Double.nan, .infinity, -.infinity, -1, 2] {
            let motion = HarcRecordingPresenceMotion(time: .nan, level: level, diameter: 44)
            #expect(motion.radius(baseRadius: 17.6, angle: 0).isFinite)
            #expect((0 ... 1).contains(motion.level))
            var envelope = HarcFluidAudioSmoother()
            envelope.step(rawLevel: level, deltaTime: .nan)
            envelope.step(rawLevel: 0.8, deltaTime: 1 / 60)
            #expect(envelope.level.isFinite)
            #expect(envelope.level > 0)
        }
    }

    @Test("Audio response is independent of the Mac and iPhone frame cadence")
    func cadenceIndependentEnvelope() {
        func envelope(at framesPerSecond: Double) -> Double {
            var audio = HarcFluidAudioSmoother()
            for _ in 0 ..< Int(framesPerSecond) {
                audio.step(rawLevel: 0.7, deltaTime: 1 / framesPerSecond)
            }
            for _ in 0 ..< Int(framesPerSecond / 2) {
                audio.step(rawLevel: 0, deltaTime: 1 / framesPerSecond)
            }
            return audio.level
        }
        #expect(abs(envelope(at: 24) - envelope(at: 60)) < 0.000_001)
    }
}
