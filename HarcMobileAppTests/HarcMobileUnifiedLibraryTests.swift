import Foundation
import HarcDomain
import XCTest
@testable import HarcMobile

final class HarcMobileUnifiedLibraryTests: XCTestCase {
    func testExactOriginIdentityLetsHostRowReplaceLocalRow() throws {
        let origin = try origin(deviceByte: 1, recordingByte: 1)
        let local = localRecording(origin: origin, startedAt: date(10))
        let host = try hostRecording(
            origin: origin,
            canonicalByte: 2,
            startedAt: date(10)
        )

        let items = HarcMobileUnifiedLibrary.items(
            local: [local],
            host: [host]
        )

        XCTAssertEqual(items, [.host(host)])
    }

    func testDifferentOriginIdentityNeverGuessesAtDedupe() throws {
        let localOrigin = try origin(deviceByte: 1, recordingByte: 1)
        let hostOrigin = try origin(deviceByte: 2, recordingByte: 1)
        let local = localRecording(origin: localOrigin, startedAt: date(10))
        let host = try hostRecording(
            origin: hostOrigin,
            canonicalByte: 2,
            startedAt: date(10)
        )

        let items = HarcMobileUnifiedLibrary.items(
            local: [local],
            host: [host]
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.contains(.local(local)))
        XCTAssertTrue(items.contains(.host(host)))
    }

    func testGroupsAreNewestFirstWithTodayAndYesterdayLabels() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = date(12 * 60 * 60)
        let today = localRecording(
            origin: try origin(deviceByte: 1, recordingByte: 1),
            startedAt: date(11 * 60 * 60)
        )
        let yesterday = localRecording(
            origin: try origin(deviceByte: 1, recordingByte: 2),
            startedAt: date(-(2 * 60 * 60))
        )

        let groups = HarcMobileUnifiedLibrary.groups(
            local: [yesterday, today],
            host: [],
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(groups.map(\.title), ["Today", "Yesterday"])
        XCTAssertEqual(groups[0].recordings, [.local(today)])
        XCTAssertEqual(groups[1].recordings, [.local(yesterday)])
    }

