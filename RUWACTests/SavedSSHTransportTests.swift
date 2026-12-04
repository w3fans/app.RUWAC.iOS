import Foundation
import XCTest
@testable import RUWAC

final class SavedSSHTransportTests: XCTestCase {
    func testOnlyPossiblyDeliveredInputRequiresDraftInspection() {
        XCTAssertTrue(TerminalInputError.deliveryUncertain.requiresDraftInspection)
        for error in [TerminalInputError.targetChanged, .processReplaced, .invalidDraft] {
            XCTAssertFalse(error.requiresDraftInspection)
        }
    }

    func testRouteCheckVerifiesTheSavedPinWithoutSigningIn() async throws {
        let fixture = try Fixture.read()
        var host = fixture.host(username: "pin-probe")
        try await SavedSSHTransport.checkRoute(for: host)
        host.fingerprint += "="
        try await SavedSSHTransport.checkRoute(for: host)

        host.fingerprint = "SHA256:" + String(repeating: "A", count: 43)
        do {
            try await SavedSSHTransport.checkRoute(for: host)
            XCTFail("The route check accepted a changed key")
        } catch let error as SavedSSHError {
            XCTAssertEqual(error, .changedFingerprint)
        }
    }

    func testDeviceKeyAndReplyValidationAgainstLoopbackSSH() async throws {
        let fixture = try Fixture.read()
        let key = try XCTUnwrap(Data(base64Encoded: fixture.clientSeed))
        let credential = try SSHCredential.phoneKey(.init(ed25519Key: .init(rawRepresentation: key)))
        let host = fixture.host()
        let client = RuwacClient(transport: SavedSSHTransport(host: host, credential: credential))
        let sessions = try await client.sessions()
        XCTAssertEqual(sessions.map(\.name), ["SSH fixture session"])

        for (username, expected) in [
            ("wrong-id", WireError.invalidReply as any Error),
            ("oversized", SavedSSHError.invalidReply as any Error),
        ] {
            let transport = SavedSSHTransport(host: fixture.host(username: username), credential: .password(fixture.password))
            do {
                _ = try await RuwacClient(transport: transport).sessions()
                XCTFail("An invalid SSH reply was accepted")
            } catch let error as WireError {
                XCTAssertEqual(error, expected as? WireError)
            } catch let error as SavedSSHError {
                XCTAssertEqual(error, expected as? SavedSSHError)
            }
        }
    }

    func testFirstUseAndChangedHostKeyBeforeAuthentication() async throws {
        let fixture = try Fixture.read()
        var host = fixture.host(username: "pin-probe")
        host.fingerprint = ""
        let observed = try await SavedSSHTransport.fingerprint(for: host)
        XCTAssertEqual(observed, fixture.fingerprint)

        let key = try XCTUnwrap(Data(base64Encoded: fixture.clientSeed))
        let device = try SSHCredential.phoneKey(.init(ed25519Key: .init(rawRepresentation: key)))
        let credentials: [(String, SSHCredential)] = [
            ("pin-password", .password(fixture.password)), ("pin-device-key", device)
        ]
        for (username, credential) in credentials {
            host.username = username
            host.fingerprint = "SHA256:" + String(repeating: "A", count: 43)
            let client = RuwacClient(transport: SavedSSHTransport(host: host, credential: credential))
            do {
                _ = try await client.sessions()
                XCTFail("Session discovery accepted a changed host key")
            } catch let error as SavedSSHError {
                XCTAssertEqual(error, .changedFingerprint)
            }
        }

        host = fixture.host()
        host.fingerprint = observed + "="
        let client = RuwacClient(transport: SavedSSHTransport(host: host, credential: .password(fixture.password)))
        let sessions = try await client.sessions()
        XCTAssertEqual(sessions.map(\.name), ["SSH fixture session"])
    }

    func testWindowAndPaneInventoryAgainstLoopbackSSH() async throws {
        let fixture = try Fixture.read()
        let client = RuwacClient(transport: SavedSSHTransport(host: fixture.host(), credential: .password(fixture.password)))
        let sessions = try await client.sessions()
        let session = try XCTUnwrap(sessions.first)
        let windows = try await client.inventory(in: session)
        XCTAssertEqual(windows.map(\.name), ["SSH build window", "SSH shell window"])
        XCTAssertEqual(windows.map { $0.panes.map(\.id) }, [
            ["pane_" + String(repeating: "1", count: 32), "pane_" + String(repeating: "2", count: 32)],
            ["pane_" + String(repeating: "3", count: 32)],
        ])
        XCTAssertEqual(windows.map { $0.panes.map(\.ended) }, [[true, false], [false]])

        let stale = RuwacSession(id: "session_" + String(repeating: "9", count: 32), name: "Removed session")
        do {
            _ = try await client.inventory(in: stale)
            XCTFail("A removed session returned an inventory")
        } catch let error as RPCError {
            XCTAssertEqual(error.code, "STALE_ID")
        }
    }

