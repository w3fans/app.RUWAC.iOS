import AVFoundation
import PhotosUI
import Speech
import SwiftUI
import UIKit

@MainActor
private struct SupportSummary {
    private static let bundle = Bundle.main
    private static func version(_ key: String) -> String {
        bundle.object(forInfoDictionaryKey: key) as? String ?? "Unknown"
    }

    let version = SupportSummary.version("CFBundleShortVersionString")
    let build = SupportSummary.version("CFBundleVersion")
    let system = ProcessInfo.processInfo.operatingSystemVersionString

    func diagnostics(savedHosts: Int, openTabs: Int, retainedConnections: Int) -> String {
        let family = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        let microphone = switch AVAudioApplication.shared.recordPermission {
        case .granted: "Allowed"
        case .denied: "Denied"
        case .undetermined: "Undetermined"
        @unknown default: "Unknown"
        }
        let speech = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: "Allowed"
        case .denied: "Denied"
        case .restricted: "Restricted"
        case .notDetermined: "Undetermined"
        @unknown default: "Unknown"
        }
        return """
        RUWAC \(version) build \(build)
        \(system)
        Device family: \(family)
        SSH: pinned host verification
        Saved hosts: \(savedHosts)
        Open host tabs: \(openTabs)
        Retained SSH connections: \(retainedConnections)
        Microphone permission: \(microphone)
        Speech recognition permission: \(speech)
        """
    }
}

struct SupportView: View {
    let savedHosts: Int
    let openTabs: Int
    let retainedConnections: Int
    private let details = SupportSummary()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var copied = false
    private var incidents: [SupportIncident] { SupportIncidents.shared.recent }
    @AppStorage(TerminalAppearance.preferenceKey) private var appearance = TerminalAppearance.system

    var body: some View {
        let summary = details.diagnostics(savedHosts: savedHosts, openTabs: openTabs, retainedConnections: retainedConnections)
        let reports = incidents.map {
            "\($0.kind.rawValue) · \($0.reportDate.ISO8601Format()) · App \($0.applicationVersion)"
        }
        let reportText = reports.isEmpty ? "No local system reports." : reports.joined(separator: "\n")
        let diagnostics = summary + "\n\nRecent system reports\n" + reportText
        NavigationStack {
            Form {
                Section("About") {
                    LabeledContent("Version", value: details.version)
                    LabeledContent("Build", value: details.build)
                    Text("Open Linux RUWAC sessions over verified SSH.")
                    if let releases = URL(string: "https://github.com/w3fans/app.RUWAC.iOS/releases") {
                        Link("Release Notes", destination: releases)
                    }
                }
                Section("Appearance") {
                    NavigationLink {
                        TerminalAppearancePicker()
                    } label: {
                        LabeledContent("Terminal Palette", value: appearance.title)
                    }
                    .accessibilityIdentifier("support-terminal-palette")
                }
                Section("Terminal Input") {
                    NavigationLink("Terminal Key Confirmations") {
                        TerminalKeyPreferences()
                    }
                    .accessibilityIdentifier("support-terminal-key-confirmations")
                }
                if let group = Bundle.main.object(forInfoDictionaryKey: "RUWACVPNKeychainGroup") as? String {
                    Section {
                        NavigationLink("VPN Software Licenses") { VPNLicensesView() }
                        NavigationLink {
                            ReviewedVPNSetupView(keychainGroup: group, providerBundle: "com.pzb.ruwac.ios.vpn")
                        } label: {
                            Label("VPN", systemImage: "lock.shield")
                        }
                    }
                }
                Section("Diagnostics") {
                    NavigationLink("Report a Problem") {
                        FeedbackView(diagnostics: diagnostics)
                    }
                    Text(verbatim: diagnostics)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("support-diagnostics")
                    Button(copied ? "Diagnostics Copied" : "Copy Diagnostics", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": diagnostics]],
                                                     options: [.localOnly: true])
                        copied = true
                    }
                }
            }
            .navigationTitle("About and Support")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onChange(of: scenePhase) { _, _ in copied = false }
    }
}

private struct FeedbackView: View {
    let diagnostics: String
    @State private var message = ""
    @State private var photo: PhotosPickerItem?
    @State private var preview: (item: PhotosPickerItem, screenshot: PanePNG)?
    @State private var includesDiagnostics = true
    @State private var issue: String?
    @State private var sharing: FeedbackExport?

    private var screenshot: PanePNG? { preview?.item == photo ? preview?.screenshot : nil }

    private var report: String {
        let note = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return includesDiagnostics ? note + "\n\n" + diagnostics : note
    }

    var body: some View {
        Form {
            Section("What happened?") {
                TextEditor(text: $message)
                    .frame(minHeight: 105)
                    .accessibilityLabel("Feedback message")
                    .onChange(of: message) { _, value in
                        if value.count > 4_000 { message = String(value.prefix(4_000)) }
                    }
            }
            Section {
                Toggle("Include diagnostics", isOn: $includesDiagnostics)
                if includesDiagnostics {
                    Text(verbatim: diagnostics).font(.footnote.monospaced()).textSelection(.enabled)
                }
                PhotosPicker("Choose a Screenshot", selection: $photo, matching: .screenshots)
                if let screenshot, let image = UIImage(data: screenshot.bytes) {
                    Image(uiImage: image)
                        .resizable().scaledToFit().frame(maxHeight: 260)
                        .accessibilityLabel("Feedback screenshot preview")
                    Button("Remove Screenshot", role: .destructive) {
                        photo = nil
                        preview = nil
                    }
                } else if photo != nil {
                    ProgressView("Opening screenshot…")
                }
            } header: {
                Text("Review attachments")
            } footer: {
                Text("Review the screenshot for visible terminal output or private text before sharing.")
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.secondary) }
            Button("Share Report", systemImage: "square.and.arrow.up", action: prepareReport)
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (photo != nil && screenshot == nil))
        }
        .navigationTitle("Report a Problem")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: photo) {
            guard let photo else { return }
            do {
                guard let image = try await photo.loadTransferable(type: PanePNG.self) else {
                    throw PaneImageError.invalidImage
                }
                try Task.checkCancellation()
                guard photo == self.photo else { return }
                preview = (photo, image)
                issue = nil
            } catch {
                guard !Task.isCancelled, photo == self.photo else { return }
                self.photo = nil
                preview = nil
                issue = "Couldn’t open this screenshot."
            }
        }
        .sheet(item: $sharing, onDismiss: { sharing = nil }) { export in
            FeedbackShareSheet(export: export)
        }
    }

    private func prepareReport() {
        guard photo == nil || screenshot != nil else { return }
        do { sharing = try FeedbackExport(report: report, screenshot: screenshot) }
        catch { issue = "Couldn’t prepare this report for sharing." }
    }
}

private final class FeedbackExport: Identifiable {
    let directory: URL
    let items: [URL]

    init(report: String, screenshot: PanePNG?) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let text = directory.appendingPathComponent("RUWAC-feedback.txt")
            try Data(report.utf8).write(to: text, options: [.atomic, .completeFileProtection])
            if let screenshot {
                let image = directory.appendingPathComponent("RUWAC-screenshot.png")
                try screenshot.bytes.write(to: image, options: [.atomic, .completeFileProtection])
                items = [text, image]
            } else {
                items = [text]
            }
            self.directory = directory
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private struct FeedbackShareSheet: UIViewControllerRepresentable {
    let export: FeedbackExport

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: export.items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
