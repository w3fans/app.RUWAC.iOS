import Foundation
import NetworkExtension

struct HomeVPNPolicy {
    let networkNames: [String]
    let localProbe: URL

    init(networkNames: [String], localProbe: String) throws {
        guard !networkNames.isEmpty,
              networkNames.allSatisfy({ (1...32).contains($0.utf8.count) &&
                  $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw Validation.invalidNetworkName
        }
        guard let address = URLComponents(string: localProbe),
              address.scheme?.lowercased() == "https",
              let host = address.host, !host.isEmpty,
              let url = address.url,
              address.user == nil, address.password == nil, address.query == nil, address.fragment == nil,
              address.port.map({ (1...65_535).contains($0) }) ?? true else {
            throw Validation.invalidProbe
        }
        self.networkNames = networkNames
        self.localProbe = url
    }

    var rules: [NEOnDemandRule] {
        let atHome = NEOnDemandRuleDisconnect()
        atHome.interfaceTypeMatch = .wiFi
        atHome.ssidMatch = networkNames
        atHome.probeURL = localProbe
        return [atHome, NEOnDemandRuleConnect()]
    }

    enum Validation: Error {
        case invalidNetworkName
        case invalidProbe
    }
}