    func testPaneCaptureValidatesOutputAndSupportsLegacyPlainReply() async throws {
        let fixture = try Fixture.read()
        let window = "window_" + String(repeating: "1", count: 32)
        let ended = RuwacPane(id: "pane_" + String(repeating: "1", count: 32), window: window, ended: true)
        let live = RuwacPane(id: "pane_" + String(repeating: "2", count: 32), window: window, ended: false)

        let normal = RuwacClient(transport: SavedSSHTransport(host: fixture.host(), credential: .password(fixture.password)))
        let snapshot = try await normal.snapshot(of: ended, format: .ansi)
        XCTAssertTrue(snapshot.ended)
        XCTAssertEqual(snapshot.format, .ansi)
        XCTAssertEqual(TerminalOutput(snapshot.text, format: snapshot.format).plainText, "SSH saved pane output")

        let oldHost = SavedSSHTransport(host: fixture.host(username: "legacy"), credential: .password(fixture.password))
        let fallback = try await RuwacClient(transport: oldHost).snapshot(of: live, format: .ansi)
        XCTAssertFalse(fallback.ended)
        XCTAssertEqual(fallback.format, .plain)
        XCTAssertEqual(fallback.text, "SSH running pane output")

        let wrong = SavedSSHTransport(host: fixture.host(username: "wrong-pane"), credential: .password(fixture.password))
        do {
            _ = try await RuwacClient(transport: wrong).snapshot(of: live, format: .ansi)
            XCTFail("A reply for another pane was accepted")
        } catch let error as WireError {
            XCTAssertEqual(error, .invalidReply)
        }

        let removed = RuwacPane(id: "pane_" + String(repeating: "9", count: 32), window: window, ended: false)
        do {
            _ = try await normal.snapshot(of: removed, format: .ansi)
            XCTFail("A removed pane returned output")
        } catch let error as RPCError {
            XCTAssertEqual(error.code, "STALE_ID")
        }
    }

    func testSavedTransportRejectsOutOfScopeRuwacRequests() async throws {
        let host = SavedHost(
            name: "Test", hostname: "127.0.0.1", port: 1, username: "test",
            fingerprint: "SHA256:" + String(repeating: "A", count: 43)
        )
        let transport = SavedSSHTransport(host: host, credential: .password("fixture-only"))
        let session = "session_" + String(repeating: "1", count: 32)
        let pane = "pane_" + String(repeating: "1", count: 32)
        let cases: [(RuwacRequest.Method, RuwacRequest.Parameters)] = [
            (.capture, .init(pane: pane, lines: 200)),
            (.capture, .init(pane: pane, lines: 201, buffer: "active")),
            (.capture, .init(pane: pane, lines: 200, buffer: "primary")),
            (.capture, .init(session: session, pane: pane, lines: 200, buffer: "active")),
            (.capture, .init(pane: "other", lines: 200, buffer: "active")),
            (.sessions, .init(session: session)),
            (.windows, .init()),
            (.windows, .init(session: "other")),
            (.panes, .init(session: session, pane: "other")),
            (.sendKey, .init(pane: pane, key: "Enter")),
            (.job, .init(pane: pane, text: "unexpected")),
        ]
        for (method, parameters) in cases {
            let query = RuwacRequest(version: 0, id: UUID().uuidString, method: method, params: parameters)
            let frame = try ProtocolFrame.encode(JSONEncoder().encode(query))
            do {
                _ = try await transport.exchange(frame)
                XCTFail("Saved SSH accepted an unsupported \(method.rawValue) request")
            } catch let error as SavedSSHError {
                XCTAssertEqual(error, .remoteFailure)
            }
        }
    }

    func testDictationReviewChecksTheLiveCommandBytesWithoutTerminalWriteAccess() async throws {
        let fixture = try Fixture.read()
        let client = RuwacClient(transport: SavedSSHTransport(host: fixture.host(username: "dictation-target"),
                                                              credential: .password(fixture.password)))
        let session = RuwacSession(id: "session_" + String(repeating: "1", count: 32), name: "Fixture")
        let pane = RuwacPane(id: "pane_" + String(repeating: "2", count: 32),
                             window: "window_" + String(repeating: "1", count: 32), ended: false)
        let target = try await client.terminalJob(session: session, pane: pane)
        try await client.verify(target, session: session, pane: pane)
        do {
            try await client.verify(target, session: session, pane: pane)
            XCTFail("Changing the live command bytes must invalidate transcript review")
        } catch let error as TerminalInputError {
            XCTAssertEqual(error, .targetChanged)
        }
    }

