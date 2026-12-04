import Foundation
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var active: ActiveTunnel?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let profile = protocolConfiguration as? NETunnelProviderProtocol,
                  let reference = profile.passwordReference,
                  let group = Bundle.main.object(forInfoDictionaryKey: "RUWACVPNKeychainGroup") as? String else {
                throw TunnelError.missingProfile
            }
            let contents = try VPNProfileSecrets(accessGroup: group).load(reference)
            let tunnel = ActiveTunnel(provider: self, started: completionHandler)
            guard lock.withLock({
                guard active == nil else { return false }
                active = tunnel
                return true
            }) else { throw TunnelError.alreadyRunning }
            tunnel.run(contents)
        } catch {
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        guard let tunnel = lock.withLock({ active }) else {
            completionHandler()
            return
        }
        tunnel.stop(completionHandler)
    }

    fileprivate func finished(_ tunnel: ActiveTunnel, unexpected: Bool) {
        lock.withLock { if active === tunnel { active = nil } }
        if unexpected { cancelTunnelWithError(TunnelError.connectionEnded) }
    }
}

private enum TunnelError: Error {
    case missingProfile
    case alreadyRunning
    case cannotStart
    case connectionEnded
}

private final class ActiveTunnel: @unchecked Sendable {
    private weak var provider: PacketTunnelProvider?
    private let worker = DispatchQueue(label: "RUWAC OpenVPN")
    private let lock = NSLock()
    private var client: OpaquePointer?
    private var socket: PacketSocket?
    private var started: ((Error?) -> Void)?
    private var stopped: [() -> Void] = []
    private var stopRequested = false
    private var completed = false

    init(provider: PacketTunnelProvider, started: @escaping (Error?) -> Void) {
        self.provider = provider
        self.started = started
    }

    func run(_ profile: Data) {
        worker.async { [self] in
            let callbacks = RuwacVPNCallbacks(owner: Unmanaged.passUnretained(self).toOpaque(),
                establish: { pointer, settings in
                    guard let pointer, let settings else { return -1 }
                    return Unmanaged<ActiveTunnel>.fromOpaque(pointer).takeUnretainedValue().configure(settings.pointee)
                }, teardown: { pointer in
                    guard let pointer else { return }
                    Unmanaged<ActiveTunnel>.fromOpaque(pointer).takeUnretainedValue().tearDownSocket()
                }, connected: { pointer in
                    guard let pointer else { return }
                    Unmanaged<ActiveTunnel>.fromOpaque(pointer).takeUnretainedValue().connected()
                })
            if let backend = ruwac_vpn_create(callbacks) {
                let accepted = lock.withLock {
                    if stopRequested { return false }
                    client = backend
                    return true
                }
                if accepted {
                    _ = profile.withUnsafeBytes { ruwac_vpn_run(backend, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
                }
                lock.withLock { client = nil }
                ruwac_vpn_destroy(backend)
            }
            finish()
        }
    }

    func stop(_ completion: @escaping () -> Void) {
        let alreadyEnded = lock.withLock {
            if completed { return true }
            stopped.append(completion)
            stopRequested = true
            if let client { ruwac_vpn_stop(client) }
            return false
        }
        if alreadyEnded { completion() }
    }

    private func configure(_ wire: RuwacVPNNetworkSettings) -> Int32 {
        guard let provider, let remote = wire.remote_address,
              !lock.withLock({ stopRequested }) else { return -1 }

        func prefixes(_ list: UnsafePointer<RuwacVPNPrefix>?, count: Int) -> [PacketTunnelConfiguration.Prefix] {
            UnsafeBufferPointer(start: list, count: count).compactMap { item in
                item.address.map { .init(address: String(cString: $0), length: Int(item.prefix)) }
            }
        }
        func text(_ list: UnsafePointer<UnsafePointer<CChar>?>?, count: Int) -> [String] {
            UnsafeBufferPointer(start: list, count: count).compactMap { $0.map { String(cString: $0) } }
        }
        let configuration = PacketTunnelConfiguration(remoteAddress: String(cString: remote),
            addresses: prefixes(wire.addresses, count: wire.address_count),
            included: prefixes(wire.included_routes, count: wire.included_route_count),
            excluded: prefixes(wire.excluded_routes, count: wire.excluded_route_count),
            dnsServers: text(wire.dns_servers, count: wire.dns_server_count),
            dnsDomains: text(wire.dns_domains, count: wire.dns_domain_count),
            mtu: Int(wire.mtu))
        guard let settings = try? configuration.settings() else { return -1 }
        let applied = SettingsResult()
        provider.setTunnelNetworkSettings(settings) { error in applied.complete(error == nil) }
        guard applied.wait(), !lock.withLock({ stopRequested }),
              let socket = try? PacketSocket(flow: provider.packetFlow) else { return -1 }
        tearDownSocket()
        self.socket = socket
        socket.start()
        return socket.openVPNDescriptor
    }

    private func tearDownSocket() {
        socket?.stop()
        socket = nil
    }

    private func connected() {
        let callback = lock.withLock {
            guard !stopRequested else { return nil as ((Error?) -> Void)? }
            let completion = started
            started = nil
            return completion
        }
        callback?(nil)
    }

    private func finish() {
        tearDownSocket()
        let (start, stop, unexpected) = lock.withLock {
            let result = (started, stopped, started == nil && !stopRequested)
            started = nil
            stopped.removeAll()
            completed = true
            return result
        }
        provider?.finished(self, unexpected: unexpected)
        start?(TunnelError.cannotStart)
        for callback in stop { callback() }
    }
}

private final class SettingsResult: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var succeeded = false

    func complete(_ succeeded: Bool) {
        lock.withLock { self.succeeded = succeeded }
        semaphore.signal()
    }

    func wait() -> Bool {
        semaphore.wait(timeout: .now() + 10) == .success && lock.withLock { succeeded }
    }
}
