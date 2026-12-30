import XCTest

final class CastDeviceConfirmationUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func makeDeepLinkURL(
        url: String,
        title: String,
        deviceId: String? = nil,
        deviceName: String? = nil
    ) throws -> URL {
        var payload: [String: Any] = [
            "url": url,
            "title": title,
            "contentType": "application/x-mpegurl",
            "resolution": "1080p",
            "duration": 1440
        ]
        if let deviceId { payload["deviceId"] = deviceId }
        if let deviceName { payload["deviceName"] = deviceName }
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let b64 = jsonData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return try XCTUnwrap(URL(string: "safaricast://cast?p=\(b64)"))
    }

    func testUnconfirmedDeepLinkOpensConfirmationSheetRequiresExplicitSelectionAndCancelsCleanly() throws {
        let app = XCUIApplication()
        app.launch()

        let deepURL = try makeDeepLinkURL(
            url: "https://cdn.example/integration-unconfirmed.m3u8",
            title: "Integration Test Movie"
        )
        app.open(deepURL)

        let navBar = app.navigationBars["Cast to Device"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 5), "Unconfirmed deep link must present ConfirmCastDeviceSheet")
        XCTAssertTrue(app.staticTexts["Integration Test Movie"].waitForExistence(timeout: 2))

        let confirmBtn = app.buttons["confirmCastDevice.confirmButton"]
        XCTAssertTrue(confirmBtn.waitForExistence(timeout: 2))
        if confirmBtn.label == "Select a Device" {
            XCTAssertFalse(confirmBtn.isEnabled, "Confirm button must be disabled when no last-used device is available")
        } else {
            XCTAssertTrue(confirmBtn.label.hasPrefix("Cast to "), "Pre-selected confirm button should show the last-used TV name")
            XCTAssertTrue(confirmBtn.isEnabled, "Pre-selected last-used TV must enable Confirm immediately")
        }

        let sharePlayOption = app.buttons["confirmCastDevice.sharePlayOption"]
        XCTAssertTrue(sharePlayOption.waitForExistence(timeout: 2))
        sharePlayOption.tap()

        XCTAssertTrue(confirmBtn.isEnabled, "Selecting SharePlay must enable the Confirm button")
        XCTAssertEqual(confirmBtn.label, "Watch with SharePlay")

        let cancelBtn = app.buttons["confirmCastDevice.cancelButton"]
        cancelBtn.tap()

        let dismissed = NSPredicate(format: "exists == false")
        expectation(for: dismissed, evaluatedWith: navBar)
        waitForExpectations(timeout: 5)
    }

    func testCastLinkSheetTransitionsCleanlyToConfirmationSheetAndConfirmsSharePlay() throws {
        let app = XCUIApplication()
        app.launch()

        let openLinkBtn = app.buttons["Cast a Video Link"]
        XCTAssertTrue(openLinkBtn.waitForExistence(timeout: 5))
        openLinkBtn.tap()

        let urlField = app.textFields["castLink.urlField"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 3))
        urlField.tap()
        urlField.typeText("https://cdn.example/integration-pasted.m3u8")

        let submitBtn = app.buttons["castLink.openButton"]
        XCTAssertTrue(submitBtn.isEnabled)
        submitBtn.tap()

        // Verifies CastLinkSheet dismisses and ConfirmCastDeviceSheet presents cleanly with zero UIKit sheet collision
        let navBar = app.navigationBars["Cast to Device"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 5), "Pasting a link in CastLinkSheet must transition cleanly to ConfirmCastDeviceSheet")
        XCTAssertTrue(app.staticTexts["integration-pasted.m3u8"].waitForExistence(timeout: 2))

        let confirmBtn = app.buttons["confirmCastDevice.confirmButton"]
        XCTAssertTrue(confirmBtn.waitForExistence(timeout: 2))
        if confirmBtn.label == "Select a Device" {
            XCTAssertFalse(confirmBtn.isEnabled)
        } else {
            XCTAssertTrue(confirmBtn.isEnabled)
        }

        app.buttons["confirmCastDevice.sharePlayOption"].tap()
        XCTAssertTrue(confirmBtn.isEnabled)
        XCTAssertEqual(confirmBtn.label, "Watch with SharePlay")
        confirmBtn.tap()

        let dismissed = NSPredicate(format: "exists == false")
        expectation(for: dismissed, evaluatedWith: navBar)
        waitForExpectations(timeout: 5)

        // Player stage should now be expanded with the Back navigation button
        XCTAssertTrue(app.buttons["Back"].waitForExistence(timeout: 5))
    }

    func testConfirmedTVDeepLinkSkipsConfirmationSheetAndTargetsConfirmedTV() throws {
        let app = XCUIApplication()
        app.launch()

        let deepURL = try makeDeepLinkURL(
            url: "https://cdn.example/integration-living-room.m3u8",
            title: "Living Room Show",
            deviceId: "tv-living-integration",
            deviceName: "Living Room TV"
        )
        app.open(deepURL)

        // Already confirmed in browser -> must NOT present ConfirmCastDeviceSheet
        let confirmNavBar = app.navigationBars["Cast to Device"]
        XCTAssertFalse(confirmNavBar.waitForExistence(timeout: 2), "Browser-confirmed TV must not show a redundant confirmation sheet")

        XCTAssertTrue(app.staticTexts["Living Room Show"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts["Finding Living Room TV on Wi-Fi..."].waitForExistence(timeout: 5),
            "Confirmed TV deep link must target the confirmed TV directly"
        )
    }
}
