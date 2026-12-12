import SwiftUI

struct SavedThreadsView: View {
    let host: SavedHost
    let workspace: SavedHostWorkspace
    let tabActions: ConnectionTabActions?
    private var access: SavedHostAccess { workspace.access }

    @Environment(\.dismiss) private var dismiss
    @FocusState private var queryFocused: Bool
    @State private var transport: SavedSSHTransport?
    @State private var provider = ThreadProvider.codex
    @State private var query = ""
    @State private var showInternal = false
    @State private var rows: [SavedThread] = []
    @State private var visibleFilter: SavedThreadCache.Filter?
    @State private var nextOffset: Int?
    @State private var warning: String?
    @State private var searched = false
    @State private var didStart = false
    @State private var enteringPassword = false
    @State private var lookup: Lookup?
    @State private var pending: Resume?
    @State private var reviewing: Review?
    @State private var selected: Resume?
    @State private var confirmResume = false
    @State private var destination: Destination?
    @State private var failure: String?
    @State private var resumeUncertain = false

    private struct Lookup: Identifiable {
        let id = UUID()
        let provider: ThreadProvider
        let query: String
        let offset: Int
        let showInternal: Bool

        var filter: SavedThreadCache.Filter {
            .init(provider: provider, query: query, includesInternal: showInternal)
        }
    }

    private struct Review: Identifiable {
        let id = UUID()
        let provider: ThreadProvider
        let thread: SavedThread
    }

    private struct Resume: Identifiable {
        let id = UUID()
        let provider: ThreadProvider
        let thread: SavedThread
        let host: SavedHost
    }

    private struct Destination: Hashable {
        let host: SavedHost
        let session: RuwacSession
        let selection: TerminalSelection
    }

