import Foundation
import NetworkExtension
import Testing
@testable import RUWAC

struct HomeVPNPolicyTests {
    @Test func homeDisconnectionRequiresApprovedWiFiNameAndProbe() throws {
        let names = ["Example Home", "Example Upstairs"]
        let probe = try #require(URL(string: "https://home.example.test:8443/vpn-probe"))
        let policy = try HomeVPNPolicy(networkNames: names, localProbe: probe.absoluteString)

        let rules = policy.rules
        #expect(rules.count == 2)
        let atHome = try #require(rules.first as? NEOnDemandRuleDisconnect)
        #expect(atHome.interfaceTypeMatch == .wiFi)
        #expect(atHome.ssidMatch == names)
        #expect(atHome.probeURL == probe)

        let away = try #require(rules.last as? NEOnDemandRuleConnect)
        #expect(away.interfaceTypeMatch == .any)
        #expect(away.ssidMatch == nil)
        #expect(away.probeURL == nil)
    }

    @Test func rejectsInvalidNetworkNamesAndProbes() {
        let probe = "https://home.example.test/vpn-probe"
        for names in [[], [""], ["home\n"], [String(repeating: "é", count: 17)]] {
            #expect(throws: HomeVPNPolicy.Validation.self) {
                try HomeVPNPolicy(networkNames: names, localProbe: probe)
            }
        }
        let invalidProbes = [
            "http://home.example.test/vpn-probe",
            "https://me:password@home.example.test/vpn-probe",
            "https://home.example.test/vpn-probe?token=example",
            "https://home.example.test/vpn-probe#section",
            "https://home.example.test:65536/vpn-probe",
        ]
        for address in invalidProbes {
            #expect(throws: HomeVPNPolicy.Validation.self) {
                try HomeVPNPolicy(networkNames: ["Example Home"], localProbe: address)
            }
        }
    }
}
