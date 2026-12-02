import Foundation
import Observation

struct HostImportReview: Identifiable {
    let id = UUID()
    let original: [SavedHost]
    let plan: HostImportPlan
}

@MainActor
@Observable
final class HostCatalog {
    private static let maximumBytes = 4 * 1024 * 1024

    private let file: URL
    private(set) var hosts: [SavedHost] = []
    private(set) var loadIssue: String?

    init(file: URL) {
        self.file = file
        reload()
    }

    func reload() {
        do {
            let data = try readBoundedFile(file, limit: Self.maximumBytes)
            guard data.count <= Self.maximumBytes else {
                throw HostCatalogError.message("The host catalog exceeds the storage limit.")
            }
            let saved = try JSONDecoder().decode([SavedHost].self, from: data)
            guard Set(saved.map(\.id)).count == saved.count, saved.allSatisfy({ !$0.id.isEmpty }) else {
                throw HostCatalogError.message("The host catalog has invalid or duplicate IDs.")
            }
            for host in saved { try host.validate() }
            hosts = saved
            loadIssue = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            hosts = []
            loadIssue = nil
        } catch {
            loadIssue = "Couldn’t open the saved host catalog."
        }
    }

    func add(_ host: SavedHost) throws {
        try requireAvailable()
        try host.validate()
        guard !hosts.contains(where: { $0.id == host.id }) else {
            throw HostCatalogError.message("A host with this ID is already saved.")
        }
        try persist(hosts + [host])
    }

    func update(_ draft: SavedHost, replacing reviewed: SavedHost) throws {
        let index = try indexOfReviewedHost(reviewed)
        var updated = draft
        updated.id = reviewed.id
        let sameDestination = updated.endpoint == reviewed.endpoint &&
            updated.executable == reviewed.executable && updated.socket.utf8.elementsEqual(reviewed.socket.utf8)
        updated.fingerprint = sameDestination ? reviewed.fingerprint : ""
        try updated.validate()
        guard updated != reviewed else { return }
        var revised = hosts
        revised[index] = updated
        try discardPassword(for: reviewed, unlessMatching: updated)
        try persist(revised)
    }

    func remove(_ reviewed: SavedHost) throws {
        let index = try indexOfReviewedHost(reviewed)
        var revised = hosts
        revised.remove(at: index)
        try discardPassword(for: reviewed, unlessMatching: nil)
        try persist(revised)
    }

    func review(_ incoming: [SavedHost]) throws -> HostImportReview {
        try requireAvailable()
        return HostImportReview(original: hosts, plan: try HostImportPlan(incoming: incoming, existing: hosts))
    }

    func confirmFingerprint(_ fingerprint: String, for reviewed: SavedHost) throws {
        try requireAvailable()
        guard reviewed.fingerprint.isEmpty, let index = hosts.firstIndex(of: reviewed) else {
            throw HostCatalogError.message("Saved host details changed. Review its fingerprint again.")
        }
        var updated = hosts
        updated[index].fingerprint = fingerprint
        try updated[index].validate(requireUsername: true)
        guard !fingerprint.isEmpty else {
            throw HostCatalogError.message("The SSH fingerprint is missing.")
        }
        try persist(updated)
    }

    func commit(_ review: HostImportReview, approveCorrections: Bool) throws {
        try requireAvailable()
        guard review.original == hosts else {
            throw HostCatalogError.message("Saved hosts changed during review. Choose the JSON file again.")
        }
        let merged = try review.plan.applying(to: hosts, approveCorrections: approveCorrections)
        guard merged != hosts else { return }
        let replacements = Dictionary(uniqueKeysWithValues: merged.map { ($0.id, $0) })
        for host in hosts {
            try discardPassword(for: host, unlessMatching: replacements[host.id])
        }
        try persist(merged)
    }

    private func discardPassword(for host: SavedHost, unlessMatching replacement: SavedHost?) throws {
        #if os(iOS)
        guard SavedHostPassword.canStore(host) else { return }
        if let replacement, SavedHostPassword.canStore(replacement),
           SavedHostPassword.Scope(host) == SavedHostPassword.Scope(replacement) { return }
        try SavedHostPassword.forget(host)
        #endif
    }

    private func indexOfReviewedHost(_ host: SavedHost) throws -> Int {
        try requireAvailable()
        guard let index = hosts.firstIndex(of: host) else {
            throw HostCatalogError.message("This saved host changed. Open it again to review the current details.")
        }
        return index
    }

    private func requireAvailable() throws {
        if let loadIssue { throw HostCatalogError.message(loadIssue) }
    }

    private func persist(_ updated: [SavedHost]) throws {
        let data = try JSONEncoder().encode(updated)
        guard data.count <= Self.maximumBytes else {
            throw HostCatalogError.message("Saved hosts exceed the storage limit.")
        }
        do {
            var directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            throw HostCatalogError.message("Couldn’t save hosts on this device.")
        }
        hosts = updated
    }
}
