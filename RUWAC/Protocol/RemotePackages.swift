import Foundation

struct RemotePackageStatus: Decodable, Sendable {
    let supported: Bool
    let installed: Bool
    let managed: Bool
    let debian: DebianPackageRelease?
    let fedora: FedoraPackageReview?
    let fedoraCanCheckUpdates: Bool?
    let user: UserPackageReview?
    let perUserAvailable: Bool?
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case supported, installed, managed, debian, fedora, user, reason
        case perUserAvailable = "per_user_available"
        case fedoraCanCheckUpdates = "fedora_can_check_updates"
    }
}

enum UserPackageDelivery: String, Codable, Sendable {
    case sourceBuild = "source-build"
}

struct UserPackageReview: Codable, Sendable {
    let tag: String
    let commit: String
    let digest: String?
    let installed: String?
    let desktop: Bool
    let delivery: UserPackageDelivery?

    var buildsFromSource: Bool { delivery == .sourceBuild }

    enum CodingKeys: String, CodingKey {
        case tag, commit, digest, installed, desktop, delivery
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tag, forKey: .tag)
        try container.encode(commit, forKey: .commit)
        try container.encodeIfPresent(digest, forKey: .digest)
        try container.encode(installed, forKey: .installed)
        try container.encode(desktop, forKey: .desktop)
        try container.encodeIfPresent(delivery, forKey: .delivery)
    }
}

struct FedoraPackageReview: Codable, Sendable {
    let installed: String
}

struct FedoraPackageUpdates: Decodable, Sendable {
    let packages: [String: String]
}

struct DebianPackageRelease: Codable, Sendable {
    let tag: String
    let commit: String
    let digest: String
}

struct RemotePackageReceipt: Decodable, Sendable {
    let status: String
    let changed: Bool
}

enum PackageReviewOperation: String, Sendable {
    case inspect, install, maintain
    case inspectUser = "inspect-user"
    case inspectFedora = "inspect-fedora"
}

struct PackageReview: Identifiable {
    let id = UUID()
    let verifiedHost: SavedHost
    let operation: PackageReviewOperation
    var debian: DebianPackageRelease? = nil
    var fedora: FedoraPackageReview? = nil
    var user: UserPackageReview? = nil
}

enum RemotePackageError: LocalizedError {
    case unsupportedHost
    case helperUnavailable
    case unconfirmed
    case remote(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedHost: "Verify the SSH host and use the standard RUWAC executable to manage packages."
        case .helperUnavailable: "The package management helper is unavailable."
        case .unconfirmed: "The host did not confirm the package operation. Check its packages before trying again."
        case .remote(let message): message
        }
    }
}