    func testUnresolvedDaemonAllowsReadsButRejectsTerminalWrites() async throws {
        let fixture = try Fixture.read()
        let pinned = fixture.host(username: "unresolved-input")
        var bookmark = pinned
        bookmark.socket = ""
        let transport = SavedSSHTransport(host: bookmark, credential: .password(fixture.password),
                                          allowsTerminalInput: true)
        let route = try await transport.resolvedPaneHost()
        XCTAssertTrue(route.socket.isEmpty)
        let implicit = SavedSSHTransport.PaneChannel(session: transport, socket: route.socket,
                                                     allowsTerminalInput: true)
        let explicit = SavedSSHTransport.PaneChannel(session: transport, socket: pinned.socket,
                                                     allowsTerminalInput: true)
        let pane = RuwacPane(id: "pane_" + String(repeating: "2", count: 32),
                             window: "window_" + String(repeating: "1", count: 32), ended: false)
        let client = RuwacClient(transport: implicit)
        let before = try await client.snapshot(of: pane)
        XCTAssertTrue(before.text.contains("Paste receipts 0\nEnter receipts 0"))
        let request = RuwacRequest(version: 0, id: UUID().uuidString, method: .sendKey,
                                   params: .init(pane: pane.id, key: "Enter"),
                                   operation: UUID().uuidString + "-key")
        let frame = try ProtocolFrame.encode(JSONEncoder().encode(request))
        let unresolvedChannels: [any RuwacTransport] = [transport, implicit]
        for channel in unresolvedChannels {
            do {
                _ = try await channel.exchange(frame)
                XCTFail("Terminal input reached an unresolved daemon")
            } catch let error as SavedSSHError {
                XCTAssertEqual(error, .remoteFailure)
            }
        }
        let rejected = try await client.snapshot(of: pane)
        XCTAssertTrue(rejected.text.contains("Live tick 2"))
        XCTAssertTrue(rejected.text.contains("Paste receipts 0\nEnter receipts 0"))

        _ = try await explicit.exchange(frame)
        let after = try await client.snapshot(of: pane)
        XCTAssertTrue(after.text.contains("Paste receipts 0\nEnter receipts 1"))
    }

    func testInputChecksForegroundAndNeverContinuesAfterAnUncertainPaste() async throws {
        let fixture = try Fixture.read()
        let session = RuwacSession(id: "session_" + String(repeating: "1", count: 32), name: "Fixture")
        let pane = RuwacPane(id: "pane_" + String(repeating: "2", count: 32),
                             window: "window_" + String(repeating: "1", count: 32), ended: false)
        let text = "plain ž\nsecond line"
        XCTAssertNotNil(TerminalInput.bracketed(text))
        let combining = try XCTUnwrap(TerminalInput.bracketed("\u{0301} ž\nsecond line"))
        XCTAssertTrue(TerminalInput.isBracketed(combining))
        XCTAssertNil(TerminalInput.bracketed("bad\u{1B}[201~"))
        XCTAssertNil(TerminalInput.bracketed(String(repeating: "é", count: 16_385)))
        for (username, expected, pastes, enters) in [
            ("changed-target", TerminalInputError.targetChanged, 0, 0),
            ("changed-after-paste", .pasteQueuedWithoutEnter, 1, 0),
            ("lost-paste", .deliveryUncertain, 1, 0),
            ("lost-enter", .deliveryUncertain, 1, 1),
        ] {
            let client = RuwacClient(transport: SavedSSHTransport(host: fixture.host(username: username),
                credential: .password(fixture.password), allowsTerminalInput: true))
            let target = try await client.terminalJob(session: session, pane: pane)
            do {
                try await client.submit(.text(text), to: target, session: session, pane: pane)
                XCTFail("The input should have stopped")
            } catch let error as TerminalInputError {
                XCTAssertEqual(error, expected)
                XCTAssertEqual(error.requiresDraftInspection, pastes > 0)
            }
            let snapshot = try await client.snapshot(of: pane)
            XCTAssertTrue(snapshot.text.contains("Paste receipts \(pastes)\nEnter receipts \(enters)"))
        }
        let client = RuwacClient(transport: SavedSSHTransport(host: fixture.host(username: "interactive"),
            credential: .password(fixture.password), allowsTerminalInput: true))
        let target = try await client.terminalJob(session: session, pane: pane)
        try await client.submit(.text(text, sendEnter: false), to: target, session: session, pane: pane)
        let staged = try await client.snapshot(of: pane)
        XCTAssertTrue(staged.text.contains("Paste receipts 1\nEnter receipts 0"))
        try await client.submit(.key(.shiftLeft), to: target, session: session, pane: pane)
        try await client.submit(.key(.enter), to: target, session: session, pane: pane)
        let snapshot = try await client.snapshot(of: pane)
        XCTAssertTrue(snapshot.text.contains("Enter receipts 1"))
    }

