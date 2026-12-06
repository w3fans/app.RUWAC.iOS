import Darwin
import Foundation
import NetworkExtension

struct PacketTunnelConfiguration {
    struct Prefix {
        let address: String
        let length: Int
    }

    let remoteAddress: String
    let addresses: [Prefix]
    let included: [Prefix]
    let excluded: [Prefix]
    let dnsServers: [String]
    let dnsDomains: [String]
    let mtu: Int

    func settings() throws -> NEPacketTunnelNetworkSettings {
        guard Self.family(remoteAddress) != nil, !addresses.isEmpty,
              (576...1_500).contains(mtu), included.count <= 512, excluded.count <= 512,
              dnsServers.count <= 8 && dnsServers.allSatisfy({ Self.family($0) != nil }) else {
            throw Validation.invalidNetworkSettings
        }
        let configuration = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: remoteAddress)
        let network = try Self.split(addresses)
        let include = try Self.split(included)
        let exclude = try Self.split(excluded)
        if !network.v4.isEmpty {
            let ip = NEIPv4Settings(addresses: network.v4.map(\.address), subnetMasks: network.v4.map(Self.mask))
            ip.includedRoutes = include.v4.map { NEIPv4Route(destinationAddress: $0.address, subnetMask: Self.mask($0)) }
            ip.excludedRoutes = exclude.v4.map { NEIPv4Route(destinationAddress: $0.address, subnetMask: Self.mask($0)) }
            configuration.ipv4Settings = ip
        } else if !include.v4.isEmpty || !exclude.v4.isEmpty {
            throw Validation.invalidNetworkSettings
        }
        if !network.v6.isEmpty {
            let ip = NEIPv6Settings(addresses: network.v6.map(\.address),
                                    networkPrefixLengths: network.v6.map { NSNumber(value: $0.length) })
            ip.includedRoutes = include.v6.map {
                NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.length))
            }
            ip.excludedRoutes = exclude.v6.map {
                NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.length))
            }
            configuration.ipv6Settings = ip
        } else if !include.v6.isEmpty || !exclude.v6.isEmpty {
            throw Validation.invalidNetworkSettings
        }
        if !dnsServers.isEmpty {
            let dns = NEDNSSettings(servers: dnsServers)
            if !dnsDomains.isEmpty { dns.searchDomains = dnsDomains }
            configuration.dnsSettings = dns
        }
        configuration.mtu = NSNumber(value: mtu)
        return configuration
    }

    private static func split(_ prefixes: [Prefix]) throws -> (v4: [Prefix], v6: [Prefix]) {
        var v4: [Prefix] = []
        var v6: [Prefix] = []
        for prefix in prefixes {
            switch family(prefix.address) {
            case AF_INET where (0...32).contains(prefix.length): v4.append(prefix)
            case AF_INET6 where (0...128).contains(prefix.length): v6.append(prefix)
            default: throw Validation.invalidNetworkSettings
            }
        }
        return (v4, v6)
    }

    private static func family(_ address: String) -> Int32? {
        guard !address.utf8.contains(0) else { return nil }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 { return AF_INET }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, address, &ipv6) == 1 { return AF_INET6 }
        return nil
    }

    private static func mask(_ prefix: Prefix) -> String {
        let bits = prefix.length == 0 ? 0 : UInt32.max << (32 - prefix.length)
        return [24, 16, 8, 0].map { String((bits >> $0) & 255) }.joined(separator: ".")
    }

    enum Validation: Error { case invalidNetworkSettings }
}
