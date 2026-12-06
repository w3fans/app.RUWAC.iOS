import SwiftUI
import UniformTypeIdentifiers

struct ReviewedVPNSetupView: View {
    let controller: VPNSettingsController
    @State private var choosingSetup = false
    @State private var reviewed: Candidate?
    @State private var operation: Operation?
    @State private var wifiNames = [WiFiName()]
    @State private var localProbe = ""
    @State private var issue: String?

    private enum Operation: String, Identifiable {
        case connect = "Connect VPN"
        case automatic = "Enable Automatic VPN"
        var id: String { rawValue }
    }

    private struct Candidate: Identifiable {
        let id = UUID()
        let destinations: [String]
        let profile: ReviewedVPNProfile
    }

    private struct WiFiName: Identifiable {
        let id = UUID()
        var value = ""
    }

    private var homeNetworkNames: [String] {
        wifiNames.map(\.value).filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            Section("VPN Privacy") {
                Text("RUWAC saves your VPN configuration and certificate on this device. While connected, iOS routes selected network traffic to the VPN server in your profile. Automatic mode checks the Wi-Fi names and home HTTPS address you specify.")
                Text("RUWAC does not log VPN traffic, send it to a RUWAC service, or use it for advertising or tracking. Your VPN server is operated separately.")
            }
            Section("RUWAC VPN") {
                LabeledContent("Status", value: controller.statusText)
                    .accessibilityIdentifier("vpn-configuration-status")
                Button("Import Private Setup", systemImage: "square.and.arrow.down") {
                    issue = nil
                    choosingSetup = true
                }
                .disabled(controller.busy)
                if controller.configured {
                    Button("Connect", systemImage: "lock.shield") { operation = .connect }
                        .disabled(!controller.canConnect)
                    Button("Disconnect", systemImage: "lock.open") { perform { try await controller.disconnect() } }
                        .disabled(!controller.canDisconnect)
                }
            }
            if controller.configured {
                Section {
                    ForEach($wifiNames) { $network in
                        HStack {
                            TextField("Wi-Fi name", text: $network.value)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if !controller.automatic, wifiNames.count > 1 {
                                let networkID = network.id
                                Button("Remove Wi-Fi name", systemImage: "minus.circle", role: .destructive) {
                                    wifiNames.removeAll { $0.id == networkID }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                            }
                        }
                        .disabled(controller.automatic || controller.busy)
                    }
                    if !controller.automatic {
                        Button("Add Wi-Fi Name", systemImage: "plus") {
                            wifiNames.append(WiFiName())
                        }
                        .disabled(controller.busy || wifiNames.contains { $0.value.isEmpty })
                    }
                    TextField("Home-only HTTPS address", text: $localProbe)
                        .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                        .disabled(controller.automatic || controller.busy)
                    if controller.automatic {
                        Button("Pause Automatic VPN") { perform { try await controller.setAutomatic(nil) } }
                            .disabled(controller.busy)
                    } else {
                        Button("Enable Automatic VPN") { operation = .automatic }
                            .disabled(controller.busy || !controller.enabled || homeNetworkNames.isEmpty || localProbe.isEmpty)
                    }
                } header: {
                    Text("Home Wi-Fi")
                } footer: {
                    Text("iOS disconnects the tunnel at home when a saved Wi-Fi name matches and the home-only HTTPS check succeeds.")
                    if !controller.enabled {
                        Text("Connect RUWAC manually before enabling automatic VPN.")
                    }
                }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.secondary) }
        }
        .navigationTitle("VPN")
        .task {
            try? await controller.refresh()
            if homeNetworkNames.isEmpty, localProbe.isEmpty, let policy = controller.homePolicy {
                wifiNames = policy.networkNames.map { WiFiName(value: $0) }
                localProbe = policy.localProbe.absoluteString
            }
        }
        .fileImporter(isPresented: $choosingSetup, allowedContentTypes: [.json]) { result in
            do { reviewed = try Self.review(result.get()) }
            catch let error as CocoaError where error.code == .userCancelled {}
            catch { issue = "Couldn’t open a valid certificate-based private VPN setup." }
        }
        .sheet(item: $reviewed) { item in
            NavigationStack {
                Form {
                    Section("VPN destinations") {
                        ForEach(item.destinations.indices, id: \.self) { position in
                            Text(verbatim: item.destinations[position])
                        }
                    }
                    Text("RUWAC will save the VPN identity in this device’s Keychain.")
                }
                .navigationTitle("Review VPN Setup")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { reviewed = nil } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save Profile") {
                            reviewed = nil
                            perform { try await controller.install(item.profile) }
                        }
                    }
                }
            }
        }
        .alert(item: $operation) { action in
            Alert(title: Text(action.rawValue),
                  message: Text("iOS can replace the active VPN when RUWAC connects. Continue with the reviewed RUWAC profile?"),
                  primaryButton: .default(Text("Confirm")) {
                      switch action {
                      case .connect: perform { try await controller.connect() }
                      case .automatic:
                          perform {
                              let policy = try HomeVPNPolicy(networkNames: homeNetworkNames, localProbe: localProbe)
                              try await controller.setAutomatic(policy)
                          }
                      }
                  }, secondaryButton: .cancel())
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        issue = nil
        Task {
            do { try await action() }
            catch { issue = "Couldn’t change the RUWAC VPN. Review the saved profile and VPN settings." }
        }
    }

    private static func review(_ url: URL) throws -> Candidate {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let setup = try PrivateVPNSetup(data: file.read(upToCount: 2 * 1_024 * 1_024 + 1) ?? Data())
        let authorities = Data(setup.authorities.utf8)
        let certificate = Data(setup.certificate.utf8)
        let key = Data(setup.key.utf8)
        let identityValid = certificate.withUnsafeBytes { certificateBuffer in
            key.withUnsafeBytes { keyBuffer in
                ruwac_validate_vpn_identity(certificateBuffer.bindMemory(to: UInt8.self).baseAddress, certificate.count,
                                            keyBuffer.bindMemory(to: UInt8.self).baseAddress, key.count) == 1
            }
        }
        let profile = Data(setup.profile.utf8)
        let authorityValid = authorities.withUnsafeBytes {
            ruwac_validate_vpn_authorities($0.bindMemory(to: UInt8.self).baseAddress, $0.count) == 1
        }
        var endpoint = [CChar](repeating: 0, count: 1_024)
        let profileValid = profile.withUnsafeBytes {
            ruwac_inspect_openvpn_profile($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &endpoint, endpoint.count) == 1
        }
        guard authorityValid, identityValid, profileValid,
              let host = endpoint.withUnsafeBufferPointer({ $0.baseAddress.flatMap(String.init(validatingCString:)) }) else {
            throw PrivateVPNSetup.Validation.invalidFormat
        }
        return Candidate(destinations: setup.destinations, profile: ReviewedVPNProfile(server: host, profile: profile))
    }
}


