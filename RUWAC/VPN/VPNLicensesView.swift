import SwiftUI

struct VPNLicensesView: View {
    private struct License: Identifiable {
        let title: String
        let file: String
        let source: String
        var id: String { file }
    }

    private let licenses = [
        License(title: "OpenVPN 3 Core 3.11.7", file: "OpenVPN-3.11.7-MPL-2.0",
         source: "https://github.com/OpenVPN/openvpn3/tree/18edfae7e7fd8051c93bd4746ec69be91eb02dbb"),
        License(title: "Asio 1.24.0", file: "Asio-1.24.0-Boost-1.0",
         source: "https://github.com/chriskohlhoff/asio/tree/asio-1-24-0"),
        License(title: "OpenSSL 3.5.10", file: "OpenSSL-3.5.10-Apache-2.0",
         source: "https://github.com/openssl/openssl/releases/tag/openssl-3.5.10")
    ]

    var body: some View {
        List(licenses) { item in
            NavigationLink(item.title) {
                List {
                    if let source = URL(string: item.source) {
                        Link("Covered Source Code", destination: source)
                            .accessibilityIdentifier("vpn-covered-source")
                    }
                    if let url = Bundle.main.url(forResource: item.file, withExtension: "txt", subdirectory: "ThirdPartyLicenses"),
                       let license = try? String(contentsOf: url, encoding: .utf8) {
                        Text(verbatim: license).font(.footnote).textSelection(.enabled)
                    }
                }
                .navigationTitle(item.title)
            }
        }
        .navigationTitle("VPN Software Licenses")
    }
}
