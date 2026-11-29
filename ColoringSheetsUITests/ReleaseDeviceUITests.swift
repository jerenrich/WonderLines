import XCTest
final class ReleaseDeviceUITests: XCTestCase {
    @MainActor private func capture(_ name: String, app: XCUIApplication) {
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = name; screen.lifetime = .keepAlways; add(screen)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + " UI tree"; tree.lifetime = .keepAlways; add(tree)
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) {
        for _ in 0..<6 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            app.swipeDown()
        }
        XCTAssertTrue(element.isHittable)
    }
    @MainActor private func tapVisible(_ query: XCUIElementQuery) throws {
        let elements = query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        try XCTUnwrap(elements.first, "No visible matching control").tap()
    }
    @MainActor private func action(_ title: String, app: XCUIApplication) {
        if !app.buttons[title].isHittable { app.buttons["sheetActions"].tap() }
        app.buttons[title].tap()
    }
    @MainActor func testInspectInstalledWonderLines() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["WONDERLINES_DEVICE_VERIFICATION"] == "build13-one-batch" else {
            throw XCTSkip("Requires explicit physical Release verification")
        }
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        capture("Installed Wonder Lines inspection", app: app)
    }
    @MainActor func testReleaseGenerationAndLifecycle() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["WONDERLINES_DEVICE_VERIFICATION"] == "build13-one-batch" else {
            throw XCTSkip("Requires explicit bounded live check")
        }
        let claim = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("build13-one-batch.claim")
        guard !FileManager.default.fileExists(atPath: claim.path) else { throw XCTSkip("Batch already claimed; use export-only test") }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 10))
        capture("00 before Settings", app: app)
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.isHittable, "The device must remain unlocked for physical UI verification")
        settings.tap()
        capture("00 after Settings", app: app)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        // Revoking sharing pauses future requests without deleting the account/gallery.
        let withdraw = app.buttons["withdrawConsent"]
        reveal(app.buttons["deleteAccount"], app: app)
        if withdraw.exists {
            reveal(withdraw, app: app)
            withdraw.tap()
            try tapVisible(app.buttons.matching(NSPredicate(format: "label == %@", "Withdraw consent")))
        }
        let policy = app.buttons["privacyPolicy"]
        reveal(policy, app: app); policy.tap()
        let home = app.webViews.links["Wonder Lines home"]
        XCTAssertTrue(home.waitForExistence(timeout: 35))
        home.tap()
        XCTAssertTrue(app.alerts["Link unavailable here"].waitForExistence(timeout: 5))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(home.exists)
        capture("01 restricted privacy document", app: app)
        app.buttons["closePrivacyPolicy"].tap()
        app.buttons["Done"].tap()
        let subject = app.descendants(matching: .any).matching(identifier: "subject").firstMatch
        if !subject.isHittable, app.buttons["editDescription"].exists { app.buttons["editDescription"].tap() }
        XCTAssertTrue(subject.waitForExistence(timeout: 5))
        subject.tap()
        if app.buttons["clearDescription"].exists { app.buttons["clearDescription"].tap(); subject.tap() }
        else if let value = subject.value as? String, !value.hasPrefix("Describe your") {
            subject.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        subject.typeText("A friendly dinosaur riding a bicycle on the moon")
        if app.buttons["dismissKeyboard"].exists { app.buttons["dismissKeyboard"].tap() }
        app.buttons["generate"].tap()
        XCTAssertTrue(app.buttons["cancelAIConsent"].waitForExistence(timeout: 6))
        app.buttons["cancelAIConsent"].tap()
        XCTAssertFalse(app.staticTexts["generationProgress"].exists)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["generate"].waitForExistence(timeout: 10))
        app.buttons["generate"].tap()
        let question = app.staticTexts["parentalGateQuestion"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        let numbers = question.label.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
        XCTAssertEqual(numbers.count, 2)
        let answer = app.textFields["parentalGateAnswer"]
        answer.tap(); answer.typeText(String(numbers[0] * numbers[1]))
        let hideKeyboard = app.buttons["Hide keyboard"]
        if hideKeyboard.exists && hideKeyboard.isHittable { hideKeyboard.tap() }
        let next = app.buttons["parentalGateContinue"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: next)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed)
        reveal(next, app: app)
        var previous = next.frame
        var stableSamples = 0
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.3)
            let current = next.frame
            stableSamples = current == previous ? stableSamples + 1 : 0
            previous = current
            if stableSamples >= 3 && next.isHittable { break }
        }
        next.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let agree = app.buttons["agreeToAI"]
        reveal(agree, app: app)
        capture("02 real sharing consent", app: app)
        try Data("claimed before live acceptance".utf8).write(to: claim, options: .withoutOverwriting)
        agree.tap()
        let progress = app.staticTexts["generationProgress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: progress)
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 240), .completed)
        XCTAssertTrue(app.images["sheetPreview"].exists, "Generation must return a real image")
        XCTAssertFalse(app.buttons["failureDiagnostics"].exists)
        capture("03 generated after background resume", app: app)
        if app.buttons["nextSheet"].isEnabled { app.buttons["nextSheet"].tap() }
        let position = app.staticTexts["sheetPosition"].label
        app.terminate(); app.launch()
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["sheetPosition"].label, position)
        XCTAssertFalse(app.buttons["cancelAIConsent"].exists)
        capture("04 gallery retained after termination", app: app)
    }
    @MainActor func testExportExistingGallery() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["WONDERLINES_DEVICE_VERIFICATION"] == "build13-one-batch" else {
            throw XCTSkip("Requires explicit physical export verification")
        }
        let app = XCUIApplication()
        app.terminate()
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 10), "Export-only check sends no generation")
        capture("05 existing gallery", app: app)
        action("Save to Photos", app: app)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let denied = system.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@ OR label == %@", "kTCCServicePhotosAdd-deny-button", "Don’t Allow", "Don't Allow"))
        XCTAssertTrue(denied.firstMatch.waitForExistence(timeout: 8))
        let denyFrame = denied.firstMatch.frame
        system.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: denyFrame.midX, dy: denyFrame.midY)).tap()
        XCTAssertTrue(app.staticTexts["Photos access is off. Allow Wonder Lines to add photos in Settings, then try again."].waitForExistence(timeout: 8))
        capture("06 Photos permission denied safely", app: app)
        app.alerts.buttons["OK"].tap()
        app.terminate()
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 10))
        action("Save to Photos", app: app)
        let saved = app.staticTexts["The coloring sheet is now in your Photos library."]
        for _ in 0..<12 {
            if saved.exists { break }
            let allow = system.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@ OR label == %@ OR label == %@", "kTCCServicePhotosAdd-allow-button", "Allow Photos to Be Added", "Allow", "Add Photos Only")).firstMatch
            if allow.exists {
                let frame = allow.frame
                system.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
            }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        capture("06 saved to Photos", app: app)
        app.alerts.buttons["OK"].tap()
        action("Share", app: app)
        Thread.sleep(forTimeInterval: 2)
        capture("07 share presentation", app: app)
        let closes = app.buttons.matching(NSPredicate(format: "label == 'Close' OR label == 'Cancel'"))
        if closes.allElementsBoundByIndex.contains(where: { $0.isHittable }) { try tapVisible(closes) }
        else { app.swipeDown() }
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 6))
        action("Print", app: app)
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 8))
        capture("08 print presentation", app: app)
        try tapVisible(app.buttons.matching(NSPredicate(format: "label == 'Cancel'")))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 6))
        capture("09 landscape layout", app: app)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 6))
        action("Report sheet", app: app)
        XCTAssertTrue(app.buttons["sendSheetReport"].waitForExistence(timeout: 5))
        capture("10 reporting controls", app: app)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.images["sheetPreview"].exists)
        app.terminate(); app.launch()
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 10))
        capture("11 exported gallery retained", app: app)
    }

    /// Continue the device check after policy/withdrawal/cancel checks have
    /// already passed, without spending another minute repeating those steps.
    @MainActor func testFinishReleaseGenerationAndLifecycle() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["WONDERLINES_DEVICE_VERIFICATION"] == "build13-resume-one-batch" else {
            throw XCTSkip("Set WONDERLINES_DEVICE_VERIFICATION=build13-resume-one-batch after the pre-generation checks")
        }
        let claim = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("build13-resume-one-batch.claim")
        guard !FileManager.default.fileExists(atPath: claim.path) else { throw XCTSkip("Resume batch already claimed") }
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["generate"].waitForExistence(timeout: 10))
        // An installed app with consent can generate immediately from this tap.
        try Data("claimed before triggering live generation".utf8).write(to: claim, options: .withoutOverwriting)
        app.buttons["generate"].tap()
        let question = app.staticTexts["parentalGateQuestion"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        let numbers = question.label.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
        XCTAssertEqual(numbers.count, 2)
        let answer = app.textFields["parentalGateAnswer"]
        answer.tap(); answer.typeText(String(numbers[0] * numbers[1]))
        let hide = app.buttons["Hide keyboard"]
        if hide.exists && hide.isHittable { hide.tap() }
        Thread.sleep(forTimeInterval: 1)
        let next = app.buttons["parentalGateContinue"]
        capture("12 iPad gate before scrolling", app: app)
        reveal(next, app: app)
        XCTAssertTrue(next.isHittable)
        next.tap()
        let agree = app.buttons["agreeToAI"]
        reveal(agree, app: app)
        capture("12 actual iPad sharing notice", app: app)
        agree.tap()
        let progress = app.staticTexts["generationProgress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1)
        app.activate()
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: progress)
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 240), .completed)
        XCTAssertTrue(app.images["sheetPreview"].exists)
        XCTAssertFalse(app.buttons["failureDiagnostics"].exists)
        capture("13 iPad real generated gallery", app: app)
        app.terminate(); app.launch()
        XCTAssertTrue(app.images["sheetPreview"].waitForExistence(timeout: 10))
        capture("14 iPad gallery restored", app: app)
    }
}
