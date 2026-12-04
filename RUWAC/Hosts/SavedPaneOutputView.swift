import AVFoundation
import SwiftUI

@MainActor
@Observable
final class SavedPaneMemory {
    var observedHost: SavedHost?
    var dashboardSelection: DashboardJob?
    var snapshot: PaneSnapshot?
    var readFailure: String?
    var identity: TerminalJob?
    var draft = ""
    var selectedImage: PanePNG?
    var reviewedImage: PaneImageReview?
    var colors = true
    var following = true
    let viewport = TerminalViewport()
    var live = true
    var deliveryNotice: String?
    var unconfirmedWindow = false
}

@MainActor
@Observable
final class SavedTerminalWorkspace {
    private(set) var active: SavedTerminalDestination
    private(set) var memories: [SavedTerminalDestination.ID: SavedPaneMemory]
    let inventory = SavedTerminalInventory()

    init(_ initial: SavedTerminalDestination, route: SavedHost?, dashboardSelection: DashboardJob? = nil) {
        active = initial
        let memory = SavedPaneMemory()
        memory.observedHost = route
        memory.dashboardSelection = dashboardSelection
        memories = [initial.id: memory]
    }

    func select(_ destination: SavedTerminalDestination) {
        guard destination.id != active.id else { return }
        if memories[destination.id] == nil {
            let memory = SavedPaneMemory()
            memory.observedHost = memories[active.id]?.observedHost
            memories[destination.id] = memory
        }
        active = destination
    }
}

struct SavedPaneOutputView: View {
    let host: SavedHost
    let workspace: SavedHostWorkspace
    let showsThreads: Bool
    let tabActions: ConnectionTabActions?
    private let terminal: SavedTerminalWorkspace
    private let openedFromDashboard: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var fullscreenDestination: SavedTerminalDestination.ID?

    init(host: SavedHost, workspace: SavedHostWorkspace, session: RuwacSession, terminal: TerminalSelection,
         showsThreads: Bool = true, initialRoute: SavedHost? = nil, tabActions: ConnectionTabActions? = nil,
         dashboardSelection: DashboardJob? = nil) {
        self.host = host
        self.workspace = workspace
        self.showsThreads = showsThreads
        self.tabActions = tabActions
        self.openedFromDashboard = dashboardSelection != nil
        self.terminal = workspace.terminal(.init(session: session, terminal: terminal), route: initialRoute,
                                           dashboardSelection: dashboardSelection)
    }

    var body: some View {
        let active = terminal.active
        if let memory = terminal.memories[active.id] {
            SavedTerminalPaneView(host: host, workspace: workspace, session: active.session, terminal: active.terminal,
                                  showsThreads: showsThreads, tabActions: tabActions, memory: memory,
                                  inventory: terminal.inventory, selectTerminal: terminal.select,
                                  returnToAgents: openedFromDashboard ? { dismiss() } : nil,
                                  fullscreenDestination: $fullscreenDestination)
                .id(active.id)
        }
    }
}

private struct SavedTerminalPaneView: View {
    let host: SavedHost
    let workspace: SavedHostWorkspace
    private var access: SavedHostAccess { workspace.access }
    let session: RuwacSession
    let terminal: TerminalSelection
    let showsThreads: Bool
    let tabActions: ConnectionTabActions?
    @Bindable var memory: SavedPaneMemory
    let inventory: SavedTerminalInventory
    let selectTerminal: (SavedTerminalDestination) -> Void
    let returnToAgents: (() -> Void)?
    @Binding var fullscreenDestination: SavedTerminalDestination.ID?
    private let deliveryJournal = TerminalDeliveryJournal(catalog: HostCatalog.applicationFile)

    @Environment(PaneTranscripts.self) private var paneTranscripts
    @Environment(\.connectionTabActive) private var tabActive
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var drafting: Bool
    @State private var transport: SavedSSHTransport?
    @State private var job: TerminalJob?
    @State private var showingAttachment = false
    @State private var fullscreen = false
    @State private var fullscreenDraft = false
    @State private var passwordPrompt = false
    @State private var showingThreads = false
    @State private var restoreFullscreenAfterThreads = false
    @State private var showingSessions = false
    @State private var selectedSessionTerminal: SavedTerminalDestination?
    @State private var returningToFullscreen = false
    @State private var showingWindows = false
    @State private var chosenWindowAction: WindowAction?
    @State private var confirmingWindow = false
    @State private var approvedWindow = false
    @State private var windowRequest: WindowRequest?
    @State private var navigationAfterFullscreen: FullscreenNavigation?
    @State private var windowNote: String?
    @State private var didStart = false
    @State private var failure: String?
    @State private var checkedOutputAvailable = false
    @State private var proposed: ProposedInput?
    @State private var confirming = false
    @State private var reviewingImageSend = false
    @State private var showingKeys = false
    @State private var keyAction: TerminalKeyAction?
    @State private var showingKeyPreferences = false
    @AppStorage(TerminalKeyPreferences.storageKey) private var confirmedKeys = TerminalKeyPreferences.defaults
    @State private var pending: PendingInput?
    @State private var revision = 0

    @State private var dictation = PaneDictation()
    @State private var dictationNotice: String?
    @State private var transcriptReview: UUID?
    @State private var transcriptTarget: TerminalJob?

    private struct Refresh: Equatable {
        let revision: Int
        let foreground: Bool
    }

    private struct ProposedInput {
        let input: TerminalInput
        let target: TerminalJob
        var picker: TerminalPickerInput?
        var image: PaneImageReview?
        var preserveDraft = false
    }

    private struct PendingInput: Identifiable {
        let id = UUID()
        let proposal: ProposedInput
        let transport: SavedSSHTransport
        let socket: String
    }

