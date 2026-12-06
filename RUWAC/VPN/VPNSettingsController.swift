import Foundation
import NetworkExtension
import Observation

struct ReviewedVPNProfile {
    let server: String
    let profile: Data
}

@MainActor
@Observable
final class VPNSettingsController {
    private let providerBundle: String
    private let secrets: VPNProfileSecrets
    private(set) var busy = false
    private(set) var status = NEVPNStatus.invalid
    private(set) var configured = false
    private(set) var automatic = false
    private(set) var enabled = false
    private(set) var homePolicy: HomeVPNPolicy?
    private var refreshGeneration = 0

    static func forApplication() -> VPNSettingsController? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "RUWACVPNKeychainGroup") as? String else {
            return nil
        }
        return VPNSettingsController(keychainGroup: group, providerBundle: "com.pzb.ruwac.ios.vpn")
    }

    var statusText: String {
        guard configured else { return "No saved VPN profile" }
        return switch status {
        case .invalid: "Unavailable"
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .reasserting: "Reconnecting"
        case .disconnecting: "Disconnecting"
        @unknown default: "Unknown"
        }
    }

    var canConnect: Bool {
        configured && !busy && (status == .invalid || status == .disconnected)
    }

    var canDisconnect: Bool {
        configured && !busy && (automatic || (status != .invalid && status != .disconnected))
    }

    init(keychainGroup: String, providerBundle: String) {
        secrets = VPNProfileSecrets(accessGroup: keychainGroup)
        self.providerBundle = providerBundle
    }

    func refresh() async throws {
        guard !busy else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        let manager = try await installed()
        guard !busy && generation == refreshGeneration else { return }
        observe(manager)
    }

    func install(_ reviewed: ReviewedVPNProfile) async throws {
        try begin()
        defer { busy = false }
        let manager = try await installed() ?? NETunnelProviderManager()
        guard manager.connection.status == .invalid || manager.connection.status == .disconnected else {
            throw Failure.stopBeforeReplacing
        }
        let previous = manager.protocolConfiguration?.passwordReference
        let stored = try secrets.store(reviewed.profile)
        let profile = NETunnelProviderProtocol()
        profile.providerBundleIdentifier = providerBundle
        profile.serverAddress = reviewed.server
        profile.passwordReference = stored
        manager.protocolConfiguration = profile
        manager.localizedDescription = "RUWAC VPN"
        manager.isOnDemandEnabled = false
        do {
            try await manager.saveToPreferences()
        } catch {
            if let records = try? await NETunnelProviderManager.loadAllFromPreferences(),
               !records.contains(where: { $0.protocolConfiguration?.passwordReference == stored }) {
                try? secrets.remove(stored)
            }
            throw error
        }
        let current = try await requireInstalled()
        guard current.protocolConfiguration?.passwordReference == stored else { throw Failure.changedPreferences }
        if let previous { try? secrets.remove(previous) }
        observe(current)
    }

    func connect() async throws {
        try begin()
        defer { busy = false }
        let manager = try await requireInstalled()
        manager.isOnDemandEnabled = false
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        try manager.connection.startVPNTunnel()
        observe(manager)
    }

    func disconnect() async throws {
        try begin()
        defer { busy = false }
        let manager = try await requireInstalled()
        if manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        manager.connection.stopVPNTunnel()
        observe(manager)
    }

    func setAutomatic(_ policy: HomeVPNPolicy?) async throws {
        try begin()
        defer { busy = false }
        let manager = try await requireInstalled()
        guard policy == nil || manager.isEnabled else { throw Failure.activateFirst }
        if let policy { manager.onDemandRules = policy.rules }
        manager.isOnDemandEnabled = policy != nil
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        observe(manager)
    }

    private func begin() throws {
        guard !busy else { throw Failure.operationInProgress }
        refreshGeneration += 1
        busy = true
    }

    private func installed() async throws -> NETunnelProviderManager? {
        let own = try await NETunnelProviderManager.loadAllFromPreferences().filter { item in
            (item.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerBundle
        }
        guard own.count <= 1 else { throw Failure.duplicateProfiles }
        return own.first
    }

    private func requireInstalled() async throws -> NETunnelProviderManager {
        guard let manager = try await installed() else { throw Failure.missingProfile }
        return manager
    }

    private func observe(_ manager: NETunnelProviderManager?) {
        configured = manager?.protocolConfiguration?.passwordReference != nil
        status = manager?.connection.status ?? .invalid
        automatic = manager?.isOnDemandEnabled == true
        enabled = manager?.isEnabled == true
        if let rule = manager?.onDemandRules?.first as? NEOnDemandRuleDisconnect,
           let names = rule.ssidMatch, let probe = rule.probeURL {
            homePolicy = try? HomeVPNPolicy(networkNames: names, localProbe: probe.absoluteString)
        } else {
            homePolicy = nil
        }
    }

    enum Failure: Error {
        case stopBeforeReplacing
        case changedPreferences
        case duplicateProfiles
        case missingProfile
        case operationInProgress
        case activateFirst
    }
}
