import XCTest

final class ChatTests: XCTestCase {
  @MainActor func testChat() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchEnvironment = ProcessInfo.processInfo.environment.filter {
      $0.key.hasPrefix("VT_TEST_")
    }
    app.launch()
    let last = app.staticTexts["echo Veyterm"]
    XCTAssertTrue(last.waitForExistence(timeout: 12))
    let thumb = app.buttons["thumbnail"]
    XCTAssertTrue(thumb.waitForExistence(timeout: 6))
    XCTAssertEqual(app.buttons.matching(identifier: "thumbnail").count, 1)
    XCTAssertLessThan(thumb.frame.maxY, app.staticTexts["Check the link"].frame.minY)
    let verbose = app.buttons["Verbose"]
    if let expected = app.launchEnvironment["VT_TEST_VERBOSE"] {
      XCTAssertEqual(verbose.value as? String, expected)
    }
    if verbose.value as? String != "On" { verbose.tap() }
    XCTAssertEqual(verbose.value as? String, "On")
    let field = app.descendants(matching: .any)["composer"]
    field.tap()
    let hide = app.buttons["Hide keyboard"]
    XCTAssertTrue(hide.waitForExistence(timeout: 3))
    hide.tap()
    XCTAssertTrue(hide.waitForNonExistence(timeout: 3))
    XCTAssertFalse(app.keyboards.firstMatch.exists)
    let before = last.frame.maxY
    app.buttons["models"].tap()
    app.buttons["Done"].tap()
    XCTAssertTrue(last.isHittable)
    XCTAssertEqual(before, last.frame.maxY, accuracy: 3)
    thumb.tap()
    let newest = app.staticTexts["2 / 2"]
    let oldest = app.staticTexts["1 / 2"]
    XCTAssertTrue(newest.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Sample.png"].exists)
    app.swipeLeft()
    XCTAssertTrue(newest.exists)
    app.swipeRight()
    XCTAssertTrue(oldest.waitForExistence(timeout: 4))
    XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 5))
    app.swipeRight()
    XCTAssertTrue(oldest.exists)
    app.swipeLeft()
    XCTAssertTrue(newest.waitForExistence(timeout: 4))
    let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    center.doubleTap()
    app.swipeDown()
    app.swipeUp()
    XCTAssertTrue(newest.exists)
    center.doubleTap()
    app.swipeDown()
    XCTAssertTrue(newest.waitForNonExistence(timeout: 4))
    XCTAssertTrue(last.isHittable)
    for (movie, up) in [(false, true), (true, false), (true, true)] {
      thumb.tap()
      XCTAssertTrue(newest.waitForExistence(timeout: 4))
      if movie {
        app.swipeRight()
        XCTAssertTrue(oldest.waitForExistence(timeout: 4))
      }
      if up { app.swipeUp() } else { app.swipeDown() }
      XCTAssertTrue(app.buttons["Close gallery"].waitForNonExistence(timeout: 4))
      XCTAssertTrue(last.isHittable)
    }
    if app.launchEnvironment["VT_TEST_AUDIO"] != nil {
      app.buttons["Record voice"].tap()
      XCTAssertTrue(app.buttons["sendVoice"].waitForExistence(timeout: 5))
      XCTAssertFalse(app.buttons["Stop recording"].exists)
      XCTAssertFalse(app.buttons["Play audio"].exists)
      app.buttons["Cancel"].tap()
      app.buttons["Record voice"].tap()
      XCTAssertTrue(app.buttons["sendVoice"].waitForExistence(timeout: 5))
      app.buttons["sendVoice"].tap()
      XCTAssertTrue(app.buttons["sendVoice"].waitForNonExistence(timeout: 3))
    }
  }
}