    private enum FullscreenNavigation {
        case agents
        case threads
        case window(SavedTerminalDestination)
    }

    private enum TerminalKeyAction {
        case preferences
        case input(TerminalInput, TerminalJob, SavedSSHTransport, preserveDraft: Bool)
    }

    private enum WindowAction { case next, review }

    private struct WindowRequest: Identifiable {
        enum Kind { case next, shell }
        let id = UUID()
        let kind: Kind
        let route: SavedHost
        let connection: SavedSSHTransport
    }

    private var canChangeConnection: Bool {
        pending == nil && windowRequest == nil &&
        !confirming && !reviewingImageSend && !passwordPrompt && !showingKeys && tabActive && scenePhase == .active
    }

    private var refreshTask: Refresh {
        Refresh(revision: revision, foreground: tabActive && scenePhase == .active)
    }

    private var canPickSession: Bool { transport != nil && canChangeConnection }

    private var canChooseWindow: Bool { canPickSession && memory.observedHost?.socket.isEmpty == false }

    private var inputEnabled: Bool {
        transport != nil && memory.observedHost?.socket.isEmpty == false &&
        job?.acceptsInput == true && failure == nil && memory.readFailure == nil &&
        memory.snapshot?.ended == false && memory.deliveryNotice == nil && pending == nil && windowRequest == nil && tabActive && scenePhase == .active &&
        transcriptReview == nil && dictation.phase == .idle && dictation.transcript.isEmpty
    }

    var body: some View {
        terminalSheets(paneScreen, inFullscreen: false)
    }

