import Foundation
import XCTest

@MainActor
final class DuoPoseTests: XCTestCase {
    let fixture = "com.shinycomputers.contextpanel.screenshots.contextpanelcompanion"

    func testFoldWhileViewingTheSameAccount() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let id = try XCTUnwrap(env["DUO_UDID"])
        let output = URL(fileURLWithPath: try XCTUnwrap(env["DUO_OUTPUT"]))
        let host = XCUIApplication(bundleIdentifier: try XCTUnwrap(env["DUO_HUB_ID"]))
        func note(_ text: String) {
            XCTContext.runActivity(named: text) { _ in }
        }
        note("Configured host UI test for \(id), Device Hub state \(host.state.rawValue)")

        func saveTree(_ name: String) throws {
            let tree = host.debugDescription
            let attachment = XCTAttachment(string: tree)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            try tree.write(to: output.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
        func simctl(_ args: [String]) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["simctl"] + args
            let stdout = Pipe()
            p.standardOutput = stdout
            try p.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " "))
            return String(decoding: data, as: UTF8.self)
        }
        func button(_ label: String) -> XCUIElement {
            host.buttons.matching(NSPredicate(format: "label ==[c] %@ OR title ==[c] %@ OR identifier ==[c] %@", label, label, label)).firstMatch
        }
        func pose(_ label: String) throws {
            let control = button(label)
            if !control.waitForExistence(timeout: 8) {
                let row = host.descendants(matching: .any).matching(identifier: "TableRow.Device." + id).firstMatch
                if row.exists { row.click() }
            }
            try saveTree("controls-" + label)
            XCTAssertTrue(control.waitForExistence(timeout: 20), "Missing Device Hub pose control " + label)
            if control.isEnabled { control.click() }
            Thread.sleep(forTimeInterval: 4)
        }
        func capture(_ name: String, display: Int) throws {
            try saveTree(name)
            _ = try simctl(["io", id, "screenshot", "--display=\(display)", output.appendingPathComponent(name + ".png").path])
        }

        if host.state == .notRunning { host.activate() }
        try saveTree("initial")
        try pose("Closed")
        let overview = try simctl(["launch", id, fixture])
        XCTAssertTrue(overview.contains(fixture))
        Thread.sleep(forTimeInterval: 5)
        try capture("01-folded-overview", display: 1)
        try pose("Open")
        try capture("02-open-overview", display: 3)
        // Use the repository's seeded native detail route, then change only the hinge.
        _ = try simctl(["terminate", id, fixture])
        let detail = try simctl(["launch", id, fixture, "--screenshot-detail"])
        Thread.sleep(forTimeInterval: 4)
        try capture("03-open-detail", display: 3)
        try pose("Closed")
        try capture("04-folded-detail", display: 1)
        try pose("Open")
        try capture("05-reopened-detail", display: 3)
        let processes = try simctl(["spawn", id, "launchctl", "list"])
        let pid = try XCTUnwrap(detail.split(separator: ":").last).trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = processes.split(separator: "\n").filter { row in
            row.split(whereSeparator: \.isWhitespace).first.map(String.init) == pid && row.contains(fixture)
        }
        XCTAssertEqual(matching.count, 1, "The selected detail must survive folding in the same app process.")
        try detail.write(to: output.appendingPathComponent("detail-process.txt"), atomically: true, encoding: .utf8)
    }
}
