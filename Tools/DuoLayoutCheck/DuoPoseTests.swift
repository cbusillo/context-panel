import XCTest

@MainActor
final class DuoPoseTests: XCTestCase {
    func testOpen() throws { try changePose("Open") }
    func testClose() throws { try changePose("Closed") }

    private func changePose(_ label: String) throws {
        continueAfterFailure = false
        let id = try XCTUnwrap(ProcessInfo.processInfo.environment["DUO_HUB_ID"])
        let hub = XCUIApplication(bundleIdentifier: id)
        let window = hub.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        let before = XCTAttachment(screenshot: window.screenshot())
        before.name = "before-" + label
        before.lifetime = .keepAlways
        add(before)
        let query = hub.buttons.matching(NSPredicate(format: "label ==[c] %@ OR title ==[c] %@ OR identifier ==[c] %@", label, label, label))
        if query.firstMatch.exists {
            query.firstMatch.click()
        } else {
            let description = XCTAttachment(string: window.debugDescription)
            description.name = "pose-controls"
            description.lifetime = .keepAlways
            add(description)
            // Device Hub's visible pose strip on this hosted runner, measured in its window.
            // The workflow checks the real active framebuffer after the interaction.
            let offset = CGVector(dx: label == "Open" ? 0.725 : 0.659, dy: 0.962)
            window.coordinate(withNormalizedOffset: offset).click()
        }
        Thread.sleep(forTimeInterval: 3)
        let after = XCTAttachment(screenshot: window.screenshot())
        after.name = "after-" + label
        after.lifetime = .keepAlways
        add(after)
    }
}
