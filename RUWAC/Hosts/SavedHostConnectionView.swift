import NIOSSH
import SwiftUI

struct SavedHostConnectionView: View {
    private struct Request: Identifiable {
        let id = UUID()
        let transport: SavedSSHTransport?
    }

    private struct Enrollment: Identifiable {
        let id = UUID()
        let key: NIOSSHPrivateKey
        let transport: SavedSSHTransport
    }

    private enum Sheet: Identifiable {
        case password, fingerprint(String), publicKey(String), enrollKey(NIOSSHPrivateKey)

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
    @State private var enrollment: Enrollment?
    @State private var sheet: Sheet?
    @State private var sessions: [RuwacSession]?
    @State private var failure: String?
    @State private var passwordSaved = false
    @State private var showingThreads = false

    var body: some View {
        Form {
            Section("Sessions") {
                if request != nil {
                    ProgressView(host.fingerprint.isEmpty ? "Checking Host Key…" : "Discovering Sessions…")
                    Button("Cancel Discovery") { request = nil }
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
                if let sessions {
                    if sessions.isEmpty {
                        Text("No Sessions").foregroundStyle(.secondary)
                    } else {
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
                if !host.fingerprint.isEmpty, !host.username.isEmpty, host.executable == SavedHost.defaultExecutable {
                    NavigationLink(value: RemotePackagesDestination.packages) {
                        Label("RUWAC Packages", systemImage: "shippingbox")
                    }
                }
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
                sheet = nil
            }
        }
        .onDisappear { request = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                request?.transport?.disconnect()
                request = nil
                access.disconnect()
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
            case .enrollKey(let key):
                EnrollPhoneKeySheet(host: host, key: key) { password in
                    guard scenePhase == .active, enrollment == nil else { return }
                    failure = nil
                    let transport = SavedSSHTransport(host: host, credential: .password(password))
                    enrollment = Enrollment(key: key, transport: transport)
                }
            case .publicKey(let key):
                NavigationStack {
                    Form {
                        Text("Add this public key to the SSH account before discovering sessions.")
                        Text(verbatim: key).textSelection(.enabled)
                    }
                    .navigationTitle("Phone SSH Key")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { self.sheet = nil } }
                    }
                }
            }
        }
    }

    private func discover() {
        failure = nil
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
        do { sheet = .enrollKey(try PhoneSSHKey.load()) }
        catch { failure = error.localizedDescription }
    }

    private func installKey(_ operation: Enrollment) async {
        defer {
            operation.transport.disconnect()
            if enrollment?.id == operation.id { enrollment = nil }
        }
        do {
            try await operation.transport.enrollPhoneKey(operation.key)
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
            sheet = .publicKey(String(openSSHPublicKey: key.publicKey) + " RUWAC")
        } catch {
            failure = error.localizedDescription
        }
    }

    private func run(_ operation: Request) async {
        defer { if request?.id == operation.id { request = nil } }
        do {
            if let transport = operation.transport {
                let found = try await RuwacClient(transport: transport).sessions()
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
            if let transport = operation.transport { access.forget(transport, after: error) }
            failure = error.localizedDescription
        }
    }
}

struct SSHPasswordSheet: View {
    let host: SavedHost
    var explanation: LocalizedStringKey = "Enter the SSH password for this account."
    let connect: (SavedSSHTransport) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var rememberPassword = false

    var body: some View {
        NavigationStack {
            Form {
                Text(verbatim: host.login)
                SecureField("SSH password", text: $password)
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
