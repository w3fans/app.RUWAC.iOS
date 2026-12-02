import XCTest

final class SSHDiscoveryNavigationTests: XCTestCase {
    @MainActor
    func testAgentDashboardOpensTheSelectedLivePane() throws {
        let app = try openDashboardPane(username: "dashboard-live")
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(output.waitForExistence(timeout: 12))
        XCTAssertTrue(output.label.hasPrefix("SSH running pane output"))
    }

    @MainActor
    func testSwitchHostsKeepsTheReviewedDashboardPaneAndDraft() throws {
        let app = try openDashboardPane(username: "dashboard-tabs", secondHost: true)
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("unsent agent draft")
        try tapWhenReady(app.buttons["Connection Tabs"])
        try tapWhenReady(app.buttons["open-host-second-fixture"])
        XCTAssertTrue(app.buttons["host-tab-second-fixture"].isSelected)
        XCTAssertTrue(app.buttons["Discover Sessions"].waitForExistence(timeout: 12))
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: draft)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 12), .completed)
        try tapWhenReady(app.buttons["host-tab-ssh-fixture"])
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "unsent agent draft")
        XCTAssertTrue(waitForLabel(app.staticTexts["snapshot-output"], containing: "SSH running pane output"))
    }

    @MainActor
    func testDashboardRequiresRefreshWhenTheSelectedAgentChanges() throws {
        let app = try openDashboardPane(username: "dashboard-replaced")
        XCTAssertTrue(app.staticTexts["This dashboard row changed. Return to Agents and Panes and refresh before opening it."].waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["Send to terminal"].exists)
        XCTAssertFalse(app.staticTexts["snapshot-output"].exists)
    }

    @MainActor
    func testDashboardReconnectRetainsTheDraftWhenTheAgentChanged() throws {
        let fixture = try Fixture.read()
        let app = try openDashboardPane(username: "dashboard-reconnect")
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        draft.tap()
        draft.typeText("review first")
        app.buttons["Reconnect"].tap()
        try signIn(app, password: fixture.password)
        let changed = app.staticTexts["This dashboard row changed. Return to Agents and Panes and refresh before opening it."]
        XCTAssertTrue(changed.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "review first")
        XCTAssertFalse(app.buttons["Send to terminal"].isEnabled)
    }

    @MainActor
    private func openDashboardPane(username: String, secondHost: Bool = false) throws -> XCUIApplication {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: username,
                                    secondHost: secondHost)
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let dashboard = app.buttons["Agents and Panes"]
        XCTAssertTrue(dashboard.waitForExistence(timeout: 12))
        dashboard.tap()
        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        XCTAssertTrue(pane.label.contains("Codex"))
        pane.tap()
        return app
    }

    @MainActor
    func testFirstUseVerifiesThenShowsReadOnlyPaneOutput() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: "", username: "refresh-ui")
        let discover = app.buttons["Discover Sessions"]
        XCTAssertTrue(discover.waitForExistence(timeout: 8))
        discover.tap()
        let fingerprint = app.staticTexts["ssh-fingerprint"]
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 12))
        XCTAssertEqual(fingerprint.label, fixture.fingerprint)
        let approve = app.buttons["Save Fingerprint"]
        XCTAssertFalse(approve.isEnabled)
        let toggle = app.switches["ssh-fingerprint-confirmation"]
        let control = toggle.switches.firstMatch
        if control.exists { control.tap() } else { toggle.tap() }
        XCTAssertTrue(approve.isEnabled)
        approve.tap()

        XCTAssertTrue(discover.waitForExistence(timeout: 8))
        discover.tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        XCTAssertTrue(app.staticTexts["SSH build window"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["SSH shell window"].exists)
        let ended = app.descendants(matching: .any)
            .matching(identifier: "pane_" + String(repeating: "1", count: 32)).firstMatch
        XCTAssertTrue(ended.exists)
        XCTAssertTrue(ended.label.contains("Ended") || (ended.value as? String) == "Ended")
        XCTAssertTrue(app.buttons["Refresh Inventory"].exists)
        let running = app.descendants(matching: .any)
            .matching(identifier: "pane_" + String(repeating: "2", count: 32)).firstMatch
        XCTAssertTrue(running.exists)
        running.tap()
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        XCTAssertTrue(app.staticTexts["Live snapshot · Read-only"].exists)
        let autoRefresh = app.switches["Auto-refresh output"]
        XCTAssertTrue(autoRefresh.waitForExistence(timeout: 8))
        let beforePause = output.label
        let autoRefreshControl = autoRefresh.switches.firstMatch
        if autoRefreshControl.exists { autoRefreshControl.tap() } else { autoRefresh.tap() }
        XCTAssertTrue(waitForReadOnlyCapture(output, after: beforePause))
        let options = app.buttons["inline-terminal-options"]
        options.tap()
        let disableColors = app.buttons["Turn terminal colors off"]
        XCTAssertTrue(disableColors.waitForExistence(timeout: 8))
        disableColors.tap()
        let beforeRefresh = output.label
        app.buttons["Refresh"].tap()
        XCTAssertTrue(waitForReadOnlyCapture(output, after: beforeRefresh))
        options.tap()
        XCTAssertTrue(app.buttons["Turn terminal colors on"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testDictationAppendsOnlyAfterReviewAndStaysWithTheOriginalPane() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "picker-ui",
                                    dictationTranscript: "reviewed words")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let originalSession = app.buttons["a"].firstMatch
        try tapWhenReady(originalSession)
        let originalID = "pane_" + String(repeating: "2", count: 32)
        let pane = app.descendants(matching: .any).matching(identifier: originalID).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()

        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        draft.tap()
        draft.typeText("typed")
        let dictate = app.buttons["Dictate on device"]
        XCTAssertTrue(dictate.waitForExistence(timeout: 8))
        dictate.tap()
        let transcript = app.descendants(matching: .any).matching(identifier: "dictation-transcript").firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 12))
        XCTAssertEqual(transcript.value as? String, "reviewed words")
        XCTAssertEqual(draft.value as? String, "typed")
        XCTAssertFalse(app.buttons["Send to terminal"].isEnabled)

        let sessions = app.buttons["terminal-sessions"]
        sessions.tap()
        let otherWindow = app.buttons["session-terminal-pane_" + String(repeating: "3", count: 32)]
        XCTAssertTrue(otherWindow.waitForExistence(timeout: 18))
        otherWindow.tap()
        XCTAssertTrue(app.navigationBars["SSH shell window"].waitForExistence(timeout: 12))
        XCTAssertFalse(transcript.exists)
        sessions.tap()

        let original = app.buttons["session-terminal-" + originalID]
        XCTAssertTrue(original.waitForExistence(timeout: 12))
        original.tap()
        XCTAssertTrue(transcript.waitForExistence(timeout: 12))
        XCTAssertEqual(transcript.value as? String, "reviewed words")
        let append = app.buttons["Add to Draft"]
        XCTAssertTrue(append.isEnabled)
        append.tap()
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "typed reviewed words"), object: draft)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 12), .completed)
        XCTAssertFalse(transcript.exists)
    }

    @MainActor
    func testSessionsPickerSwitchesExistingWindowsAndKeepsTheOriginalDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "picker-ui")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let originalSession = app.buttons["a"].firstMatch
        try tapWhenReady(originalSession)
        let originalID = "pane_" + String(repeating: "2", count: 32)
        let pane = app.descendants(matching: .any).matching(identifier: originalID).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        draft.tap()
        draft.typeText("keep this with a")

        let sessions = app.buttons["terminal-sessions"]
        sessions.tap()
        let title = app.navigationBars["RUWAC Sessions"]
        XCTAssertTrue(title.waitForExistence(timeout: 12))
        let otherWindow = app.buttons["session-terminal-pane_" + String(repeating: "3", count: 32)]
        XCTAssertTrue(otherWindow.waitForExistence(timeout: 18))
        XCTAssertTrue(app.staticTexts["agents"].exists)
        XCTAssertTrue(app.staticTexts["d"].exists)
        otherWindow.tap()
        XCTAssertTrue(app.navigationBars["SSH shell window"].waitForExistence(timeout: 12))
        XCTAssertFalse(draft.exists)
        sessions.tap()

        let otherSession = app.buttons["session-terminal-pane_" + String(repeating: "8", count: 32)]
        XCTAssertTrue(otherSession.waitForExistence(timeout: 12))
        otherSession.tap()
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "d fixture output"))
        sessions.tap()
        let original = app.buttons["session-terminal-" + originalID]
        XCTAssertTrue(original.waitForExistence(timeout: 12))
        original.tap()
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "keep this with a")
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testRemotePackageMaintenanceWaitsForExplicitApproval() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "package-fixture",
                                    executable: "ruwac")
        let packages = app.buttons["RUWAC Packages"]
        for _ in 0..<2 where !packages.exists { app.swipeUp() }
        try tapWhenReady(packages)
        try signIn(app, password: fixture.password)
        let review = app.buttons["Review Package Maintenance"]
        try tapWhenReady(review)
        try tapWhenReady(app.buttons["Cancel"])
        let receipt = app.staticTexts["RUWAC packages are current (fixture)."]
        XCTAssertFalse(receipt.exists)
        try tapWhenReady(review)
        try tapWhenReady(app.buttons["Maintain RUWAC Packages"])
        XCTAssertTrue(receipt.waitForExistence(timeout: 12))
    }

    @MainActor
    func testNextAndReviewedNewWindowPreserveTheOriginalDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "shell-window")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("unsent window draft")
        let windows = app.buttons["Windows"]
        try tapWhenReady(windows)
        try tapWhenReady(app.buttons["Next Window"])
        XCTAssertTrue(app.navigationBars["SSH shell window"].waitForExistence(timeout: 12))
        try tapWhenReady(windows)
        try tapWhenReady(app.buttons["Next Window"])
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "unsent window draft")
        try tapWhenReady(windows)
        try tapWhenReady(app.buttons["New Window"])
        try tapWhenReady(app.buttons["Open New Window"])
        XCTAssertTrue(waitForLabel(app.staticTexts["snapshot-output"], containing: "Reviewed new shell"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testTerminalKeySettingsSkipEnterReviewAndPreserveDraftReview() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "key-confirmation")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])

        let output = app.staticTexts["snapshot-output"]
        try tapWhenReady(app.buttons["Keys"])
        try tapWhenReady(app.buttons["Terminal Key Confirmations"])
        let settings = app.navigationBars["Terminal Key Confirmations"]
        let enterSetting = app.switches["Confirm Enter"]
        XCTAssertTrue(enterSetting.waitForExistence(timeout: 12))
        let control = enterSetting.switches.firstMatch
        if (enterSetting.value as? String) == "1" {
            if control.exists { try tapWhenReady(control) } else { try tapWhenReady(enterSetting) }
        }
        try tapWhenReady(settings.buttons["Done"])

        try tapWhenReady(app.buttons["Enter"])
        XCTAssertTrue(waitForLabel(output, containing: "Enter receipts 1"))
        XCTAssertFalse(app.buttons["Send Enter"].exists)

        try tapWhenReady(app.buttons["Keys"])
        try tapWhenReady(app.buttons["Terminal Key Confirmations"])
        if control.exists { try tapWhenReady(control) } else { try tapWhenReady(enterSetting) }
        try tapWhenReady(settings.buttons["Done"])

        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("review this draft")
        try tapWhenReady(app.buttons["Send to terminal"])
        XCTAssertTrue(app.buttons["Paste and Send Enter"].waitForExistence(timeout: 8))
        XCTAssertTrue(output.label.contains("Paste receipts 0"))
    }

    @MainActor
    func testConfirmedInputLiveOutputAndReconnectPreserveTheDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "reconnect")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        let pane = app.descendants(matching: .any)
            .matching(identifier: "pane_" + String(repeating: "2", count: 32)).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        let input = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        input.tap()
        input.typeText("hello")
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "Live tick 3"))
        XCTAssertTrue(app.staticTexts["Disconnected · Last output"].waitForExistence(timeout: 15))
        XCTAssertEqual(input.value as? String, "hello")
        XCTAssertFalse(app.buttons["Send to terminal"].isEnabled)
        app.buttons["Reconnect"].tap()
        try signIn(app, password: fixture.password)
        XCTAssertTrue(waitForLabel(output, containing: "Enter receipts 0"))
        XCTAssertEqual(input.value as? String, "hello")
        let send = app.buttons["Send to terminal"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: send)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
        send.tap()
        let confirmation = app.buttons["Paste and Send Enter"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        XCTAssertTrue(output.label.contains("Enter receipts 0"))
        confirmation.tap()
        XCTAssertTrue(waitForLabel(output, containing: "Enter receipts 1"))
    }

    private func waitForReadOnlyCapture(_ element: XCUIElement, after previous: String) -> Bool {
        let update = NSPredicate(format: "label != %@ AND label CONTAINS %@", previous, "Read-only capture")
        let changed = XCTNSPredicateExpectation(predicate: update, object: element)
        return XCTWaiter.wait(for: [changed], timeout: 12) == .completed
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testQueuedImageRequiresInspectingTheTerminalBeforeAnotherAttachment() throws {
        let fixture = try Fixture.read()
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP478DwHwAFwAI/Ko64jQAAAABJRU5ErkJggg=="
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint,
                                    username: "image-queued-ui", attachment: png)
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)
        let pane = app.descendants(matching: .any)
            .matching(identifier: "pane_" + String(repeating: "2", count: 32)).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()

        let attach = app.buttons["Attach Image"]
        XCTAssertTrue(attach.waitForExistence(timeout: 12))
        let output = app.staticTexts["snapshot-output"]
        let previousCount = try XCTUnwrap(Int(output.label))
        attach.tap()
        try tapWhenReady(app.buttons["Load Fixture Image"])
        let enabled = NSPredicate(format: "exists == true AND enabled == true")
        try tapWhenReady(app.navigationBars["Attach Image"].buttons["Review Attachment"])
        let confirm = app.buttons["Attach PNG"]
        for _ in 0..<2 where !confirm.isHittable { app.swipeUp() }
        try tapWhenReady(confirm)

        let notice = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The host queued the PNG")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 12))
        XCTAssertFalse(attach.exists && attach.isEnabled)
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", String(previousCount + 1)), object: output)
        XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 12), .completed)
        let checked = app.buttons["I checked the terminal"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: checked)], timeout: 12), .completed)
        checked.tap()
        XCTAssertTrue(attach.isEnabled)
        XCTAssertFalse(notice.exists)
    }
    #endif

    private func waitForLabel(_ element: XCUIElement, containing text: String) -> Bool {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", text), object: element)
        return XCTWaiter.wait(for: [expected], timeout: 12) == .completed
    }

    @MainActor
    func testSavedThreadSearchAndResumeKeepTheOriginalTerminalDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "threads-ui")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)
        let pane = app.descendants(matching: .any)
            .matching(identifier: "pane_" + String(repeating: "2", count: 32)).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        draft.tap()
        draft.typeText("keep this")

        app.buttons["Threads"].tap()
        let codex = app.descendants(matching: .any)
            .matching(identifier: "saved-thread-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa").firstMatch
        XCTAssertTrue(app.navigationBars["Saved Threads"].waitForExistence(timeout: 8))
        let query = app.textFields["Find thread or folder"]
        query.tap()
        query.typeText("Codex fixture")
        app.buttons["thread-search-submit"].tap()
        XCTAssertTrue(codex.waitForExistence(timeout: 12), app.debugDescription)
        codex.tap()
        let confirm = app.alerts.buttons["Resume Thread"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        confirm.tap()
        let output = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "snapshot-output", "Resumed fixture output"
        )).firstMatch
        XCTAssertTrue(app.navigationBars["Codex fixture thread"].waitForExistence(timeout: 12))
        XCTAssertTrue(output.waitForExistence(timeout: 12))
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "keep this")

        app.buttons["Threads"].tap()
        app.buttons["Claude"].tap()
        let claude = app.descendants(matching: .any)
            .matching(identifier: "saved-thread-bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb").firstMatch
        XCTAssertTrue(claude.waitForExistence(timeout: 12), app.debugDescription)
        claude.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        confirm.tap()
        XCTAssertTrue(app.navigationBars["Claude fixture thread"].waitForExistence(timeout: 12))
        XCTAssertTrue(output.waitForExistence(timeout: 12))
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "keep this")
    }

    @MainActor
    func testChecksTheSSHRouteBeforeAskingForCredentials() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fixture")
        let check = app.buttons["Check SSH Route"]
        XCTAssertTrue(check.waitForExistence(timeout: 8))
        check.tap()
        let result = app.staticTexts["ssh-route-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 12))
        XCTAssertEqual(result.label, "Last route check verified the saved SSH host key.")
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        XCTAssertFalse(app.staticTexts["SSH fixture session"].exists)

        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        XCTAssertTrue(app.staticTexts["SSH fixture session"].waitForExistence(timeout: 12))
    }

    @MainActor
    func testRemovingActiveBookmarkReturnsToTheOtherOpenConnection() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint,
                                    username: "interactive", secondHost: true)
        try tapWhenReady(app.buttons["Connection Tabs"])
        try tapWhenReady(app.buttons["open-host-second-fixture"])
        let second = app.buttons["host-tab-second-fixture"]
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND selected == true"), object: second)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 12), .completed)
        let remove = app.buttons["remove-saved-host"]
        for _ in 0..<3 where !remove.isHittable {
            app.swipeUp()
        }
        try tapWhenReady(remove)
        let alert = app.alerts["Remove Saved Host?"]
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["host-tab-second-fixture"].isSelected)
        remove.tap()
        alert.buttons["Remove Host"].tap()
        XCTAssertTrue(app.buttons["Discover Sessions"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Connection Tabs"].exists)
        app.buttons["Discover Sessions"].tap()
        XCTAssertTrue(app.secureTextFields["ssh-password"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "interactive@", "127.0.0.1")).firstMatch.exists)
    }

    @MainActor
    func testSwitchHostsKeepsPaneNavigationAndUnsentDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint,
                                    username: "interactive", secondHost: true)
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)

        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        draft.tap()
        draft.typeText("unsent tab draft")
        try tapWhenReady(app.buttons["Connection Tabs"])
        let second = app.buttons["open-host-second-fixture"]
        try tapWhenReady(second)
        XCTAssertTrue(app.buttons["host-tab-second-fixture"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["host-tab-second-fixture"].isSelected)
        XCTAssertFalse(draft.exists)
        try tapWhenReady(app.buttons["host-tab-ssh-fixture"])
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "unsent tab draft")
        try tapWhenReady(app.buttons["Connection Tabs"])
        app.buttons["Close Current Tab"].tap()
        XCTAssertTrue(app.buttons["host-tab-second-fixture"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["host-tab-second-fixture"].isSelected)
        XCTAssertFalse(app.buttons["host-tab-ssh-fixture"].exists)
    }

    @MainActor
    func testChangedHostKeyBlocksBeforeAuthentication() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(
            fixture: fixture, fingerprint: "SHA256:" + String(repeating: "A", count: 43), username: "wrong-pin"
        )
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let refusal = app.staticTexts["ssh-discovery-error"]
        XCTAssertTrue(refusal.waitForExistence(timeout: 12))
        XCTAssertTrue(refusal.label.contains("no longer matches"))
        XCTAssertFalse(app.staticTexts["SSH fixture session"].exists)
    }

    @MainActor
    private func openSavedHost(fixture: Fixture, fingerprint: String, username: String,
                               dictationTranscript: String? = nil, secondHost: Bool = false,
                               attachment: String? = nil, executable: String = "/fixture/ruwac") throws -> XCUIApplication {
        let catalog = UUID().uuidString
        let scope = catalog.replacingOccurrences(of: "-", with: "").lowercased()
        func account(_ username: String) -> String {
            fixture.authenticationScopes == true ? username + "@" + scope : username
        }
        let host: [String: Any] = [
            "id": "ssh-fixture", "name": "SSH fixture host", "hostname": "127.0.0.1", "port": fixture.port,
            "username": account(username), "auth": "PASSWORD", "fingerprint": fingerprint, "executable": executable,
            "socket": fixture.catalogSocket ?? "/fixture/socket path",
        ]
        var hosts = [host]
        if secondHost {
            var other = host
            other["id"] = "second-fixture"
            other["username"] = account("fixture")
            hosts.append(other)
        }
        let data = try JSONSerialization.data(withJSONObject: ["schema": "ruwac.hosts.v1", "hosts": hosts])
        let app = XCUIApplication()
        app.launchEnvironment["RUWAC_UI_TEST_CATALOG"] = catalog
        app.launchEnvironment["RUWAC_UI_TEST_DICTATION_TRANSCRIPT"] = dictationTranscript
        app.launchEnvironment["RUWAC_UI_TEST_ATTACHMENT"] = attachment
        app.launchEnvironment["RUWAC_UI_TEST_HOST_JSON"] = String(decoding: data, as: UTF8.self)
        app.launch()
        app.buttons["Import JSON"].tap()
        let review = app.navigationBars["Review Host Import"]
        try tapWhenReady(review.buttons["Import Hosts"])
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: review)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 12), .completed)
        try tapWhenReady(app.buttons["saved-host-ssh-fixture"])
        return app
    }

    @MainActor
    func testPickerPasswordRefusalLeavesReviewedSessionAvailable() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fixture")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        XCTAssertTrue(session.waitForExistence(timeout: 12))
        XCUIDevice.shared.press(.home)
        app.activate()
        session.tap()
        try signIn(app, password: fixture.password)
        let picker = app.buttons["Open Provider Picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 12))
        picker.tap()
        XCTAssertTrue(app.buttons["Review New Window"].waitForExistence(timeout: 8))
        XCUIDevice.shared.press(.home)
        app.activate()
        app.buttons["Review New Window"].tap()
        try signIn(app, password: fixture.password + "-incorrect")
        let reason = app.staticTexts["The server refused SSH authentication. Check the password or enrolled phone key."]
        XCTAssertTrue(reason.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["Review New Window"].isEnabled)
        XCTAssertFalse(app.buttons["Open Codex Resume"].exists)
    }

    @MainActor
    func testReviewedProviderPickerOpensTheReceiptPaneWithoutAnotherLogin() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "picker-launch")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)
        let picker = app.buttons["Open Provider Picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 12))
        picker.tap()
        app.buttons["Review New Window"].tap()
        let confirmation = app.buttons["Open Thread Picker"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 12))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        XCTAssertFalse(app.buttons["Open Codex Resume"].exists)
        confirmation.tap()
        let opened = app.buttons["Open Codex Resume"]
        XCTAssertTrue(opened.waitForExistence(timeout: 12))
        opened.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["snapshot-output"], containing: "Reviewed provider picker"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    private func tapWhenReady(_ element: XCUIElement) throws {
        let actionable = NSPredicate(format: "exists == true AND hittable == true AND enabled == true")
        let ready = XCTNSPredicateExpectation(predicate: actionable, object: element)
        guard XCTWaiter.wait(for: [ready], timeout: 12) == .completed else {
            XCTFail("Could not tap the expected control")
            throw NSError(domain: "Fixture", code: 2)
        }
        element.tap()
    }

    @MainActor
    private func signIn(_ app: XCUIApplication, password: String) throws {
        let field = app.secureTextFields["ssh-password"]
        guard field.waitForExistence(timeout: 8) else {
            XCTFail("SSH password prompt did not appear")
            throw NSError(domain: "Fixture", code: 1)
        }
        field.tap()
        field.typeText(password)
        app.buttons["ssh-submit-password"].tap()
    }

    @MainActor
    func testDirectThreadResumeDisplaysAndUsesResolvedDaemon() throws {
        var fixture = try Fixture.read()
        fixture.catalogSocket = ""
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "threads-ui")
        app.buttons["Saved Threads"].tap()
        try signIn(app, password: fixture.password)
        let row = app.buttons["saved-thread-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"]
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "/fixture/socket path")).firstMatch.exists)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "/fixture/socket path")).firstMatch.exists)
        alert.buttons["Resume Thread"].tap()
        let output = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "snapshot-output", "Resumed fixture output"
        )).firstMatch
        XCTAssertTrue(output.waitForExistence(timeout: 12))
    }

    private struct Fixture: Decodable {
        var catalogSocket: String?
        let port: Int
        let fingerprint: String
        let password: String
        let authenticationScopes: Bool?

        static func read() throws -> Self {
            guard let raw = ProcessInfo.processInfo.environment["RUWAC_SSH_FIXTURE"] else {
                throw XCTSkip("Start the isolated SSH fixture to run the saved host acceptance tests.")
            }
            return try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
        }
    }
}