    private var paneScreen: some View {
        paneContent
        .navigationTitle(terminal.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ConnectionTabsMenu(actions: tabActions) {
                    suspendDictation()
                    drafting = false
                }
            }
            if memory.snapshot != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Reconnect", systemImage: "link", action: reconnect)
                        .disabled(!canChangeConnection)
                }
            }
            if showsThreads {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Threads", systemImage: "list.bullet.rectangle", action: showThreads)
                        .disabled(pending != nil || passwordPrompt)
                }
            }
        }
        .task(id: tabActive && scenePhase == .active) {
            guard tabActive, scenePhase == .active, !didStart else { return }
            didStart = true
            if let current = access.current(for: host) { connect(current) }
            else if !access.requiresManualReconnect { reconnect() }
        }
        .task(id: refreshTask) { [refreshTask] in
            guard refreshTask == self.refreshTask, refreshTask.foreground,
                  memory.readFailure == nil, let transport else { return }
            await observe(using: transport)
        }
        .task(id: pending?.id) {
            guard let pending else { return }
            await deliver(pending)
        }
        .task(id: windowRequest?.id) {
            guard let windowRequest else { return }
            await openWindow(windowRequest)
        }
        .task(id: transcriptReview) {
            guard let transcriptReview else { return }
            await reviewDictationTarget(transcriptReview)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase != .active && dictation.phase != .authorizing) {
                suspendDictation()
            }
            if phase == .background {
                closeWindows()
                closeTerminalKeys()
                passwordPrompt = false
                access.disconnect()
                transport = nil
                job = nil
                checkedOutputAvailable = false
                fullscreenDestination = nil
                returningToFullscreen = false
                restoreFullscreenAfterThreads = false
                navigationAfterFullscreen = nil
                confirmingWindow = false
                approvedWindow = false
            }
        }
        .onChange(of: tabActive) { _, active in
            if !active {
                closeWindows()
                closeTerminalKeys()
                suspendDictation()
                drafting = false
                fullscreen = false
                fullscreenDestination = nil
                returningToFullscreen = false
                selectedSessionTerminal = nil
                showingSessions = false
                showingThreads = false
                restoreFullscreenAfterThreads = false
                navigationAfterFullscreen = nil
                job = nil
                checkedOutputAvailable = false
                passwordPrompt = false
                confirming = false
                reviewingImageSend = false
                confirmingWindow = false
                approvedWindow = false
                proposed = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) {
            dictation.handleInterruption($0)
        }
        .onDisappear {
            suspendDictation()
            if let transcriptTarget {
                paneTranscripts.save(dictation.transcript, host: memory.observedHost ?? host, job: transcriptTarget)
            }
        }
        .sheet(isPresented: $showingSessions, onDismiss: finishSessions) { sessionsPicker }
        .sheet(isPresented: $showingThreads, onDismiss: finishThreads) {
            SavedThreadsView(host: host, workspace: workspace, tabActions: tabActions)
        }
        .sheet(isPresented: $showingWindows, onDismiss: finishWindows) {
            NavigationStack {
                List {
                    windowActions { action in
                        chosenWindowAction = action
                        showingWindows = false
                    }
                }
                .navigationTitle("Windows")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: closeWindows) }
                }
            }
        }
        .onChange(of: fullscreen) { _, enabled in
            drafting = false
            suspendDictation()
            if !enabled { fullscreenDraft = false }
        }
        .onChange(of: canRestoreFullscreen, initial: true) { _, ready in
            if ready {
                fullscreenDestination = nil
                fullscreen = true
            }
        }
    }

    private var paneContent: some View {
        ZStack {
            if let snapshot = memory.snapshot {
                snapshotView(snapshot)
            } else if transport != nil && memory.readFailure == nil {
                ProgressView("Loading Pane Output…")
            } else {
                ContentUnavailableView {
                    Label("Pane Output", systemImage: "terminal")
                } description: {
                    if let message = failure ?? memory.readFailure { Text(message) }
                } actions: {
                    if transport != nil {
                        Button("Retry Pane Output", action: refresh)
                            .disabled(!canChangeConnection)
                        Button("Sessions") { showSessions() }
                            .disabled(!canPickSession)
                            .accessibilityIdentifier("terminal-sessions")
                    } else {
                        Button(failure == nil ? "Load Pane Output" : "Reconnect", action: reconnect)
                    }
                }
            }
        }
    }

    private func snapshotView(_ snapshot: PaneSnapshot) -> some View {
        let options = pickerOptions(in: snapshot)
        return SnapshotPresentation(title: terminal.title, snapshot: snapshot, isDemo: false, colors: $memory.colors,
                             fullscreen: $fullscreen, following: $memory.following, viewport: memory.viewport,
                             refresh: refresh, statusOverride: outputStatus, canFollow: true,
                             canRefreshFullscreen: transport != nil, openSessions: openSessionsAction,
                             disconnectSSH: disconnectAction, onDismissFullscreen: finishFullscreenNavigation,
                             readingPaused: showingThreads || showingSessions || showingWindows || confirmingWindow,
                             readingConnection: transport.map(ObjectIdentifier.init), readingTarget: job,
                             needsReadingVerification: !snapshot.ended && transport != nil,
                             verifyReading: snapshot.ended ? nil : liveReadingVerification,
                             pickerOptions: options,
                             pickerEnabled: inputEnabled, choosePickerOption: { choice in
                                 reviewPickerChoice(choice, options: options, snapshot: snapshot)
                             }) { perform in
            fullscreenTerminalActions(perform)
        } footer: { inFullscreen in
            terminalFooter(inFullscreen: inFullscreen)
        }
    }

    private var liveReadingVerification: (@MainActor () async throws -> Void)? {
        guard let transport, let route = memory.observedHost, !route.socket.isEmpty,
              let job, job.acceptsInput, memory.readFailure == nil else { return nil }
        let client = RuwacClient(transport: SavedSSHTransport.PaneChannel(session: transport, socket: route.socket))
        return { try await client.verify(job, session: session, pane: terminal.pane) }
    }

    @ViewBuilder private func fullscreenTerminalActions(_ perform: @escaping (@escaping () -> Void) -> Void) -> some View {
        if returnToAgents != nil {
            Button("Back to Agents", systemImage: "rectangle.grid.2x2") {
                perform {
                    guard canChangeConnection else { return }
                    suspendDictation()
                    drafting = false
                    navigationAfterFullscreen = .agents
                    fullscreen = false
                }
            }
            .disabled(!canChangeConnection)
        }
        if showsThreads {
            Button("Choose Thread", systemImage: "list.bullet.rectangle") { perform(showThreads) }
                .disabled(!canPickSession)
        }
        windowActions { action in perform { applyWindowAction(action) } }
        if memory.snapshot?.ended == false {
            Button(memory.live ? "Pause automatic refresh" : "Resume automatic refresh", systemImage: "arrow.clockwise") {
                perform {
                    guard canPickSession else { return }
                    memory.live.toggle()
                    refresh()
                }
            }
            .disabled(!canPickSession)
        }
    }

    @ViewBuilder private func windowActions(_ choose: @escaping (WindowAction) -> Void) -> some View {
        Button("Next Window") { choose(.next) }
            .disabled(!canChooseWindow)
        Button("New Window") { choose(.review) }
            .disabled(!canChooseWindow || memory.unconfirmedWindow)
    }

    private func closeWindows() {
        chosenWindowAction = nil
        showingWindows = false
    }

    private func finishWindows() {
        let action = chosenWindowAction
        chosenWindowAction = nil
        if let action { applyWindowAction(action) }
    }

    private func applyWindowAction(_ action: WindowAction) {
        guard canChooseWindow else { return }
        switch action {
        case .next: requestWindow(.next)
        case .review: reviewWindow()
        }
    }

    private var disconnectAction: (() -> Void)? {
        guard canPickSession else { return nil }
        return { disconnectByUser() }
    }

    @ViewBuilder private var sessionsPicker: some View {
        if let transport {
            SavedTerminalSessionsView(
                transport: SavedSSHTransport.PaneChannel(session: transport, socket: memory.observedHost?.socket ?? host.socket),
                                      current: .init(session: session, terminal: terminal),
                                      inventory: inventory) { destination in
                selectedSessionTerminal = destination
                showingSessions = false
            }
        }
    }
    private var openSessionsAction: (() -> Void)? {
        guard canPickSession else { return nil }
        return { showSessions(returnToFullscreen: true) }
    }

    private var canRestoreFullscreen: Bool {
        fullscreenDestination == SavedTerminalDestination(session: session, terminal: terminal).id &&
        memory.snapshot != nil && tabActive && scenePhase == .active && !showingSessions
    }


    @ViewBuilder
    private var dictationControls: some View {
        switch dictation.phase {
        case .idle where dictation.transcript.isEmpty:
            Button("Dictate on device", systemImage: "mic", action: beginDictation)
            .disabled(!canReviewDictation)
        case .idle:
            Button("Add to Draft", systemImage: "text.append") {
                transcriptReview = UUID()
            }
            .disabled(!canReviewDictation)
            Button("Discard Transcript", role: .destructive) {
                transcriptReview = nil
                dictationNotice = nil
                dictation.discardTranscript()
            }
        case .authorizing:
            ProgressView("Preparing Dictation…")
            Button("Cancel Dictation") { dictation.cancel() }
        case .recording:
            Button("Finish Dictation", systemImage: "stop.circle") { dictation.stop() }
            Button("Cancel Dictation") { dictation.cancel() }
        case .finishing:
            ProgressView("Finishing Dictation…")
            Button("Cancel Dictation") { dictation.cancel() }
        }
        if transcriptReview != nil && dictation.phase == .idle { ProgressView("Checking terminal…") }
        if !dictation.transcript.isEmpty {
            Text(verbatim: dictation.transcript)
                .font(.callout)
                .accessibilityLabel("Dictation transcript")
                .accessibilityValue(dictation.transcript)
                .accessibilityIdentifier("dictation-transcript")
        }
        if let issue = dictation.issue {
            Text(issue).font(.footnote).foregroundStyle(.secondary)
        }
        if let dictationNotice { Text(dictationNotice).font(.footnote) }
    }

    private func beginDictation() {
        dictationNotice = nil
        transcriptReview = UUID()
    }

    private func suspendDictation() {
        transcriptReview = nil
        dictation.suspend()
    }

    private var canReviewDictation: Bool {
        transcriptReview == nil && transport != nil && job?.acceptsInput == true && memory.snapshot?.ended == false &&
        pending == nil && memory.deliveryNotice == nil && !confirming && !passwordPrompt && tabActive && scenePhase == .active
    }

    private func reviewDictationTarget(_ review: UUID) async {
        defer { if transcriptReview == review { transcriptReview = nil } }
        guard let target = job, let transport, dictation.phase == .idle, tabActive, scenePhase == .active else { return }
        let recording = dictation
        let client = RuwacClient(transport: SavedSSHTransport.PaneChannel(
            session: transport, socket: memory.observedHost?.socket ?? host.socket
        ))
        do {
            try await client.verify(target, session: session, pane: terminal.pane)
            try Task.checkCancellation()
            guard transcriptReview == review, tabActive, scenePhase == .active, recording === dictation,
                  job == target, memory.snapshot?.ended == false else { return }
            dictationNotice = nil
            if recording.transcript.isEmpty {
                await recording.start()
            } else {
                memory.draft = try PaneSpeechText.append(recording.transcript, to: memory.draft)
                recording.discardTranscript()
            }
        } catch {
            if transcriptReview == review && !Task.isCancelled { dictationNotice = error.localizedDescription }
        }
    }

    private var confirmationTitle: String {
        if proposed?.image != nil {
            return proposed?.input.draft == nil ? "Attach PNG and Send Enter" : "Attach PNG, Paste and Send Enter"
        }
        if proposed?.picker?.key == .enter { return "Choose" }
        if case .key(let key) = proposed?.input { return "Send \(key.label)" }
        if case .text(_, false) = proposed?.input { return "Paste Without Enter" }
        return "Paste and Send Enter"
    }

    private var confirmationPrompt: String {
        proposed?.picker?.key == .enter ? "Choose this option?" : "Send to this terminal?"
    }

    private var confirmationDetails: String {
        guard let proposed, let foreground = proposed.target.foreground else { return "" }
        let process = "\(terminal.title)\n\(foreground.command) (PID \(foreground.pid))"
        let destination = foreground.cwd.map { process + "\n" + $0 } ?? process
        let text = proposed.picker?.title ?? proposed.input.draft
        let image: String? = proposed.image.map { "\($0.image.width) × \($0.image.height) PNG" }
        return [destination, image, text].compactMap { $0 }.joined(separator: "\n\n")
    }

    private var outputStatus: LocalizedStringKey {
        if transport == nil { return "Disconnected · Last output" }
        if memory.readFailure != nil { return "Refresh failed · Last output" }
        if job?.acceptsInput == true { return memory.live ? "Live output · Connected" : "Auto-refresh paused · Connected" }
        return "Live snapshot · Read-only"
    }

    private func presentation(_ value: Binding<Bool>, inFullscreen: Bool) -> Binding<Bool> {
        Binding {
            fullscreen == inFullscreen && value.wrappedValue
        } set: { update in
            if fullscreen == inFullscreen { value.wrappedValue = update }
        }
    }

    private func terminalSheets<Content: View>(_ content: Content, inFullscreen: Bool) -> some View {
        content
        .sheet(isPresented: presentation($passwordPrompt, inFullscreen: inFullscreen)) {
            SSHPasswordSheet(host: host, connect: connect)
        }
        .sheet(isPresented: presentation($confirmingWindow, inFullscreen: inFullscreen), onDismiss: finishWindowReview) {
            windowReview
        }
        .sheet(isPresented: presentation($confirming, inFullscreen: inFullscreen),
               onDismiss: { proposed = nil }) {
            terminalInputReview(forImage: false)
        }
        .sheet(isPresented: presentation($reviewingImageSend, inFullscreen: inFullscreen),
               onDismiss: { proposed = nil }) {
            terminalInputReview(forImage: true)
        }
        .sheet(isPresented: presentation($showingKeys, inFullscreen: inFullscreen), onDismiss: finishTerminalKeyAction) {
            terminalKeySheet
        }
        .sheet(isPresented: presentation($showingKeyPreferences, inFullscreen: inFullscreen)) {
            NavigationStack { TerminalKeyPreferences() }
        }
        .sheet(isPresented: presentation($showingAttachment, inFullscreen: inFullscreen)) {
            if let route = memory.observedHost, !route.socket.isEmpty, let job, let transport {
                NavigationStack {
                    PaneImageComposer(host: route, session: session, pane: terminal.pane, paneTitle: terminal.title,
                                      job: job, transport: transport,
                                      selected: $memory.selectedImage) { review in
                        memory.reviewedImage = review
                    }
                }
            } else {
                ContentUnavailableView("Reconnect to Attach an Image", systemImage: "network.slash")
            }
        }
    }

    private var windowConfirmationMessage: String {
        "Open a blank window in \(session.name) on \(host.login). The current terminal and its draft stay open."
    }

    private var windowReview: some View {
        NavigationStack {
            ScrollView {
                Text(windowConfirmationMessage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("New Window")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { confirmingWindow = false }
                        .accessibilityIdentifier("cancel-window-review")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Open New Window") {
                        approvedWindow = true
                        confirmingWindow = false
                    }
                    .disabled(!canPickSession || memory.unconfirmedWindow)
                    .accessibilityIdentifier("approve-window-review")
                }
            }
        }
    }

    private func reviewWindow() {
        suspendDictation()
        drafting = false
        confirmingWindow = true
    }

    private func finishWindowReview() {
        let approved = approvedWindow
        approvedWindow = false
        guard approved, tabActive, scenePhase == .active else { return }
        requestWindow(.shell)
    }

    private func terminalInputReview(forImage: Bool) -> some View {
        NavigationStack {
            ScrollView {
                Text(verbatim: confirmationDetails)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .safeAreaInset(edge: .bottom) {
                if forImage {
                    reviewApproval {
                        confirming = false
                        reviewingImageSend = false
                    }
                    .buttonStyle(.borderedProminent)
                    .padding()
                }
            }
            .navigationTitle(confirmationPrompt)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        confirming = false
                        reviewingImageSend = false
                    }
                }
                if !forImage {
                    ToolbarItem(placement: .confirmationAction) {
                        reviewApproval { confirming = false }
                    }
                }
            }
        }
    }

    private func reviewApproval(onApproval: @escaping () -> Void) -> some View {
        Button(confirmationTitle) {
            confirmSend()
            onApproval()
        }
        .disabled(!inputEnabled || job != proposed?.target)
    }

    @ViewBuilder private func terminalFooter(inFullscreen: Bool) -> some View {
        if inFullscreen {
            terminalSheets(controls(inFullscreen: true), inFullscreen: true)
        } else {
            controls(inFullscreen: false)
        }
    }

    private func controls(inFullscreen: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let issue = failure ?? memory.readFailure {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
            if transport != nil, job?.acceptsInput == true, memory.observedHost?.socket.isEmpty == true {
                Text("Set the daemon socket in the saved host to send terminal input.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let deliveryNotice = memory.deliveryNotice {
                Text(deliveryNotice).font(.footnote)
                Button("I checked the terminal", action: clearReviewedDelivery)
                    .disabled(!checkedOutputAvailable || transport == nil || job?.acceptsInput != true || pending != nil)
            }
            if let windowNote { Text(verbatim: windowNote).font(.footnote).foregroundStyle(.secondary) }
            if memory.unconfirmedWindow && windowRequest == nil {
                Button("I checked Sessions") { memory.unconfirmedWindow = false; windowNote = nil }
            }
            if inFullscreen && transport == nil {
                Button("Reconnect SSH", systemImage: "link", action: reconnect)
                    .buttonStyle(.bordered)
                    .disabled(!canChangeConnection)
            }
            if !inFullscreen {
                HStack {
                    Button("Windows", systemImage: "rectangle.on.rectangle") { showingWindows = true }
                        .labelStyle(.iconOnly)
                        .disabled(!canChooseWindow)
                    Button("Sessions", systemImage: "rectangle.stack") { showSessions() }
                        .disabled(!canPickSession)
                        .accessibilityIdentifier("terminal-sessions")
                    if memory.snapshot?.ended == false {
                        Toggle("Auto-refresh output", isOn: $memory.live)
                            .font(.footnote)
                            .onChange(of: memory.live) { _, _ in refresh() }
                    }
                }
            }
            if inFullscreen && memory.snapshot?.ended == false && !fullscreenDraft &&
               (job?.acceptsInput == true || !memory.draft.isEmpty || memory.reviewedImage != nil || !dictation.transcript.isEmpty) {
                HStack {
                    Button("Review draft", systemImage: "square.and.pencil") { fullscreenDraft = true }
                    if dictation.phase == .idle && dictation.transcript.isEmpty {
                        Button("Dictate on device", systemImage: "mic") {
                            fullscreenDraft = true
                            beginDictation()
                        }
                        .disabled(!canReviewDictation)
                    }
                }
            }
            if memory.snapshot?.ended == false && (!inFullscreen || fullscreenDraft) {
                if inFullscreen {
                    Button("Hide draft", systemImage: "keyboard.chevron.compact.down") {
                        drafting = false
                        suspendDictation()
                        fullscreenDraft = false
                    }
                }
                pickerControls
                if job?.acceptsInput == true || !memory.draft.isEmpty || memory.reviewedImage != nil ||
                   !dictation.transcript.isEmpty || dictation.phase != .idle {
                    TextField("Terminal input", text: $memory.draft, axis: .vertical)
                        .focused($drafting)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded { drafting = true })
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(pending != nil)
                        .accessibilityIdentifier("terminal-draft")
                    if !inFullscreen && drafting {
                        Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") {
                            drafting = false
                        }
                    }
                    dictationControls
                    if let image = memory.reviewedImage?.image {
                        HStack {
                            Label("\(image.width) × \(image.height) PNG ready", systemImage: "photo")
                                .font(.footnote)
                            Spacer()
                            Button("Remove Image", systemImage: "xmark.circle") {
                                memory.reviewedImage = nil
                                memory.selectedImage = nil
                            }
                            .labelStyle(.iconOnly)
                            .disabled(pending != nil)
                        }
                    }
                    HStack {
                        Button("Send to terminal", action: proposeDraft)
                            .buttonStyle(.borderedProminent)
                            .disabled(!inputEnabled || draftInput == nil ||
                                      memory.reviewedImage.map { $0.agent.process != job } == true)
                        Button("Enter") { propose(.key(.enter)) }
                            .buttonStyle(.bordered)
                            .disabled(!inputEnabled)
                        Button("Attach Image", systemImage: "photo.badge.plus") {
                            suspendDictation()
                            drafting = false
                            showingAttachment = true
                        }
                            .labelStyle(.iconOnly)
                            .disabled(!inputEnabled)
                        Button("Keys") {
                            drafting = false
                            showingKeys = true
                        }
                        if pending != nil { ProgressView() }
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    private var terminalKeySheet: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Terminal Key Confirmations") {
                        keyAction = .preferences
                        showingKeys = false
                    }
                    Button("Paste without Enter") { selectTerminalInput(.text(memory.draft, sendEnter: false)) }
                        .disabled(!inputEnabled || TerminalInput.bracketed(memory.draft) == nil)
                }
                Section("Terminal keys") {
                    ForEach(TerminalKey.allCases.filter { $0 != .enter && ($0 != .ctrlS || isClaude) }) { key in
                        Button(key == .help ? "? · Agent help" : key.label) { selectTerminalInput(.key(key)) }
                            .disabled(!inputEnabled)
                    }
                }
                Section(isClaude ? "Claude Code commands" : agentName?.contains("codex") == true ? "Codex commands" : "Agent commands") {
                    ForEach(agentCommands, id: \.text) { command in
                        Button {
                            selectTerminalInput(.text(command.text), preserveDraft: true)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: command.text).font(.body.monospaced())
                                Text(command.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel(Text(verbatim: command.text))
                        .disabled(!inputEnabled)
                    }
                }
            }
            .navigationTitle("Terminal Keys")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: closeTerminalKeys) }
            }
        }
    }

    private var agentCommands: [(text: String, detail: LocalizedStringKey)] {
        let codex = agentName?.contains("codex") == true
        var commands: [(String, LocalizedStringKey)] = [("/status", "Session, model and limits")]
        if !codex { commands.append(("/usage", "Claude Code plan usage limits")) }
        commands.append(("/model", "Choose model"))
        if !codex { commands.append(("/effort", "Claude Code reasoning effort")) }
        if codex || isClaude { commands.append(("/voice", "Voice on the connected machine")) }
        return commands
    }

    private func selectTerminalInput(_ input: TerminalInput, preserveDraft: Bool = false) {
        guard inputEnabled, let job, let transport else { return }
        keyAction = .input(input, job, transport, preserveDraft: preserveDraft)
        showingKeys = false
    }

    private func finishTerminalKeyAction() {
        let action = keyAction
        keyAction = nil
        guard tabActive, scenePhase == .active else { return }
        switch action {
        case .preferences:
            showingKeyPreferences = true
        case .input(let input, let target, let connection, let preserveDraft):
            guard job == target, transport === connection else { return }
            propose(input, preserveDraft: preserveDraft)
        case nil:
            break
        }
    }

    private func closeTerminalKeys() {
        keyAction = nil
        showingKeys = false
    }

    private func showThreads() {
        suspendDictation()
        drafting = false
        if fullscreen {
            navigationAfterFullscreen = .threads
            fullscreen = false
        } else {
            showingThreads = true
        }
    }

    private func finishThreads() {
        guard restoreFullscreenAfterThreads else { return }
        restoreFullscreenAfterThreads = false
        guard tabActive, scenePhase == .active else { return }
        fullscreenDestination = SavedTerminalDestination(session: session, terminal: terminal).id
    }

    private func showSessions(returnToFullscreen: Bool = false) {
        guard canPickSession else { return }
        suspendDictation()
        drafting = false
        returningToFullscreen = returnToFullscreen
        selectedSessionTerminal = nil
        showingSessions = true
    }

    private func finishSessions() {
        let selection = selectedSessionTerminal
        let returnToFullscreen = returningToFullscreen
        selectedSessionTerminal = nil
        returningToFullscreen = false
        guard tabActive, scenePhase == .active else { return }
        if returnToFullscreen {
            fullscreenDestination = (selection ?? SavedTerminalDestination(session: session, terminal: terminal)).id
        }
        if let selection { selectTerminal(selection) }
    }

    private func reconnect() {
        guard canChangeConnection else { return }
        suspendDictation()
        memory.readFailure = nil
        if let saved = SavedHostPassword.connection(for: host) {
            connect(saved)
        } else if host.auth == .password {
            passwordPrompt = true
        } else {
            do { connect(.init(host: host, credential: .phoneKey(try PhoneSSHKey.load()))) }
            catch { disconnect(error) }
        }
    }

    private func connect(_ connected: SavedSSHTransport) {
        suspendDictation()
        failure = nil
        job = nil
        checkedOutputAvailable = false
        access.remember(connected)
        transport = connected
        revision += 1
    }

    private func disconnectByUser() {
        guard canPickSession else { return }
        drafting = false
        access.disconnect(byUser: true)
        disconnect()
    }

    private func disconnect(_ error: (any Error)? = nil) {
        suspendDictation()
        failure = error?.localizedDescription
        if let transport, access.current(for: host) === transport { access.disconnect() }
        transport = nil
        job = nil
        checkedOutputAvailable = false
        revision += 1
    }

    private func requestWindow(_ kind: WindowRequest.Kind) {
        guard canPickSession, let route = memory.observedHost, !route.socket.isEmpty, let transport else { return }
        if case .shell = kind, memory.unconfirmedWindow { return }
        suspendDictation()
        drafting = false
        windowNote = nil
        windowRequest = WindowRequest(kind: kind, route: route, connection: transport)
    }

    private func openWindow(_ request: WindowRequest) async {
        defer { if windowRequest?.id == request.id { windowRequest = nil } }
        do {
            switch request.kind {
            case .next:
                let client = RuwacClient(transport: SavedSSHTransport.PaneChannel(session: request.connection,
                                                                                 socket: request.route.socket))
                guard let (pane, title) = try await client.nextWindow(in: session, from: terminal.pane) else {
                    windowNote = "No other window in this session."
                    return
                }
                try Task.checkCancellation()
                showWindow(pane, title: title, responseTo: request)
            case .shell:
                let client = RuwacClient(transport: try request.connection.shellWindowTransport(on: request.route))
                memory.unconfirmedWindow = true
                let pane = try await client.createShellWindow(in: session, from: terminal.pane, operation: request.id)
                try Task.checkCancellation()
                memory.unconfirmedWindow = false
                showWindow(pane, title: "New Shell", responseTo: request)
            }
        } catch {
            if let error = error as? WindowNavigationError, case .changed = error {
                memory.unconfirmedWindow = false
            }
            if !Task.isCancelled { windowNote = error.localizedDescription }
        }
    }

    private func showWindow(_ pane: RuwacPane, title: String, responseTo request: WindowRequest) {
        guard transport === request.connection, tabActive, scenePhase == .active else { return }
        let destination = SavedTerminalDestination(session: session, terminal: TerminalSelection(pane: pane, title: title))
        if fullscreen {
            navigationAfterFullscreen = .window(destination)
            fullscreen = false
        } else {
            selectTerminal(destination)
        }
    }

    private func finishFullscreenNavigation() {
        let navigation = navigationAfterFullscreen
        navigationAfterFullscreen = nil
        guard let navigation, tabActive, scenePhase == .active else { return }
        switch navigation {
        case .agents:
            returnToAgents?()
        case .threads:
            restoreFullscreenAfterThreads = true
            showingThreads = true
        case .window(let destination):
            fullscreenDestination = destination.id
            selectTerminal(destination)
        }
    }

    private func refresh() {
        guard transport != nil else {
            reconnect()
            return
        }
        memory.readFailure = nil
        revision += 1
    }

    private func observe(using active: SavedSSHTransport) async {
        do {
            let route: SavedHost
            if let observedHost = memory.observedHost {
                route = observedHost
            } else {
                route = try await active.resolvedPaneHost()
                try Task.checkCancellation()
                guard transport === active else { return }
                memory.observedHost = route
            }
            let client = RuwacClient(transport: SavedSSHTransport.PaneChannel(session: active, socket: route.socket))
            let first = try await client.snapshot(of: terminal.pane, format: .ansi)
            try Task.checkCancellation()
            guard transport === active else { return }
            failure = nil
            guard !first.ended, !terminal.pane.ended else {
                suspendDictation()
                memory.snapshot = first
                job = nil
                return
            }

            if job == nil {
                do {
                    let current = try await client.terminalJob(session: session, pane: terminal.pane)
                    try Task.checkCancellation()
                    guard transport === active else { return }
                    try memory.dashboardSelection?.verifySelection(current)
                    if let identity = memory.identity, !current.sameProcess(as: identity) { throw TerminalInputError.processReplaced }
                    if current.acceptsInput {
                        if let restored = paneTranscripts.restoredTranscript(host: route, previous: transcriptTarget,
                                                                             current: current, pending: dictation.transcript) {
                            dictation.cancel()
                            dictationNotice = nil
                            dictation = PaneDictation(transcript: restored)
                        }
                        transcriptTarget = current
                        memory.identity = current
                        job = current
                        if memory.deliveryNotice == nil {
                            do {
                                if try deliveryJournal.isPending(host: route, job: current) {
                                    memory.deliveryNotice = TerminalDeliveryJournal.Failure.pending.localizedDescription
                                }
                            } catch {
                                memory.deliveryNotice = error.localizedDescription
                            }
                        }
                    }
                } catch let error as RPCError where error.code == "METHOD_NOT_FOUND" {
                    // Legacy engines still support safe read-only snapshots.
                }
            }

            let subscription = memory.live ? try? active.outputEvents(socket: route.socket) : nil
            defer { subscription?.cancel() }
            var refresh = OutputRefreshSchedule(subscription)
            try Task.checkCancellation()
            guard transport === active else { return }
            memory.snapshot = first
            checkedOutputAvailable = memory.deliveryNotice != nil
            while memory.live {
                try await refresh.wait()
                let next = try await client.snapshot(of: terminal.pane, format: .ansi)
                try Task.checkCancellation()
                guard transport === active else { return }
                if next.text != memory.snapshot?.text || next.ended != memory.snapshot?.ended || next.format != memory.snapshot?.format {
                    memory.snapshot = next
                }
                if next.ended {
                    suspendDictation()
                    job = nil
                    return
                }
            }
        } catch let error as RPCError where error.code == "STALE_ID" {
            guard !Task.isCancelled, transport === active else { return }
            suspendDictation()
            memory.readFailure = error.localizedDescription
            job = nil
            checkedOutputAvailable = false
        } catch {
            if !Task.isCancelled, transport === active { disconnect(error) }
        }
    }

    @ViewBuilder private var pickerControls: some View {
        if let snapshot = memory.snapshot {
            let options = pickerOptions(in: snapshot)
            if !options.isEmpty {
                Menu("Picker Options", systemImage: "list.bullet") {
                    ForEach(options) { choice in
                        Button {
                            reviewPickerChoice(choice, options: options, snapshot: snapshot)
                        } label: {
                            Label(choice.title, systemImage: choice.highlighted ? "checkmark.circle.fill" : "circle")
                        }
                    }
                }
                .disabled(!inputEnabled)
            }
        }
    }

    private func pickerOptions(in snapshot: PaneSnapshot) -> [TerminalPickerChoice] {
        guard !snapshot.ended, let agentName,
              let provider: ThreadProvider = agentName.contains("claude") ? .claude :
                  (agentName.contains("codex") ? .codex : nil) else { return [] }
        let plainText = TerminalOutput(snapshot.text, format: snapshot.format).plainText
        return TerminalPickerChoices.choices(plainText, provider: provider)
    }

    private func reviewPickerChoice(_ choice: TerminalPickerChoice, options: [TerminalPickerChoice],
                                    snapshot: PaneSnapshot) {
        guard inputEnabled, !confirming, !reviewingImageSend, let current = memory.snapshot,
              current.pane == snapshot.pane, current.format == snapshot.format, current.buffer == snapshot.buffer,
              current.text.utf8.elementsEqual(snapshot.text.utf8),
              let input = TerminalPickerChoices.input(for: choice, in: options, snapshot: current) else { return }
        propose(.key(input.key), picker: input)
    }

    private var agentName: String? { job?.foreground?.command.lowercased() }
    private var isClaude: Bool { agentName?.contains("claude") == true }

    private var draftInput: TerminalInput? {
        if TerminalInput.bracketed(memory.draft) != nil { return .text(memory.draft) }
        if memory.draft.isEmpty, memory.reviewedImage != nil { return .key(.enter) }
        return nil
    }

    private func proposeDraft() {
        guard inputEnabled, let job, let draftInput else { return }
        let image = memory.reviewedImage
        guard image.map({ $0.agent.process == job }) != false else { return }
        proposed = ProposedInput(input: draftInput, target: job, image: image)
        if image == nil {
            confirming = true
        } else {
            drafting = false
            reviewingImageSend = true
        }
    }

    private func propose(_ input: TerminalInput, picker: TerminalPickerInput? = nil, preserveDraft: Bool = false) {
        guard inputEnabled, let job else { return }
        proposed = ProposedInput(input: input, target: job, picker: picker, preserveDraft: preserveDraft)
        if case .key(let key) = input, picker?.key != .enter, !TerminalKeyPreferences.keys(in: confirmedKeys).contains(key) {
            confirmSend()
        } else {
            confirming = true
        }
    }

    private func confirmSend() {
        guard inputEnabled, let proposed, job == proposed.target, let transport else { return }
        pending = PendingInput(proposal: proposed, transport: transport, socket: memory.observedHost?.socket ?? host.socket)
        self.proposed = nil
    }

    private func clearReviewedDelivery() {
        guard checkedOutputAvailable, pending == nil, transport != nil, let job, job.acceptsInput else { return }
        do {
            try deliveryJournal.clear(host: memory.observedHost ?? host, job: job)
            memory.deliveryNotice = nil
        } catch {
            memory.deliveryNotice = error.localizedDescription
        }
    }

    private func requireDraftInspection(_ message: String) {
        memory.deliveryNotice = message
        job = nil
        checkedOutputAvailable = false
        if transport != nil { refresh() }
    }

    private func deliver(_ action: PendingInput) async {
        let client = RuwacClient(transport: SavedSSHTransport.PaneChannel(
            session: action.transport, socket: action.socket, allowsTerminalInput: true
        ))
        defer { pending = nil }
        var imageWasObserved = false
        var marker: URL?
        do {
            try await client.verify(action.proposal.target, session: session, pane: terminal.pane)
            try Task.checkCancellation()
            guard transport === action.transport, tabActive, scenePhase == .active else { return }
            var route = host
            route.socket = action.socket
            marker = try deliveryJournal.begin(host: route, job: action.proposal.target)
            if let image = action.proposal.image {
                guard image.host.socket.utf8.elementsEqual(action.socket.utf8),
                      image.agent.process == action.proposal.target else { throw TerminalInputError.targetChanged }
                let receipt: PaneImageReceipt
                do {
                    receipt = try await action.transport.attachReviewedImage(image, session: session, pane: terminal.pane)
                } catch PaneImageError.uncertain {
                    memory.reviewedImage = nil
                    requireDraftInspection(ImageDraftInspection.uncertain.message)
                    return
                }
                memory.reviewedImage = nil
                guard receipt.observed else {
                    requireDraftInspection(ImageDraftInspection.queued.message)
                    return
                }
                if memory.selectedImage?.id == image.image.id { memory.selectedImage = nil }
                imageWasObserved = true
                try Task.checkCancellation()
            }
            if let picker = action.proposal.picker {
                try await client.submitPicker(picker, to: action.proposal.target, session: session, pane: terminal.pane)
            } else {
                try await client.submit(action.proposal.input, to: action.proposal.target, session: session, pane: terminal.pane)
            }
            if !action.proposal.preserveDraft, let sent = action.proposal.input.draft,
               sent.utf8.elementsEqual(memory.draft.utf8) {
                memory.draft = ""
            }
            if let marker { try deliveryJournal.clear(marker) }
            if transport != nil { refresh() }
        } catch let error as TerminalDeliveryJournal.Failure {
            requireDraftInspection(error.localizedDescription)
        } catch let error as TerminalInputError where !error.requiresDraftInspection && !imageWasObserved {
            do {
                if let marker { try deliveryJournal.clear(marker) }
                if transport === action.transport { disconnect(error) }
            } catch {
                requireDraftInspection(error.localizedDescription)
            }
        } catch {
            if let inputError = error as? TerminalInputError, inputError.requiresDraftInspection {
                requireDraftInspection(inputError.localizedDescription)
            } else if imageWasObserved {
                requireDraftInspection("The PNG was observed in the remote draft. Review that draft before trying again.")
            } else if marker != nil {
                requireDraftInspection(TerminalDeliveryJournal.Failure.pending.localizedDescription)
            } else if transport === action.transport && !Task.isCancelled {
                disconnect(error)
            }
        }
    }
}
