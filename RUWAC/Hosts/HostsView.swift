import NetworkExtension
import SwiftUI
import UniformTypeIdentifiers

struct HostsView: View {
    private enum Selection: Hashable {
        case saved(String)
        case demo(DemoHost)
    }

    private enum Sheet: Identifiable {
        case add
        case edit(SavedHost)
        case review(HostImportReview)
        case support
        case vpn

        var id: String {
            switch self {
            case .add: "add"
            case .edit(let host): "edit-\(host.id)"
            case .review(let review): review.id.uuidString
            case .support: "support"
            case .vpn: "vpn"
            }
        }
    }

    @State private var paneTranscripts = PaneTranscripts()
    let catalog: HostCatalog
    let vpn: VPNSettingsController?
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection: Selection?
    @State private var sidebarSelection: Selection?
    @State private var search = ""
    @State private var openHosts = OpenHostTabs()
    @State private var workspaces: [HostTabIdentity: SavedHostWorkspace] = [:]
    @State private var sheet: Sheet?
    @State private var choosingFile = false
    @State private var readingFile = false
    @State private var importError: String?
    @State private var removal: SavedHost?
    @State private var removalError: String?

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { sidebarSelection }, set: navigateFromSidebar)) {
                Section("Saved hosts") {
                    if let issue = catalog.loadIssue {
                        Text(issue)
                        Button("Retry", action: catalog.reload)
                    } else if catalog.hosts.isEmpty {
                        Text("No saved hosts").foregroundStyle(.secondary)
                    } else if filteredHosts.isEmpty {
                        Text("No matching hosts").foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredHosts) { host in
                            NavigationLink(value: Selection.saved(host.id)) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: host.name)
                                    Text(verbatim: host.login)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("saved-host-" + host.id)
                        }
                    }
                    if readingFile { ProgressView("Reading host JSON…") }
                }
                if search.isEmpty, let vpn {
                    Section {
                        VPNHostRow(controller: vpn) { sheet = .vpn }
                    }
                }
                if search.isEmpty {
                    Section("Demo hosts") {
                        ForEach(DemoHost.allCases) { host in
                            NavigationLink(value: Selection.demo(host)) {
                                Label(host.title, systemImage: "server.rack")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Hosts")
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search hosts")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("About and Support", systemImage: "info.circle") { sheet = .support }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Import JSON", systemImage: "square.and.arrow.down", action: chooseFile)
                        .disabled(readingFile || catalog.loadIssue != nil)
                    Button("Add Host", systemImage: "plus") { sheet = .add }
                        .disabled(readingFile || catalog.loadIssue != nil)
                }
            }
        } detail: {
            Group {
                if let host = selectedSavedHost, let workspace = workspaces[HostTabIdentity(host)] {
                    NavigationStack(path: path(for: host.id, workspace: workspace)) {
                        SavedHostConnectionView(host: host, catalog: catalog, workspace: workspace,
                                                tabActions: tabActions(for: host),
                                                editHost: { sheet = .edit(host) },
                                                removeHost: { removal = host })
                    }
                    .id(HostTabIdentity(host))
                } else if case .demo(let host) = selection {
                    NavigationStack { DemoHostView(host: host) }.id(host)
                } else {
                    ContentUnavailableView("Choose a Host", systemImage: "server.rack")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let host = selectedSavedHost, catalog.hosts.count > 1 || openHosts.ids.count > 1 {
                    connectionBar(host)
                }
            }
        }
        .onChange(of: selection, initial: true) { _, selected in
            if case .saved(let id) = selected {
                openHosts.open(id)
                reconcileWorkspaces()
            }
        }
        .onChange(of: catalog.hosts.map(HostTabIdentity.init)) { _, hosts in
            let ids = hosts.map(\.id)
            if case .saved(let id) = selection {
                selection = openHosts.retain(ids, selecting: id).map { .saved($0) }
            } else {
                openHosts.retain(ids)
            }
            reconcileWorkspaces()
        }
        .task(id: scenePhase) {
            if scenePhase == .active { try? await vpn?.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)) { _ in
            Task { try? await vpn?.refresh() }
        }
        .environment(paneTranscripts)
        .navigationSplitViewStyle(.balanced)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json, .plainText, .data]) { result in
            switch result {
            case .success(let url): previewImport { try HostImport.read(from: url) }
            case .failure(let error as CocoaError) where error.code == .userCancelled: break
            case .failure: importError = "Unable to open host JSON."
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .add:
                HostEditorView(save: catalog.add)
            case .edit(let host):
                HostEditorView(original: host) { try catalog.update($0, replacing: host) }
            case .support:
                let connected = catalog.hosts.count { host in
                    workspaces[HostTabIdentity(host)]?.access.current(for: host) != nil
                }
                SupportView(savedHosts: catalog.hosts.count, openTabs: openHosts.ids.count,
                            retainedConnections: connected, vpn: vpn)
            case .vpn:
                if let vpn { VPNSettingsSheet(controller: vpn) }
            case .review(let review):
                HostImportReviewView(plan: review.plan) { approved in
                    try catalog.commit(review, approveCorrections: approved)
                }
            }
        }
        .alert("Remove Saved Host?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { host in
            Button("Remove Host", role: .destructive) { remove(host) }
            Button("Cancel", role: .cancel) { removal = nil }
        } message: { host in
            Text("Remove the saved bookmark for \(host.name) from this device?")
        }
        .alert("Couldn’t Remove Host", isPresented: Binding(
            get: { removalError != nil }, set: { if !$0 { removalError = nil } }
        )) {
            Button("OK") { removalError = nil }
        } message: {
            Text(removalError ?? "")
        }
        .alert("Couldn’t Import Hosts", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    private var filteredHosts: [SavedHost] {
        guard !search.isEmpty else { return catalog.hosts }
        return catalog.hosts.filter { host in
            [host.name, host.hostname, host.group].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    private func connectionBar(_ active: SavedHost) -> some View {
        let titles = OpenHostTabs.titles(for: catalog.hosts)
        return HStack {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(openHosts.ids, id: \.self) { id in
                        if let host = catalog.hosts.first(where: { $0.id == id }) {
                            Button {
                                selectHost(id)
                            } label: {
                                Text(titles[host.id] ?? host.name)
                                    .lineLimit(1)
                                    .frame(maxWidth: 145)
                            }
                            .accessibilityLabel(titles[host.id] ?? host.name)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("host-tab-" + id)
                            .accessibilityAddTraits(id == active.id ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private func path(for id: String, workspace: SavedHostWorkspace) -> Binding<NavigationPath> {
        Binding(get: { workspace.path }, set: {
            if selection == .saved(id) { workspace.path = $0 }
        })
    }

    private func reconcileWorkspaces() {
        let identities = Set(catalog.hosts.filter { openHosts.ids.contains($0.id) }.map(HostTabIdentity.init))
        for (identity, workspace) in workspaces where !identities.contains(identity) {
            workspace.access.disconnect()
            workspaces.removeValue(forKey: identity)
        }
        for identity in identities where workspaces[identity] == nil {
            workspaces[identity] = SavedHostWorkspace()
        }
    }

    private func navigateFromSidebar(_ destination: Selection?) {
        let previous = sidebarSelection
        sidebarSelection = destination
        if destination == nil, case .saved(let id) = previous,
           !catalog.hosts.contains(where: { $0.id == id }) {
            return
        }
        selection = destination
    }

    private func selectHost(_ id: String) {
        openHosts.open(id)
        reconcileWorkspaces()
        selection = .saved(id)
    }

    private func tabActions(for active: SavedHost) -> ConnectionTabActions? {
        guard catalog.hosts.count > 1 || openHosts.ids.count > 1 else { return nil }
        let titles = OpenHostTabs.titles(for: catalog.hosts)
        return ConnectionTabActions(
            choices: catalog.hosts.map { .init(id: $0.id, title: titles[$0.id] ?? $0.name) },
            select: selectHost,
            close: {
                let next = openHosts.close(active.id)
                reconcileWorkspaces()
                selection = next.map { .saved($0) }
                if next == nil { sidebarSelection = nil }
            }
        )
    }

    private var selectedSavedHost: SavedHost? {
        guard case .saved(let id) = selection else { return nil }
        return catalog.hosts.first { $0.id == id }
    }

    private func remove(_ host: SavedHost) {
        do {
            try catalog.remove(host)
            let neighbor = openHosts.close(host.id)
            reconcileWorkspaces()
            if sidebarSelection == .saved(host.id) { sidebarSelection = neighbor.map { .saved($0) } }
            if selection == .saved(host.id) { selection = neighbor.map { .saved($0) } }
        } catch {
            removalError = error.localizedDescription
        }
    }

    private func chooseFile() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["RUWAC_UI_TEST_CATALOG"] != nil, let json = environment["RUWAC_UI_TEST_HOST_JSON"] {
            previewImport {
                let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
                try Data(json.utf8).write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                return try HostImport.read(from: file)
            }
            return
        }
        #endif
        choosingFile = true
    }

    private func previewImport(read: @escaping @Sendable () throws -> [SavedHost]) {
        readingFile = true
        Task {
            defer { readingFile = false }
            do {
                let incoming = try await Task.detached(operation: read).value
                sheet = .review(try catalog.review(incoming))
            } catch {
                importError = (error as? HostCatalogError)?.localizedDescription ?? "Unable to read host JSON."
            }
        }
    }
}

struct HostMetadataRows: View {
    let host: SavedHost

    var body: some View {
        LabeledContent("Address", value: host.address)
        LabeledContent("SSH username", value: host.username.isEmpty ? "Not set" : host.username)
        LabeledContent("Authentication", value: host.auth.title)
        if !host.group.isEmpty { LabeledContent("Group", value: host.group) }
        LabeledContent("RUWAC executable", value: host.executable)
        LabeledContent("RUWAC socket", value: host.socket.isEmpty ? "Default" : host.socket)
        LabeledContent("Expected fingerprint", value: host.fingerprint.isEmpty ? "Not set" : host.fingerprint)
            .textSelection(.enabled)
    }
}
