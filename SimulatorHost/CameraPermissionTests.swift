import XCTest

final class CameraPermissionTests: XCTestCase {
    func testForegroundCameraPermissionAndBaseline() throws {
        let app = XCUIApplication()
        app.launch()
        let status = app.staticTexts["cameraReport"]
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if alert.waitForExistence(timeout: 5) {
            XCTAssertTrue(alert.label.localizedCaseInsensitiveContains("camera"), alert.label)
            let allow = alert.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "OK"])).firstMatch
            XCTAssertTrue(allow.exists)
            if allow.exists { allow.tap() }
        }
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH 'Finished:'"),
                                                 object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 25), .completed)
        print("ForegroundCameraBaseline " + status.label)
    }
}