struct VPNHostRow: View {
    let controller: VPNSettingsController
    let openSettings: () -> Void
    @State private var reviewConnection = false
    @State private var issue = false

    var body: some View {
        Menu {
            Button("VPN Settings", systemImage: "gearshape", action: openSettings)
            if controller.configured {
                Button("Connect VPN", systemImage: "lock.shield") { reviewConnection = true }
                    .disabled(!controller.canConnect)
                Button("Disconnect VPN", systemImage: "lock.open") {
                    perform { try await controller.disconnect() }
                }
                .disabled(!controller.canDisconnect)
            }
        } label: {
            LabeledContent {
                Text(controller.automatic ? "\(controller.statusText) · Automatic" : controller.statusText)
                    .foregroundStyle(.secondary)
            } label: {
                Label("VPN", systemImage: "lock.shield")
            }
        }
        .accessibilityIdentifier("hosts-vpn")
        .confirmationDialog("Connect RUWAC VPN?", isPresented: $reviewConnection, titleVisibility: .visible) {
            Button("Connect RUWAC VPN") { perform { try await controller.connect() } }
        } message: {
            Text("iOS can replace the active VPN when RUWAC connects.")
        }
        .alert("Couldn’t Change VPN", isPresented: $issue) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Review the saved profile and VPN settings.")
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() }
            catch { issue = true }
        }
    }
}

struct VPNSettingsSheet: View {
    let controller: VPNSettingsController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ReviewedVPNSetupView(controller: controller)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}
