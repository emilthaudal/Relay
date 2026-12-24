//
//  HealthAccessTests.swift
//  RelayUITests
//
//  Answers iOS's Health permission sheet in a simulator, which no command can do.
//

import XCTest

final class HealthAccessTests: XCTestCase {
    @MainActor
    func testAllowHealthAccess() {
        let app = XCUIApplication()
        app.launchArguments = ["-relay-health-access"]
        app.launch()

        // Health takes a while to answer on a simulator's first boot.
        let selectAll = app.cells["UIA.Health.AuthSheet.AllCategoryButton"]
        XCTAssert(selectAll.waitForExistence(timeout: 120), "no Health sheet appeared")
        selectAll.tap()
        let next = app.staticTexts["Continue"]
        let allData = app.staticTexts["All Recorded Data and Future Data"]
        // A tap while the list is still scrolling only stops the scrolling, so try until the page changes.
        for _ in 0..<15 where !allData.waitForExistence(timeout: 2) {
            if next.isHittable { next.tap() } else { app.swipeUp(velocity: .fast) }
        }
        allData.tap()
        app.buttons["Allow"].tap()
        XCTAssert(app.buttons["Allow"].waitForNonExistence(timeout: 30), app.debugDescription)
        XCTAssert(app.buttons["Get Started"].isHittable, "a Health sheet is still open")
    }
}
