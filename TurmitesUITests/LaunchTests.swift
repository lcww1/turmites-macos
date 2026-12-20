import XCTest

/// Testing sessions always start from a known world or an embedded fixture.
/// They bypass session restoration and autosave and override launch speed.
/// Keep the testing arguments on every launch to protect local experiments.
final class LaunchTests: XCTestCase {
    private static let testingSession = [
        "-TurmitesTestingSession", "YES", "-tourInvitationDismissed", "YES",
    ]

    /// A v3 document with its saved state: Langton's vant at step 11,200
    /// (the scratch generator's `A-rl-11200-state`), shipped as a fixture.
    private func savedStateDocumentArgument() throws -> [String] {
        let url = try XCTUnwrap(
            Bundle(for: LaunchTests.self).url(forResource: "rl-11200-state", withExtension: "turmite"),
            "the fixture is a resource of the UI test bundle")
        return ["-TurmitesTestingDocument", try Data(contentsOf: url).base64EncodedString()]
    }

    /// A v3 document whose state is step 0: Langton's vant before its first
    /// step (the generator's `rl-0-state`), shipped as a fixture.
    private func stepZeroStateDocumentArgument() throws -> [String] {
        let url = try XCTUnwrap(
            Bundle(for: LaunchTests.self).url(forResource: "rl-0-state", withExtension: "turmite"),
            "the fixture is a resource of the UI test bundle")
        return ["-TurmitesTestingDocument", try Data(contentsOf: url).base64EncodedString()]
    }