    var body: some View {
        NavigationStack {
            List {
                searchControls
                if lookup != nil {
                    ProgressView("Searching \(provider.name) threads…")
                }
                if let failure {
                    Text(failure).foregroundStyle(.secondary)
                        .accessibilityIdentifier("thread-error")
                }
                if resumeUncertain {
                    Button("Close and Check Sessions", action: { dismiss() })
                }
                if reviewing != nil { ProgressView("Checking RUWAC connection…") }
                if pending != nil { ProgressView("Opening Thread…") }
                if rows.isEmpty && searched && nextOffset == nil && lookup == nil && failure == nil {
                    ContentUnavailableView("No Matching Threads", systemImage: "magnifyingglass")
                }
                ForEach(rows, content: threadRow)
                if let nextOffset {
                    Button("More Threads") { search(offset: nextOffset) }
                        .disabled(lookup != nil || reviewing != nil || pending != nil)
                }
                if let warning { Text(warning).font(.footnote).foregroundStyle(.secondary) }
            }
            .navigationTitle("Saved Threads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { closeButton }
            .navigationDestination(item: $destination) { target in
                SavedPaneOutputView(host: host, workspace: workspace, session: target.session, terminal: target.selection,
                                    showsThreads: false, initialRoute: target.host, tabActions: tabActions)
                    .toolbar { closeButton }
            }
        }
        .interactiveDismissDisabled(pending != nil)
        .task {
            guard !didStart else { return }
            didStart = true
            if let current = access.current(for: host) { authenticate(current) }
            else if !access.requiresManualReconnect { connect() }
        }
        .task(id: lookup?.id) {
            guard let lookup, let transport else { return }
            await load(lookup, using: transport)
        }
        .task(id: reviewing?.id) {
            guard let reviewing, let transport else { return }
            await prepare(reviewing, using: transport)
        }
        .task(id: pending?.id) {
            guard let pending, let transport else { return }
            await resume(pending, using: transport)
        }
        .sheet(isPresented: $enteringPassword) {
            SSHPasswordSheet(host: host, explanation: "Sign in to search saved threads on this account.",
                             connect: authenticate)
        }
        .alert("Resume this \(selected?.provider.name ?? provider.name) thread?",
               isPresented: $confirmResume, presenting: selected) { selection in
            Button("Resume Thread") {
                guard pending == nil, !resumeUncertain, selection.provider == provider,
                      rows.contains(selection.thread), selection.thread.canResume else { return }
                lookup = nil
                pending = selection
            }
            Button("Cancel", role: .cancel) { selected = nil }
        } message: { selection in
            let folder = selection.thread.folder
            let title = selection.thread.displayTitle
            if selection.host.socket.isEmpty {
                Text("\(title)\n\(folder)\n\nRUWAC opens or reuses a separate terminal on \(host.name).")
            } else {
                Text("\(title)\n\(folder)\n\nRUWAC opens or reuses a terminal on \(host.name) using \(selection.host.socket).")
            }
        }
    }

    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close") { dismiss() }.disabled(pending != nil)
        }
    }

    private var searchControls: some View {
        Section {
            Picker("Thread provider", selection: $provider) {
                ForEach(ThreadProvider.allCases) { provider in Text(provider.name).tag(provider) }
            }
            .pickerStyle(.segmented)
            .onChange(of: provider) { _, _ in
                query = ""
                search(useRecent: true)
            }
            TextField("Find thread or folder", text: $query)
                .focused($queryFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { search() }
                .onChange(of: query) { _, _ in
                    let filter = currentFilter
                    guard lookup?.filter != filter, visibleFilter != filter else { return }
                    lookup = nil
                    visibleFilter = nil
                    rows = []
                    nextOffset = nil
                    warning = nil
                    searched = false
                }
            if provider == .codex {
                Toggle("Show internal safety reviews", isOn: $showInternal)
                    .onChange(of: showInternal) { _, _ in search(useRecent: true) }
            }
            Button(transport == nil ? "Sign In" : "Search") {
                if transport == nil { connect() } else { search() }
            }
            .accessibilityIdentifier("thread-search-submit")
        } header: {
            Text(verbatim: host.name)
        }
        .disabled(pending != nil || reviewing != nil)
    }

    private func threadRow(_ thread: SavedThread) -> some View {
        Button {
            reviewing = Review(provider: provider, thread: thread)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: thread.displayTitle).font(.headline)
                Text(verbatim: thread.folder).font(.subheadline)
                HStack {
                    if thread.updated > 0 {
                        Text(Date(timeIntervalSince1970: TimeInterval(thread.updated)), style: .date)
                    }
                    if thread.archived { Text("Archived") }
                }
                .font(.caption)
                if thread.internalReview {
                    Text("Internal safety review · Cannot resume").font(.caption)
                } else if !thread.canResume {
                    Text("Resume unavailable").font(.caption)
                }
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("saved-thread-" + thread.id)
        .disabled(!thread.canResume || reviewing != nil || pending != nil || resumeUncertain)
    }

    private func connect() {
        guard !host.fingerprint.isEmpty else { failure = SavedSSHError.hostKeyUnavailable.localizedDescription; return }
        if let saved = SavedHostPassword.connection(for: host) {
            authenticate(saved)
        } else if host.auth == .password {
            enteringPassword = true
        } else {
            do { authenticate(.init(host: host, credential: .phoneKey(try PhoneSSHKey.load()))) }
            catch { failure = error.localizedDescription }
        }
    }

    private func authenticate(_ transport: SavedSSHTransport) {
        self.transport = transport
        search(useRecent: true)
    }

    private var currentFilter: SavedThreadCache.Filter {
        .init(provider: provider, query: query, includesInternal: provider == .codex && showInternal)
    }

    private func search(offset: Int = 0, useRecent: Bool = false) {
        guard pending == nil else { return }
        queryFocused = false
        lookup = nil
        failure = nil
        if offset == 0 {
            visibleFilter = nil
            rows = []
            nextOffset = nil
            warning = nil
            searched = false
        }
        guard let transport else { return }
        let filter = currentFilter
        if useRecent, offset == 0, let page = workspace.savedThreads.recent(filter, on: transport) {
            show(page, for: filter)
            return
        }
        guard query.unicodeScalars.count <= 200 else {
            failure = "Enter up to 200 characters to search."
            return
        }
        lookup = Lookup(provider: provider, query: query, offset: offset, showInternal: provider == .codex && showInternal)
    }

    private func load(_ operation: Lookup, using transport: SavedSSHTransport) async {
        defer { if lookup?.id == operation.id { lookup = nil } }
        let client = SavedThreadClient(transport: transport)
        do {
            let page = try await client.search(provider: operation.provider, query: operation.query,
                                               offset: operation.offset, includeInternal: operation.showInternal)
            try Task.checkCancellation()
            guard lookup?.id == operation.id, currentFilter == operation.filter else { return }
            access.remember(transport)
            let existing = Set(rows.map(\.id))
            let loaded = SavedThreadCache.Page(rows: rows + page.threads.filter { !existing.contains($0.id) },
                                                nextOffset: page.nextOffset, warning: page.warning)
            workspace.savedThreads.remember(loaded, for: operation.filter, on: transport)
            show(loaded, for: operation.filter)
        } catch {
            if !Task.isCancelled, lookup?.id == operation.id {
                if (error as? SavedSSHError)?.requiresReconnect == true {
                    access.forget(transport, after: error)
                    self.transport = nil
                }
                failure = error.localizedDescription
            }
        }
    }

    private func show(_ page: SavedThreadCache.Page, for filter: SavedThreadCache.Filter) {
        visibleFilter = filter
        rows = page.rows
        nextOffset = page.nextOffset
        warning = page.warning
        searched = true
    }

    private func prepare(_ review: Review, using transport: SavedSSHTransport) async {
        defer { if reviewing?.id == review.id { reviewing = nil } }
        failure = nil
        do {
            let route: SavedHost
            if let pinned = workspace.startedDaemonRoute {
                route = pinned
            } else {
                route = try await transport.resolvedPaneHost()
            }
            try Task.checkCancellation()
            guard reviewing?.id == review.id, review.provider == provider, rows.contains(review.thread) else { return }
            selected = Resume(provider: review.provider, thread: review.thread, host: route)
            confirmResume = true
        } catch {
            if !Task.isCancelled, reviewing?.id == review.id { failure = error.localizedDescription }
        }
    }

    private func resume(_ operation: Resume, using transport: SavedSSHTransport) async {
        defer { pending = nil }
        failure = nil
        do {
            let receipt = try await SavedThreadClient(transport: transport)
                .resume(operation.thread, provider: operation.provider, socket: operation.host.socket)
            let client = RuwacClient(transport: SavedSSHTransport.PaneChannel(session: transport, socket: operation.host.socket))
            guard let session = try await client.sessions().first(where: { $0.id == receipt.sessionID }) else {
                throw SavedThreadError.terminalUnavailable
            }
            let inventory = try await client.inventory(in: session)
            guard let pane = inventory.flatMap(\.panes).first(where: { $0.id == receipt.paneID }) else {
                throw SavedThreadError.terminalUnavailable
            }
            try Task.checkCancellation()
            destination = Destination(
                host: operation.host, session: session, selection: TerminalSelection(pane: pane, title: operation.thread.displayTitle)
            )
        } catch let refusal as ThreadRefusal where refusal.code != "UNCONFIRMED" {
            failure = refusal.localizedDescription
        } catch SavedThreadError.pythonUnavailable {
            failure = SavedThreadError.pythonUnavailable.localizedDescription
        } catch {
            resumeUncertain = true
            failure = "The thread may have opened. Check Sessions before trying again."
        }
    }
}