    func testPinnedConnectionStaysScopedAcrossExecRequests() async throws {
        let fixture = try Fixture.read()
        let host = fixture.host(username: "connection-scope")
        let transport = SavedSSHTransport(host: host, credential: .password(fixture.password))
        let client = RuwacClient(transport: transport)

        let first = try await client.sessions()
        XCTAssertEqual(first.count, 1)
        let session = try XCTUnwrap(first.first)
        XCTAssertNotNil(UUID(uuidString: session.name))
        let inventory = try await client.inventory(in: session)
        XCTAssertEqual(inventory.count, 2)

        let stale = RuwacSession(id: "session_" + String(repeating: "9", count: 32), name: "Removed session")
        do {
            _ = try await client.inventory(in: stale)
            XCTFail("An unavailable session returned inventory")
        } catch let error as RPCError {
            XCTAssertEqual(error.code, "STALE_ID")
        }
        let afterError = try await client.sessions()
        XCTAssertEqual(afterError, first)

        let otherConnection = RuwacClient(
            transport: SavedSSHTransport(host: host, credential: .password(fixture.password))
        )
        let next = try await otherConnection.sessions()
        XCTAssertEqual(next.map(\.id), first.map(\.id))
        XCTAssertNotEqual(next.map(\.name), first.map(\.name))

        transport.disconnect()
        do {
            _ = try await client.sessions()
            XCTFail("A disconnected transport reopened without a new sign-in")
        } catch let error as SavedSSHError {
            XCTAssertEqual(error, .connection)
        }
    }

    @MainActor
    func testConnectionAccessComparesTheCompleteSavedBookmark() throws {
        let host = SavedHost(name: "Test", hostname: "node.example", username: "test")
        let transport = SavedSSHTransport(host: host, credential: .password("fixture-only"))
        let access = SavedHostAccess()
        access.remember(transport)
        XCTAssertTrue(access.current(for: host) === transport)

        var other = host
        other.username = "other"
        XCTAssertNil(access.current(for: other))
        other = host
        other.socket = "/tmp/second.sock"
        XCTAssertNil(access.current(for: other))
        other = host
        other.fingerprint = "SHA256:" + String(repeating: "A", count: 43)
        XCTAssertNil(access.current(for: other))

        access.forget(transport, after: SavedSSHError.remoteFailure)
        XCTAssertTrue(access.current(for: host) === transport)
        access.forget(transport, after: SavedSSHError.connection)
        XCTAssertNil(access.current(for: host))
    }

    func testReviewedPNGExceedingTheSSHWindowArrivesIntact() async throws {
        let fixture = try Fixture.read()
        let host = fixture.host(username: "image-large")
        let transport = SavedSSHTransport(host: host, credential: .password(fixture.password))
        let client = RuwacClient(transport: transport)
        let sessions = try await client.sessions()
        let session = try XCTUnwrap(sessions.first)
        let windows = try await client.inventory(in: session)
        let pane = try XCTUnwrap(windows.first?.panes.first { !$0.ended })
        let job = try await client.terminalJob(session: session, pane: pane)
        let target = try await client.imageTarget(session: session, pane: pane, reviewedJob: job)

        // A 1024-square RGB PNG with one uncompressed DEFLATE block per scanline.
        // Fixed PNG headers and checksums keep this fixture small in the test bundle.
        var png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAABAAAAAQACAIAAADwf7zUADAYBklEQVR4AQ=="))
        let samples = (0..<3072).map { UInt8(truncatingIfNeeded: $0) }
        for y in 0..<1024 {
            png.append(contentsOf: [y == 1023 ? 1 : 0, 0x01, 0x0c, 0xfe, 0xf3, 0])
            png.append(contentsOf: samples)
        }
        png.append(try XCTUnwrap(Data(base64Encoded: "wNNmqCTyf9cAAAAASUVORK5CYII=")))
        let image = PanePNG(bytes: png, sha256: "21910425d405d19c7b0beca186237d73a813c68b3b384eff9358fd6bd474a772", width: 1024, height: 1024)
        let review = PaneImageReview(host: host, agent: target, image: image)
        let receipt = try await transport.attachReviewedImage(review, session: session, pane: pane)
        XCTAssertTrue(receipt.observed)
        XCTAssertFalse(receipt.submitted)
        XCTAssertEqual(receipt.bytes, png.count)
        XCTAssertEqual(receipt.sha256, image.sha256)
    }