    /// The inspector's tab row fits its panel whatever the SDK's control
    /// metrics (author report from the Mac mini, built against the macOS 27
    /// SDK: the five segments outgrew the 340 pt panel and overflowed both
    /// edges — "Rule" over the canvas, "View" cut off by the window). Every
    /// tab button lies inside the window and to the right of the canvas.
    @MainActor
    func testInspectorTabRowFitsItsPanel() throws {
        let app = XCUIApplication()
        app.launchArguments = Self.testingSession
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let lab = window.staticTexts["Lab"].firstMatch
        if lab.waitForExistence(timeout: 5) { lab.click() }
        let canvas = window.descendants(matching: .any)["Simulation canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "the canvas is an accessibility element")
        if !window.radioButtons["View"].firstMatch.exists {
            let toggle = window.buttons["Show or hide the inspector"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "inspector toggle")
            toggle.click()
        }
        let windowFrame = window.frame
        let canvasFrame = canvas.frame
        for title in ["Rule", "World", "Measure", "Log", "View"] {
            let tab = window.radioButtons[title].firstMatch
            XCTAssertTrue(tab.waitForExistence(timeout: 5), "tab \(title)")
            let frame = tab.frame
            XCTAssertTrue(
                frame.minX >= canvasFrame.maxX - 1 && frame.maxX <= windowFrame.maxX + 1,
                "tab \(title) lies inside the panel: \(frame) against canvas \(canvasFrame), window \(windowFrame)")
            XCTAssertTrue(tab.isHittable, "tab \(title) is hittable")
        }
    }

    /// A state saved at step 0 holds no ink, and framing it fitted the
    /// track's one home cell: 128 px/cell on every relaunch of a paused
    /// fresh world (author report, 2026-10-08). It opens at the default zoom
    /// now — pinned through the document path, with the default fixed by an
    /// argument-domain default so the author's own Settings value cannot
    /// leak into the measurement (24, not the built-in 16, so the framing
    /// provably goes through the setting).
    @MainActor
    func testAStateSavedAtStepZeroOpensAtTheDefaultZoom() throws {
        let app = XCUIApplication()
        app.launchArguments =
            Self.testingSession + ["-defaultZoomPixelsPerCell", "24"]
            + (try stepZeroStateDocumentArgument())
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let lab = window.staticTexts["Lab"].firstMatch
        if lab.waitForExistence(timeout: 5) { lab.click() }
        // The document is open: the title bar's subtitle names it.
        let subtitle = window.staticTexts.matching(
            NSPredicate(format: "value BEGINSWITH 'rl-0-state' OR label BEGINSWITH 'rl-0-state'")
        ).firstMatch
        XCTAssertTrue(subtitle.waitForExistence(timeout: 15), "the fixture document is open")
        let field = window.textFields.matching(
            NSPredicate(format: "placeholderValue == 'px/cell' OR label == 'px/cell'")
        ).firstMatch
        if !field.exists {
            let toggle = window.buttons["Show or hide the inspector"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "inspector toggle")
            toggle.click()
        }
        let viewTab = window.radioButtons["View"].firstMatch
        XCTAssertTrue(viewTab.waitForExistence(timeout: 5), "inspector View tab")
        viewTab.click()
        XCTAssertTrue(field.waitForExistence(timeout: 5), "zoom field")
        // The framing lands after the state's first pull: wait for it.
        let framed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == '24'"), object: field)
        XCTAssertEqual(
            XCTWaiter().wait(for: [framed], timeout: 10), .completed,
            "a fresh world frames at the default zoom, not its home cell filling the window: \(field.value ?? "")")
    }

    @MainActor
    func testAppLaunchesToFourSectionShell() throws {
        let app = XCUIApplication()
        app.launchArguments = Self.testingSession
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
    }

    /// The CGImage software fallback (§5.3), forced through its documented
    /// switch: launches, survives the four sections and the view modes it
    /// offers (fix phase Batch 4, review F307 — the path had no coverage).
    @MainActor
    func testSoftwareFallbackLaunchesAndSwitchesSections() throws {
        let app = XCUIApplication()
        app.launchArguments = Self.testingSession + ["-TurmitesForceSoftwareRenderer", "YES"]
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        for section in ["Learn", "Library", "Survey", "Lab"] {
            let row = window.staticTexts[section].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), "sidebar row \(section)")
            row.click()
        }
        // The fallback draws Symbols and Track; Truchet is withheld without Metal.
        let track = window.radioButtons["Track"].firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 5), "view-mode picker")
        track.click()
        XCTAssertFalse(window.radioButtons["Truchet"].exists)
        window.radioButtons["Symbols"].firstMatch.click()
        XCTAssertTrue(window.exists)
    }

    /// The canvas gesture path (author report after document format v3):
    /// an ⌥-scroll over the canvas zooms — the View tab's zoom field follows
    /// the camera within a moment — and a plain scroll pans without error.
    @MainActor
    func testCanvasZoomsWithOptionScroll() throws {
        let app = XCUIApplication()
        // The first-launch world starts at Settings' default zoom (an
        // argument-domain default here, so the author's own value cannot
        // leak in; 24 is not the built-in 16, so the setting is exercised —
        // capped pass of the camera change).
        app.launchArguments = Self.testingSession + ["-defaultZoomPixelsPerCell", "24"]
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let lab = window.staticTexts["Lab"].firstMatch
        if lab.waitForExistence(timeout: 5) { lab.click() }
        let canvas = window.descendants(matching: .any)["Simulation canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "the canvas is an accessibility element")
        // The zoom readout lives in the inspector's View tab.
        let field = window.textFields.matching(
            NSPredicate(format: "placeholderValue == 'px/cell' OR label == 'px/cell'")
        ).firstMatch
        if !field.exists {
            let toggle = window.buttons["Show or hide the inspector"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "inspector toggle")
            toggle.click()
        }
        let viewTab = window.radioButtons["View"].firstMatch
        XCTAssertTrue(viewTab.waitForExistence(timeout: 5), "inspector View tab")
        viewTab.click()
        XCTAssertTrue(field.waitForExistence(timeout: 5), "zoom field")
        let before = field.value as? String ?? ""
        XCTAssertEqual(before, "24", "the first-launch world starts at Settings' default zoom")
        canvas.hover()
        XCUIElement.perform(withKeyModifiers: .option) {
            canvas.scroll(byDeltaX: 0, deltaY: 60)
        }
        let zoomed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != %@", before), object: field)
        XCTAssertEqual(
            XCTWaiter().wait(for: [zoomed], timeout: 5), .completed,
            "⌥-scroll over the canvas zooms: \(before) → \(field.value ?? "")")
        // A plain scroll pans; the app stays responsive.
        canvas.scroll(byDeltaX: 40, deltaY: 0)
        canvas.scroll(byDeltaX: -40, deltaY: 0)
        XCTAssertTrue(window.exists)
    }

    /// Zoom latency while the world runs (author report: pan and zoom
    /// unusable mid-run, from a RESTORED state): the fixture document's
    /// saved state — Langton's vant at step 11,200 — is installed at
    /// launch and set running at Max, then ten ⌥-scrolls over the canvas
    /// must each move the View tab's zoom readout within a moment; the
    /// per-step times are printed for the record.
    @MainActor
    func testCanvasZoomIsPromptWhileRunning() throws {
        let app = XCUIApplication()
        app.launchArguments = Self.testingSession + (try savedStateDocumentArgument())
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let lab = window.staticTexts["Lab"].firstMatch
        if lab.waitForExistence(timeout: 5) { lab.click() }
        let canvas = window.descendants(matching: .any)["Simulation canvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 5), "the canvas is an accessibility element")
        // The saved state landed: the transport bar's step counter reads
        // 11,200 (the canvas's own summary is exposed only to VoiceOver —
        // reading it per tick made the follow glide jumpy, an author round).
        // A SwiftUI Text reaches the hierarchy as a StaticText whose VALUE
        // is the string and whose label is empty (the author's run's
        // hierarchy dump); the grouping separator follows the locale.
        let counter = window.staticTexts.matching(
            NSPredicate(format: "value MATCHES '11[,. ]?200' OR label MATCHES '11[,. ]?200'")
        ).firstMatch
        XCTAssertTrue(
            counter.waitForExistence(timeout: 15),
            "the fixture's saved state (step 11,200) is installed and shown by the step counter")
        // The premise of the measurement is an unthrottled run.
        let max = window.checkBoxes["Max"].firstMatch
        XCTAssertTrue(max.waitForExistence(timeout: 5), "the transport bar's Max toggle")
        let maxOn = (max.value as? Int == 1) || (max.value as? Bool == true) || (max.value as? String == "1")
        XCTAssertTrue(maxOn, "a testing session runs at Max (value \(String(describing: max.value)))")
        let field = window.textFields.matching(
            NSPredicate(format: "placeholderValue == 'px/cell' OR label == 'px/cell'")
        ).firstMatch
        if !field.exists {
            let toggle = window.buttons["Show or hide the inspector"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "inspector toggle")
            toggle.click()
        }
        let viewTab = window.radioButtons["View"].firstMatch
        XCTAssertTrue(viewTab.waitForExistence(timeout: 5), "inspector View tab")
        viewTab.click()
        XCTAssertTrue(field.waitForExistence(timeout: 5), "zoom field")
        let run = window.buttons["Run"].firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 5), "transport Run button")
        run.click()
        XCTAssertTrue(window.buttons["Pause"].firstMatch.waitForExistence(timeout: 5), "the world runs")
        canvas.hover()
        var seconds: [Double] = []
        for i in 0..<10 {
            let before = field.value as? String ?? ""
            let start = Date()
            XCUIElement.perform(withKeyModifiers: .option) {
                canvas.scroll(byDeltaX: 0, deltaY: i % 2 == 0 ? 60 : -60)
            }
            let zoomed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value != %@", before), object: field)
            let outcome = XCTWaiter().wait(for: [zoomed], timeout: 3)
            seconds.append(Date().timeIntervalSince(start))
            XCTAssertEqual(outcome, .completed, "zoom step \(i) moved the readout (was \(before))")
        }
        // XCTest's own synthesis and one-second predicate poll cost ~1.4 s a
        // step (measured: a paused zoom takes the same); a step past 3 s is
        // the app, not the harness.
        print("ZOOM-WHILE-RUNNING seconds per step:", seconds.map { String(format: "%.2f", $0) })
        XCTAssertLessThan(seconds.max() ?? 99, 3, "each zoom step registers within a moment: \(seconds)")
        window.buttons["Pause"].firstMatch.click()
    }
}

