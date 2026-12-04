import NIOSSH
import SwiftUI

struct SavedHostConnectionView: View {
    private enum ConnectionAction {
        case discover, openAvailable, start(SavedHost), prepareFirstSession, createFirstSession(SavedHost)

        var reviewedRoute: SavedHost? {
            switch self {
            case .start(let route), .createFirstSession(let route): route
            default: nil
            }
        }
    }

    private struct Request: Identifiable {
        let id = UUID()
        let transport: SavedSSHTransport?
        var action = ConnectionAction.discover
    }

    private struct OpenTerminal: Hashable {
        let route: SavedHost
        let session: RuwacSession
        let selection: TerminalSelection
    }

    private struct DaemonStartReview: Identifiable {
        let id = UUID()
        let transport: SavedSSHTransport
        let route: SavedHost
    }

    private struct Enrollment: Identifiable {
        let id = UUID()
        let key: NIOSSHPrivateKey
        let comment: String
        let transport: SavedSSHTransport
    }

    private enum Sheet: Identifiable {
        case password, fingerprint(String), publicKey(String, String), enrollKey(NIOSSHPrivateKey, String)

        var id: Int {
            switch self {
            case .password: 0
            case .fingerprint: 1
            case .publicKey: 2
            case .enrollKey: 3
            }
        }
    }

    let host: SavedHost
    let catalog: HostCatalog
    let workspace: SavedHostWorkspace
    let tabActions: ConnectionTabActions?
    @Environment(\.connectionTabActive) private var tabActive
    let editHost: () -> Void
    let removeHost: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    private var access: SavedHostAccess { workspace.access }
    @State private var request: Request?
    @State private var availableStart: DaemonStartReview?
    @State private var openTerminal: OpenTerminal?
    @State private var reviewingStart: DaemonStartReview?
    @State private var approvedStart: DaemonStartReview?
    @State private var reviewingFirstSession: DaemonStartReview?
    @State private var approvedFirstSession: DaemonStartReview?
    @State private var enrollment: Enrollment?
    @State private var sheet: Sheet?
    @State private var sessions: [RuwacSession]?
    @State private var failure: String?
    @State private var passwordSaved = false
    @State private var showingThreads = false

