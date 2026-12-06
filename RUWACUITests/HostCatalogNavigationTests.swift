import XCTest

final class HostCatalogNavigationTests: XCTestCase {
    @MainActor
    func testAddHostValidatesAndPersistsAcrossLaunches() {
        let app = isolatedApp()
        app.launch()
        app.buttons["Add Host"].tap()
        let save = app.buttons["Save Host"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        save.tap()
        XCTAssertTrue(app.alerts.staticTexts["Enter a host name."].waitForExistence(timeout: 8))
        app.alerts.buttons["OK"].tap()

        let name = app.textFields["host-name"]
        name.tap()
        name.typeText("Manual fixture")
        let address = app.textFields["host-address"]
        address.tap()
        address.typeText("manual.example")
        save.tap()
        XCTAssertTrue(app.staticTexts["Manual fixture"].waitForExistence(timeout: 8))

        app.terminate()
        app.launch()
        let saved = app.staticTexts["Manual fixture"]
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["manual.example:9223"].exists)
        saved.tap()
        XCTAssertTrue(app.navigationBars["Manual fixture"].waitForExistence(timeout: 8), app.debugDescription)
        let authentication = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value == %@", "Phone SSH key", "Phone SSH key")).firstMatch
        XCTAssertTrue(authentication.waitForExistence(timeout: 8), app.debugDescription)
    }