    func testReviewedPNGFrameAndReceiptOverPinnedSSH() async throws {
        let fixture = try Fixture.read()
        let bytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP478DwHwAFwAI/Ko64jQAAAABJRU5ErkJggg=="))
        let image = PanePNG(bytes: bytes, sha256: "c3ec764cf81143674982800a03cd0d67764e37632c7de139da4a6e38be2e57a4", width: 1, height: 1)
        for username in ["image-receipt", "image-bad-receipt", "image-lost-receipt", "image-queued"] {
            var host = fixture.host(username: username)
            if username == "image-receipt" {
                let expected = host.socket
                host.socket = ""
                host = try await SavedSSHTransport(host: host, credential: .password(fixture.password)).resolvedPaneHost()
                XCTAssertEqual(host.socket, expected)
            }
            let transport = SavedSSHTransport(host: host, credential: .password(fixture.password))
            let client = RuwacClient(transport: transport)
            let sessions = try await client.sessions()
            let session = try XCTUnwrap(sessions.first)
            let windows = try await client.inventory(in: session)
            let pane = try XCTUnwrap(windows.first?.panes.first { !$0.ended })
            let job = try await client.terminalJob(session: session, pane: pane)
            let target = try await client.imageTarget(session: session, pane: pane, reviewedJob: job)
            if username == "image-receipt" {
                var implicit = host
                implicit.socket = ""
                let unresolved = SavedSSHTransport(host: implicit, credential: .password(fixture.password))
                do {
                    _ = try await unresolved.attachReviewedImage(PaneImageReview(host: implicit, agent: target, image: image),
                                                                 session: session, pane: pane)
                    XCTFail("An unresolved daemon must not receive a reviewed image")
                } catch let error as TerminalInputError {
                    XCTAssertEqual(error, .targetChanged)
                }
                var reviewedHost = host
                reviewedHost.socket = "/tmp/caf\u{e9}.sock"
                var changedHost = reviewedHost
                changedHost.socket = "/tmp/cafe\u{301}.sock"
                let other = SavedSSHTransport(host: changedHost, credential: .password(fixture.password))
                let original = PaneImageReview(host: reviewedHost, agent: target, image: image)
                do {
                    _ = try await other.attachReviewedImage(original, session: session, pane: pane)
                    XCTFail("Changing the socket bytes must invalidate image approval")
                } catch let error as TerminalInputError {
                    XCTAssertEqual(error, .targetChanged)
                }
            }
            let initial = try await client.snapshot(of: pane, format: .plain)
            let initialCount = try XCTUnwrap(Int(initial.text))
            let review = PaneImageReview(host: host, agent: target, image: image)
            do {
                let receipt = try await transport.attachReviewedImage(review, session: session, pane: pane)
                XCTAssertTrue(["image-receipt", "image-queued"].contains(username))
                XCTAssertEqual(receipt.observed, username == "image-receipt")
                XCTAssertFalse(receipt.submitted)
            } catch let error as PaneImageError {
                XCTAssertTrue(["image-bad-receipt", "image-lost-receipt"].contains(username))
                XCTAssertEqual(error, .uncertain)
            }
            let latest = try await client.snapshot(of: pane, format: .plain)
            XCTAssertEqual(Int(latest.text), initialCount + 1)
        }
    }

