import XCTest

/// Simulator-safe UI coverage using a real durable synthetic WAV, never microphone capture.
@MainActor
final class HarcMobileRecordingDetailUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLocalDetailPlaybackSectionsAndReopening() {
        // Keep section-retention coverage independent of XCTest's best-effort
        // midpoint gesture. Long real audio cannot finish during slow navigation;
        // the dedicated 60-second case below retains the original seek checks.
        let app = launchFixture(longPlayback: true)
        openRecent(in: app)
        assertSavedDetail(in: app)
        let title = app.staticTexts["harc.mobile.detail.title"].label
        XCTAssertFalse(app.staticTexts["Saved on your Mac"].exists)

        let play = app.buttons["harc.mobile.detail.play"]
        reveal(play, in: app)
        assertSkipButtonTargets(in: app)
        play.tap()
        expectPlaybackButton("Pause", in: app)
        play.tap()
        expectPlaybackButton("Play", in: app)
        let position = app.sliders["Playback position"]
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        XCTAssertTrue(position.isEnabled)
        let beforeSkip = position.value as? String ?? ""
        XCTAssertTrue(beforeSkip.hasSuffix(" seconds of 600 seconds"))
        guard let pausedSeconds = Int(beforeSkip.split(separator: " ").first ?? "") else {
            XCTFail("Playback position must expose seconds: \(beforeSkip)")
            return
        }
        app.buttons["Forward 15 seconds"].tap()
        XCTAssertEqual(position.value as? String, "\(pausedSeconds + 15) seconds of 600 seconds")
        XCTAssertEqual(play.label, "Play", "Skipping paused audio must not start playback")
        app.buttons["Back 15 seconds"].tap()
        XCTAssertEqual(position.value as? String, beforeSkip)
        XCTAssertEqual(play.label, "Play")
        play.tap()
        expectPlaybackButton("Pause", in: app)

        let sections = app.segmentedControls["harc.mobile.detail.sections"]
        reveal(sections, in: app)
        XCTAssertEqual(sections.buttons.allElementsBoundByIndex.map(\.label), ["Notes", "Transcript"])
        XCTAssertTrue(sections.buttons["Notes"].isSelected)
        sections.buttons["Transcript"].tap()
        XCTAssertTrue(app.staticTexts["On-device transcript"].waitForExistence(timeout: 5))
        // Native speech availability varies by simulator. The local surface
        // must be reachable without a Host, regardless of model readiness.
        XCTAssertFalse(app.staticTexts["No transcript is available from your Mac yet."].exists)
        sections.buttons["Notes"].tap()
        // Section changes retain the same playback controller.
        XCTAssertEqual(play.label, "Pause")
        XCTAssertTrue(app.buttons["harc.mobile.detail.newRecording"].isEnabled)
        reveal(app.textViews["harc.mobile.detail.notes"], in: app)
        XCTAssertFalse(app.buttons["Save notes"].exists)
        keepScreenshot(app, named: "Notes-editor-without-Mac")
        // Summary and actions live with the editor, even when waiting for a Mac.
        reveal(app.staticTexts["Summary not available yet"], in: app)
        keepScreenshot(app, named: "Local-recording-detail-pending")

        closeDetail(in: app)
        XCTAssertTrue(
            app.buttons.matching(
                NSPredicate(
                    format: "identifier BEGINSWITH %@",
                    "harc.mobile.local.recording."
                )
            ).firstMatch.waitForExistence(timeout: 10)
        )
        openRecent(in: app)
        assertSavedDetail(in: app)
        XCTAssertEqual(app.staticTexts["harc.mobile.detail.title"].label, title)
        XCTAssertEqual(app.buttons["harc.mobile.detail.play"].label, "Play")
        closeDetail(in: app)

