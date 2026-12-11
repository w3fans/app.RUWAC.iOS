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
    func testDashboardSearchOpensExactPaneAndReturnsFromFullscreen() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "dashboard-live")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["Agents and Panes"])

        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        let ended = app.buttons["pane_" + String(repeating: "1", count: 32)]
        XCTAssertTrue(pane.waitForExistence(timeout: 12))
        XCTAssertTrue(ended.exists)
        let search = app.searchFields["Provider, machine, session or pane"]
        try tapWhenReady(search)
        search.typeText("CoDeX host session")
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: ended)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 12), .completed)
        try tapWhenReady(pane)

        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try focusInlineDraft(draft, in: app)
        draft.typeText("keep the exact draft")
        try tapWhenReady(app.buttons["Fullscreen terminal"])
        try tapWhenReady(app.buttons["fullscreen-terminal-options"])
        try tapWhenReady(app.buttons["Back to Agents"])
        try tapWhenReady(pane)
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        XCTAssertEqual(draft.value as? String, "keep the exact draft")
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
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
        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        try reveal(pane, byTapping: dashboard)
        XCTAssertTrue(pane.label.contains("Codex"))
        try tapWhenReady(pane)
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
    func testReadOutputStopsWhenForegroundChanges() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "speech-target")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])

        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "Read aloud fixture line 180."))
        try tapWhenReady(app.buttons["inline-terminal-options"])
        try tapWhenReady(app.buttons["Read output"])

        let issue = app.staticTexts["Reading stopped because the foreground terminal could not be verified."]
        XCTAssertTrue(issue.waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["inline-terminal-options"])
        XCTAssertTrue(app.buttons["Read output"].exists)
        XCTAssertFalse(app.buttons["Stop reading"].exists)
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
        let pane = app.buttons[originalID]
        let output = app.staticTexts["snapshot-output"]
        try tapWhenReady(pane)
        if !output.waitForExistence(timeout: 5), pane.exists, pane.isHittable, pane.isEnabled {
            try tapWhenReady(pane)
        }
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))

        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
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
        let originalID = "pane_" + String(repeating: "2", count: 32)
        let pane = app.buttons[originalID]
        try reveal(pane, byTapping: originalSession)
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try reveal(draft, byTapping: pane)
        try focusInlineDraft(draft, in: app)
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
    func testFailedPaneReadCanRetryAndKeepTheOriginalDraftWithoutAnotherLogin() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "picker-read-fault")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["a"].firstMatch)
        let originalID = "pane_" + String(repeating: "2", count: 32)
        try tapWhenReady(app.buttons[originalID])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("keep this with a")
        let sessions = app.buttons["terminal-sessions"]
        try tapWhenReady(sessions)
        try tapWhenReady(app.buttons["session-terminal-pane_" + String(repeating: "8", count: 32)])

        let retry = app.buttons["Retry Pane Output"]
        XCTAssertTrue(retry.waitForExistence(timeout: 12))
        XCTAssertTrue(sessions.isEnabled)
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        try tapWhenReady(retry)
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "d fixture output"))
        try tapWhenReady(sessions)
        try tapWhenReady(app.buttons["session-terminal-" + originalID])
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        XCTAssertEqual(draft.value as? String, "keep this with a")
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testRemoteVoiceCommandIsReviewedWithoutChangingTheDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "terminal-choices")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("keep this draft")
        try tapWhenReady(app.buttons["Keys"])
        let voice = app.buttons["/voice"]
        XCTAssertTrue(app.navigationBars["Terminal Keys"].waitForExistence(timeout: 12))
        for _ in 0..<3 where !voice.isHittable { app.swipeUp() }
        try tapWhenReady(voice)
        XCTAssertTrue(app.buttons["Paste and Send Enter"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Cancel"])
        XCTAssertEqual(draft.value as? String, "keep this draft")
    }

    @MainActor
    func testLivePickerMovesHighlightAndReviewsSelection() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "terminal-choices")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let inline = app.buttons["snapshot-output-picker-3"]
        try tapWhenReady(inline)
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: inline)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 12), .completed)

        try tapWhenReady(app.buttons["Fullscreen terminal"])
        let fullscreen = app.buttons["fullscreen-snapshot-output-picker-3"]
        try tapWhenReady(fullscreen)
        XCTAssertTrue(app.buttons["Choose"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Cancel"])
        XCTAssertTrue(fullscreen.waitForExistence(timeout: 12))
        XCTAssertTrue(fullscreen.isSelected)
        try tapWhenReady(fullscreen)
        try tapWhenReady(app.buttons["Choose"])
        let snapshot = app.staticTexts["fullscreen-snapshot-output"]
        XCTAssertTrue(waitForLabel(snapshot, containing: "Selected fixture option 3"))
    }

    @MainActor
    func testFirstSessionRequiresReviewAndOpensItsExactReceiptPane() throws {
        let app = try reviewFirstSession(account: "empty-session-ui")
        try tapWhenReady(app.buttons["cancel-first-session"])
        let closed = NSPredicate(format: "exists == false")
        let sheet = app.navigationBars["Open First Session"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: closed, object: sheet)], timeout: 12), .completed)
        XCTAssertTrue(app.staticTexts["No Sessions"].exists)
        try tapWhenReady(app.buttons["Review Opening First Session"])
        try tapWhenReady(app.buttons["approve-first-session"])
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testFirstSessionApprovalPreservesAnExistingConcurrentSession() throws {
        let app = try reviewFirstSession(account: "empty-session-race-ui")
        try tapWhenReady(app.buttons["approve-first-session"])
        XCTAssertTrue(app.buttons["a"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["snapshot-output"].exists)
        XCTAssertFalse(app.buttons["Review Opening First Session"].exists)
    }

    @MainActor
    private func reviewFirstSession(account: String) throws -> XCUIApplication {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: account)
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        XCTAssertTrue(app.staticTexts["No Sessions"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Review Opening First Session"])
        XCTAssertTrue(app.navigationBars["Open First Session"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["/fixture/socket path"].exists)
        return app
    }

    @MainActor
    func testOpenAvailableTerminalPrefersTheRunningAWithoutWriting() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "preferred-terminal-ui")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        XCTAssertTrue(app.buttons["first session"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Open Available Terminal"])
        XCTAssertTrue(waitForLabel(app.staticTexts["snapshot-output"], containing: "SSH running pane output"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testUnresolvedDaemonKeepsOutputAndDraftAvailableWithInputDisabled() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint,
                                    username: "unresolved-input", socket: "")
        try tapWhenReady(app.buttons["Discover Sessions"])
        let session = app.buttons["SSH fixture session"]
        try signIn(app, password: fixture.password, revealing: session)
        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        try reveal(pane, byTapping: session)
        try tapWhenReady(pane)

        let snapshot = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(snapshot, containing: "Paste receipts 0\nEnter receipts 0"))
        let draft = app.textFields["terminal-draft"]
        try focusInlineDraft(draft, in: app)
        draft.typeText("unsent fixture draft")
        XCTAssertEqual(draft.value as? String, "unsent fixture draft")
        if app.buttons["Hide Keyboard"].exists {
            try tapWhenReady(app.buttons["Hide Keyboard"])
        }

        let warning = app.staticTexts["Set the daemon socket in the saved host to send terminal input."]
        XCTAssertTrue(warning.waitForExistence(timeout: 8))
        for title in ["Send to terminal", "Enter", "Attach Image"] {
            let button = app.buttons[title]
            XCTAssertTrue(button.exists, title)
            XCTAssertFalse(button.isEnabled, title)
        }
        let current = snapshot.label
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "label != %@ AND label CONTAINS %@", current, "Paste receipts 0\nEnter receipts 0"
        ), object: snapshot)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 12), .completed)
        XCTAssertEqual(draft.value as? String, "unsent fixture draft")
    }

    @MainActor
    func testInstalledDaemonStartRequiresApprovalAndReusesPinnedSession() throws {
        try verifyInstalledDaemonStart(account: "daemon-start-ui", socket: "/fixture/socket path")
    }

    @MainActor
    func testDefaultDaemonStartReviewsAndPinsTheReportedSocket() throws {
        try verifyInstalledDaemonStart(account: "daemon-default-start-ui", socket: "")
    }

    @MainActor
    private func verifyInstalledDaemonStart(account: String, socket: String) throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: account, socket: socket)
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        let review = app.buttons["Review Starting RUWAC"]
        try tapWhenReady(review)
        XCTAssertTrue(app.staticTexts["/fixture/socket path"].exists)
        let sheet = app.navigationBars["Start RUWAC"]
        let closed = NSPredicate(format: "exists == false")
        try tapWhenReady(app.buttons["cancel-daemon-start"])
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: closed, object: sheet)], timeout: 12), .completed)
        XCTAssertFalse(app.buttons["SSH fixture session"].exists)

        try tapWhenReady(review)
        try tapWhenReady(app.buttons["approve-daemon-start"])
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: closed, object: sheet)], timeout: 12), .completed)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        XCTAssertTrue(waitForLabel(app.staticTexts["snapshot-output"], containing: "SSH running pane output"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testDebianInstallRequiresTheReviewedPublishedVersion() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "debian-package-fixture",
                                    executable: "ruwac")
        try tapWhenReady(app.buttons["host-ruwac-packages"])
        try signIn(app, password: fixture.password)
        let provenance = app.buttons["Release Provenance"]
        try tapWhenReady(provenance)
        XCTAssertTrue(app.staticTexts[String(repeating: "1", count: 40)].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[String(repeating: "2", count: 64)].exists)
        try tapWhenReady(provenance)
        let review = app.buttons["Review Installation"]
        try tapWhenReady(review)
        let message = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "v0.6.1")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        try tapWhenReady(app.alerts.buttons["Cancel"])
        let receipt = app.staticTexts["Installed verified RUWAC Debian package 0.6.1-1 (fixture)."]
        XCTAssertFalse(receipt.exists)
        try tapWhenReady(review)
        try tapWhenReady(app.alerts.buttons["Install RUWAC"])
        XCTAssertTrue(receipt.waitForExistence(timeout: 12))
    }

    @MainActor
    func testPerUserBundleUsesOnlyTheApprovedReleaseAfterCancellation() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "user-package-fixture",
                                    executable: "ruwac")
        try tapWhenReady(app.buttons["host-ruwac-packages"])
        try signIn(app, password: fixture.password)
        let check = app.buttons["Check Per-User Install"]
        try tapWhenReady(check)
        let alert = app.alerts.firstMatch
        let version = alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "v0.6.3")).firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 12))
        XCTAssertTrue(version.label.contains(String(repeating: "3", count: 40)))
        XCTAssertTrue(version.label.contains(String(repeating: "4", count: 64)))
        let confirm = alert.buttons["Install RUWAC for This Account"]
        XCTAssertTrue(confirm.exists)
        try tapWhenReady(alert.buttons["Cancel"])
        let receipt = app.staticTexts["Installed verified per-user RUWAC 0.6.3 (fixture)."]
        XCTAssertFalse(receipt.exists)
        try tapWhenReady(check)
        try tapWhenReady(confirm)
        XCTAssertTrue(receipt.waitForExistence(timeout: 12))
    }

    @MainActor
    func testFedoraUpdateCheckShowsBothCandidatesWithoutRequestingMaintenance() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fedora-check-fixture",
                                    executable: "ruwac")
        try tapWhenReady(app.buttons["host-ruwac-packages"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["Check for Fedora Updates"])
        let cli = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "0.6.14-1.fc44"))
        XCTAssertTrue(cli.firstMatch.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "1:0.6.14-1.fc44")).firstMatch.exists)
        XCTAssertTrue(app.buttons["Review Package Maintenance"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    @MainActor
    func testFedoraMaintenanceReviewsTheInstalledRPMBeforeRunningItsUpdater() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fedora-updater-fixture",
                                    executable: "ruwac")
        try tapWhenReady(app.buttons["host-ruwac-packages"])
        try signIn(app, password: fixture.password)
        let review = app.buttons["Review Package Maintenance"]
        try tapWhenReady(review)
        let version = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "0.6.2-1.fc44")).firstMatch
        XCTAssertTrue(version.waitForExistence(timeout: 8))
        try tapWhenReady(app.alerts.buttons["Cancel"])
        let receipt = app.staticTexts["Updated RUWAC to 0.6.3-1.fc44 (fixture)."]
        XCTAssertFalse(receipt.exists)
        try tapWhenReady(review)
        try tapWhenReady(app.alerts.buttons["Maintain RUWAC Packages"])
        XCTAssertTrue(receipt.waitForExistence(timeout: 12))
    }

    @MainActor
    func testPerUserSourceBuildReviewsTheExactCommitAndRequiresApproval() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "user-source-fixture",
                                    executable: "ruwac")
        try tapWhenReady(app.buttons["host-ruwac-packages"])
        try signIn(app, password: fixture.password)
        let check = app.buttons["Check Per-User Install"]
        try tapWhenReady(check)
        let alert = app.alerts.firstMatch
        let hostBuild = alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "build RUWAC v0.6.3")).firstMatch
        XCTAssertTrue(hostBuild.waitForExistence(timeout: 12))
        XCTAssertTrue(hostBuild.label.contains(String(repeating: "3", count: 40)))
        try tapWhenReady(alert.buttons["Cancel"])
        let receipt = app.staticTexts["Installed verified per-user RUWAC 0.6.3 (fixture)."]
        XCTAssertFalse(receipt.exists)
        try tapWhenReady(check)
        try tapWhenReady(alert.buttons["Build and Install for This Account"])
        XCTAssertTrue(receipt.waitForExistence(timeout: 12))
    }

    @MainActor
    func testRemotePackageMaintenanceWaitsForExplicitApproval() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "package-fixture",
                                    executable: "ruwac")
        XCTAssertTrue(app.buttons["Discover Sessions"].waitForExistence(timeout: 12))
        let packages = app.buttons["host-ruwac-packages"]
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
        try tapWhenReady(app.buttons["Hide Keyboard"])
        let windows = app.buttons["Windows"]
        try tapWhenReady(windows)
        XCTAssertTrue(app.navigationBars["Windows"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Cancel"])
        XCTAssertEqual(draft.value as? String, "unsent window draft")
        XCTAssertFalse(app.navigationBars["SSH shell window"].exists)
        try tapWhenReady(windows)
        try tapWhenReady(app.buttons["Next Window"])
        XCTAssertTrue(app.navigationBars["SSH shell window"].waitForExistence(timeout: 12))
        try tapWhenReady(windows)
        try tapWhenReady(app.buttons["Next Window"])
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "unsent window draft")
        try tapWhenReady(windows)
        try tapWhenReady(app.buttons["New Window"])
        try tapWhenReady(app.buttons["approve-window-review"])
        XCTAssertTrue(waitForLabel(app.staticTexts["snapshot-output"], containing: "Reviewed new shell"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testTerminalKeySettingsSkipEnterReviewAndPreserveDraftReview() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "key-confirmation")
        try tapWhenReady(app.buttons["Discover Sessions"])
        let session = app.buttons["SSH fixture session"]
        try signIn(app, password: fixture.password, revealing: session)
        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        try reveal(pane, byTapping: session)
        try tapWhenReady(pane)

        let output = app.staticTexts["snapshot-output"]
        try tapWhenReady(app.buttons["Keys"])
        try tapWhenReady(app.buttons["Terminal Key Confirmations"])
        let settings = app.navigationBars["Terminal Key Confirmations"]
        func setEnterConfirmation(_ enabled: Bool) throws {
            let enterSetting = app.switches["Confirm Enter"]
            XCTAssertTrue(enterSetting.waitForExistence(timeout: 12))
            let expected = enabled ? "1" : "0"
            if (enterSetting.value as? String) != expected {
                let control = enterSetting.switches.firstMatch
                try tapWhenReady(control.exists ? control : enterSetting)
                let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected),
                                                        object: enterSetting)
                XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 12), .completed)
            }
        }
        try setEnterConfirmation(false)
        try tapWhenReady(settings.buttons["Done"])

        try tapWhenReady(app.buttons["Enter"])
        XCTAssertTrue(waitForLabel(output, containing: "Enter receipts 1"))
        XCTAssertFalse(app.buttons["Send Enter"].exists)

        try tapWhenReady(app.buttons["Keys"])
        try tapWhenReady(app.buttons["Terminal Key Confirmations"])
        try setEnterConfirmation(true)
        try tapWhenReady(settings.buttons["Done"])

        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try focusInlineDraft(draft, in: app)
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
        XCTAssertTrue(app.staticTexts["Disconnected · Last output"].waitForExistence(timeout: 15))
        // Check the retained snapshot advanced before the fixture closed the channel.
        let advanced = ["Live tick 2", "Live tick 3", "Live tick 4"]
        XCTAssertTrue(advanced.contains { output.label.contains($0) })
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

    @MainActor
    func testLostPasteHoldsInputAfterAppRelaunchUntilInspection() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "lost-paste")
        func openPane() throws {
            try tapWhenReady(app.buttons["Discover Sessions"])
            try signIn(app, password: fixture.password)
            try tapWhenReady(app.buttons["SSH fixture session"])
            try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        }
        try openPane()
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("review lost receipt")
        try tapWhenReady(app.buttons["Send to terminal"])
        try tapWhenReady(app.buttons["Paste and Send Enter"])
        let firstNotice = app.staticTexts["Input may have reached the terminal. Check the output before sending anything else."]
        XCTAssertTrue(firstNotice.waitForExistence(timeout: 12))

        app.terminate()
        app.launch()
        try tapWhenReady(app.buttons["saved-host-ssh-fixture"])
        try openPane()
        let pending = app.staticTexts["An earlier delivery to this terminal is unconfirmed. Inspect the output before sending again."]
        XCTAssertTrue(pending.waitForExistence(timeout: 12))
        let output = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "Paste receipts 1"))
        XCTAssertTrue(waitForLabel(output, containing: "Enter receipts 0"))
        XCTAssertFalse(app.buttons["Enter"].isEnabled)
        try tapWhenReady(app.buttons["I checked the terminal"])
        try tapWhenReady(app.buttons["Keys"])
        XCTAssertTrue(app.buttons["Paste without Enter"].exists)
        XCTAssertFalse(pending.exists)
    }

    private func waitForReadOnlyCapture(_ element: XCUIElement, after previous: String) -> Bool {
        let update = NSPredicate(format: "label != %@ AND label CONTAINS %@", previous, "Read-only capture")
        let changed = XCTNSPredicateExpectation(predicate: update, object: element)
        return XCTWaiter.wait(for: [changed], timeout: 12) == .completed
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testConfirmedImageAndTextSendToTheReviewedPane() throws {
        let fixture = try Fixture.read()
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP478DwHwAFwAI/Ko64jQAAAABJRU5ErkJggg=="
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint,
                                    username: "image-submit-ui", attachment: png)
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let output = app.staticTexts["snapshot-output"]
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("reviewed image and text")

        try tapWhenReady(app.buttons["Attach Image"])
        try tapWhenReady(app.buttons["Load Fixture Image"])
        try tapWhenReady(app.navigationBars["Attach Image"].buttons["Review Attachment"])
        try tapWhenReady(app.navigationBars["Attach Image"].buttons["Use PNG in Draft"])
        XCTAssertTrue(output.label.contains("Image receipts 0"))
        try tapWhenReady(app.buttons["Send to terminal"])
        let approval = app.buttons["Attach PNG, Paste and Send Enter"]
        XCTAssertTrue(approval.waitForExistence(timeout: 8))
        XCTAssertTrue(output.label.contains("Paste receipts 0"))
        XCTAssertTrue(output.label.contains("Enter receipts 0"))
        try tapWhenReady(approval)

        XCTAssertTrue(waitForLabel(output, containing: "Image receipts 1"))
        XCTAssertTrue(waitForLabel(output, containing: "Paste receipts 1"))
        XCTAssertTrue(waitForLabel(output, containing: "Enter receipts 1"))
        XCTAssertFalse(app.staticTexts["1 × 1 PNG ready"].exists)
    }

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
        try tapWhenReady(app.navigationBars["Attach Image"].buttons["Use PNG in Draft"])

        let send = app.buttons["Send to terminal"]
        try tapWhenReady(send)
        let confirmation = app.buttons["Attach PNG and Send Enter"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        XCTAssertEqual(output.label, String(previousCount))
        try tapWhenReady(app.buttons["Cancel"])
        XCTAssertTrue(app.staticTexts["1 × 1 PNG ready"].exists)
        XCTAssertEqual(output.label, String(previousCount))
        try tapWhenReady(send)
        try tapWhenReady(confirmation)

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
    func testSwitchingProvidersReusesRecentThreadResults() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "threads-ui")
        try tapWhenReady(app.buttons["Saved Threads"])
        try signIn(app, password: fixture.password)
        let codex = app.buttons["saved-thread-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"]
        let claude = app.buttons["saved-thread-bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"]
        guard codex.waitForExistence(timeout: 30) else {
            XCTFail("The initial Codex search did not return a thread. \(app.debugDescription)")
            return
        }
        try tapWhenReady(app.buttons["Claude"])
        guard claude.waitForExistence(timeout: 30) else {
            XCTFail("The initial Claude search did not return a thread. \(app.debugDescription)")
            return
        }
        try tapWhenReady(app.buttons["Codex"])
        XCTAssertTrue(codex.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertFalse(claude.exists)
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
                               attachment: String? = nil, executable: String = "/fixture/ruwac",
                               socket: String? = nil, usePhoneKey: Bool = false) throws -> XCUIApplication {
        let catalog = UUID().uuidString
        let scope = catalog.replacingOccurrences(of: "-", with: "").lowercased()
        func account(_ username: String) -> String {
            fixture.authenticationScopes == true ? username + "@" + scope : username
        }
        let host: [String: Any] = [
            "id": "ssh-fixture", "name": "SSH fixture host", "hostname": "127.0.0.1", "port": fixture.port,
            "username": account(username), "auth": usePhoneKey ? "PHONE_KEY" : "PASSWORD", "fingerprint": fingerprint, "executable": executable,
            "socket": socket ?? fixture.catalogSocket ?? "/fixture/socket path",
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
        let importJSON = app.buttons["Import JSON"]
        let review = app.navigationBars["Review Host Import"]
        let summary = app.staticTexts["host-import-summary"]
        try tapWhenReady(importJSON)
        if !summary.waitForExistence(timeout: 5), !review.exists, !app.alerts.firstMatch.exists,
           importJSON.exists, importJSON.isHittable, importJSON.isEnabled {
            // Retry a missed simulator toolbar tap before the local review has opened.
            try tapWhenReady(importJSON)
        }
        XCTAssertTrue(summary.waitForExistence(timeout: 12), "The fixture host import review should appear.")
        let confirm = review.buttons["Import Hosts"]
        func importDismissed(timeout: TimeInterval) -> Bool {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: review)
            return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
        }

        try tapWhenReady(confirm)
        if !importDismissed(timeout: 3) {
            // A synthesized tap can leave the toolbar confirmation open.
            // Only retry the local fixture action while the original review is still actionable.
            if review.exists, confirm.exists, confirm.isHittable, confirm.isEnabled, !app.alerts.firstMatch.exists {
                try tapWhenReady(confirm)
            }
            XCTAssertTrue(importDismissed(timeout: 12), "The fixture host import review should close after confirmation.")
        }
        let savedHost = app.buttons["saved-host-ssh-fixture"]
        let destination = app.navigationBars["SSH fixture host"]
        try reveal(destination, byTapping: savedHost)
        return app
    }

    @MainActor
    func testPhoneKeyNamePreservesThePublicKeyInTheManualSetupSheet() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint,
                                    username: "fixture", usePhoneKey: true)
        try tapWhenReady(app.buttons["Show Phone SSH Key"])
        let field = app.textFields["Key name"]
        let publicKey = app.staticTexts["phone-ssh-public-key"]
        XCTAssertTrue(publicKey.waitForExistence(timeout: 8))
        let originalName = try XCTUnwrap(field.value as? String)
        let originalKey = publicKey.label.split(separator: " ", maxSplits: 2).prefix(2).joined(separator: " ")
        let newName = "Fixture iOS " + UUID().uuidString.prefix(6)
        func setName(_ name: String, replacing prior: String) throws {
            try tapWhenReady(field)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: prior.count) + name)
            try tapWhenReady(app.buttons["Save Key Name"])
        }
        try setName(newName, replacing: originalName)
        XCTAssertTrue(waitForLabel(publicKey, containing: originalKey + " " + newName))
        XCTAssertTrue(app.buttons["Copy Public Key"].isEnabled)
        try tapWhenReady(app.navigationBars["Phone SSH Key"].buttons["Done"])
        try tapWhenReady(app.buttons["Show Phone SSH Key"])
        XCTAssertTrue(waitForLabel(publicKey, containing: originalKey + " " + newName))
        try setName(originalName, replacing: newName)
    }

    @MainActor
    func testPickerPasswordRefusalLeavesReviewedSessionAvailable() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fixture")
        app.buttons["Discover Sessions"].tap()
        try signIn(app, password: fixture.password)
        func backgroundAndRestore() {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        }

        let session = app.buttons["SSH fixture session"]
        XCTAssertTrue(session.waitForExistence(timeout: 12))
        backgroundAndRestore()
        try tapWhenReady(session)
        try signIn(app, password: fixture.password)
        let picker = app.buttons["Open Provider Picker"]
        try tapWhenReady(picker)
        let review = app.buttons["Review New Window"]
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        backgroundAndRestore()
        try tapWhenReady(review)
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
    private func focusInlineDraft(_ draft: XCUIElement, in app: XCUIApplication) throws {
        let hideKeyboard = app.buttons["Hide Keyboard"]
        try tapWhenReady(draft)
        if !hideKeyboard.waitForExistence(timeout: 3) {
            try tapWhenReady(draft)
        }
        XCTAssertTrue(hideKeyboard.waitForExistence(timeout: 8), "The selected pane draft should gain focus.")
    }

    // Retry a navigation tap only while its destination is absent and the original control is still available.
    @MainActor
    private func reveal(_ destination: XCUIElement, byTapping control: XCUIElement) throws {
        try tapWhenReady(control)
        if !destination.waitForExistence(timeout: 5), control.exists, control.isHittable, control.isEnabled {
            try tapWhenReady(control)
        }
        guard destination.waitForExistence(timeout: 12) else {
            XCTFail("The expected navigation destination did not appear: \(destination)")
            throw NSError(domain: "Fixture", code: 3)
        }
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
    private func signIn(_ app: XCUIApplication, password: String, tapPasswordField: Bool = true,
                        revealing destination: XCUIElement? = nil) throws {
        let field = app.secureTextFields["ssh-password"]
        guard field.waitForExistence(timeout: 8) else {
            XCTFail("SSH password prompt did not appear")
            throw NSError(domain: "Fixture", code: 1)
        }
        if tapPasswordField { try tapWhenReady(field) }
        field.typeText(password)
        let submit = app.buttons["ssh-submit-password"]
        if let destination {
            try reveal(destination, byTapping: submit)
        } else {
            try tapWhenReady(submit)
        }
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
    func testFullscreenDisconnectPreservesDraftAndRequiresReconnect() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "picker-ui")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password, tapPasswordField: false)
        try tapWhenReady(app.buttons["a"].firstMatch)
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("unsent disconnected draft")
        try tapWhenReady(app.buttons["Fullscreen terminal"])

        let fullscreenMenu = app.buttons["fullscreen-terminal-options"]
        let output = app.staticTexts["fullscreen-snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        try tapWhenReady(fullscreenMenu)
        try tapWhenReady(app.buttons["Disconnect SSH"])
        XCTAssertTrue(app.staticTexts["Disconnected · Last output"].waitForExistence(timeout: 12))
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        try tapWhenReady(app.buttons["Review draft"])
        XCTAssertEqual(draft.value as? String, "unsent disconnected draft")
        XCTAssertFalse(app.buttons["Send to terminal"].isEnabled)
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
        try tapWhenReady(app.buttons["Hide draft"])

        try tapWhenReady(app.buttons["Reconnect SSH"])
        try signIn(app, password: fixture.password, tapPasswordField: false)
        XCTAssertTrue(app.staticTexts["Live output · Connected"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Review draft"])
        XCTAssertEqual(draft.value as? String, "unsent disconnected draft")
        XCTAssertTrue(app.buttons["Send to terminal"].isEnabled)
    }

    @MainActor
    func testFullscreenWindowsKeepTheSelectedPaneAndReviewShellCreation() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "shell-window")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("unsent fullscreen window draft")
        try tapWhenReady(app.buttons["Fullscreen terminal"])

        let menu = app.buttons["fullscreen-terminal-options"]
        let output = app.staticTexts["fullscreen-snapshot-output"]
        try tapWhenReady(menu)
        try tapWhenReady(app.buttons["Next Window"])
        XCTAssertTrue(app.staticTexts["SSH shell window"].waitForExistence(timeout: 12))
        XCTAssertTrue(output.waitForExistence(timeout: 12))
        try tapWhenReady(menu)
        try tapWhenReady(app.buttons["Next Window"])
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        try reveal(draft, byTapping: app.buttons["Review draft"])
        XCTAssertEqual(draft.value as? String, "unsent fullscreen window draft")
        try tapWhenReady(app.buttons["Hide draft"])

        try tapWhenReady(menu)
        try tapWhenReady(app.buttons["New Window"])
        try tapWhenReady(app.buttons["cancel-window-review"])
        XCTAssertTrue(waitForLabel(output, containing: "SSH running pane output"))
        try tapWhenReady(menu)
        try tapWhenReady(app.buttons["New Window"])
        try tapWhenReady(app.buttons["approve-window-review"])
        XCTAssertTrue(waitForLabel(output, containing: "Reviewed new shell"))
        XCTAssertFalse(app.secureTextFields["ssh-password"].exists)
    }

    @MainActor
    func testFullscreenOpensSavedThreadsAndReturnsToTheOriginalDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "threads-ui")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        try tapWhenReady(app.buttons["pane_" + String(repeating: "2", count: 32)])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("unsent fullscreen thread draft")
        try tapWhenReady(app.buttons["Fullscreen terminal"])
        try tapWhenReady(app.buttons["fullscreen-terminal-options"])
        try tapWhenReady(app.buttons["Choose Thread"])
        XCTAssertTrue(app.navigationBars["Saved Threads"].waitForExistence(timeout: 12))

        let query = app.textFields["Find thread or folder"]
        try tapWhenReady(query)
        query.typeText("Codex fixture")
        try tapWhenReady(app.buttons["thread-search-submit"])
        let codex = app.descendants(matching: .any)
            .matching(identifier: "saved-thread-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa").firstMatch
        try tapWhenReady(codex)
        try tapWhenReady(app.alerts.buttons["Resume Thread"])
        let resumed = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "snapshot-output", "Resumed fixture output"
        )).firstMatch
        XCTAssertTrue(resumed.waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Close"].firstMatch)
        XCTAssertTrue(waitForLabel(app.staticTexts["fullscreen-snapshot-output"], containing: "SSH running pane output"))
        try tapWhenReady(app.buttons["Review draft"])
        XCTAssertEqual(draft.value as? String, "unsent fullscreen thread draft")
    }

    @MainActor
    func testFullscreenSessionsRestoresSelectedPaneAndItsDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "picker-ui")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["a"].firstMatch)
        let original = "pane_" + String(repeating: "2", count: 32)
        try tapWhenReady(app.buttons[original])
        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        try tapWhenReady(draft)
        draft.typeText("unsent fullscreen navigation")
        try tapWhenReady(app.buttons["Fullscreen terminal"])

        let fullscreenOutput = app.staticTexts["fullscreen-snapshot-output"]
        func openSessions() throws {
            try tapWhenReady(app.buttons["fullscreen-terminal-options"])
            try tapWhenReady(app.buttons["Sessions"])
            XCTAssertTrue(app.navigationBars["RUWAC Sessions"].waitForExistence(timeout: 12))
        }

        try openSessions()
        try tapWhenReady(app.buttons["Close"])
        XCTAssertTrue(waitForLabel(fullscreenOutput, containing: "SSH running pane output"))

        try openSessions()
        let other = "pane_" + String(repeating: "8", count: 32)
        try tapWhenReady(app.buttons["session-terminal-" + other])
        XCTAssertTrue(waitForLabel(fullscreenOutput, containing: "d fixture output"))
        XCTAssertFalse(draft.exists)

        try openSessions()
        try tapWhenReady(app.buttons["session-terminal-" + original])
        XCTAssertTrue(waitForLabel(fullscreenOutput, containing: "SSH running pane output"))
        try tapWhenReady(app.buttons["Review draft"])
        XCTAssertEqual(draft.value as? String, "unsent fullscreen navigation")
    }

    @MainActor
    func testFullscreenDictationReviewsAndKeepsThePaneDraft() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fullscreen-input",
                                    dictationTranscript: "fullscreen draft")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        try tapWhenReady(pane)
        try tapWhenReady(app.buttons["Fullscreen terminal"])

        let draft = app.descendants(matching: .any).matching(identifier: "terminal-draft").firstMatch
        let transcript = app.descendants(matching: .any).matching(identifier: "dictation-transcript").firstMatch
        let review = app.buttons["Review draft"]
        XCTAssertTrue(review.waitForExistence(timeout: 12))
        XCTAssertFalse(draft.exists)
        try tapWhenReady(app.buttons["Dictate on device"])
        XCTAssertTrue(transcript.waitForExistence(timeout: 12))
        XCTAssertEqual(transcript.value as? String, "fullscreen draft")
        XCTAssertFalse(app.buttons["Send to terminal"].isEnabled)
        try tapWhenReady(app.buttons["Add to Draft"])
        let reviewed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "fullscreen draft"), object: draft)
        XCTAssertEqual(XCTWaiter.wait(for: [reviewed], timeout: 12), .completed)

        try tapWhenReady(app.buttons["Send to terminal"])
        XCTAssertTrue(app.buttons["Paste and Send Enter"].waitForExistence(timeout: 12))
        try tapWhenReady(app.buttons["Cancel"])
        XCTAssertTrue(draft.waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "fullscreen draft")
        try tapWhenReady(app.buttons["Hide draft"])
        try tapWhenReady(review)
        XCTAssertEqual(draft.value as? String, "fullscreen draft")
        try tapWhenReady(app.buttons["Exit fullscreen"])
        XCTAssertTrue(app.staticTexts["snapshot-output"].waitForExistence(timeout: 12))
        XCTAssertEqual(draft.value as? String, "fullscreen draft")

        try tapWhenReady(app.buttons["Fullscreen terminal"])
        try tapWhenReady(app.buttons["Review draft"])
        try tapWhenReady(app.buttons["Send to terminal"])
        try tapWhenReady(app.buttons["Paste and Send Enter"])
        let output = app.staticTexts["fullscreen-snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "Paste receipts 1\nEnter receipts 1"))
    }

    @MainActor
    func testPausedOutputKeepsItsViewportAcrossFullscreen() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fullscreen-scroll")
        try tapWhenReady(app.buttons["Discover Sessions"])
        try signIn(app, password: fixture.password)
        try tapWhenReady(app.buttons["SSH fixture session"])
        let pane = app.buttons["pane_" + String(repeating: "2", count: 32)]
        try tapWhenReady(pane)

        let inline = app.staticTexts["snapshot-output"]
        XCTAssertTrue(waitForLabel(inline, containing: "Historical terminal line 90"))
        let inlineScroll = app.scrollViews["snapshot-output-scroll"]
        let full = app.staticTexts["fullscreen-snapshot-output"]
        let fullScroll = app.scrollViews["fullscreen-snapshot-output-scroll"]
        let fullBar = app.navigationBars.containing(.button, identifier: "Exit fullscreen").firstMatch

        func fullscreenOffset() -> CGFloat {
            guard fullBar.exists else { return .nan }
            return max(fullScroll.frame.minY, fullBar.frame.maxY) - full.frame.minY
        }

        func offset(_ output: XCUIElement, _ scroll: XCUIElement) -> CGFloat {
            scroll.frame.minY - output.frame.minY
        }

        func wait(_ message: String, for condition: @escaping () -> Bool) {
            let prediction = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [prediction], timeout: 8), .completed, message)
        }

        func scrollBack(_ view: XCUIElement) {
            let start = view.coordinate(withNormalizedOffset: .init(dx: 0.6, dy: 0.25))
            let earlier = start.withOffset(.init(dx: 0, dy: 175))
            start.press(forDuration: 0.12, thenDragTo: earlier, withVelocity: .slow, thenHoldForDuration: 0.2)
        }

        wait("The initial output follows the latest capture") { offset(inline, inlineScroll) > 400 }
        let original = offset(inline, inlineScroll)
        scrollBack(inlineScroll)
        wait("The inline gesture moved the visible output") { offset(inline, inlineScroll) < original - 120 }
        // Move clear of the lower edge so the larger fullscreen viewport can reach the same point.
        scrollBack(inlineScroll)
        wait("The inline viewport moved away from its lower edge") { offset(inline, inlineScroll) < original - 240 }
        let paused = offset(inline, inlineScroll)

        try tapWhenReady(app.buttons["Fullscreen terminal"])
        wait("Fullscreen restored the inline viewport") {
            full.exists && abs(fullscreenOffset() - paused) < 18
        }
        let fullscreenEntry = fullscreenOffset()
        print("Viewport inline pause \(paused), fullscreen entry \(fullscreenEntry)")
        scrollBack(fullScroll)
        wait("The fullscreen gesture moved farther back") { fullscreenOffset() < fullscreenEntry - 120 }
        let fullscreenPaused = fullscreenOffset()

        try tapWhenReady(app.buttons["Exit fullscreen"])
        wait("Inline restored the updated fullscreen viewport") {
            inline.exists && abs(offset(inline, inlineScroll) - fullscreenPaused) < 18
        }
        print("Viewport fullscreen pause \(fullscreenPaused), inline return \(offset(inline, inlineScroll))")
    }

    @MainActor
    func testManualRefreshUpdatesFullscreenWhileAutomaticRefreshIsPaused() throws {
        let fixture = try Fixture.read()
        let app = try openSavedHost(fixture: fixture, fingerprint: fixture.fingerprint, username: "fullscreen-scroll")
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
        try tapWhenReady(app.buttons["Fullscreen terminal"])
        let output = app.staticTexts["fullscreen-snapshot-output"]
        XCTAssertTrue(waitForLabel(output, containing: "Live tick"))
        let fullscreenMenu = app.buttons["fullscreen-terminal-options"]
        let paused = app.staticTexts["Auto-refresh paused · Connected"].firstMatch
        XCTAssertTrue(paused.waitForExistence(timeout: 8))
        let resume = app.buttons["Resume automatic refresh"]
        try reveal(resume, byTapping: fullscreenMenu)
        let beforeResuming = output.label
        try tapWhenReady(resume)
        waitForNextCapture(output, after: beforeResuming)
        let pause = app.buttons["Pause automatic refresh"]
        try reveal(pause, byTapping: fullscreenMenu)
        try tapWhenReady(pause)
        XCTAssertTrue(paused.waitForExistence(timeout: 8))
        let scroll = app.scrollViews["fullscreen-snapshot-output-scroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 12))
        scroll.swipeDown()
        let follow = app.buttons["Follow output"]
        try reveal(follow, byTapping: fullscreenMenu)
        try tapWhenReady(follow)
        let before = output.label
        XCTAssertTrue(paused.exists)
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