extension SSHDiscoveryNavigationTests {
    @MainActor
    func testManualRefreshUpdatesFullscreenWhileAutomaticRefreshIsPaused() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "interactive")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        let session = app.buttons["SSH fixture session"]
        try tapWhenReady(session)
        let pane = app.descendants(matching: .any)
            .matching(identifier: "pane_" + String(repeating: "2", count: 32)).firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        pane.tap()
        let toggle = app.switches["Auto-refresh output"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 12))
        let inline = app.staticTexts["snapshot-output"]
        let previous = inline.label
        if toggle.switches.firstMatch.exists { toggle.switches.firstMatch.tap() } else { toggle.tap() }
        func waitForNextCapture(_ element: XCUIElement, after label: String) {
            let update = NSPredicate(format: "label != %@ AND label CONTAINS %@", label, "Live tick")
            let changed = XCTNSPredicateExpectation(predicate: update, object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 12), .completed)
        }
        waitForNextCapture(inline, after: previous)
        app.buttons["Fullscreen terminal"].tap()
        let output = app.staticTexts["fullscreen-snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "Live tick"))
        let before = output.label
        let paused = app.staticTexts["Auto-refresh paused · Connected"].firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 8))
        let refresh = app.buttons["fullscreen-refresh"]
        XCTAssertTrue(refresh.isEnabled)
        refresh.tap()
        waitForNextCapture(output, after: before)
        XCTAssertTrue(paused.exists)
        let after = output.label
        app.buttons["Exit fullscreen"].tap()
        XCTAssertTrue(inline.waitForExistence(timeout: 8))
        XCTAssertEqual(inline.label, after)
    }
}