    var body: some View {
        Form {
            Section("Sessions") {
                if let request {
                    switch request.action {
                    case .start:
                        ProgressView("Starting RUWAC…")
                    case .createFirstSession:
                        ProgressView("Opening the First Session…")
                    case .openAvailable, .prepareFirstSession:
                        ProgressView("Checking Available Terminals…")
                        Button("Cancel Discovery") { self.request = nil }
                    case .discover:
                        ProgressView(host.fingerprint.isEmpty ? "Checking Host Key…" : "Discovering Sessions…")
                        Button("Cancel Discovery") { self.request = nil }
                    }
                } else {
                    Button(sessions == nil ? "Discover Sessions" : "Refresh Sessions", action: discover)
                        .disabled(host.username.isEmpty || enrollment != nil)
                }
                if host.username.isEmpty {
                    Text("Set an SSH username to discover sessions.")
                        .foregroundStyle(.secondary)
                }
                if let failure {
                    Text(failure)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("ssh-discovery-error")
                }
                if let availableStart, request == nil {
                    Button("Review Starting RUWAC", systemImage: "play.circle") { reviewingStart = availableStart }
                }
                if let sessions {
                    if sessions.isEmpty {
                        Text("No Sessions").foregroundStyle(.secondary)
                        Button("Review Opening First Session", systemImage: "plus.rectangle") {
                            prepareFirstSession()
                        }
                        .disabled(request != nil || access.current(for: host) == nil)
                    } else {
                        Button("Open Available Terminal", systemImage: "terminal", action: openAvailableTerminal)
                            .disabled(request != nil || access.current(for: host) == nil)
                        NavigationLink(value: AgentDashboardDestination.dashboard) {
                            Label("Agents and Panes", systemImage: "rectangle.grid.2x2")
                        }
                        ForEach(sessions) { session in
                            NavigationLink(value: session) {
                                Label { Text(verbatim: session.name) } icon: { Image(systemName: "terminal") }
                            }
                        }
                    }
                }
            }
            Section {
                Button("Saved Threads", systemImage: "list.bullet.rectangle") { showingThreads = true }
                    .disabled(host.username.isEmpty || host.fingerprint.isEmpty)
                if !host.fingerprint.isEmpty, !host.username.isEmpty, host.executable == SavedHost.defaultExecutable {
                    NavigationLink(value: RemotePackagesDestination.packages) {
                        Label("RUWAC Packages", systemImage: "shippingbox")
                    }
                    .accessibilityIdentifier("host-ruwac-packages")
                }
            }
            Section("Connection details") {
                HostMetadataRows(host: host)
                if !host.fingerprint.isEmpty && !host.username.isEmpty {
                    SavedHostRouteCheck(host: host)
                        .id(host)
                }
                if host.auth == .phoneKey {
                    Button("Show Phone SSH Key", action: showPublicKey)
                } else {
                    if enrollment != nil {
                        ProgressView("Installing and verifying the phone key…")
                    } else {
                        Button("Enroll Phone SSH Key", systemImage: "key", action: reviewKeyEnrollment)
                            .disabled(request != nil || !SavedHostPassword.canStore(host))
                    }
                    if passwordSaved {
                        Button("Forget Saved Password", systemImage: "key.slash", role: .destructive) {
                            do {
                                try SavedHostPassword.forget(host)
                                passwordSaved = false
                            } catch { failure = error.localizedDescription }
                        }
                    }
                }
            }
            Section("Manage saved host") {
                Button("Edit Host", systemImage: "pencil", action: editHost)
                    .accessibilityIdentifier(tabActive ? "edit-saved-host" : "")
                Button(role: .destructive, action: removeHost) {
                    Label("Remove Host", systemImage: "trash")
                }
                .accessibilityIdentifier(tabActive ? "remove-saved-host" : "")
            }
        }
        .onAppear { passwordSaved = SavedHostPassword.isSaved(for: host) }
        .onReceive(NotificationCenter.default.publisher(for: .savedHostPasswordChanged)) { change in
            guard change.object as? String == host.id else { return }
            passwordSaved = SavedHostPassword.isSaved(for: host)
            if let issue = change.userInfo?["error"] as? String { failure = issue }
        }
        .accessibilityHidden(!tabActive)
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { ConnectionTabsMenu(actions: tabActions) }
        }
        .navigationDestination(for: AgentDashboardDestination.self) { _ in
            AgentDashboard(host: host, workspace: workspace, tabActions: tabActions)
        }
        .navigationDestination(for: RemotePackagesDestination.self) { _ in
            RemotePackagesView(host: host, access: access)
        }
        .navigationDestination(for: RuwacSession.self) { session in
            SavedSessionInventoryView(host: host, workspace: workspace, session: session, tabActions: tabActions)
        }
        .navigationDestination(item: $openTerminal) { terminal in
            SavedPaneOutputView(host: host, workspace: workspace, session: terminal.session,
                                terminal: terminal.selection, initialRoute: terminal.route, tabActions: tabActions)
        }
        .task(id: enrollment?.id) {
            guard let enrollment else { return }
            await installKey(enrollment)
        }
        .task(id: request?.id) {
            guard let request else { return }
            await run(request)
        }
        .onChange(of: tabActive) { _, active in
            if !active {
                request = nil
                availableStart = nil
                reviewingStart = nil
                approvedStart = nil
                reviewingFirstSession = nil
                approvedFirstSession = nil
                sheet = nil
            }
        }
        .onDisappear { request = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                request?.transport?.disconnect()
                request = nil
                availableStart = nil
                reviewingStart = nil
                approvedStart = nil
                reviewingFirstSession = nil
                approvedFirstSession = nil
                access.disconnect()
            }
        }
        .sheet(item: $reviewingStart, onDismiss: startReviewedDaemon) { review in
            NavigationStack {
                Form {
                    Text(verbatim: review.route.login)
                    Text(verbatim: review.route.executable)
                    Text(verbatim: review.route.socket)
                    Text("Start or reuse this daemon. Existing sessions stay open.")
                }
                .navigationTitle("Start RUWAC")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { reviewingStart = nil }
                            .accessibilityIdentifier("cancel-daemon-start")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Start RUWAC") {
                            approvedStart = review
                            reviewingStart = nil
                        }
                        .accessibilityIdentifier("approve-daemon-start")
                    }
                }
            }
        }
        .sheet(item: $reviewingFirstSession, onDismiss: openReviewedFirstSession) { review in
            NavigationStack {
                Form {
                    Text(verbatim: review.route.login)
                    Text(verbatim: review.route.executable)
                    Text(verbatim: review.route.socket)
                    Text("Open session a with the account’s cx command when present, or Codex Resume. RUWAC checks again that no sessions exist before opening it.")
                }
                .navigationTitle("Open First Session")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { reviewingFirstSession = nil }
                            .accessibilityIdentifier("cancel-first-session")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Open Session") {
                            approvedFirstSession = review
                            reviewingFirstSession = nil
                        }
                        .accessibilityIdentifier("approve-first-session")
                    }
                }
            }
        }
        .sheet(isPresented: $showingThreads) { SavedThreadsView(host: host, workspace: workspace, tabActions: tabActions) }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .password:
                SSHPasswordSheet(host: host) { start($0) }
            case .fingerprint(let fingerprint):
                SSHFingerprintSheet(address: host.address, fingerprint: fingerprint) {
                    do {
                        try catalog.confirmFingerprint(fingerprint, for: host)
                        self.sheet = nil
                    } catch {
                        self.sheet = nil
                        failure = error.localizedDescription
                    }
                }
            case .enrollKey(let key, let comment):
                EnrollPhoneKeySheet(host: host, publicKey: "\(String(openSSHPublicKey: key.publicKey)) \(comment)") { password in
                    guard scenePhase == .active, enrollment == nil else { return }
                    failure = nil
                    let transport = SavedSSHTransport(host: host, credential: .password(password))
                    enrollment = Enrollment(key: key, comment: comment, transport: transport)
                }
            case .publicKey(let key, let comment):
                PhoneSSHKeySheet(publicKey: key, comment: comment)
            }
        }
    }

    private func discover() {
        failure = nil
        availableStart = nil
        if host.fingerprint.isEmpty {
            start(nil)
        } else if let current = access.current(for: host) {
            start(current)
        } else if let saved = SavedHostPassword.connection(for: host) {
            start(saved)
        } else if host.auth == .password {
            sheet = .password
        } else {
            do { start(.init(host: host, credential: .phoneKey(try PhoneSSHKey.load()))) }
            catch { failure = error.localizedDescription }
        }
    }

    private func start(_ transport: SavedSSHTransport?) {
        failure = nil
        sessions = nil
        request = Request(transport: transport)
    }

    private func reviewKeyEnrollment() {
        do { sheet = .enrollKey(try PhoneSSHKey.load(), try PhoneSSHKey.comment()) }
        catch { failure = error.localizedDescription }
    }

    private func installKey(_ operation: Enrollment) async {
        defer {
            operation.transport.disconnect()
            if enrollment?.id == operation.id { enrollment = nil }
        }
        do {
            try await operation.transport.enrollPhoneKey(operation.key, comment: operation.comment)
            try Task.checkCancellation()
            guard enrollment?.id == operation.id else { return }
            var updated = host
            updated.auth = .phoneKey
            try catalog.update(updated, replacing: host)
            access.disconnect()
        } catch {
            if !Task.isCancelled, enrollment?.id == operation.id { failure = error.localizedDescription }
        }
    }

    private func showPublicKey() {
        do {
            let key = try PhoneSSHKey.load()
            sheet = .publicKey(String(openSSHPublicKey: key.publicKey), try PhoneSSHKey.comment())
        } catch {
            failure = error.localizedDescription
        }
    }

    private func openAvailableTerminal() {
        guard request == nil, tabActive, scenePhase == .active, let transport = access.current(for: host) else { return }
        failure = nil
        availableStart = nil
        request = Request(transport: transport, action: .openAvailable)
    }

    private func startReviewedDaemon() {
        let review = approvedStart
        approvedStart = nil
        guard let review, availableStart?.id == review.id, tabActive, scenePhase == .active, request == nil else { return }
        availableStart = nil
        failure = nil
        request = Request(transport: review.transport, action: .start(review.route))
    }

    private func prepareFirstSession() {
        guard request == nil, sessions?.isEmpty == true, tabActive, scenePhase == .active,
              let transport = access.current(for: host) else { return }
        failure = nil
        request = Request(transport: transport, action: .prepareFirstSession)
    }

    private func openReviewedFirstSession() {
        let review = approvedFirstSession
        approvedFirstSession = nil
        guard let review, tabActive, scenePhase == .active, request == nil, sessions?.isEmpty == true,
              access.current(for: host) === review.transport else { return }
        sessions = nil
        failure = nil
        request = Request(transport: review.transport, action: .createFirstSession(review.route))
    }

    private func run(_ operation: Request) async {
        defer { if request?.id == operation.id { request = nil } }
        do {
            if let transport = operation.transport {
                let route: SavedHost?
                switch operation.action {
                case .openAvailable, .prepareFirstSession:
                    if let pinned = workspace.startedDaemonRoute {
                        route = pinned
                    } else {
                        route = try await transport.resolvedPaneHost()
                    }
                    guard route?.socket.isEmpty == false else { throw SavedSSHError.invalidReply }
                default:
                    route = operation.action.reviewedRoute ?? workspace.startedDaemonRoute
                }
                var createdSession: String?
                switch operation.action {
                case .start(let reviewed):
                    try await transport.startReviewedDaemon(on: reviewed)
                case .createFirstSession(let reviewed):
                    createdSession = try await transport.createReviewedFirstSession(on: reviewed, operation: operation.id)
                default:
                    break
                }
                let reader = SavedSSHTransport.PaneChannel(session: transport, socket: route?.socket ?? host.socket)
                let client = RuwacClient(transport: reader)
                let found = try await client.sessions()
                try Task.checkCancellation()
                guard request?.id == operation.id else { return }
                switch operation.action {
                case .prepareFirstSession:
                    if found.isEmpty, let route {
                        reviewingFirstSession = DaemonStartReview(transport: transport, route: route)
                    }
                case .createFirstSession:
                    if let createdSession, let session = found.first(where: { $0.id == createdSession }), let route {
                        try await showPreferredTerminal(using: client, in: [session], route: route, request: operation)
                    } else if let createdSession, !found.contains(where: { $0.id == createdSession }) {
                        throw SavedSSHError.invalidReply
                    }
                    if let route { workspace.startedDaemonRoute = route }
                case .openAvailable:
                    if let route { try await showPreferredTerminal(using: client, in: found, route: route, request: operation) }
                case .start:
                    workspace.startedDaemonRoute = route
                case .discover:
                    break
                }
                try Task.checkCancellation()
                guard request?.id == operation.id else { return }
                access.remember(transport)
                sessions = found
                passwordSaved = SavedHostPassword.isSaved(for: host)
            } else {
                let fingerprint = try await SavedSSHTransport.fingerprint(for: host)
                try Task.checkCancellation()
                if request?.id == operation.id { sheet = .fingerprint(fingerprint) }
            }
        } catch {
            guard !Task.isCancelled, request?.id == operation.id else { return }
            if let transport = operation.transport {
                access.forget(transport, after: error)
                if case .discover = operation.action, !host.fingerprint.isEmpty,
                   (error as? SavedSSHError) == .remoteFailure,
                   let stopped = try? await transport.reviewableStoppedDaemon(on: workspace.startedDaemonRoute ?? host) {
                    guard !Task.isCancelled, request?.id == operation.id else { return }
                    availableStart = DaemonStartReview(transport: transport, route: stopped)
                }
            }
            switch operation.action {
            case .start:
                failure = "Couldn’t confirm the RUWAC daemon is ready. Refresh Sessions before trying again."
            case .createFirstSession:
                failure = "The first session might have opened. Refresh Sessions before trying again."
            default:
                failure = error.localizedDescription
            }
        }
    }
    private func showPreferredTerminal(using client: RuwacClient, in sessions: [RuwacSession], route: SavedHost,
                                       request operation: Request) async throws {
        let preferred = try await client.preferredTerminal(in: sessions)
        try Task.checkCancellation()
        guard request?.id == operation.id else { return }
        guard let (session, window, pane) = preferred else {
            failure = "No terminal panes are available."
            return
        }
        let title = window.name.isEmpty ? window.id : window.name
        openTerminal = OpenTerminal(route: route, session: session, selection: TerminalSelection(pane: pane, title: title))
    }
}