        app.tabBars.buttons["Library"].tap()
        let libraryRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        reveal(libraryRow, in: app)
        libraryRow.tap()
        assertSavedDetail(in: app)
        XCTAssertEqual(app.staticTexts["harc.mobile.detail.title"].label, title)
        XCTAssertTrue(app.buttons["harc.mobile.detail.newRecording"].isEnabled)
        XCTAssertFalse(app.buttons["harc.mobile.record.stop"].exists)
    }

    func testNotesAutosaveAndLibraryPinSurviveRelaunchWithoutMac() {
        let app = launchFixture()
        openRecent(in: app)
        let editor = app.textViews["harc.mobile.detail.notes"]
        reveal(editor, in: app)
        editor.tap()
        let note = "Budget review: confirm the revised timeline."
        editor.typeText(note)
        let bullet = app.buttons["harc.mobile.detail.notes.bullet"]
        XCTAssertTrue(bullet.waitForExistence(timeout: 5))
        bullet.tap()
        XCTAssertEqual(editor.value as? String, "- " + note)
        let saved = app.staticTexts["harc.mobile.detail.notes.status"]
        XCTAssertTrue(saved.wait(for: \.label, toEqual: "Saved on iPhone · Waiting for Mac", timeout: 10))
        keepScreenshot(app, named: "Notes-autosaved-keyboard", verifying: editor)
        XCTAssertFalse(app.buttons["Save notes"].exists)
        app.toolbars.buttons["Done"].firstMatch.tap()
        closeDetail(in: app)
        app.tabBars.buttons["Library"].tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "harc.mobile.local.recording.")).firstMatch
        reveal(row, in: app)
        let protectedID = row.identifier
        row.swipeLeft()
        let remove = app.buttons["Remove"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertTrue(remove.isEnabled)
        remove.tap()
        let safetyAlert = app.alerts["Recording"]
        XCTAssertTrue(safetyAlert.waitForExistence(timeout: 5))
        let protectedCopyMessage = safetyAlert.staticTexts.matching(
            NSPredicate(
                format: "label == %@",
                "This iPhone still holds the protected recording. Send it to your Mac and wait for a verified receipt before removing the iPhone copy."
            )
        ).firstMatch
        XCTAssertTrue(protectedCopyMessage.exists)
        safetyAlert.buttons["OK"].tap()
        XCTAssertTrue(safetyAlert.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons[protectedID].waitForExistence(timeout: 5))

        row.swipeRight()
        XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 5))
        app.buttons["Pin"].tap()
        XCTAssertTrue(app.images["Pinned"].waitForExistence(timeout: 5))
        let pinnedRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "harc.mobile.local.recording.")).firstMatch
        reveal(pinnedRow, in: app)
        pinnedRow.swipeRight()
        XCTAssertTrue(app.buttons["Unpin"].waitForExistence(timeout: 5))
        app.buttons["Unpin"].tap()
        XCTAssertTrue(app.images["Pinned"].waitForNonExistence(timeout: 5))

        let unpinnedRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "harc.mobile.local.recording.")).firstMatch
        reveal(unpinnedRow, in: app)
        unpinnedRow.swipeRight()
        XCTAssertTrue(app.buttons["Pin"].waitForExistence(timeout: 5))
        app.buttons["Pin"].tap()
        XCTAssertTrue(app.images["Pinned"].waitForExistence(timeout: 5))
        keepScreenshot(app, named: "Library-pinned-recording", verifying: unpinnedRow)
        // The same scoped root is reopened without reset or reseeding.
        app.terminate()
        app.launchArguments = Array(app.launchArguments.prefix(2))
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Library"].tap()
        let restored = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "harc.mobile.local.recording.")).firstMatch
        reveal(restored, in: app)
        XCTAssertTrue(app.images["Pinned"].waitForExistence(timeout: 5))
        restored.tap()
        let restoredEditor = app.textViews["harc.mobile.detail.notes"]
        reveal(restoredEditor, in: app)
        XCTAssertEqual(restoredEditor.value as? String, "- " + note)
        keepScreenshot(app, named: "Notes-restored-after-relaunch")
    }

    func testLocalDetailSeekPreservesPausedPlayback() {
        // Preserve the original real-audio midpoint/seconds/no-autoplay checks.
        // Staying paused after the gesture separates seek accuracy from EOF.
        let app = launchFixture()
        openRecent(in: app, allowHittableFastPath: true)
        assertSavedDetail(in: app)
        let play = app.buttons["harc.mobile.detail.play"]
        reveal(play, in: app, allowHittableFastPath: true)
        play.tap()
        expectPlaybackButton("Pause", in: app)
        play.tap()
        expectPlaybackButton("Play", in: app)
        let position = app.sliders["Playback position"]
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        XCTAssertTrue(position.isEnabled)
        // XCTest's normalized adjustment drags from the current thumb position.
        // Establish an exact paused origin through the real skip controls, then
        // move off zero so iOS cannot interpret the midpoint drag as Back.
        app.buttons["Back 15 seconds"].tap()
        XCTAssertEqual(position.value as? String, "0 seconds of 60 seconds")
        XCTAssertEqual(play.label, "Play")
        app.buttons["Forward 15 seconds"].tap()
        XCTAssertEqual(position.value as? String, "15 seconds of 60 seconds")
        XCTAssertEqual(play.label, "Play")
        let beforeSeek = position.value as? String
        XCTAssertTrue(beforeSeek?.hasSuffix(" seconds of 60 seconds") == true)
        position.adjust(toNormalizedSliderPosition: 0.5)
        XCTAssertNotEqual(position.value as? String, beforeSeek)
        let seekValue = position.value as? String ?? ""
        XCTAssertTrue(seekValue.hasSuffix(" seconds of 60 seconds"))
        let seekSeconds = Int(seekValue.split(separator: " ").first ?? "")
        XCTAssertNotNil(seekSeconds)
        XCTAssertTrue((25...35).contains(seekSeconds ?? -1), "A midpoint seek must expose seconds, not percent: \(seekValue)")
        // Seeking paused audio must not silently start it.
        XCTAssertEqual(play.label, "Play")
    }

    func testLocalDetailRemainsUsableAtLargestDynamicType() {
        let app = launchFixture(largestText: true)
        openRecent(in: app)
        assertSavedDetail(in: app)
        let newRecording = app.buttons["harc.mobile.detail.newRecording"]
        XCTAssertTrue(newRecording.isEnabled)
        XCTAssertTrue(newRecording.isHittable)
        XCTAssertTrue(app.frame.contains(newRecording.frame))
        let play = app.buttons["harc.mobile.detail.play"]
        reveal(play, in: app)
        XCTAssertTrue(play.isEnabled)
        XCTAssertTrue(app.frame.contains(play.frame))
        assertSkipButtonTargets(in: app)
        play.tap()
        expectPlaybackButton("Pause", in: app)
        XCTAssertTrue(app.frame.contains(play.frame))
        XCTAssertLessThan(play.frame.height, 180, "Accessible playback uses a clear icon, not a fragmented word")
        keepScreenshot(app, named: "Local-recording-largest-text-playing")
        play.tap()
        expectPlaybackButton("Play", in: app)
        let sections = app.buttons["harc.mobile.detail.sections"]
        for name in ["Transcript", "Notes"] {
            reveal(sections, in: app)
            sections.tap()
            let section = app.buttons[name]
            XCTAssertTrue(section.waitForExistence(timeout: 5))
            section.tap()
        }
        keepScreenshot(app, named: "Local-recording-detail-largest-text")
        let close = detailCloseControl(in: app)
        let closeHittable = close.isHittable
        // Synthetic-only failure metadata: booleans, no labels, frames, paths,
        // screenshots or hierarchy. Preserve the initial failed observation.
        var closeDiagnostic = ""
        if !closeHittable {
            closeDiagnostic = "synthetic-close-state"
                + " exists=\(close.exists)"
                + " enabled=\(close.exists && close.isEnabled)"
                + " inViewport=\(close.exists && app.frame.contains(close.frame))"
                + " notesSelected=\(sections.exists && sections.label == "View Notes")"
                + " transcriptChoiceHittable=\(app.buttons["Transcript"].exists && app.buttons["Transcript"].isHittable)"
                + " notesChoiceHittable=\(app.buttons["Notes"].exists && app.buttons["Notes"].isHittable)"
                + " alertPresent=\(app.alerts.firstMatch.exists)"
        }
        XCTAssertTrue(closeHittable, closeDiagnostic)
        closeDetail(in: app)
        XCTAssertTrue(
            app.buttons.matching(
                NSPredicate(
                    format: "identifier BEGINSWITH %@",
                    "harc.mobile.local.recording."
                )
            ).firstMatch.waitForExistence(timeout: 10)
        )
        XCTAssertFalse(app.buttons["harc.mobile.record.stop"].exists)
    }

    func testStorageWarningSurvivesDoneRecentAndLibrary() {
        let app = launchFixture(storageExhausted: true)
        openRecent(in: app)
        assertStorageWarning(in: app)
        let title = app.staticTexts["harc.mobile.detail.title"].label
        closeDetail(in: app)
        openRecent(in: app)
        assertStorageWarning(in: app)
        XCTAssertEqual(app.staticTexts["harc.mobile.detail.title"].label, title)
        closeDetail(in: app)
        app.tabBars.buttons["Library"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        reveal(row, in: app)
        row.tap()
        assertStorageWarning(in: app)
        XCTAssertEqual(app.staticTexts["harc.mobile.detail.title"].label, title)
        XCTAssertFalse(app.buttons["harc.mobile.record.stop"].exists)
        keepScreenshot(app, named: "Local-recording-persisted-storage-warning")
    }

    private func assertStorageWarning(in app: XCUIApplication) {
        assertSavedDetail(in: app)
        XCTAssertTrue(app.staticTexts[
            "Recording stopped when storage ran out. Audio up to the last save is on this iPhone. Check free space before recording again."
        ].waitForExistence(timeout: 10))
        let newRecording = app.buttons["harc.mobile.detail.newRecording"]
        XCTAssertTrue(newRecording.exists)
        XCTAssertTrue(newRecording.isEnabled)
        XCTAssertTrue(app.buttons["harc.mobile.detail.play"].isEnabled)
    }

    private func assertSkipButtonTargets(in app: XCUIApplication) {
        for label in ["Back 15 seconds", "Forward 15 seconds"] {
            let button = app.buttons[label]
            XCTAssertTrue(button.exists)
            XCTAssertGreaterThanOrEqual(button.frame.width + 0.001, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height + 0.001, 44)
        }
    }

    private func launchFixture(
        largestText: Bool = false, storageExhausted: Bool = false, longPlayback: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--harc-ui-test-root-id", UUID().uuidString,
            "--harc-ui-test-reset-root", "--harc-ui-test-local-recording",
        ]
        if storageExhausted {
            app.launchArguments.append("--harc-ui-test-local-recording-storage-exhausted")
        }
        if longPlayback {
            app.launchArguments.append("--harc-ui-test-long-playback-recording")
        }
        if largestText {
            app.launchArguments += [
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            ]
        }
        addTeardownBlock { @MainActor in
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        }
        app.launch()
        return app
    }

    private func openRecent(in app: XCUIApplication, allowHittableFastPath: Bool = false) {
        let library = app.tabBars.buttons["Library"]
        XCTAssertTrue(library.waitForExistence(timeout: 20))
        library.tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        let recording = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "harc.mobile.local.recording."
            )
        ).firstMatch
        reveal(recording, in: app, allowHittableFastPath: allowHittableFastPath)
        recording.tap()
    }

    private func detailCloseControl(in app: XCUIApplication) -> XCUIElement {
        let done = app.buttons["harc.mobile.detail.done"]
        if done.exists { return done }
        return app.navigationBars.buttons["Library"].firstMatch
    }

    private func closeDetail(in app: XCUIApplication) {
        let close = detailCloseControl(in: app)
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "harc.mobile.detail")
                .firstMatch.waitForNonExistence(timeout: 10),
            "The detail must close before driving Library controls behind it"
        )
    }

    private func assertSavedDetail(in app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "harc.mobile.detail")
            .firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Saved on this iPhone"].waitForExistence(timeout: 10))
    }

    private func reveal(
        _ element: XCUIElement, in app: XCUIApplication, allowHittableFastPath: Bool = false
    ) {
        if allowHittableFastPath, element.exists, element.isHittable { return }
        let navigation = app.navigationBars.firstMatch
        let top = navigation.exists ? navigation.frame.maxY : app.frame.minY
        let newRecording = app.buttons["harc.mobile.detail.newRecording"]
        let tabs = app.tabBars.firstMatch
        let bottom = newRecording.exists ? newRecording.frame.minY
            : (tabs.exists ? tabs.frame.minY : app.frame.maxY)
        for _ in 0..<16 {
            // List may not materialize offscreen rows at accessibility sizes.
            let exists = element.exists
            let frame = exists ? element.frame : .zero
            if exists, element.isHittable, frame.minY >= top + 8, frame.maxY <= bottom - 8 { break }
            // Short drags avoid overshooting a control behind the persistent CTA
            // at accessibility text sizes. SwipeUp can advance several rows.
            let centerY = top + (bottom - top) * 0.5
            let distance = min(140, (bottom - top) * 0.25)
            let down = !frame.isEmpty && frame.minY < top + 8
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.midX, dy: centerY + (down ? -distance / 2 : distance / 2)))
            let end = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.midX, dy: centerY + (down ? distance / 2 : -distance / 2)))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.05)
        }
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        XCTAssertTrue(element.isHittable)
        XCTAssertGreaterThanOrEqual(element.frame.minY, top)
        XCTAssertLessThanOrEqual(element.frame.maxY, bottom)
    }

    private func expectPlaybackButton(
        _ label: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        // Keep the element out of the expectation's object. On a loading-state
        // mismatch XCTest spent the remaining wait capturing its debug description.
        // Read the label and enabled state together from each fresh snapshot.
        var samples = 0
        var lastState = "unavailable"
        let ready = NSPredicate { _, _ in
            samples += 1
            let button = app.buttons["harc.mobile.detail.play"]
            guard let snapshot = try? button.snapshot() else {
                lastState = "unavailable"
                return false
            }
            lastState = "\(snapshot.label), enabled=\(snapshot.isEnabled)"
            return snapshot.label == label && snapshot.isEnabled
        }
        let expectation = XCTNSPredicateExpectation(predicate: ready, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed,
                       "Expected enabled \(label). Last state \(lastState) after \(samples) checks.",
                       file: file, line: line)
    }

    private func keepScreenshot(_ app: XCUIApplication, named name: String, verifying marker: XCUIElement? = nil) {
        // Native menu/button material transitions can outlive XCTest's idle
        // signal. Keep evidence after compositing settles, not mid-transition.
        Thread.sleep(forTimeInterval: 1)
        if let marker { XCTAssertTrue(marker.exists) }
        else { XCTAssertEqual(app.buttons["harc.mobile.detail.newRecording"].label, "New recording") }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
