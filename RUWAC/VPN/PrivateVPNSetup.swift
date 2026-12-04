import Foundation

struct PrivateVPNSetup {
    let profile: String
    let authorities: String
    let certificate: String
    let key: String
    let destinations: [String]

    private struct Envelope: Decodable {
        let schema: String
        let vpn_config: String
    }

    private static let identityBlocks: Set<String> = ["ca", "cert", "key"]
    private static let privateBlocks: Set<String> = ["tls-auth", "tls-crypt", "tls-crypt-v2"]
    private static let unsupported: Set<String> = [
        "auth-gen-token-secret", "auth-user-pass", "cd", "chroot", "config", "credentials",
        "down", "engine", "extra-certs", "http-proxy-user-pass", "include", "ipchange", "keying-material-exporter",
        "learn-address", "log", "log-append", "machine-readable-output", "pkcs11-providers", "pkcs12", "plugin",
        "provider", "providers", "route-pre-down", "route-up", "script-security", "setenv", "setenv-safe",
        "status", "tls-verify", "tmp-dir", "up", "writepid"
    ]

    init(data: Data) throws {
        guard (2...2 * 1_024 * 1_024).contains(data.count),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              ["dproof.private-installation.v1", "ruwac.private-setup.v1"].contains(envelope.schema),
              (1...1_024 * 1_024).contains(envelope.vpn_config.utf8.count) else {
            throw Validation.invalidFormat
        }
        let allowedControls: Set<UInt32> = [9, 10, 13]
        guard envelope.vpn_config.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) || allowedControls.contains($0.value)
        }) else { throw Validation.invalidFormat }

        var currentBlock: String?
        var blocks = Set<String>()
        var material: [String: String] = [:]
        var destinations: [String] = []
        var checkedServerRole = false
        for line in envelope.vpn_config.split(whereSeparator: \.isNewline) {
            let content = line.trimmingCharacters(in: .whitespaces)
            if content.hasPrefix("<"), let end = content.lastIndex(of: ">"), end == content.index(before: content.endIndex) {
                let tag = String(content.dropFirst().dropLast())
                if let current = currentBlock {
                    guard tag == "/" + current else { throw Validation.invalidInlineBlock }
                    currentBlock = nil
                } else {
                    guard (Self.identityBlocks.contains(tag) || Self.privateBlocks.contains(tag)),
                          blocks.insert(tag).inserted else { throw Validation.invalidInlineBlock }
                    currentBlock = tag
                }
                continue
            }
            if let current = currentBlock {
                if Self.identityBlocks.contains(current) { material[current, default: ""] += content + "\n" }
                continue
            }
            if content.isEmpty || content.hasPrefix("#") || content.hasPrefix(";") { continue }
            let tokens = content.split(whereSeparator: \.isWhitespace)
            guard let first = tokens.first else { continue }
            let directive = first.hasPrefix("--") ? String(first.dropFirst(2)) : String(first)
            guard !directive.isEmpty, directive.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  !directive.hasPrefix("management"), !directive.hasPrefix("pkcs11"),
                  !Self.unsupported.contains(directive),
                  !Self.identityBlocks.contains(directive), !Self.privateBlocks.contains(directive) else {
                throw Validation.unsupportedDirective
            }
            if directive == "remote-cert-tls" {
                guard tokens.count == 2, tokens[1] == "server", !checkedServerRole else {
                    throw Validation.invalidServerRole
                }
                checkedServerRole = true
            }
            if directive == "remote" { destinations.append(String(tokens.dropFirst().joined(separator: " "))) }
        }
        guard currentBlock == nil else { throw Validation.invalidInlineBlock }
        guard Self.identityBlocks.isSubset(of: blocks) else { throw Validation.missingIdentity }
        guard let authorities = material["ca"], let certificate = material["cert"],
              let key = material["key"], !destinations.isEmpty else {
            throw Validation.missingIdentity
        }
        profile = checkedServerRole ? envelope.vpn_config : envelope.vpn_config + "\nremote-cert-tls server\n"
        self.authorities = authorities
        self.certificate = certificate
        self.key = key
        self.destinations = destinations
    }

    enum Validation: Error {
        case invalidFormat
        case invalidInlineBlock
        case unsupportedDirective
        case invalidServerRole
        case missingIdentity
    }
}