struct SSHPasswordSheet: View {
    let host: SavedHost
    var explanation: LocalizedStringKey = "Enter the SSH password for this account."
    let connect: (SavedSSHTransport) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var rememberPassword = false
    @FocusState private var passwordFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Text(verbatim: host.login)
                SecureField("SSH password", text: $password)
                    .focused($passwordFocused)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { passwordFocused = true })
                    .accessibilityIdentifier("ssh-password")
                Text(explanation)
                    .foregroundStyle(.secondary)
                if SavedHostPassword.canStore(host) {
                    Toggle("Save Password in Keychain", isOn: $rememberPassword)
                    if rememberPassword {
                        Text("Use the saved password for this verified host while this device is unlocked.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .task {
                await Task.yield()
                if !Task.isCancelled { passwordFocused = true }
            }
            .navigationTitle("SSH Sign-In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In") {
                        let secret = password
                        password = ""
                        dismiss()
                        connect(SavedHostPassword.connection(for: host, password: secret, remember: rememberPassword))
                    }
                    .disabled(password.isEmpty)
                    .accessibilityIdentifier("ssh-submit-password")
                }
            }
        }
    }
}

private struct SSHFingerprintSheet: View {
    let address: String
    let fingerprint: String
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var verified = false

    var body: some View {
        NavigationStack {
            Form {
                Text(verbatim: address)
                Text(verbatim: fingerprint)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("ssh-fingerprint")
                Text("Compare this SHA256 fingerprint with your server administrator or another trusted source.")
                Toggle("I verified this fingerprint", isOn: $verified)
                    .accessibilityIdentifier("ssh-fingerprint-confirmation")
            }
            .navigationTitle("Verify SSH Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Fingerprint", action: confirm)
                        .disabled(!verified)
                }
            }
        }
    }
}
