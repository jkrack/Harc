import AppKit
import XCTest

final class HarcAppUITests: XCTestCase {
    private var app: XCUIApplication!
    private var rootURL: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        // FileManager.temporaryDirectory belongs to this runner's private
        // container. The separately bundled app cannot safely use that root:
        // macOS may block mkdir awaiting cross-container privacy approval.
        // Give each case a unique shared scratch path and let the target create
        // it. Use its canonical /private/tmp spelling: Foundation directory
        // enumeration resolves /tmp, so mixing aliases makes legacy ingestion
        // treat the same fixture WAV as a second recording after relaunch.
        // Never point synthetic fixtures at the user's normal Library.
        let ssdParent = "/Volumes/MacMiniSDD/HarcBuilds/UITestFixtures"
        let parentPath = ProcessInfo.processInfo.environment["HARC_UI_TEST_FIXTURE_PARENT"] ?? "/private/tmp"
        guard ["/private/tmp", ssdParent].contains(parentPath) else {
            throw NSError(domain: "HarcUITestIsolation", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Unsupported UI-test fixture parent."])
        }
        if parentPath == ssdParent {
            let volume = URL(fileURLWithPath: "/Volumes/MacMiniSDD")
            guard try volume.resourceValues(forKeys: [.volumeURLKey]).volume?.path == volume.path else {
                throw NSError(domain: "HarcUITestIsolation", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "The UI-test SSD must be mounted."])
            }
        }
        let parent = URL(fileURLWithPath: parentPath, isDirectory: true)
        guard parent.path == parentPath else {
            throw NSError(domain: "HarcUITestIsolation", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "UI-test fixture paths must be canonical."])
        }
        rootURL = parent.appendingPathComponent("harc-app-ui-\(UUID().uuidString)", isDirectory: true)
        // Foundation standardizes/resolves the existing /private/tmp to /tmp. Keep
        // the approved spelling here; the target's launch guard uses realpath
        // to reject filesystem redirection before it creates any fixtures.
        // Xcode's UI runner is sandboxed read-only outside its container.
        // The guarded target creates its own UUID-scoped fixtures; do not
        // make the runner write the shared temporary or SSD directory.

        app = XCUIApplication()
        app.launchEnvironment["HARC_UI_TESTING"] = "1"
        app.launchEnvironment["HARC_UI_TEST_ROOT"] = rootURL.path
        app.launchEnvironment["TMPDIR"] = parent.path
        app.launchEnvironment["HARC_UI_TEST_SEED_LIBRARY"] = "1"
        app.launchEnvironment["HARC_UI_TEST_OPEN_LIBRARY"] = "1"
    }

    override func tearDownWithError() throws {
        app?.terminate()
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
        app = nil
        rootURL = nil
    }

    func testFirstCaptureGuideDismissalAndDictationPractice() {
        app.launchEnvironment["HARC_UI_TEST_LIBRARY_STATE"] = "empty"
        app.launchEnvironment["HARC_UI_TEST_FAKE_RECORDING"] = "1"
        app.launch()
        app.activate()
        let entry = app.buttons["harc.library.firstCapture"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60))
        XCTAssertTrue(entry.isHittable)
        entry.click()
        let done = app.buttons["harc.firstCapture.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Mac-first-capture-guide"
        shot.lifetime = .keepAlways
        add(shot)
        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Recording"].exists, "Dismissing guidance must not start capture")
        entry.click()
        let practice = app.buttons["harc.firstCapture.dictation"]
        XCTAssertTrue(practice.waitForExistence(timeout: 10))
        for _ in 0..<4 where !practice.isHittable {
            app.scrollViews["harc.firstCapture.content"].scroll(byDeltaX: 0, deltaY: -240)
        }
        XCTAssertTrue(practice.isHittable)
        practice.click()
        let instructions = app.staticTexts["harc.dictationPractice.instructions"]
        XCTAssertTrue(instructions.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Speak"].isEnabled)
        XCTAssertFalse(app.buttons["Stop and Add"].exists, "Opening practice must not request the microphone")
        XCTAssertFalse(app.staticTexts["Recording"].exists)
        let practiceShot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        practiceShot.name = "Mac-dictation-practice"
        practiceShot.lifetime = .keepAlways
        add(practiceShot)
        app.buttons["Done"].click()
        XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        app.buttons["libraryQuickThoughts"].click()
        XCTAssertTrue(app.buttons["Speak"].waitForExistence(timeout: 10))
        XCTAssertFalse(instructions.exists,
                       "The ordinary toolbar action must leave practice mode")
        app.buttons["Done"].click()
        XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 10))
    }

    func testProjectConnectionsExplicitSingleSourceConsent() throws {
        app.launchEnvironment["HARC_UI_TEST_PROJECT_REVIEW"] = "host"
        app.launch()
        // Connections can be available before asynchronous Library selection
        // restoration finishes. This case checks explicit source consent, not
        // default selection: select the isolated fixture and wait for its detail.
        let recording = seededRecordingRow()
        XCTAssertTrue(recording.waitForExistence(timeout: 60))
        recording.click()
        let title = app.textFields["harc.recording.title"]
        let sourceLoaded = NSPredicate(format: "value == %@", "UI Test Customer Renewal")
        XCTAssertEqual(XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: sourceLoaded, object: title)],
            timeout: 10
        ), .completed)
        let entry = app.buttons["libraryProjectConnections"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60))
        entry.click()
        let disclosure = app.disclosureTriangles["projectMention.disclosure"]
        XCTAssertTrue(disclosure.waitForExistence(timeout: 10))
        XCTAssertTrue(disclosure.isHittable)
        XCTAssertTrue(NSPredicate(format: "value == 0").evaluate(with: disclosure))
        disclosure.click()
        let expanded = NSPredicate(format: "value == 1")
        XCTAssertEqual(XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: expanded, object: disclosure)],
            timeout: 10
        ), .completed)
        let source = app.staticTexts["projectMention.source"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        XCTAssertEqual(source.value as? String, "Source: UI Test Customer Renewal")
        XCTAssertTrue(source.isHittable, "Expanded consent must visibly identify its selected source")
        let find = app.buttons["projectMention.find"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        XCTAssertFalse(find.isEnabled)
        let name = app.textFields["projectMention.newProject"]
        name.click(); name.typeText("customer renewal")
        app.buttons["projectMention.create"].click()
        XCTAssertTrue(app.staticTexts["Project created. Choose whether to check the selected transcript."].waitForExistence(timeout: 10))
        XCTAssertFalse(find.isEnabled)
        app.checkBoxes["projectMention.consent"].click()
        XCTAssertTrue(find.isEnabled)
        find.click()
        let receipt = app.staticTexts["projectMention.feedback"]
        let produced = NSPredicate(format: "value CONTAINS %@", "New suggestion for ")
        XCTAssertEqual(XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: produced, object: receipt)], timeout: 15
        ), .completed)
        XCTAssertFalse(find.isEnabled)
    }

    func testProjectConnectionsHostFlowDark() throws {
        try verifyProjectConnections(appearance: "dark")
    }

    func testProjectConnectionsHostFlowLight() throws {
        try verifyProjectConnections(appearance: "light")
    }

    private func verifyProjectConnections(appearance: String) throws {
        app.launchEnvironment["HARC_UI_TEST_PROJECT_REVIEW"] = "host"
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = appearance
        app.launch()
        let entry = app.buttons["libraryProjectConnections"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60), app.debugDescription)
        let search = app.searchFields["harc.library.search"]
        search.click()
        search.typeText("unrelated-no-match")
        XCTAssertTrue(app.staticTexts["No results"].waitForExistence(timeout: 15))
        entry.click()
        let yes = app.buttons["Accept link from UI Test Customer Renewal to Customer renewal"]
        XCTAssertTrue(yes.waitForExistence(timeout: 15), app.debugDescription)
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = "project-connections-\(appearance)"
        shot.lifetime = .keepAlways
        add(shot)
        yes.click()
        XCTAssertTrue(app.staticTexts["Review complete. You can check for more suggestions."].waitForExistence(timeout: 10))
        let undo = app.buttons["Undo answer for UI Test Customer Renewal, Customer renewal"]
        XCTAssertTrue(undo.waitForExistence(timeout: 10))
        undo.click()
        let open = app.buttons["Open recording: UI Test Customer Renewal"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
        open.click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any)["harc.player.waveform.ready"].waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertEqual(search.value as? String, "")
        entry.click()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(open.waitForNonExistence(timeout: 10))
        entry.click()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        app.buttons["Done"].click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 10))
    }

    func testAcceptedMapExplicitOpenBackRefreshAndDismiss() throws {
        app.launchEnvironment["HARC_UI_TEST_PROJECT_REVIEW"] = "host"
        app.launch()
        let recording = seededRecordingRow()
        XCTAssertTrue(recording.waitForExistence(timeout: 60))
        recording.click()
        let entry = app.buttons["libraryProjectConnections"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60))
        entry.click()
        let open = app.buttons["projectMap.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: open)], timeout: 10), .completed)
        XCTAssertFalse(app.staticTexts["Accepted connections"].exists)
        open.click()
        let heading = app.staticTexts["Accepted connections"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        // macOS exposes this SwiftUI Text's literal content as AXValue, not label.
        let mapTitle = app.staticTexts["projectMap.recordingTitle"]
        XCTAssertTrue(mapTitle.waitForExistence(timeout: 10))
        XCTAssertEqual(mapTitle.value as? String, "UI Test Customer Renewal")
        app.buttons["projectMap.refresh"].click()
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        app.buttons["projectMap.back"].click()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertFalse(heading.exists)
        open.click()
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(heading.waitForNonExistence(timeout: 10))
        entry.click()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        XCTAssertFalse(heading.exists)
    }

    func testProjectConnectionsAbsentWithoutHostAuthority() throws {
        app.launch()
        XCTAssertTrue(app.searchFields["harc.library.search"].waitForExistence(timeout: 60))
        XCTAssertFalse(app.buttons["libraryProjectConnections"].exists)
    }

    /// Separate cases bound screenshot memory and scratch audio per appearance.
    @MainActor
    func testTideFidelityStateMatrixDark() throws {
        try captureTideMatrix(appearance: "dark")
    }

    @MainActor
    func testTideFidelityStateMatrixLight() throws {
        try captureTideMatrix(appearance: "light")
    }

    @MainActor
    private func captureTideMatrix(appearance: String) throws {
        let states = ["complete", "untitled", "zero", "short", "integrity", "origins", "live", "short-day", "empty"]
        for state in states {
            try autoreleasepool {
                try captureTideState(state, appearance: appearance)
            }
        }
    }

    @MainActor
    private func captureTideState(_ state: String, appearance: String) throws {
        app.terminate()
        let fixtureRoot = rootURL.appendingPathComponent("\(state)-\(appearance)")
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: fixtureRoot)
        }
        app.launchEnvironment["HARC_UI_TEST_ROOT"] = fixtureRoot.path
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = appearance
        app.launchEnvironment["HARC_UI_TEST_LIBRARY_STATE"] = state
        app.launchEnvironment["HARC_UI_TEST_FAKE_RECORDING"] = "1"
        app.launch()
        XCTAssertTrue(app.searchFields["harc.library.search"].waitForExistence(timeout: 60), app.debugDescription)
        app.activate() // Window screenshots otherwise include an occluding app in an empty fixture.
        if state == "live" {
            app.buttons["harc.library.capture.recordButton"].click()
            XCTAssertTrue(app.descendants(matching: .any)["harc.library.liveRow"].waitForExistence(timeout: 10))
        } else if state != "empty" {
            let row = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "harc.library.recording.")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 60), app.debugDescription)
            row.click()
            if ["complete", "integrity", "origins"].contains(state) {
                waitForLongRecordingLayout()
                XCTAssertTrue(app.textViews["harc.notes.editor"].waitForExistence(timeout: 5))
                XCTAssertTrue(staticText(containing: "pricing risk").waitForExistence(timeout: 20), app.debugDescription)
                XCTAssertTrue(staticText(containing: "send the renewal plan").waitForExistence(timeout: 20), app.debugDescription)
                selectRecordingSection("Transcript")
                XCTAssertTrue(app.descendants(matching: .any)["harc.player.waveform.ready"].waitForExistence(timeout: 60), app.debugDescription)
            }
        }
        if state == "untitled" {
            XCTAssertTrue(app.descendants(matching: .any)["harc.player.waveform.ready"].waitForExistence(timeout: 60), app.debugDescription)
        } else if state == "short" {
            XCTAssertTrue(staticText(containing: "Less than a second of audio").waitForExistence(timeout: 10), app.debugDescription)
        } else if state == "short-day" {
            XCTAssertTrue(staticText(containing: "1 second of audio").waitForExistence(timeout: 10), app.debugDescription)
        } else if state == "empty" {
            let message = app.staticTexts["Ready for your first recording"]
            XCTAssertTrue(message.waitForExistence(timeout: 10), app.debugDescription)
            message.click() // Raise the agent app without focusing the search field.
        }
        if ["untitled", "zero", "short", "short-day"].contains(state) {
            XCTAssertTrue(staticText(containing: "No transcript available").waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertFalse(app.buttons["Generate"].exists, app.debugDescription)
            selectRecordingSection("Transcript")
            XCTAssertTrue(staticText(containing: "No transcript available").waitForExistence(timeout: 10), app.debugDescription)
        }
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = "fidelity-mac-\(state)-\(appearance)"
        shot.lifetime = .keepAlways
        add(shot)
        if state == "short-day" {
            let list = app.scrollViews.firstMatch
            list.swipeUp()
            let scrolled = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            scrolled.name = "fidelity-mac-short-day-scrolled-\(appearance)"
            scrolled.lifetime = .keepAlways
            add(scrolled)
        }
        if state == "origins" {
            // A row identifier is inherited by every child text element.
            let phone = app.outlines.staticTexts.matching(NSPredicate(
                format: "label == %@ OR value == %@", "James’s iPhone", "James’s iPhone"
            )).firstMatch
            XCTAssertTrue(phone.waitForExistence(timeout: 10), app.debugDescription)
            phone.click()
            XCTAssertTrue(staticText(containing: "Recorded on James’s iPhone").waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.descendants(matching: .any)["harc.player.waveform.ready"].waitForExistence(timeout: 60), app.debugDescription)
            let origin = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            origin.name = "fidelity-mac-origin-second-\(appearance)"
            origin.lifetime = .keepAlways
            add(origin)
        }
    }

    @MainActor
    func testPlaybackControlsSeekAndPause() throws {
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = "dark"
        try verifyPlaybackControlsSeekAndPause()
    }

    @MainActor
    func testPlaybackControlsSeekAndPauseLight() throws {
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = "light"
        try verifyPlaybackControlsSeekAndPause()
    }

    @MainActor
    private func verifyPlaybackControlsSeekAndPause() throws {
        app.launchEnvironment["HARC_UI_TEST_LIBRARY_STATE"] = "complete"
        app.launch()
        let row = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "harc.library.recording.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        row.click()
        let waveform = app.descendants(matching: .any)["harc.player.waveform.ready"]
        XCTAssertTrue(waveform.waitForExistence(timeout: 60))
        let compactHeight = waveform.frame.height
        XCTAssertLessThan(compactHeight, 100, "Playback should leave room for reading by default")
        let expand = app.buttons["harc.player.expand"]
        expand.click()
        XCTAssertTrue(app.buttons["Collapse waveform"].waitForExistence(timeout: 5))
        XCTAssertGreaterThan(waveform.frame.height, compactHeight)
        expand.click()
        XCTAssertTrue(app.buttons["Expand waveform"].waitForExistence(timeout: 5))
        // The macOS waveform AX node is an adjustable Other without a textual
        // value. Read the visible, named elapsed control for every seek surface.
        let elapsed = app.staticTexts["harc.player.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 5))
        let playPause = app.buttons["harc.player.playPause"]
        XCTAssertEqual(playPause.label, "Play recording")
        waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != nil AND NOT value BEGINSWITH %@", "0:00 / "),
            object: elapsed)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
        assertPlaybackPosition(elapsed, fraction: 0.5)
        XCTAssertEqual(playPause.label, "Play recording", "Seeking paused audio must not start it")
        playPause.click()
        XCTAssertTrue(app.buttons["Pause recording"].waitForExistence(timeout: 5))
        waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).click()
        assertPlaybackPosition(elapsed, fraction: 0.3)
        XCTAssertEqual(playPause.label, "Pause recording", "Seeking playing audio must keep playing")
        playPause.click()
        XCTAssertTrue(app.buttons["Play recording"].waitForExistence(timeout: 5))
        let start = waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let end = waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end)
        assertPlaybackPosition(elapsed, fraction: 0.7)
        XCTAssertEqual(playPause.label, "Play recording")
        let strip = app.descendants(matching: .any)["harc.player.speakerStrip"]
        XCTAssertTrue(strip.exists)
        strip.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).click()
        assertPlaybackPosition(elapsed, fraction: 0.25)
        XCTAssertEqual(playPause.label, "Play recording")
        app.buttons["Speakers"].click()
        let speakers = app.descendants(matching: .any)["harc.player.speakers"]
        XCTAssertTrue(speakers.waitForExistence(timeout: 5))
        speakers.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).click()
        assertPlaybackPosition(elapsed, fraction: 0.6)
        XCTAssertEqual(playPause.label, "Play recording")
        XCTAssertEqual(speakers.label, "Speaker turns playback position")
        XCTAssertEqual(strip.label, "Speaker timeline playback position")
        // Decorative marker must leave the full-width seek target available,
        // including endpoints, and switching modes must retain paused position.
        speakers.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).click()
        assertPlaybackPosition(elapsed, fraction: 0)
        speakers.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5)).click()
        assertPlaybackPosition(elapsed, fraction: 0.99)
        speakers.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).click()
        assertPlaybackPosition(elapsed, fraction: 0.4)
        let markerEvidence = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        markerEvidence.name = "Speaker playhead and strip aligned at 40 percent (visual review required)"
        markerEvidence.lifetime = .keepAlways
        add(markerEvidence)
        app.buttons["Energy"].click()
        assertPlaybackPosition(elapsed, fraction: 0.4)
        app.buttons["Speakers"].click()
        assertPlaybackPosition(elapsed, fraction: 0.4)
        XCTAssertEqual(playPause.label, "Play recording")
        app.buttons["Energy"].click()
        selectRecordingSection("Transcript")
        let editor = app.textViews["harc.transcript.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        // First line's speaker label is deliberately not a timed word.
        editor.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 24, dy: 20)).click()
        assertPlaybackPosition(elapsed, fraction: 0)
        XCTAssertEqual(playPause.label, "Play recording")
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "Playback controls after transcript seek"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testInspectorKeepsTranscriptReadable() throws {
        app.launchEnvironment["HARC_UI_TEST_LIBRARY_STATE"] = "complete"
        app.launch()
        let row = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "harc.library.recording.")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        row.click()
        XCTAssertTrue(app.descendants(matching: .any)["harc.player.waveform.ready"].waitForExistence(timeout: 60))
        selectRecordingSection("Transcript")
        app.buttons["harc.library.recordingDetails"].click()
        let editor = app.textViews["harc.transcript.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let readable = NSPredicate { _, _ in editor.frame.height >= 180 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: readable, object: editor)], timeout: 10), .completed)
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "Compact player and transcript with Inspector"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func assertPlaybackPosition(_ element: XCUIElement, fraction: Double,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let expected = NSPredicate { object, _ in
            guard let element = object as? XCUIElement,
                  let value = element.value as? String else { return false }
            let times = value.components(separatedBy: " / ").map { time in
                time.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            }
            return times.count == 2 && times[1] > 0 && abs(times[0] / times[1] - fraction) < 0.03
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: expected, object: element)],
                                     timeout: 5), .completed,
                       "Expected playback fraction \(fraction); elapsed value: \(String(describing: element.value))",
                       file: file, line: line)
    }

    func testCaptureIntegrityWarningSurvivesRelaunch() throws {
        app.launchEnvironment["HARC_UI_TEST_CAPTURE_ISSUE"] = "1"
        launchFixtureLibrary()
        XCTAssertTrue(staticText(containing: "UI Test Customer Renewal").exists)
        let warning = app.descendants(matching: .any)
            .matching(identifier: "harc.recording.captureIntegrityWarning").firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 8), app.debugDescription)
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "HARC_UI_TEST_CAPTURE_ISSUE")
        launchFixtureLibrary()
        XCTAssertTrue(staticText(containing: "UI Test Customer Renewal").exists)
        XCTAssertTrue(warning.waitForExistence(timeout: 8), app.debugDescription)
        let evidence = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        evidence.name = "Capture warning after relaunch"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    @MainActor
    func testRapidSwitchFromLargeTranscriptKeepsLatestSelection() throws {
        app.launchEnvironment["HARC_UI_TEST_LIBRARY_STATE"] = "selection-latency"
        app.launch()
        let large = app.outlines.staticTexts.matching(NSPredicate(
            format: "label == %@ OR value == %@", "Large selection fixture", "Large selection fixture")).firstMatch
        let quick = app.outlines.staticTexts.matching(NSPredicate(
            format: "label == %@ OR value == %@", "Quick selection fixture", "Quick selection fixture")).firstMatch
        XCTAssertTrue(large.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(quick.waitForExistence(timeout: 10), app.debugDescription)
        for _ in 0..<3 {
            large.click()
            quick.click()
            selectRecordingSection("Transcript")
            let editor = app.textViews["harc.transcript.editor"]
            let expected = NSPredicate { _, _ in
                guard let text = editor.value as? String else { return false }
                return text.contains("word0 word1 word2 word3") && text.count < 100
            }
            XCTAssertEqual(XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: expected, object: editor)],
                timeout: 10), .completed, app.debugDescription)
        }
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "Quick recording after repeated long-transcript selections"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testLaunchOpensFixtureLibraryAndShowsRecordingDetail() throws {
        launchFixtureLibrary()

        let recording = seededRecordingRow()
        XCTAssertTrue(recording.waitForExistence(timeout: 8), app.debugDescription)
        recording.click()

        XCTAssertTrue(staticText(containing: "UI Test Customer Renewal").waitForExistence(timeout: 2))
        XCTAssertTrue(staticText(containing: "pricing risk").waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(staticText(containing: "send the renewal plan").waitForExistence(timeout: 4), app.debugDescription)
    }

    @MainActor
    func testTideLibraryCompositionInBothAppearances() throws {
        for appearance in ["dark", "light"] {
            app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = appearance
            launchFixtureLibrary()
            let recording = seededRecordingRow()
            XCTAssertTrue(recording.waitForExistence(timeout: 8), app.debugDescription)
            recording.click()
            XCTAssertTrue(app.searchFields["harc.library.search"].waitForExistence(timeout: 4))
            XCTAssertTrue(app.staticTexts["harc.library.recordingsHeading"].waitForExistence(timeout: 4))
            XCTAssertTrue(app.textViews["harc.notes.editor"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.disclosureTriangles["harc.recording.insights"].exists)
            XCTAssertTrue(staticText(containing: "pricing risk remains open").waitForExistence(timeout: 4), app.debugDescription)
            XCTAssertTrue(staticText(containing: "send the renewal plan").waitForExistence(timeout: 4), app.debugDescription)
            selectRecordingSection("Transcript")
            XCTAssertTrue(app.staticTexts["harc.transcript.editHint"].waitForExistence(timeout: 4))
            let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            screenshot.name = "Tide Library – \(appearance)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            app.terminate()
        }
    }

    @MainActor
    func testLibrarySearchFindsRecordingByTitleAndTranscript() throws {
        launchFixtureLibrary()
        let searchField = app.searchFields.firstMatch
        searchField.click()
        app.typeText("Customer Renewal")
        XCTAssertTrue(searchResultText(containing: "UI Test Customer Renewal").waitForExistence(timeout: 6), app.debugDescription)
        app.typeKey("a", modifierFlags: .command)
        app.typeText("pricing risk")
        XCTAssertEqual(searchField.value as? String, "pricing risk", app.debugDescription)
        let hit = searchResultText(containing: "pricing risk")
        XCTAssertTrue(hit.waitForExistence(timeout: 6), app.debugDescription)
        hit.click()
        XCTAssertTrue(app.textViews["harc.transcript.editor"].waitForExistence(timeout: 6), app.debugDescription)
        searchField.buttons["cancel"].click()
        searchField.click()
        app.typeText("no-such-recording-82941")
        XCTAssertTrue(searchResultText(containing: "No Results").waitForExistence(timeout: 6), app.debugDescription)
        searchField.buttons["cancel"].click()
        searchField.click()
        XCTAssertTrue(seededRecordingRow().waitForExistence(timeout: 6), app.debugDescription)
    }

    func testSettingsCanOpenFromLibrary() throws {
        launchFixtureLibrary()

        // The sidebar no longer carries an "Open Settings" link — that was
        // onboarding copy shipped as permanent chrome. The canonical route
        // is the standard shortcut, which exercises the SwiftUI Settings
        // scene (the path that once crashed on the Transcription pane).
        app.typeKey(",", modifierFlags: .command)

        XCTAssertTrue(app.windows["Harc Settings"].waitForExistence(timeout: 6) || app.windows["Settings"].waitForExistence(timeout: 6) || app.windows["General"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["General"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Appearance"].waitForExistence(timeout: 4))
    }

    func testPolishedSettingsLight() throws { try verifyPolishedSettings(appearance: "light") }
    func testPolishedSettingsDark() throws { try verifyPolishedSettings(appearance: "dark") }

    private func verifyPolishedSettings(appearance: String) throws {
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = appearance
        launchFixtureLibrary()
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.containing(.staticText, identifier: "harc.settings.heading").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10), app.debugDescription)
        for pane in ["General", "Devices & Sync", "Recording", "Transcription", "Dictation", "Writing Tools", "AI Models", "Agents", "About"] {
            let row = window.outlines.staticTexts[pane]
            XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
            row.click()
            let heading = window.staticTexts["harc.settings.heading"]
            let selected = NSPredicate { _, _ in heading.label == pane || heading.value as? String == pane }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: selected, object: heading)], timeout: 5), .completed)
            if ["General", "Devices & Sync", "Dictation"].contains(pane) {
                app.activate()
                let shot = XCTAttachment(screenshot: window.screenshot())
                shot.name = "polished-settings-\(pane)-\(appearance)"
                shot.lifetime = .keepAlways
                add(shot)
                if pane == "Dictation" {
                    window.scrollViews.containing(.button, identifier: "Manage Modes and Vocabulary").firstMatch.swipeUp()
                    let lower = XCTAttachment(screenshot: window.screenshot())
                    lower.name = "polished-settings-Dictation-lower-\(appearance)"
                    lower.lifetime = .keepAlways
                    add(lower)
                }
            }
        }
        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("vocabulary")
        let vocabulary = window.outlines.staticTexts["Vocabulary"]
        XCTAssertTrue(vocabulary.waitForExistence(timeout: 5))
        vocabulary.click()
        XCTAssertTrue(window.buttons["Add"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(window.staticTexts["Vocabulary"].exists)
    }

    func testPolishedQuickThoughtsLight() throws { try verifyPolishedQuickThoughts(appearance: "light") }
    func testPolishedQuickThoughtsDark() throws { try verifyPolishedQuickThoughts(appearance: "dark") }

    private func verifyPolishedQuickThoughts(appearance: String) throws {
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = appearance
        launchFixtureLibrary()
        app.buttons["libraryQuickThoughts"].click()
        let body = app.textViews["harc.thought.body"]
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        let title = app.textFields["harc.thought.title"]
        title.click()
        title.typeText("Planning note")
        body.click()
        body.typeText("Review the renewal plan before Friday.")
        XCTAssertEqual(body.value as? String, "Review the renewal plan before Friday.")
        XCTAssertTrue(app.buttons["harc.thought.speak"].exists)
        app.buttons["harc.thought.new"].click()
        title.click()
        title.typeText("New idea")
        body.click()
        body.typeText("Use a shorter agenda for the next planning meeting.")
        app.activate()
        let shot = XCTAttachment(screenshot: app.sheets.firstMatch.screenshot())
        shot.name = "polished-quick-thoughts-\(appearance)"
        shot.lifetime = .keepAlways
        add(shot)
        let previous = app.outlines.staticTexts["Planning note"]
        XCTAssertTrue(previous.waitForExistence(timeout: 5))
        previous.click()
        XCTAssertEqual(body.value as? String, "Review the renewal plan before Friday.")
        app.buttons["harc.thought.done"].click()
        XCTAssertTrue(body.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["libraryQuickThoughts"].waitForExistence(timeout: 30))
        app.buttons["libraryQuickThoughts"].click()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertEqual(title.value as? String, "New idea")
        XCTAssertEqual(body.value as? String, "Use a shorter agenda for the next planning meeting.")
        previous.click()
        XCTAssertEqual(body.value as? String, "Review the renewal plan before Friday.")
        app.buttons["harc.thought.done"].click()
    }

    func testSettingsCanOpenAfterLibraryIsClosedAndReopened() throws {
        launchFixtureLibrary()

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 4), app.debugDescription)

        // Reopen through the resident status item's actual Library command.
        // XCUIApplication.activate() only foregrounds the process; it does
        // not guarantee delivery of an application-reopen event.
        let statusItem = app.menuBars.element(boundBy: 1).children(matching: .any).firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 4), app.debugDescription)
        statusItem.click()
        let libraryButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Library")).firstMatch
        XCTAssertTrue(libraryButton.waitForExistence(timeout: 4), app.debugDescription)
        libraryButton.click()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 8), app.debugDescription)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(
            app.windows["Harc Settings"].waitForExistence(timeout: 6)
                || app.windows["Settings"].waitForExistence(timeout: 6)
                || app.windows["General"].waitForExistence(timeout: 6),
            app.debugDescription
        )
        XCTAssertTrue(app.staticTexts["Appearance"].waitForExistence(timeout: 4))
    }

    func testDockReopenKeepsRegularAppAndReturnsToLibrary() throws {
        launchFixtureLibrary()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let running = try XCTUnwrap(NSWorkspace.shared.frontmostApplication)
        XCTAssertTrue(running.bundleIdentifier?.hasPrefix("com.harc.Harc") == true)
        let bundleURL = try XCTUnwrap(running.bundleURL)
        for _ in 0..<3 {
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 4))
            XCTAssertFalse(running.isTerminated)
            XCTAssertEqual(running.activationPolicy, .regular)
            // Launch Services sends the reopen event used by the Dock. Merely
            // activating XCUIApplication would not exercise the delegate.
            let reopened = expectation(description: "Launch Services reopen")
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: .init()) { _, error in
                XCTAssertNil(error)
                reopened.fulfill()
            }
            wait(for: [reopened], timeout: 10)
            XCTAssertTrue(app.searchFields["harc.library.search"].waitForExistence(timeout: 8))
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        }
        // Settings remaining visible must not suppress the Library reopen.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 4))
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Appearance"].waitForExistence(timeout: 6))
        let reopened = expectation(description: "Reopen with Settings visible")
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: .init()) { _, error in
            XCTAssertNil(error)
            reopened.fulfill()
        }
        wait(for: [reopened], timeout: 10)
        let search = app.searchFields["harc.library.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.click()
        app.typeText("Dock reopen")
        XCTAssertEqual(search.value as? String, "Dock reopen")
    }

    func testLibraryOwnsMenusAfterRepeatedCloseAndReopen() throws {
        launchFixtureLibrary()
        for _ in 0..<3 {
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), app.debugDescription)
            let menu = app.menuBars.firstMatch
            XCTAssertTrue(menu.menuBarItems["Edit"].exists, app.debugDescription)
            XCTAssertTrue(menu.menuBarItems["File"].exists, app.debugDescription)
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(app.windows.firstMatch.waitForNonExistence(timeout: 4), app.debugDescription)
            let statusItem = app.menuBars.element(boundBy: 1).children(matching: .any).firstMatch
            XCTAssertTrue(statusItem.waitForExistence(timeout: 4), app.debugDescription)
            statusItem.click()
            let library = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Library")).firstMatch
            XCTAssertTrue(library.waitForExistence(timeout: 4), app.debugDescription)
            library.click()
            XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
            // Do not call activate() here: that would hide a failed handoff.
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5), app.debugDescription)
            let search = app.searchFields.firstMatch
            search.click()
            app.typeText("Customer")
            app.typeKey("a", modifierFlags: .command)
            app.typeText("Renewal")
            XCTAssertEqual(search.value as? String, "Renewal", app.debugDescription)
        }
    }

    @MainActor
    func testRecordingSectionsPreserveNotesAcrossNavigationAndRelaunch() throws {
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = "dark"
        app.launchEnvironment["HARC_UI_TEST_DEFER_NOTES_AUTOSAVE"] = "1"
        launchFixtureLibrary()
        let recording = seededRecordingRow()
        XCTAssertTrue(recording.waitForExistence(timeout: 15))
        recording.click()
        let notes = app.textViews["harc.notes.editor"]
        let transcript = app.textViews["harc.transcript.editor"]
        XCTAssertTrue(notes.waitForExistence(timeout: 10))
        XCTAssertFalse(transcript.exists)
        let notesTab = recordingSection("Notes")
        let transcriptTab = recordingSection("Transcript")
        XCTAssertTrue(notesTab.exists && transcriptTab.exists)
        XCTAssertLessThan(notesTab.frame.midX, transcriptTab.frame.midX)
        XCTAssertFalse(recordingSection("Summary & Actions").exists)
        XCTAssertTrue(staticText(containing: "pricing risk remains open").waitForExistence(timeout: 5))

        selectRecordingSection("Transcript")
        XCTAssertTrue(transcript.waitForExistence(timeout: 15))
        let originalTranscript = try XCTUnwrap(transcript.value as? String)
        let waveform = app.descendants(matching: .any)["harc.player.waveform.ready"]
        XCTAssertTrue(waveform.waitForExistence(timeout: 15))
        waveform.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let elapsed = app.staticTexts["harc.player.elapsed"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != nil AND NOT value BEGINSWITH %@", "0:00 / "),
            object: elapsed)], timeout: 5), .completed)
        let pausedPosition = try XCTUnwrap(elapsed.value as? String)

        selectRecordingSection("Notes")
        XCTAssertTrue(notes.waitForExistence(timeout: 5))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in notes.isHittable },
            object: notes)], timeout: 5), .completed)
        let toggle = app.buttons["harc.notes.summary.toggle"]
        let addAction = app.buttons["harc.notes.addAction.0"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(addAction.waitForExistence(timeout: 5))
        let firstLine = "Check revised pricing."
        notes.click()
        notes.typeText(firstLine)
        app.typeKey("a", modifierFlags: .command)
        app.buttons["harc.notes.format.bold"].click()
        XCTAssertEqual(notes.value as? String, "**\(firstLine)**")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(notes.value as? String, firstLine)
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(notes.value as? String, "**\(firstLine)**")
        app.typeKey(.rightArrow, modifierFlags: .command)
        let secondLine = "Keep **my notes** separate from the transcript."
        notes.typeText("\n" + secondLine)
        let draft = "**\(firstLine)**\n\(secondLine)"
        XCTAssertEqual(notes.value as? String, draft)
        XCTAssertTrue(app.staticTexts["Editing…"].exists)
        let summaryScreenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        summaryScreenshot.name = "recording-summary-dark"
        summaryScreenshot.lifetime = .keepAlways
        add(summaryScreenshot)

        // Hide the reference while writing, including on compact windows where
        // it may be stacked under the editor. The same draft stays editable.
        toggle.click()
        XCTAssertTrue(addAction.waitForNonExistence(timeout: 5))
        XCTAssertEqual(notes.value as? String, draft)
        let workspace = app.descendants(matching: .any)["harc.recording.workspace"]
        let viewport = app.scrollViews["harc.notes.viewport"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertTrue(viewport.waitForExistence(timeout: 5))
        // The hosted 1024x768 window has only a 120-point notes viewport
        // below playback. Check that it fills its workspace rather than
        // imposing a minimum larger than the available window height.
        XCTAssertGreaterThan(viewport.frame.height, 40)
        XCTAssertGreaterThanOrEqual(viewport.frame.height, workspace.frame.height - 72,
                                   "Notes should fill the workspace after its header and padding")
        XCTAssertLessThanOrEqual(workspace.frame.maxY - viewport.frame.maxY, 40)

        // Leave before the debounce finishes, then return to the same editor.
        selectRecordingSection("Transcript")
        XCTAssertTrue(notes.waitForNonExistence(timeout: 5))
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertEqual(transcript.value as? String, originalTranscript)
        XCTAssertTrue(waveform.exists)
        XCTAssertEqual(elapsed.value as? String, pausedPosition)
        selectRecordingSection("Notes")
        XCTAssertEqual(notes.value as? String, draft)
        toggle.click()
        XCTAssertTrue(addAction.waitForExistence(timeout: 5))
        let reference = app.scrollViews["harc.notes.reference"]
        XCTAssertTrue(reference.waitForExistence(timeout: 5))
        if !reference.isHittable {
            app.scrollViews["harc.notes.workspace"].scroll(byDeltaX: 0, deltaY: -140)
        }
        for _ in 0..<4 where !addAction.isHittable {
            reference.scroll(byDeltaX: 0, deltaY: -80)
        }
        XCTAssertTrue(addAction.isHittable)
        addAction.click()
        let withAction = draft + "\n- [ ] Jason: send the renewal plan by Friday"
        XCTAssertEqual(notes.value as? String, withAction)
        XCTAssertFalse(addAction.isEnabled)
        XCTAssertTrue(app.staticTexts["Editing…"].exists)
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "recording-my-notes-dark"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["harc.notes.saved"].waitForExistence(timeout: 10))
        // The same action also appears in the generated section. Check the
        // actual Notes section so a stale draft cannot satisfy the assertion.
        func waitForSavedNote(_ text: String) {
            XCTAssertNotNil(waitForFile(pathExtension: "md", containing: "## Notes\n\n\(text)\n\n## Transcript"))
        }
        waitForSavedNote(withAction)
        notes.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(notes.value as? String, draft)
        XCTAssertTrue(addAction.isEnabled)
        app.typeKey("s", modifierFlags: .command)
        waitForSavedNote(draft)
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(notes.value as? String, withAction)
        app.typeKey("s", modifierFlags: .command)
        waitForSavedNote(withAction)
        // Find always brings the transcript back, including from Notes.
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(app.textFields["Find in transcript"].waitForExistence(timeout: 5))
        XCTAssertTrue(transcript.isHittable)
        XCTAssertEqual(transcript.value as? String, originalTranscript)

        app.terminate()
        launchFixtureLibrary()
        XCTAssertTrue(recording.waitForExistence(timeout: 15))
        recording.click()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", withAction), object: notes)], timeout: 10), .completed)
        XCTAssertTrue(addAction.waitForExistence(timeout: 5))
        XCTAssertFalse(addAction.isEnabled)
    }

    @MainActor
    func testRecordingNotesStayBoundWhenSwitchingRecordings() throws {
        app.launchEnvironment["HARC_UI_TEST_APPEARANCE"] = "light"
        app.launchEnvironment["HARC_UI_TEST_DEFER_NOTES_AUTOSAVE"] = "1"
        app.launchEnvironment["HARC_UI_TEST_LIBRARY_STATE"] = "origins"
        launchFixtureLibrary()
        let rows = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "harc.library.recording."))
        // A row's title, metadata, and excerpt share its identifier on macOS.
        // Count recording identities rather than accessibility text children.
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                Set(rows.allElementsBoundByIndex.map { $0.identifier }).count == 2
            }, object: rows)], timeout: 30), .completed, app.debugDescription)
        let identifiers = Set(rows.allElementsBoundByIndex.map { $0.identifier }).sorted()
        XCTAssertEqual(identifiers.count, 2)
        let firstID = identifiers[0]
        let secondID = identifiers[1]
        let first = rows.matching(identifier: firstID).firstMatch
        let second = rows.matching(identifier: secondID).firstMatch
        let notes = app.textViews["harc.notes.editor"]
        let drafts = ["First recording: confirm pricing.", "Second recording: send the plan."]

        for (row, draft) in [(first, drafts[0]), (second, drafts[1])] {
            row.click()
            waitForLongRecordingLayout()
            XCTAssertTrue(notes.waitForExistence(timeout: 5))
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in notes.isHittable },
                object: notes)], timeout: 5), .completed)
            XCTAssertNotEqual(notes.value as? String, drafts[0])
            notes.click()
            app.typeKey("a", modifierFlags: .command)
            notes.typeText(draft)
            XCTAssertEqual(notes.value as? String, draft)
            XCTAssertTrue(app.staticTexts["Editing…"].exists)
        }

        // Each recording keeps its own draft even when switched before autosave.
        first.click()
        waitForLongRecordingLayout()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", drafts[0]), object: notes)], timeout: 10), .completed)
        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["harc.notes.saved"].waitForExistence(timeout: 10))
        let screenshot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        screenshot.name = "recording-my-notes-light"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.terminate()
        launchFixtureLibrary()
        for (identifier, draft) in [(firstID, drafts[0]), (secondID, drafts[1])] {
            let row = app.staticTexts.matching(identifier: identifier).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.click()
            waitForLongRecordingLayout()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", draft), object: notes)], timeout: 10), .completed)
        }
    }

    @MainActor
    private func waitForLongRecordingLayout() {
        // The 42-minute fixtures load the waveform and speaker strip independently.
        // Both insert rows above the picker, moving an otherwise hittable segment.
        let elements = app.descendants(matching: .any)
        XCTAssertTrue(elements["harc.player.waveform.ready"].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(elements["harc.player.speakerStrip"].waitForExistence(timeout: 10), app.debugDescription)
    }

    @MainActor
    private func recordingSection(_ title: String) -> XCUIElement {
        let picker = app.descendants(matching: .any)["harc.recording.sections"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        return picker.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR value == %@", title, title)).firstMatch
    }

    @MainActor
    private func selectRecordingSection(_ title: String) {
        app.activate()
        let section = recordingSection(title)
        XCTAssertTrue(section.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in section.isHittable && section.isEnabled },
            object: section)], timeout: 5), .completed, app.debugDescription)
        section.click()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                if let value = section.value as? NSNumber { return value.intValue == 1 }
                return section.value as? String == "1"
            }, object: section)], timeout: 5), .completed, app.debugDescription)
    }

    @MainActor
    func testTranscriptEditingPreservesSpecialCharactersAcrossRelaunch() throws {
        launchFixtureLibrary()
        selectRecordingSection("Transcript")
        let editor = app.textViews["harc.transcript.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])

        let markdown = """
        # Typed Markdown Gauntlet

        This paragraph types **bold**, *italic*, ***bold italic***, `inline code`, ~~strikethrough~~, [[Michelle]], @amy, @[Amy Williams], @person[Amy Williams], and @project[Q3 Launch].

        Symbols: ~ ! @ # $ % ^ & * ( ) _ + - = { } [ ] | \\ : ; " ' < > , . ? /
        Escaped: \\*literal asterisk\\* \\[literal brackets\\] \\`literal tick\\`

        - First typed bullet
        * Star typed bullet
        1. First typed ordered item
        - [ ] Typed unchecked task
        - [x] Typed checked task

        > Typed quote should render as a quote.

        ```swift
        let typed = "markdown"
        print(typed)
        ```

        | Field | Expected |
        | --- | --- |
        | Bullet | Created from dash space |

        ---

        [Typed Link](https://github.com/jkrack/Harc)
        """

        app.typeText(markdown)
        XCTAssertEqual(editor.value as? String, markdown, app.debugDescription)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertNotEqual(editor.value as? String, markdown)
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(editor.value as? String, markdown, app.debugDescription)

        XCTAssertTrue(textView(containing: "- First typed bullet").waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(textView(containing: "Symbols: ~ ! @ # $ % ^ & *").waitForExistence(timeout: 4), app.debugDescription)

        // The current Library edits the transcript in place and autosaves.
        XCTAssertNotNil(waitForFile(pathExtension: "md", containing: markdown))
        app.terminate()
        launchFixtureLibrary()
        selectRecordingSection("Transcript")
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(editor.value as? String, markdown, app.debugDescription)
    }

    @MainActor
    func testUndoAfterAutosaveRestoresPersistedTranscript() throws {
        launchFixtureLibrary()
        selectRecordingSection("Transcript")
        let editor = app.textViews["harc.transcript.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        let original = try XCTUnwrap(editor.value as? String)
        let replacement = "A saved edit that will be undone."
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText(replacement)
        XCTAssertNotNil(waitForFile(pathExtension: "md", containing: replacement))

        selectRecordingSection("Notes")
        XCTAssertTrue(app.textViews["harc.notes.editor"].waitForExistence(timeout: 5))
        selectRecordingSection("Transcript")
        editor.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, original, app.debugDescription)
        XCTAssertNotNil(waitForFile(pathExtension: "md", containing: original))
        app.terminate()
        launchFixtureLibrary()
        selectRecordingSection("Transcript")
        XCTAssertTrue(editor.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(editor.value as? String, original, app.debugDescription)
    }

    func testBoundSpeakerCreateUnassignAndRelinkSurviveRelaunch() throws {
        app.launchEnvironment["HARC_UI_TEST_BOUND_SPEAKERS"] = "1"
        var fixtureRecordingIdentifier: String?
        func openInspector() {
            launchFixtureLibrary()
            // Row identifiers are inherited by every child text. Deduplicate
            // them, and prove relaunch did not ingest the fixture a second time
            // before testing persistence on the original recording.
            let rows = app.staticTexts.matching(NSPredicate(
                format: "identifier BEGINSWITH[c] %@", "harc.library.recording."
            ))
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
            let identifiers = Set(rows.allElementsBoundByIndex.map { $0.identifier })
            XCTAssertEqual(identifiers.count, 1, app.debugDescription)
            let recording = seededRecordingRow()
            if let fixtureRecordingIdentifier {
                XCTAssertEqual(recording.identifier, fixtureRecordingIdentifier, app.debugDescription)
            } else {
                fixtureRecordingIdentifier = recording.identifier
            }
            recording.click()
            let inspector = app.buttons.containing(NSPredicate(format: "label BEGINSWITH[c] %@", "Recording Details")).firstMatch
            XCTAssertTrue(inspector.waitForExistence(timeout: 4), app.debugDescription)
            inspector.click()
        }
        func picker() -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: "harc.speaker.0.picker").firstMatch
        }
        func waitForPickerText(_ text: String, timeout: TimeInterval = 6) -> XCTWaiter.Result {
            let predicate = NSPredicate(
                format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@",
                text,
                text,
                text
            )
            return XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: predicate, object: picker())],
                timeout: timeout
            )
        }
        openInspector()
        XCTAssertTrue(picker().waitForExistence(timeout: 6), app.debugDescription)
        picker().click()
        app.menuItems["Add new person…"].click()
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 4), app.debugDescription)
        name.click()
        name.typeText("UI Voice Carol")
        app.buttons["Add"].click()
        XCTAssertTrue(picker().waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertEqual(waitForPickerText("UI Voice Carol"), .completed, app.debugDescription)
        app.terminate()
        openInspector()
        XCTAssertTrue(picker().waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertEqual(waitForPickerText("UI Voice Carol"), .completed, app.debugDescription)
        picker().click()
        app.menuItems["Unassign"].click()
        // The picker always includes "Speaker 1:" even while assigned. Wait
        // for the actual unassigned state before capturing another review.
        let unassigned = NSPredicate(format: "label == %@", "Speaker 1: Assign person…")
        XCTAssertEqual(XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: unassigned, object: picker())],
            timeout: 6
        ), .completed, app.debugDescription)
        picker().click()
        app.menuItems["UI Voice Carol"].click()
        XCTAssertEqual(waitForPickerText("UI Voice Carol"), .completed, app.debugDescription)
        let evidence = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        evidence.name = "Bound speaker identity after relink"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testRecordingInspectorShowsSpeakersAndFiles() throws {
        launchFixtureLibrary()

        let recording = seededRecordingRow()
        XCTAssertTrue(recording.waitForExistence(timeout: 8), app.debugDescription)
        recording.click()

        let inspector = app.buttons
            .containing(NSPredicate(format: "label BEGINSWITH[c] %@", "Recording Details"))
            .firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 4), app.debugDescription)
        inspector.click()

        XCTAssertTrue(app.staticTexts["Speakers"].waitForExistence(timeout: 6), app.debugDescription)
        let files = app.disclosureTriangles["harc.recording.files"]
        XCTAssertTrue(files.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(files.isHittable, app.debugDescription)
        XCTAssertTrue(NSPredicate(format: "value == 0").evaluate(with: files), app.debugDescription)
        files.click()
        let expanded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 1"), object: files)
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 4), .completed, app.debugDescription)
        XCTAssertTrue(staticText(containing: "09-00-00.wav").waitForExistence(timeout: 4), app.debugDescription)
    }

    @MainActor
    func testRecordStopPersistsGoldenTranscriptAcrossRelaunch() throws {
        let title = "UI Test Live Pipeline Review"
        let transcript = "Alyssa: Budget owner confirmed the launch checklist is complete. Marco: Send the customer recap by Friday and keep the renewal risk visible."
        app.launchEnvironment["HARC_UI_TEST_SEED_LIBRARY"] = "0"
        app.launchEnvironment["HARC_UI_TEST_FAKE_RECORDING"] = "1"
        app.launchEnvironment["HARC_UI_TEST_RECORDING_TITLE"] = title
        app.launchEnvironment["HARC_UI_TEST_RECORDING_TRANSCRIPT"] = transcript

        launchFixtureLibrary()

        let recordButton = app.buttons["harc.library.capture.recordButton"]
        XCTAssertTrue(recordButton.waitForExistence(timeout: 8), app.debugDescription)
        let guide = app.buttons["harc.library.firstCapture"]
        XCTAssertTrue(guide.waitForExistence(timeout: 8))
        guide.click()
        let start = app.buttons["harc.firstCapture.recording"]
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        XCTAssertTrue(start.isEnabled)
        start.click()
        XCTAssertTrue(app.staticTexts["Recording"].waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertFalse(app.windows.firstMatch.buttons.matching(NSPredicate(format: "label == 'Record'")).firstMatch.exists)
        XCTAssertTrue(app.buttons["harc.library.capture.recordButton"].waitForExistence(timeout: 4), app.debugDescription)

        app.buttons["harc.library.capture.recordButton"].click()
        XCTAssertTrue(staticText(containing: title).waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(waitForFile(pathExtension: "md", containing: "Budget owner confirmed") != nil)
        XCTAssertTrue(waitForFile(pathExtension: "json", containing: "customer recap by Friday") != nil)

        let recording = seededRecordingRow()
        XCTAssertTrue(recording.waitForExistence(timeout: 6), app.debugDescription)
        recording.click()
        selectRecordingSection("Transcript")
        XCTAssertTrue(textView(containing: "Budget owner confirmed").waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(textView(containing: "renewal risk visible").waitForExistence(timeout: 6), app.debugDescription)

        let inspector = app.buttons
            .containing(NSPredicate(format: "label BEGINSWITH[c] %@", "Recording Details"))
            .firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 4), app.debugDescription)
        inspector.click()

        app.terminate()
        launchFixtureLibrary()
        XCTAssertTrue(staticText(containing: title).waitForExistence(timeout: 8), app.debugDescription)
        selectRecordingSection("Transcript")
        XCTAssertTrue(textView(containing: "Budget owner confirmed").waitForExistence(timeout: 8), app.debugDescription)
    }

    func testMicrophoneSelectorOpensAndDismissesWithoutChangingRoute() throws {
        // The compact selector sits beside the capture button. Keep capture
        // synthetic even if a hit-target regression sends a click there.
        app.launchEnvironment["HARC_UI_TEST_FAKE_RECORDING"] = "1"
        launchFixtureLibrary()

        let picker = app.buttons["harc.microphonePicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(picker.label, "Choose microphone")
        XCTAssertTrue(picker.isEnabled)
        XCTAssertTrue(picker.isHittable)
        let initialValue = try XCTUnwrap(picker.value as? String)
        XCTAssertTrue(initialValue.hasSuffix(", collapsed"), initialValue)

        // Available devices depend on the host. The system-default choice is
        // always present, including when there is no connected microphone.
        let systemDefault = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", "System Default — "
        )).firstMatch
        for _ in 0..<2 {
            picker.click()
            XCTAssertTrue(systemDefault.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertTrue(systemDefault.isHittable)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value ENDSWITH %@", ", expanded"),
                object: picker
            )], timeout: 5), .completed, app.debugDescription)

            // Dismiss without selecting a route: this must preserve the saved
            // microphone choice and leave the compact control usable again.
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(systemDefault.waitForNonExistence(timeout: 5), app.debugDescription)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", initialValue),
                object: picker
            )], timeout: 5), .completed, app.debugDescription)
            XCTAssertTrue(picker.isEnabled)
            XCTAssertTrue(picker.isHittable)
        }
    }

    private func launchFixtureLibrary() {
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 12), app.debugDescription)
        // Launch opens the Library directly. Its window title follows the
        // selected recording; the former mode radio group no longer exists.
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    private func seededRecordingRow() -> XCUIElement {
        app.staticTexts
            .matching(NSPredicate(format: "identifier BEGINSWITH[c] %@", "harc.library.recording."))
            .firstMatch
    }

    private func searchResultText(containing text: String) -> XCUIElement {
        app.outlines.staticTexts
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", text, text))
            .firstMatch
    }

    private func staticText(containing text: String) -> XCUIElement {
        app.staticTexts
            .containing(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", text, text))
            .firstMatch
    }

    private func textView(containing text: String) -> XCUIElement {
        app.textViews
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", text, text))
            .firstMatch
    }

    private func waitForFile(pathExtension: String, containing text: String, timeout: TimeInterval = 10) -> URL? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let match = file(pathExtension: pathExtension, containing: text) {
                return match
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return nil
    }

    private func file(pathExtension: String, containing text: String) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: nil
        ) else {
            return nil
        }
        for case let url as URL in enumerator where url.pathExtension == pathExtension {
            guard let contents = try? String(contentsOf: url, encoding: .utf8),
                  contents.localizedCaseInsensitiveContains(text) else {
                continue
            }
            return url
        }
        return nil
    }
}