    @MainActor
    func testSearchSavedHostsByNameAddressAndGroup() {
        let app = isolatedApp()
        app.launchEnvironment["RUWAC_UI_TEST_HOST_JSON"] = """
            {"schema":"ruwac.hosts.v1","hosts":[
              {"id":"workstation","name":"Dev workstation","hostname":"build.example","group":"Workshop"},
              {"id":"laptop","name":"Road laptop","hostname":"travel.example","group":"Portable"}
            ]}
            """
        app.launch()
        app.buttons["Import JSON"].tap()
        let importHosts = app.buttons["Import Hosts"]
        XCTAssertTrue(importHosts.waitForExistence(timeout: 8))
        importHosts.tap()

        let workstation = app.staticTexts["Dev workstation"]
        let laptop = app.staticTexts["Road laptop"]
        XCTAssertTrue(workstation.waitForExistence(timeout: 8))
        XCTAssertTrue(laptop.exists)

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        var previousSearch = ""
        for (query, match, hidden) in [
            ("WORKSTATION", workstation, laptop),
            ("TRAVEL.EXAMPLE", laptop, workstation),
            ("workshop", workstation, laptop),
        ] {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previousSearch.count) + query)
            XCTAssertTrue(match.waitForExistence(timeout: 8))
            XCTAssertTrue(hidden.waitForNonExistence(timeout: 8))
            previousSearch = query
        }
        field.typeText("x")
        XCTAssertTrue(app.staticTexts["No matching hosts"].waitForExistence(timeout: 8))
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previousSearch.count + 1))
        XCTAssertTrue(laptop.waitForExistence(timeout: 8))
        XCTAssertTrue(workstation.exists)
    }

    @MainActor
    func testSupportShowsDiagnosticsAndRequiresFeedbackReview() {
        let app = isolatedApp()
        app.launch()
        let support = app.buttons["About and Support"]
        XCTAssertTrue(support.waitForExistence(timeout: 12))
        support.tap()
        let confirmations = app.buttons["support-terminal-key-confirmations"]
        let form = app.collectionViews.containing(.button, identifier: "support-terminal-key-confirmations").firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 12))
        let diagnostics = app.staticTexts["support-diagnostics"]
        for _ in 0..<2 where !diagnostics.isHittable { form.swipeUp(velocity: .slow) }
        guard diagnostics.waitForExistence(timeout: 12) else {
            XCTFail("Could not find diagnostics in About and Support.")
            return
        }
        XCTAssertTrue(diagnostics.label.contains("RUWAC"))
        XCTAssertTrue(diagnostics.label.contains("Device family"))
        XCTAssertTrue(diagnostics.label.contains("SSH: pinned host verification"))
        XCTAssertTrue(diagnostics.label.contains("Microphone permission"))
        XCTAssertTrue(diagnostics.label.contains("Recent system reports"))

        for _ in 0..<2 where !confirmations.isHittable { form.swipeDown(velocity: .slow) }
        XCTAssertTrue(confirmations.isHittable)
        confirmations.tap()
        let settings = app.navigationBars["Terminal Key Confirmations"]
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        XCTAssertTrue(app.switches["Confirm Enter"].exists)
        settings.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["About and Support"].waitForExistence(timeout: 12))

        let feedback = app.buttons["Report a Problem"]
        for _ in 0..<2 where !feedback.isHittable { form.swipeUp(velocity: .slow) }
        XCTAssertTrue(feedback.isHittable)
        feedback.tap()
        let reviewed = app.switches["Include diagnostics"]
        XCTAssertTrue(reviewed.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["Share Report"].isEnabled)
    }

    @MainActor
    func testVPNSetupOpensAndCancelsNativeImport() {
        let app = isolatedApp()
        app.launch()
        let support = app.buttons["About and Support"]
        XCTAssertTrue(support.waitForExistence(timeout: 12))
        support.tap()
        let vpn = app.buttons["VPN"]
        XCTAssertTrue(vpn.waitForExistence(timeout: 12), app.debugDescription)
        vpn.tap()
        XCTAssertTrue(app.staticTexts["VPN Privacy"].waitForExistence(timeout: 12))
        let choose = app.buttons["Import Private Setup"]
        XCTAssertTrue(choose.waitForExistence(timeout: 12), app.debugDescription)
        choose.tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 12), app.debugDescription)
        cancel.tap()
        XCTAssertTrue(choose.waitForExistence(timeout: 12))
        let status = app.descendants(matching: .any).matching(identifier: "vpn-configuration-status").firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["Connect"].exists)
        XCTAssertFalse(app.staticTexts["Couldn’t open a valid certificate-based private VPN setup."].exists)
    }

    @MainActor
    func testHostsVPNOpensSettingsAndReturnsToHosts() {
        let app = isolatedApp()
        app.launch()
        let vpn = app.buttons["hosts-vpn"]
        XCTAssertTrue(vpn.waitForExistence(timeout: 12), app.debugDescription)
        vpn.tap()
        let settings = app.buttons["VPN Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 12), app.debugDescription)
        settings.tap()
        XCTAssertTrue(app.navigationBars["VPN"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["Import Private Setup"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(vpn.waitForExistence(timeout: 12))
    }

    @MainActor
    func testVPNLicensesIncludeCoveredSourceAndBundledText() {
        let app = isolatedApp()
        app.launch()
        let support = app.buttons["About and Support"]
        XCTAssertTrue(support.waitForExistence(timeout: 12))
        support.tap()
        let licenses = app.buttons["VPN Software Licenses"]
        XCTAssertTrue(licenses.waitForExistence(timeout: 8))
        licenses.tap()
        let openVPN = app.buttons["OpenVPN 3 Core 3.11.7"]
        XCTAssertTrue(openVPN.waitForExistence(timeout: 8))
        openVPN.tap()
        XCTAssertTrue(app.descendants(matching: .any)["vpn-covered-source"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "Mozilla Public License")).firstMatch.exists)
    }

    @MainActor
    func testImportOpensNativeFilesPickerAndCanCancel() {
        let app = isolatedApp()
        app.launch()
        app.buttons["Import JSON"].tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        cancel.tap()
        XCTAssertTrue(app.staticTexts["No saved hosts"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["host-import-summary"].exists)
    }

    @MainActor
    func testImportCancelAndExplicitCorrectionApproval() {
        let app = isolatedApp()
        app.launchEnvironment["RUWAC_UI_TEST_HOST_JSON"] = """
            {"schema":"ruwac.hosts.v1","hosts":[
              {"id":"node","name":"Imported fixture","hostname":"original.example","port":22,"username":"user"}
            ]}
            """
        app.launch()
        app.buttons["Import JSON"].tap()
        let summary = app.staticTexts["host-import-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertEqual(summary.label, "1 new · 0 corrections · 0 already saved")
        XCTAssertTrue(app.staticTexts["Imported fixture"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["No saved hosts"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Imported fixture"].exists)

        app.buttons["Import JSON"].tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        app.buttons["Import Hosts"].tap()
        XCTAssertTrue(app.staticTexts["user@original.example:22"].waitForExistence(timeout: 8))

        app.terminate()
        app.launchEnvironment["RUWAC_UI_TEST_HOST_JSON"] = """
            {"schema":"ruwac.hosts.v1","hosts":[
              {"id":"node","name":"Imported fixture","hostname":"corrected.example","port":22,"username":"user"},
              {"id":"extra","name":"Extra fixture","hostname":"extra.example"}
            ]}
            """
        app.launch()
        app.buttons["Import JSON"].tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
        XCTAssertEqual(summary.label, "1 new · 1 corrections · 0 already saved")
        let apply = app.buttons["Import Hosts"]
        XCTAssertFalse(apply.isEnabled)
        let approval = app.switches["approve-host-corrections"]
        if approval.switches.firstMatch.exists {
            approval.switches.firstMatch.tap()
        } else {
            approval.tap()
        }
        XCTAssertTrue(apply.isEnabled)
        apply.tap()
        XCTAssertTrue(app.staticTexts["user@corrected.example:22"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Extra fixture"].exists)
        XCTAssertFalse(app.staticTexts["user@original.example:22"].exists)
    }

    @MainActor
    func testSavedHostEditorAndConfirmedRemoval() {
        let app = isolatedApp()
        app.launchEnvironment["RUWAC_UI_TEST_HOST_JSON"] = """
            {"schema":"ruwac.hosts.v1","hosts":[
              {"id":"node","name":"Editable fixture","hostname":"edit.example","username":"user"}
            ]}
            """
        app.launch()
        app.buttons["Import JSON"].tap()
        let importHosts = app.buttons["Import Hosts"]
        XCTAssertTrue(importHosts.waitForExistence(timeout: 8))
        importHosts.tap()
        let host = app.staticTexts["Editable fixture"].firstMatch
        XCTAssertTrue(host.waitForExistence(timeout: 8))
        host.tap()

        let edit = app.buttons["edit-saved-host"]
        XCTAssertTrue(edit.waitForExistence(timeout: 8))
        edit.tap()
        let editor = app.navigationBars["Edit Host"]
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(app.textFields["host-name"].value as? String, "Editable fixture")
        editor.buttons["Cancel"].tap()

        let remove = app.buttons["remove-saved-host"]
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        remove.tap()
        let confirmation = app.alerts["Remove Saved Host?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        remove.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        confirmation.buttons["Remove Host"].tap()
        XCTAssertTrue(app.staticTexts["No saved hosts"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func isolatedApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["RUWAC_UI_TEST_CATALOG"] = UUID().uuidString
        return app
    }
}
