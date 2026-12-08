import AppKit
import XCTest

final class DiskScopeUITests: XCTestCase {
    @MainActor
    func testLiveSSHConnectAndScanFolder() throws {
        guard let host = ProcessInfo.processInfo.environment["DISKSCOPE_TEST_SSH_HOST"],
              let path = ProcessInfo.processInfo.environment["DISKSCOPE_TEST_SSH_PATH"] else {
            throw XCTSkip("Set the remote host and folder environment variables to run the live SSH test.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["Connect to SSH Host…"].click()
        let input = app.textFields["ssh-host-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        if input.value as? String != host {
            input.click()
            input.typeKey("a", modifierFlags: .command)
            input.typeText(host)
        }
        app.buttons["Connect"].click()
        let volume = volumeUsageLabel(in: app, identifier: "ssh-volume")
        XCTAssertTrue(volume.waitForExistence(timeout: 20), app.debugDescription)

        let menu = app.descendants(matching: .any)["ssh-actions"].firstMatch
        XCTAssertTrue(menu.exists, app.debugDescription)
        menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.menuItems["Choose Remote Folder…"].click()
        let folder = app.textFields["ssh-folder-input"]
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.click()
        folder.typeText(path)
        app.buttons["Scan"].click()

        XCTAssertTrue(app.outlines["results-table"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(app.staticTexts["folder-title"].value as? String, path)
        XCTAssertTrue(app.buttons["Copy Remote Path"].exists)
    }

    @MainActor
    func testChooseFolderSortAndNavigate() throws {
        continueAfterFailure = false
        let manager = FileManager.default
        let fixture = manager.temporaryDirectory
            .appendingPathComponent("DiskScope-UI-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let nested = fixture.appendingPathComponent("Nested", isDirectory: true)
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: fixture) }
        try Data(repeating: 7, count: 100_000).write(to: nested.appendingPathComponent("Reveal me.txt"))
        for size in 1...65 {
            let name = String(format: "Item %02d.txt", size)
            try Data(repeating: 0, count: size).write(to: fixture.appendingPathComponent(name))
        }

        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(volumeUsageLabel(in: app, identifier: "startup-volume").waitForExistence(timeout: 10))
        app.buttons["Choose Folder…"].click()

        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(fixture.path)
        app.typeKey(.return, modifierFlags: [])
        let scan = app.buttons["Scan"].firstMatch
        XCTAssertTrue(scan.waitForExistence(timeout: 5), app.debugDescription)
        scan.click()
        app.activate()

        let table = app.outlines["results-table"]
        XCTAssertTrue(table.waitForExistence(timeout: 10), app.debugDescription)
        let capMessage = NSPredicate(format: "value == %@", "Showing the 50 largest of 65 direct files.")
        XCTAssertTrue(app.staticTexts.matching(capMessage).firstMatch.exists)
        let rows = table.descendants(matching: .outlineRow)
        let nestedName = NSPredicate(format: "value == %@", "Nested")
        let nestedRow = rows.containing(nestedName).firstMatch
        XCTAssertTrue(nestedRow.exists, table.debugDescription)
        XCTAssertTrue(rows.firstMatch.staticTexts.matching(nestedName).firstMatch.exists)

        let nameHeader = table.buttons["Name"].firstMatch
        XCTAssertTrue(nameHeader.exists, table.debugDescription)
        let headerPoint = nameHeader.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
        headerPoint.click()
        let firstName = NSPredicate(format: "value == %@", "Item 16.txt")
        XCTAssertTrue(rows.firstMatch.staticTexts.matching(firstName).firstMatch.exists)
        let lastName = NSPredicate(format: "value == %@", "Item 65.txt")
        let lastRow = rows.containing(lastName).firstMatch
        XCTAssertFalse(table.frame.intersects(lastRow.frame))
        let tablePoint = table.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
        tablePoint.scroll(byDeltaX: 0, deltaY: -1_500)
        XCTAssertTrue(table.frame.intersects(lastRow.frame))

        tablePoint.scroll(byDeltaX: 0, deltaY: 1_500)
        headerPoint.click()
        let rowPoint = nestedRow.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        rowPoint.doubleClick()
        let title = app.staticTexts["folder-title"]
        XCTAssertEqual(title.value as? String, "Nested")
        app.buttons["Up"].click()
        XCTAssertEqual(title.value as? String, fixture.lastPathComponent)

        rowPoint.click()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(title.value as? String, "Nested")
        let fileName = NSPredicate(format: "value == %@", "Reveal me.txt")
        let fileRow = rows.containing(fileName).firstMatch
        XCTAssertTrue(fileRow.exists)
        fileRow.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).doubleClick()
        let finder = NSPredicate { _, _ in
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        }
        let activated = XCTNSPredicateExpectation(predicate: finder, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [activated], timeout: 5), .completed)
    }

    @MainActor
    private func volumeUsageLabel(in app: XCUIApplication, identifier: String) -> XCUIElement {
        let usage = NSPredicate(format: "value MATCHES %@", #".+ free out of .+ \(\d+\s*%\)"#)
        return app.staticTexts.matching(identifier: identifier).matching(usage).firstMatch
    }
}