    func testPaneRoutePreservesExactLinuxSocketBytesAndLegacyBehavior() throws {
        let path = "/run/user/1000/ruwac/e\u{301}.sock "
        XCTAssertEqual(Array(try SavedSSHTransport.paneSocket(from: Data((path + "\0").utf8)).utf8), Array(path.utf8))
        let status = #"{"version":0,"result":{"machine":{"route_for_new_sessions":"/run/ruwac/2.sock"}}}"#
        XCTAssertEqual(try SavedSSHTransport.paneSocket(from: Data(status.utf8)), "/run/ruwac/2.sock")
        XCTAssertEqual(try SavedSSHTransport.paneSocket(from: Data(#"{"version":0,"result":{}}"#.utf8)), "")
        for invalid in ["\0", "relative\0", "/tmp/bad\n\0", "/" + String(repeating: "x", count: 107) + "\0"] {
            XCTAssertThrowsError(try SavedSSHTransport.paneSocket(from: Data(invalid.utf8)))
        }
    }

    func testFramedOutputSubscriptionAndIdleCancellationOverPinnedSSH() async throws {
        let fixture = try Fixture.read()
        let transport = SavedSSHTransport(host: fixture.host(username: "output-events"),
                                          credential: .password(fixture.password))
        let pane = RuwacPane(id: "pane_" + String(repeating: "2", count: 32),
                             window: "window_" + String(repeating: "1", count: 32), ended: false)
        let client = RuwacClient(transport: transport)
        let subscription = try transport.outputEvents()
        defer { subscription.cancel() }
        var events = subscription.refreshes.makeAsyncIterator()
        let ack = try await events.next()
        XCTAssertEqual(ack, .revision(4))
        let active = try await client.snapshot(of: pane)
        XCTAssertEqual(active.text, "Event channel active")
        let update = try await events.next()
        XCTAssertEqual(update, .revision(7))
        subscription.cancel()

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        repeat {
            let capture = try await client.snapshot(of: pane)
            if capture.text == "Event channel closed" { return }
            try await Task.sleep(for: .milliseconds(50))
        } while clock.now < deadline
        XCTFail("The SSH event channel stayed open after cancellation.")
    }

    func testPickerReviewAuthenticatesAndKeepsTheExactDaemonAndSession() async throws {
        let fixture = try Fixture.read()
        let original = fixture.host()
        let connection = SavedSSHTransport(host: original, credential: .password(fixture.password))
        let sessions = try await RuwacClient(transport: connection).sessions()
        let session = try XCTUnwrap(sessions.first)
        let review = try await ReviewedThreadPicker(provider: .claude, session: session, connection: connection)
        var edited = original
        edited.socket = "/tmp/replacement.sock"
        XCTAssertEqual(review.route.socket, original.socket)
        XCTAssertEqual(review.session, session)
        XCTAssertEqual(review.provider, .claude)
        XCTAssertThrowsError(try connection.pickerTransport(on: edited))
        edited = original
        edited.username = "other"
        XCTAssertThrowsError(try connection.pickerTransport(on: edited))
        edited = original
        edited.socket = ""
        XCTAssertThrowsError(try connection.pickerTransport(on: edited))
        do {
            _ = try await ReviewedThreadPicker(provider: .codex,
                session: RuwacSession(id: "session_" + String(repeating: "9", count: 32), name: "Gone"),
                connection: connection)
            XCTFail("Reviewed a missing session")
        } catch let error as ThreadPickerError {
            XCTAssertEqual(error, .sessionChanged)
        }
        let wrong = SavedSSHTransport(host: original, credential: .password(fixture.password + "-incorrect"))
        do {
            _ = try await ReviewedThreadPicker(provider: .codex, session: session, connection: wrong)
            XCTFail("An invalid password produced an actionable review")
        } catch let error as SavedSSHError {
            XCTAssertEqual(error, .authentication)
        }
    }

    func testCustomSocketIsShellQuoted() {
        let host = SavedHost(
            name: "Test", hostname: "node.example", username: "test",
            executable: "/fixture/ruwac", socket: "/tmp/one's socket"
        )
        let transport = SavedSSHTransport(host: host, credential: .password("fixture-only"))
        XCTAssertEqual(transport.command, #"exec '/fixture/ruwac' --socket '/tmp/one'\''s socket' request"#)
    }

    func testResolvedThreadDaemonSupportsResumeAndReceiptLookupOverSSH() async throws {
        let fixture = try Fixture.read()
        var bookmark = fixture.host(username: "threads-ui")
        bookmark.socket = ""
        let credential = SSHCredential.password(fixture.password)
        let route = try await SavedSSHTransport(host: bookmark, credential: credential).resolvedPaneHost()
        XCTAssertEqual(route.socket, "/fixture/socket path")
        let transport = SavedSSHTransport(host: route, credential: credential)
        let threads = SavedThreadClient(transport: transport)
        let page = try await threads.search(provider: .claude, query: "Claude fixture", offset: 0, includeInternal: false)
        let thread = try XCTUnwrap(page.threads.first)
        let receipt = try await threads.resume(thread, provider: .claude)
        let client = RuwacClient(transport: transport)
        let sessions = try await client.sessions()
        let session = try XCTUnwrap(sessions.first { $0.id == receipt.sessionID })
        let windows = try await client.inventory(in: session)
        let pane = try XCTUnwrap(windows.flatMap(\.panes).first { $0.id == receipt.paneID })
        let snapshot = try await client.snapshot(of: pane)
        XCTAssertEqual(snapshot.text, "Resumed fixture output")
    }

    func testCodexAndClaudeThreadMetadataAndExactResumeAgainstLoopbackSSH() async throws {
        let fixture = try Fixture.read()
        let transport = SavedSSHTransport(host: fixture.host(username: "threads"), credential: .password(fixture.password))
        let threads = SavedThreadClient(transport: transport)
        let first = try await threads.search(provider: .codex, query: "Page fixture", offset: 0, includeInternal: false)
        XCTAssertEqual(first.threads.count, 100)
        let next = try XCTUnwrap(first.nextOffset)
        let second = try await threads.search(provider: .codex, query: "Page fixture", offset: next, includeInternal: false)
        XCTAssertEqual(second.threads.count, 1)
        XCTAssertNil(second.nextOffset)
        let hidden = try await threads.search(provider: .codex, query: "Internal fixture", offset: 0, includeInternal: false)
        XCTAssertTrue(hidden.threads.isEmpty)
        let reviews = try await threads.search(provider: .codex, query: "Internal fixture", offset: 0, includeInternal: true)
        let review = try XCTUnwrap(reviews.threads.first)
        XCTAssertTrue(review.internalReview)
        XCTAssertFalse(review.canResume)
        let direct = try await transport.exchangeThreads(.init(action: .resume, provider: .codex,
            threadID: review.id, folder: review.folder, executable: "/fixture/ruwac", socket: "/fixture/socket path"))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: direct) as? [String: Any])
        XCTAssertEqual((envelope["error"] as? [String: String])?["code"], "INTERNAL")

        let duplicates = try await threads.search(provider: .claude, query: "duplicate", offset: 0, includeInternal: false)
        XCTAssertEqual(duplicates.threads.count, 1)
        XCTAssertFalse(try XCTUnwrap(duplicates.threads.first).canResume)
        let nested = try await threads.search(provider: .claude, query: "Nested fixture", offset: 0, includeInternal: false)
        XCTAssertTrue(nested.threads.isEmpty)

        for provider in ThreadProvider.allCases {
            let page = try await threads.search(provider: provider, query: "\(provider.name) fixture", offset: 0, includeInternal: false)
            let thread = try XCTUnwrap(page.threads.first)
            XCTAssertTrue(thread.canResume)
            XCTAssertTrue(thread.folder.hasSuffix("Project O'Neil & team"))
            XCTAssertEqual(thread.archived, provider == .codex)
            let changedFolder = try await transport.exchangeThreads(.init(action: .resume, provider: provider,
                threadID: thread.id, folder: thread.folder + " changed", executable: "/fixture/ruwac",
                socket: "/fixture/socket path"))
            let refused = try XCTUnwrap(JSONSerialization.jsonObject(with: changedFolder) as? [String: Any])
            XCTAssertEqual((refused["error"] as? [String: String])?["code"], "FOLDER")
            let created = try await threads.resume(thread, provider: provider)
            XCTAssertTrue(created.created)
            let reuse = try await threads.resume(thread, provider: provider)
            XCTAssertFalse(reuse.created)
            XCTAssertEqual(reuse.sessionID, created.sessionID)
            XCTAssertEqual(reuse.paneID, created.paneID)
            let client = RuwacClient(transport: transport)
            let sessions = try await client.sessions()
            XCTAssertTrue(sessions.contains { $0.id == "session_" + String(repeating: "e", count: 32) })
            let session = try XCTUnwrap(sessions.first { $0.id == reuse.sessionID })
            let windows = try await client.inventory(in: session)
            XCTAssertEqual(windows.flatMap(\.panes).first?.id, created.paneID)
        }
    }

    func testOpeningDashboardRowsChecksTheCurrentForegroundOverPinnedSSH() async throws {
        let fixture = try Fixture.read()
        for username in ["dashboard-live", "dashboard-replaced"] {
            let client = RuwacClient(transport: SavedSSHTransport(host: fixture.host(username: username),
                                                                  credential: .password(fixture.password)))
            let rows = try await client.dashboardJobs()
            let row = try XCTUnwrap(rows.first { $0.provider == "Codex" })
            let current = try await client.terminalJob(session: .init(id: row.session, name: row.sessionName),
                                                      pane: .init(id: row.pane, window: row.window, ended: row.ended))
            if username == "dashboard-live" {
                try row.verifySelection(current)
                XCTAssertTrue(current.acceptsInput)
            } else {
                XCTAssertThrowsError(try row.verifySelection(current)) {
                    XCTAssertEqual($0 as? DashboardError, .selectionChanged)
                }
            }
        }
    }

    func testLostThreadResumeReplyDoesNotResendTheLaunch() async throws {
        let fixture = try Fixture.read()
        let transport = SavedSSHTransport(host: fixture.host(username: "threads-loss"), credential: .password(fixture.password))
        let threads = SavedThreadClient(transport: transport)
        let page = try await threads.search(provider: .claude, query: "Claude fixture", offset: 0, includeInternal: false)
        let thread = try XCTUnwrap(page.threads.first)
        do {
            _ = try await threads.resume(thread, provider: .claude)
            XCTFail("The missing response must not be reported as a successful resume")
        } catch let error as SavedSSHError {
            XCTAssertEqual(error, .remoteFailure)
        }
        let sessions = try await RuwacClient(transport: transport).sessions()
        XCTAssertEqual(sessions.filter { $0.name == "claude-" + thread.id }.count, 1)
    }

    func testPickerTransportRejectsUnreviewedCommandsBeforeSSH() async throws {
        let host = SavedHost(name: "Test", hostname: "127.0.0.1", port: 1, username: "test",
                             fingerprint: "SHA256:" + String(repeating: "A", count: 43))
        let session = "session_" + String(repeating: "1", count: 32)
        let provider = ThreadProvider.codex
        let valid = RuwacRequest.Parameters(session: session, name: provider.windowTitle, argv: provider.arguments)
        var changed = valid
        changed.argv = ["codex", "exec"]
        for (enabled, params) in [(false, valid), (true, changed)] {
            let connection = SavedSSHTransport(host: host, credential: .password("fixture"))
            let transport = SavedSSHTransport.PaneChannel(session: connection, socket: host.socket, allowsThreadPicker: enabled)
            let request = RuwacRequest(version: 0, id: UUID().uuidString, method: .openPicker,
                                       params: params, operation: UUID().uuidString)
            do {
                _ = try await transport.exchange(ProtocolFrame.encode(JSONEncoder().encode(request)))
                XCTFail("Unreviewed provider command was accepted")
            } catch let error as SavedSSHError {
                XCTAssertEqual(error, .remoteFailure)
            }
        }
    }

    private struct Fixture: Decodable {
        let port: Int
        let fingerprint: String
        let password: String
        let clientSeed: String

        static func read() throws -> Self {
            guard let raw = ProcessInfo.processInfo.environment["RUWAC_SSH_FIXTURE"] else {
                throw XCTSkip("Start the isolated SSH fixture to run the transport acceptance test.")
            }
            return try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
        }

        func host(username: String = "fixture") -> SavedHost {
            SavedHost(
                name: "Fixture", hostname: "127.0.0.1", port: port, username: username, fingerprint: fingerprint,
                executable: "/fixture/ruwac", socket: "/fixture/socket path"
            )
        }
    }
}

extension SavedSSHTransportTests {
    func testReviewedFolderChangeStopsStandaloneEnter() async throws {
        let fixture = try Fixture.read()
        let client = RuwacClient(transport: SavedSSHTransport(host: fixture.host(username: "changed-folder"),
            credential: .password(fixture.password), allowsTerminalInput: true))
        let session = RuwacSession(id: "session_" + String(repeating: "1", count: 32), name: "Fixture")
        let pane = RuwacPane(id: "pane_" + String(repeating: "2", count: 32),
                             window: "window_" + String(repeating: "1", count: 32), ended: false)
        let target = try await client.terminalJob(session: session, pane: pane)
        do {
            try await client.submit(.key(.enter), to: target, session: session, pane: pane)
            XCTFail("Enter reached a changed working folder")
        } catch let error as TerminalInputError {
            XCTAssertEqual(error, .targetChanged)
        }
        let output = try await client.snapshot(of: pane)
        XCTAssertTrue(output.text.contains("Enter receipts 0"))
    }

    func testReviewedForegroundDistinguishesLinuxSpellingAndMissingMetadata() throws {
        typealias Foreground = TerminalJob.Foreground
        let reviewed = Foreground(pid: 8, command: "Café", cwd: "/tmp/Café")
        XCTAssertNotEqual(reviewed, Foreground(pid: 8, command: "Cafe\u{301}", cwd: reviewed.cwd))
        XCTAssertNotEqual(reviewed, Foreground(pid: 8, command: reviewed.command, cwd: "/tmp/Cafe\u{301}"))
        let legacy = try JSONDecoder().decode(Foreground.self, from: Data(#"{"pid":8,"command":"Café"}"#.utf8))
        XCTAssertNil(legacy.cwd)
        XCTAssertNotEqual(legacy, reviewed)
        XCTAssertEqual(legacy, Foreground(pid: 8, command: reviewed.command))
    }
}
