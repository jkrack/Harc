import XCTest

@MainActor
final class HarcMobileAppStoreScreenshotUITests: XCTestCase {
  override func setUpWithError() throws {
    continueAfterFailure = false
    #if targetEnvironment(simulator)
      guard
        ProcessInfo.processInfo.environment[
          "SIMULATOR_MODEL_IDENTIFIER"
        ] == "iPhone16,2"
      else {
        throw XCTSkip(
          "App Store capture requires an iPhone 15 Pro Max simulator."
        )
      }
    #else
      throw XCTSkip(
        "App Store attachments are captured on the release simulator."
      )
    #endif
  }

  func testCaptureTruthfulReleaseSurfaces() throws {
    let app = XCUIApplication()
    app.launch()

    let ready = app.staticTexts["Tap to record"]
    XCTAssertTrue(ready.waitForExistence(timeout: 15))
    keepScreenshot(named: "01-record")

    let settings = app.buttons["harc.mobile.host.health"]
    XCTAssertTrue(settings.waitForExistence(timeout: 5))
    XCTAssertEqual(settings.label, "Settings")
    settings.tap()
    let openSample = app.buttons["harc.mobile.reviewSample.open.toolbar"]
    XCTAssertTrue(openSample.waitForExistence(timeout: 10))
    openSample.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)[
        "harc.mobile.reviewSample.root"
      ].waitForExistence(timeout: 10)
    )
    let metadata = app.staticTexts["Title: Product Planning Sample"]
    app.swipeUp()
    XCTAssertTrue(metadata.waitForExistence(timeout: 5))
    XCTAssertTrue(metadata.isHittable)
    keepScreenshot(named: "03-review-sample")

    app.swipeDown()
    let privacy = app.buttons["Privacy & Data"]
    XCTAssertTrue(privacy.waitForExistence(timeout: 10))
    privacy.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["harc.mobile.privacy"]
        .waitForExistence(timeout: 10)
    )
    keepScreenshot(named: "05-privacy-host")
  }

  private func keepScreenshot(named name: String) {
    let attachment = XCTAttachment(
      screenshot: XCUIScreen.main.screenshot()
    )
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }
}
