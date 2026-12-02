import Foundation

struct RemotePackageStatus: Decodable, Sendable {
    let supported: Bool
    let installed: Bool
    let managed: Bool
}

struct RemotePackageReceipt: Decodable, Sendable {
    let status: String
    let changed: Bool
}

enum PackageReviewOperation: String, Sendable {
    case inspect, install, maintain
}

struct PackageReview: Identifiable {
    let id = UUID()
    let verifiedHost: SavedHost
    let operation: PackageReviewOperation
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