extension LaunchTests {
    @MainActor
    func testSymbolColoursPreviewCommitCancelAndReset() throws {
        let app = XCUIApplication()
        app.launchArguments = Self.testingSession + (try savedStateDocumentArgument())
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let view = window.radioButtons["View"].firstMatch
        if !view.exists { window.buttons["Show or hide the inspector"].firstMatch.click() }
        XCTAssertTrue(view.waitForExistence(timeout: 5))
        view.click()
        let edit = window.buttons["editSymbolColours"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.click()
        let field = app.textFields["symbolHex-1"].firstMatch
        let done = app.buttons["commitColours"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "#211F1C")
        let counts = app.staticTexts["colourCounts"].firstMatch
        XCTAssertEqual(counts.value as? String, "0 custom · 2 automatic")
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("zzzzzz")
        XCTAssertFalse(done.isEnabled)
        field.typeKey("a", modifierFlags: .command)
        field.typeText("0072B2")
        XCTAssertTrue(done.isEnabled)
        XCTAssertEqual(counts.value as? String, "1 custom · 1 automatic")
        let base = app.popUpButtons["colourBase"].firstMatch
        base.click()
        app.menuItems["Terminal"].firstMatch.click()
        XCTAssertEqual(app.textFields["symbolHex-0"].firstMatch.value as? String, "#0D120D")
        XCTAssertEqual(counts.value as? String, "1 custom · 1 automatic")
        XCTAssertEqual(field.value as? String, "0072B2")
        base.click()
        app.menuItems["Paper"].firstMatch.click()
        done.click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        edit.click()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "#0072B2")
        app.buttons["resetColour-1"].firstMatch.click()
        XCTAssertEqual(field.value as? String, "#211F1C")
        app.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        edit.click()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "#0072B2")
        app.buttons["resetAllColours"].firstMatch.click()
        done.click()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["All automatic"].firstMatch.waitForExistence(timeout: 5))
    }
}
