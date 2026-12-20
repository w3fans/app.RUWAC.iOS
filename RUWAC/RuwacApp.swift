import SwiftUI

@main
struct RuwacApp: App {
    @State private var catalog = HostCatalog(file: HostCatalog.applicationFile)
    @AppStorage(TerminalAppearance.preferenceKey) private var appearance = TerminalAppearance.system

    var body: some Scene {
        WindowGroup {
            HostsView(catalog: catalog)
                .task { SupportIncidents.shared.start() }
                .tint(appearance.accent)
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}

struct DemoHostView: View {
    let host: DemoHost

    var body: some View {
        let client = RuwacClient(transport: FixtureTransport(host: host))
        SessionsView(host: host, client: client)
            .navigationDestination(for: RuwacSession.self) { session in
                WindowsView(session: session, client: client)
            }
            .navigationDestination(for: TerminalSelection.self) { terminal in
                SnapshotView(terminal: terminal, client: client)
            }
    }
}

private struct SessionsView: View {
    let host: DemoHost
    let client: RuwacClient

    var body: some View {
        RemoteContent(loading: "Connecting to demo host…", failure: "Connection Failed") {
            try await client.sessions()
        } content: { sessions, refresh in
            List {
                Section {
                    Label("Connected to demo host", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                if sessions.isEmpty {
                    ContentUnavailableView("No Sessions", systemImage: "terminal")
                } else {
                    Section("Sessions") {
                        ForEach(sessions) { session in
                            NavigationLink(value: session) {
                                Label(session.name, systemImage: "rectangle.stack")
                            }
                        }
                    }
                }
            }
            .toolbar { refreshButton(refresh) }
        }
        .navigationTitle(host.title)
    }
}

struct TerminalSelection: Hashable {
    let pane: RuwacPane
    let title: String
}

private struct WindowsView: View {
    let session: RuwacSession
    let client: RuwacClient

    var body: some View {
        RemoteContent(loading: "Loading terminals…", failure: "Couldn't Load Terminals") {
            try await client.inventory(in: session)
        } content: { windows, refresh in
            List {
                if windows.isEmpty {
                    ContentUnavailableView("No Terminals", systemImage: "terminal")
                }
                ForEach(windows) { window in
                    Section(window.name) {
                        ForEach(Array(window.panes.enumerated()), id: \.element.id) { index, pane in
                            let name = window.panes.count == 1 ? "Terminal" : "Pane \(index + 1)"
                            let title = window.panes.count == 1 ? window.name : "\(window.name) · \(name)"
                            NavigationLink(value: TerminalSelection(pane: pane, title: title)) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name)
                                    Text(pane.ended ? "Ended · saved output" : "Running in demo")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .toolbar { refreshButton(refresh) }
        }
        .navigationTitle(session.name)
    }
}

private struct SnapshotView: View {
    let terminal: TerminalSelection
    let client: RuwacClient
    @State private var colors = true
    @State private var fullscreen = false
    @State private var following = true
    @State private var viewport = TerminalViewport()

    var body: some View {
        RemoteContent(loading: "Loading snapshot…", failure: "Couldn't Load Snapshot", retainDuringRefresh: true) {
            try await client.snapshot(of: terminal.pane, format: .ansi)
        } content: { snapshot, refresh in
            SnapshotPresentation(title: terminal.title, snapshot: snapshot, isDemo: true, colors: $colors,
                                 fullscreen: $fullscreen, following: $following, viewport: viewport, refresh: refresh) { _ in
                EmptyView()
            } footer: { _ in
                EmptyView()
            }
        }
        .navigationTitle(terminal.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SnapshotPresentation<FullscreenActions: View, Footer: View>: View {
    let title: String
    let snapshot: PaneSnapshot
    let isDemo: Bool
    @Binding var colors: Bool
    @Binding var fullscreen: Bool
    @Binding var following: Bool
    let viewport: TerminalViewport
    let refresh: () -> Void
    var statusOverride: LocalizedStringKey? = nil
    var canFollow = false
    var canRefreshFullscreen = true
    var openSessions: (() -> Void)? = nil
    var disconnectSSH: (() -> Void)? = nil
    var onDismissFullscreen: () -> Void = {}
    var readingPaused = false
    var readingConnection: ObjectIdentifier?
    var readingTarget: TerminalJob?
    var needsReadingVerification = false
    var verifyReading: (@MainActor () async throws -> Void)?
    var pickerOptions: [TerminalPickerChoice] = []
    var pickerEnabled = false
    var choosePickerOption: (TerminalPickerChoice) -> Void = { _ in }
    @ViewBuilder let fullscreenActions: (@escaping (@escaping () -> Void) -> Void) -> FullscreenActions
    @ViewBuilder let footer: (Bool) -> Footer

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.connectionTabActive) private var tabActive
    @AppStorage("terminal-output-text-size") private var storedOutputTextSize = 17
    @ScaledMetric(relativeTo: .body) private var outputTextScale = 1.0
    @State private var selectedOutput: String?
    @State private var reader = PaneReadAloud()
    @State private var showingInlineOptions = false
    @State private var selectedInlineOption: (() -> Void)?
    @State private var openSessionsAfterFullscreen = false
    @State private var showingFullscreenOptions = false
    @State private var selectedFullscreenOption: (() -> Void)?

    private var status: LocalizedStringKey {
        if snapshot.ended { return "Saved output · Read-only" }
        if let statusOverride { return statusOverride }
        return isDemo ? "Demo snapshot · Read-only" : "Live snapshot · Read-only"
    }

    var body: some View {
        let output = TerminalOutput(snapshot.text, format: snapshot.format)
        VStack(alignment: .leading, spacing: 0) {
            Label(status, systemImage: "terminal")
                .font(.subheadline)
                .padding()
            if let issue = reader.issue { Text(issue).font(.footnote).padding(.horizontal) }
            Divider()
            SnapshotOutputView(output: output, colors: colors, identifier: "snapshot-output", follows: followsLatest,
                               viewport: viewport, viewportActive: tabActive && !fullscreen,
                               fontSize: outputFontSize,
                               pauseFollowing: pauseFollowing, pickerOptions: pickerOptions,
                               pickerEnabled: pickerEnabled, choosePickerOption: choosePickerOption)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !fullscreen { footer(false) }
        }
        .onDisappear { reader.stop() }
        .onChange(of: tabActive) { _, active in
            if !active {
                reader.stop()
                clearInlineOptions()
                clearFullscreenOptions()
            }
        }
        .onChange(of: snapshot.pane) { _, _ in invalidateReading() }
        .onChange(of: snapshot.ended) { _, _ in invalidateReading() }
        .onChange(of: readingConnection) { _, _ in invalidateReading() }
        .onChange(of: readingTarget) { _, _ in invalidateReading() }
        .onChange(of: readingPaused) { _, paused in
            if paused { reader.stop() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                reader.stop()
                clearInlineOptions()
                clearFullscreenOptions()
            }
        }
        .accessibilityHidden(fullscreen)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                refreshButton(refresh)
                Button {
                    fullscreen = true
                } label: {
                    Label("Fullscreen terminal", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                Button("Terminal options", systemImage: "ellipsis.circle") {
                    showingInlineOptions = true
                }
                .accessibilityIdentifier("inline-terminal-options")
            }
        }
        .sheet(isPresented: $showingInlineOptions, onDismiss: finishInlineOption) {
            optionsSheet(cancel: clearInlineOptions) {
                Section {
                    terminalOptions(output, perform: selectInlineOption)
                }
                outputActions(output)
            }
        }
        .fullScreenCover(isPresented: $fullscreen, onDismiss: {
            clearFullscreenOptions()
            onDismissFullscreen()
            if openSessionsAfterFullscreen {
                openSessionsAfterFullscreen = false
                openSessions?()
            }
        }) {
            NavigationStack {
                SnapshotOutputView(output: output, colors: colors, identifier: "fullscreen-snapshot-output",
                                   follows: followsLatest, viewport: viewport, viewportActive: tabActive && fullscreen,
                                   fontSize: outputFontSize,
                                   pauseFollowing: pauseFollowing, pickerOptions: pickerOptions, pickerEnabled: pickerEnabled, choosePickerOption: choosePickerOption)
                    .safeAreaInset(edge: .bottom, spacing: 0) { footer(true) }
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            VStack {
                                Text(verbatim: title).font(.headline).lineLimit(1)
                                Text(status).font(.caption).lineLimit(1)
                                if let issue = reader.issue { Text(issue).font(.caption) }
                            }
                        }
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Exit fullscreen") { fullscreen = false }
                        }
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            refreshButton(refresh)
                                .accessibilityIdentifier("fullscreen-refresh")
                                .disabled(!canRefreshFullscreen)
                            Button("Terminal options", systemImage: "ellipsis.circle") {
                                showingFullscreenOptions = true
                            }
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("fullscreen-terminal-options")
                        }
                    }
                    .sheet(isPresented: $showingFullscreenOptions, onDismiss: finishFullscreenOption) {
                        optionsSheet(cancel: clearFullscreenOptions) {
                            Section {
                                if openSessions != nil {
                                    Button("Sessions", systemImage: "rectangle.stack") {
                                        selectFullscreenOption {
                                            openSessionsAfterFullscreen = true
                                            fullscreen = false
                                        }
                                    }
                                }
                                fullscreenActions(selectFullscreenOption)
                            }
                            Section {
                                terminalOptions(output, perform: selectFullscreenOption)
                            }
                            outputActions(output)
                        }
                    }
            }
        }
    }

    private func optionsSheet<Content: View>(cancel: @escaping () -> Void,
                                             @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            Group {
                if let selectedOutput {
                    ScrollView {
                        Text(verbatim: selectedOutput)
                            .font(.system(size: outputFontSize, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .accessibilityIdentifier("terminal-output-selection")
                    }
                } else {
                    Form(content: content)
                }
            }
                .navigationTitle(selectedOutput == nil ? "Terminal Options" : "Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if selectedOutput == nil {
                            Button("Done", action: cancel)
                        } else {
                            Button("Back") { selectedOutput = nil }
                        }
                    }
                }
        }
    }

    private var outputTextSize: Int { min(26, max(10, storedOutputTextSize)) }
    private var outputFontSize: CGFloat { CGFloat(outputTextSize) * outputTextScale }

    private func outputActions(_ output: TerminalOutput) -> some View {
        Section("Output") {
            Button("Copy output", systemImage: "doc.on.doc") {
                UIPasteboard.general.setItems([["public.utf8-plain-text": output.plainText]],
                                             options: [.localOnly: true])
            }
            .disabled(output.plainText.isEmpty)
            Button("Select text", systemImage: "text.cursor") { selectedOutput = output.plainText }
                .disabled(output.plainText.isEmpty)
            Stepper("Output text size: \(outputTextSize) pt", value: Binding(
                get: { outputTextSize },
                set: { storedOutputTextSize = $0 }
            ), in: 10...26)
            .accessibilityIdentifier("terminal-output-text-size")
        }
    }

    private func selectInlineOption(_ option: @escaping () -> Void) {
        selectedInlineOption = option
        showingInlineOptions = false
    }

    private func finishInlineOption() {
        selectedOutput = nil
        let option = selectedInlineOption
        selectedInlineOption = nil
        guard !fullscreen, tabActive, scenePhase == .active else { return }
        option?()
    }

    private func clearInlineOptions() {
        selectedOutput = nil
        selectedInlineOption = nil
        showingInlineOptions = false
    }

    private func selectFullscreenOption(_ option: @escaping () -> Void) {
        selectedFullscreenOption = option
        showingFullscreenOptions = false
    }

    private func finishFullscreenOption() {
        selectedOutput = nil
        let option = selectedFullscreenOption
        selectedFullscreenOption = nil
        guard fullscreen, tabActive, scenePhase == .active else { return }
        option?()
    }

    private func clearFullscreenOptions() {
        selectedOutput = nil
        selectedFullscreenOption = nil
        showingFullscreenOptions = false
    }

    private func invalidateReading() {
        reader.stop()
        clearInlineOptions()
        clearFullscreenOptions()
    }

    private var followsLatest: Bool { canFollow && following && !snapshot.ended }
    private func pauseFollowing() {
        if followsLatest { following = false }
    }

    @ViewBuilder private func terminalOptions(_ output: TerminalOutput,
                                               perform: @escaping (@escaping () -> Void) -> Void) -> some View {
        if reader.isReading {
            Button("Stop reading", systemImage: "stop.fill") { perform { reader.stop() } }
        } else {
            let excerpt = output.speechExcerpt
            Button("Read output", systemImage: "speaker.wave.2") {
                perform {
                    if canReadOutput { reader.read(excerpt, verifying: verifyReading) }
                }
            }
            .disabled(excerpt.isEmpty || !canReadOutput)
        }
        if let disconnectSSH {
            Button("Disconnect SSH", systemImage: "link.badge.minus") { perform(disconnectSSH) }
        }
        Button(colors ? "Turn terminal colors off" : "Turn terminal colors on") {
            perform { colors.toggle() }
        }
        if canFollow && !snapshot.ended {
            Button(following ? "Pause following output" : "Follow output") { perform { following.toggle() } }
        }
    }

    private var canReadOutput: Bool {
        tabActive && scenePhase == .active && !readingPaused && (!needsReadingVerification || verifyReading != nil)
    }
}

// Stored with the terminal pane. Geometry changes during a drag do not invalidate the snapshot view.
@MainActor
final class TerminalViewport {
    var pausedPosition: CGPoint?
}

private struct SnapshotOutputView: View {
    @AppStorage(TerminalAppearance.preferenceKey) private var appearance = TerminalAppearance.system
    @State private var scrollGeometry = ScrollOrigins()
    @State private var restoreTarget: RestoreTarget?
    @State private var restoring = true

    @MainActor
    private final class ScrollOrigins {
        var viewport: CGPoint?
        var content: CGPoint?

        var offset: CGPoint? {
            guard let viewport, let content else { return nil }
            return CGPoint(x: max(0, viewport.x - content.x), y: max(0, viewport.y - content.y))
        }
    }

    private struct RestoreTarget: Identifiable {
        let id = UUID()
        let offset: CGPoint
    }

    let output: TerminalOutput
    let colors: Bool
    let identifier: String
    let follows: Bool
    let viewport: TerminalViewport
    let viewportActive: Bool
    let fontSize: CGFloat
    let pauseFollowing: () -> Void
    let pickerOptions: [TerminalPickerChoice]
    let pickerEnabled: Bool
    let choosePickerOption: (TerminalPickerChoice) -> Void

    var body: some View {
        if output.plainText.isEmpty {
            ContentUnavailableView("No Output", systemImage: "text.alignleft")
        } else {
            ScrollViewReader { reader in
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 0) {
                        outputContent
                            .foregroundStyle(appearance.foreground)
                            .font(.system(size: fontSize, design: .monospaced))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding()
                        Color.clear.frame(height: 1).id("snapshot-end")
                    }
                    .onGeometryChange(for: CGPoint.self) { geometry in
                        geometry.frame(in: .global).origin
                    } action: { origin in
                        scrollGeometry.content = origin
                        recordPausedPosition()
                    }
                    .overlay(alignment: .topLeading) {
                        if let target = restoreTarget {
                            Color.clear.frame(width: 1, height: 1)
                                .id(target.id)
                                .onGeometryChange(for: CGRect.self) { geometry in
                                    geometry.frame(in: .global)
                                } action: { frame in
                                    guard !frame.isEmpty, restoring else { return }
                                    Task { @MainActor in
                                        guard restoring, viewportActive, restoreTarget?.id == target.id else { return }
                                        reader.scrollTo(target.id, anchor: .topLeading)
                                        restoring = false
                                    }
                                }
                                .padding(.leading, target.offset.x)
                                .padding(.top, target.offset.y)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .onGeometryChange(for: CGPoint.self) { geometry in
                    geometry.frame(in: .global).origin
                } action: { origin in
                    scrollGeometry.viewport = origin
                    recordPausedPosition()
                }
                .accessibilityIdentifier(identifier + "-scroll")
                .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { drag in
                    if drag.translation.height > abs(drag.translation.width) { pauseFollowing() }
                })
                .onChange(of: output.plainText, initial: true) { _, _ in
                    if follows { reader.scrollTo("snapshot-end", anchor: .bottom) }
                }
                .onChange(of: follows) { _, enabled in
                    if viewportActive { viewport.pausedPosition = enabled ? nil : scrollGeometry.offset }
                    if enabled {
                        restoreTarget = nil
                        reader.scrollTo("snapshot-end", anchor: .bottom)
                    }
                }
                .onChange(of: viewportActive, initial: true) { _, enabled in
                    if enabled, !follows, let point = viewport.pausedPosition {
                        restoring = true
                        restoreTarget = RestoreTarget(offset: point)
                    } else {
                        restoreTarget = nil
                        restoring = false
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(appearance.background)
        }
    }

    private func recordPausedPosition() {
        guard viewportActive, !follows, !restoring else { return }
        viewport.pausedPosition = scrollGeometry.offset
    }

    private var rendered: AttributedString {
        colors
            ? output.attributedText(foreground: appearance.foreground, background: appearance.background)
            : AttributedString(output.plainText)
    }

    @ViewBuilder private var outputContent: some View {
        if pickerOptions.isEmpty {
            Text(rendered)
                .textSelection(.enabled)
                .accessibilityLabel(Text(verbatim: output.plainText))
                .accessibilityValue(Text(verbatim: appearance.title))
                .accessibilityIdentifier(identifier)
        } else {
            let options = Dictionary(uniqueKeysWithValues: pickerOptions.map { ($0.line, $0) })
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(pickerRows.enumerated()), id: \.offset) { line, row in
                    if let choice = options[line] {
                        Button {
                            choosePickerOption(choice)
                        } label: {
                            Text(row)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: choice.title))
                        .accessibilityAddTraits(choice.highlighted ? .isSelected : [])
                        .accessibilityIdentifier(identifier + "-picker-" + String(choice.number))
                        .disabled(!pickerEnabled)
                    } else {
                        Text(row.characters.isEmpty ? AttributedString(" ") : row)
                    }
                }
            }
        }
    }

    private var pickerRows: [AttributedString] {
        let text = rendered
        let characters = text.characters
        var rows: [AttributedString] = []
        var start = characters.startIndex
        for lineEnd in characters.indices where characters[lineEnd] == "\n" {
            rows.append(AttributedString(text[start..<lineEnd]))
            start = characters.index(after: lineEnd)
        }
        rows.append(AttributedString(text[start..<characters.endIndex]))
        return rows
    }
}

@MainActor
private func refreshButton(_ action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label("Refresh", systemImage: "arrow.clockwise")
    }
}

private struct RemoteContent<Value, Content: View>: View {
    private enum Phase {
        case loading, loaded(Value), failed(String)
    }

    let loading: LocalizedStringKey
    let failure: LocalizedStringKey
    let retainDuringRefresh: Bool
    let load: @MainActor () async throws -> Value
    let content: (Value, @escaping () -> Void) -> Content
    @State private var phase = Phase.loading
    @State private var attempt = 0

    init(
        loading: LocalizedStringKey,
        failure: LocalizedStringKey,
        retainDuringRefresh: Bool = false,
        load: @escaping @MainActor () async throws -> Value,
        @ViewBuilder content: @escaping (Value, @escaping () -> Void) -> Content
    ) {
        self.loading = loading
        self.failure = failure
        self.retainDuringRefresh = retainDuringRefresh
        self.load = load
        self.content = content
    }

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView(loading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let value):
                content(value, reload)
            case .failed(let message):
                ContentUnavailableView {
                    Label(failure, systemImage: "exclamationmark.circle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Retry", action: reload)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .task(id: attempt) {
            do {
                let value = try await load()
                try Task.checkCancellation()
                phase = .loaded(value)
            } catch {
                if !Task.isCancelled {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func reload() {
        if case .loaded = phase, retainDuringRefresh {
            attempt += 1
            return
        }
        phase = .loading
        attempt += 1
    }
}