    @MainActor
    func testOneProjectionPerInputDayAndTimeZoneRevision() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = date(3_600)
        let device = try DeviceID(Data(repeating: 0x22, count: 32))
        let projector = HarcMobileLibraryProjector()
        var expected = 0
        for count in [100, 1_000, 5_000] {
            var local: [HarcMobileLocalRecording] = []
            var host: [LibraryRecordingSummary] = []
            for index in 0 ..< count {
                let origin = OriginRecordingID(deviceID: device, recordingUUID: UUID())
                let start = now.addingTimeInterval(-Double(index) * 7_200)
                local.append(localRecording(origin: origin, startedAt: start))
                host.append(try LibraryRecordingSummary(
                    canonicalID: .random(), originID: origin, revision: .initial,
                    startedAt: start, endedAt: start.addingTimeInterval(60), title: "Synthetic"
                ))
            }
            let revision = HarcMobileLibraryProjector.Revision(
                local: UUID(), host: UUID(), calendar: calendar, now: now
            )
            let start = ContinuousClock.now
            let first = try await projector.groups(for: revision, local: local, host: host)
            let elapsed = start.duration(to: .now)
            XCTAssertEqual(first.flatMap(\.recordings).count, count)
            XCTAssertEqual(first.first?.title, "Today")
            let cached = ContinuousClock.now
            for _ in 0 ..< 4 {
                let repeated = try await projector.groups(for: revision, local: local, host: host)
                XCTAssertEqual(repeated.count, first.count)
            }
            print("mobile grouped \(count) + \(count) in \(elapsed), four reuses \(cached.duration(to: .now))")
            expected += 1
            let computes = await projector.projectionCount
            XCTAssertEqual(computes, expected)
            let tomorrow = HarcMobileLibraryProjector.Revision(
                local: revision.local, host: revision.host, calendar: calendar,
                now: now.addingTimeInterval(86_400)
            )
            let advanced = try await projector.groups(for: tomorrow, local: local, host: host)
            XCTAssertEqual(advanced.first?.title, "Yesterday")
            var shifted = calendar
            shifted.timeZone = TimeZone(secondsFromGMT: -18_000)!
            let moved = HarcMobileLibraryProjector.Revision(
                local: revision.local, host: revision.host, calendar: shifted, now: now.addingTimeInterval(86_400)
            )
            let shiftedGroups = try await projector.groups(for: moved, local: local, host: host)
            XCTAssertNotEqual(advanced.first?.day, shiftedGroups.first?.day)
            expected += 2
            let afterShift = await projector.projectionCount
            XCTAssertEqual(afterShift, expected)
        }
    }

    func testAttentionUsesApprovedPriority() {
        XCTAssertEqual(
            HarcMobileLibraryAttention.make(
                securityBlocked: true,
                conflictCount: 2,
                pendingCount: 3,
                libraryIsOffline: true
            ),
            .securityBlocked
        )
        XCTAssertEqual(
            HarcMobileLibraryAttention.make(
                securityBlocked: false,
                conflictCount: 2,
                pendingCount: 3,
                libraryIsOffline: true
            ),
            .conflicts(count: 2)
        )
        XCTAssertEqual(
            HarcMobileLibraryAttention.make(
                securityBlocked: false,
                conflictCount: 0,
                pendingCount: 3,
                libraryIsOffline: true
            ),
            .pending(count: 3)
        )
        XCTAssertEqual(
            HarcMobileLibraryAttention.make(
                securityBlocked: false,
                conflictCount: 0,
                pendingCount: 0,
                libraryIsOffline: true
            ),
            .offlineCache
        )
    }

    func testLocalSearchMatchesGeneratedTitleOnly() throws {
        let recording = localRecording(
            origin: try origin(deviceByte: 1, recordingByte: 1),
            startedAt: date(11 * 60 * 60)
        )
        let title = HarcMobileUnifiedLibrary.localTitle(recording)

        XCTAssertEqual(
            HarcMobileUnifiedLibrary.localTitleMatches(
                [recording],
                query: String(title.suffix(5)),
                excludingHostOrigins: []
            ),
            [recording]
        )
        XCTAssertTrue(
            HarcMobileUnifiedLibrary.localTitleMatches(
                [recording],
                query: "transcript words",
                excludingHostOrigins: []
            ).isEmpty
        )
    }

    private func localRecording(
        origin: OriginRecordingID,
        startedAt: Date
    ) -> HarcMobileLocalRecording {
        HarcMobileLocalRecording(
            id: origin.recordingUUID,
            originID: origin,
            startedAt: startedAt,
            duration: 60,
            masterFileURL: URL(fileURLWithPath: "/tmp/\(origin.recordingUUID).caf"),
            transferState: .localOnly,
            discontinuities: []
        )
    }

    private func hostRecording(
        origin: OriginRecordingID,
        canonicalByte: UInt8,
        startedAt: Date
    ) throws -> LibraryRecordingSummary {
        try LibraryRecordingSummary(
            canonicalID: CanonicalRecordingID(
                UUID(uuidString: String(
                    format: "00000000-0000-4000-8000-%012x",
                    canonicalByte
                ))!
            ),
            originID: origin,
            revision: .initial,
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(60),
            title: "Planning",
            processing: .ready
        )
    }

    private func origin(
        deviceByte: UInt8,
        recordingByte: UInt8
    ) throws -> OriginRecordingID {
        OriginRecordingID(
            deviceID: try DeviceID(Data(repeating: deviceByte, count: 32)),
            recordingUUID: UUID(uuidString: String(
                format: "11111111-2222-4333-8444-%012x",
                recordingByte
            ))!
        )
    }

    private func date(_ offset: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_700_006_400 + offset)
    }
}
