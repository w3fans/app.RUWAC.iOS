#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Persists only an opaque pending marker. No draft or authentication data is stored.
@MainActor
struct TerminalDeliveryJournal {
    private let directory: URL

    init(catalog: URL) {
        directory = catalog.deletingLastPathComponent().appending(path: "Pending Terminal Delivery", directoryHint: .isDirectory)
    }

    func begin(host: SavedHost, job: TerminalJob) throws -> URL {
        let marker = try location(host: host, job: job)
        guard try !contains(marker) else { throw Failure.pending }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data([1]).write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return marker
        } catch {
            throw Failure.storage
        }
    }

    func isPending(host: SavedHost, job: TerminalJob) throws -> Bool {
        try contains(location(host: host, job: job))
    }

    func clear(host: SavedHost, job: TerminalJob) throws {
        try clear(location(host: host, job: job))
    }

    func clear(_ marker: URL) throws {
        do {
            try FileManager.default.removeItem(at: marker)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            throw Failure.storage
        }
    }

    private func contains(_ marker: URL) throws -> Bool {
        do {
            guard try Data(contentsOf: marker) == Data([1]) else { throw Failure.storage }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        } catch {
            throw Failure.storage
        }
    }

    private func location(host: SavedHost, job: TerminalJob) throws -> URL {
        guard job.acceptsInput, let foreground = job.foreground, let pid = job.pid, let started = job.started,
              !host.fingerprint.isEmpty else { throw TerminalInputError.targetChanged }
        let fields = [host.id, host.hostname, String(host.port), host.username, host.fingerprint, host.executable, host.socket,
                      job.session, job.window, job.pane, String(pid), String(started), String(foreground.pid)]
        // Encoding each field separately preserves exact UTF-8 bytes and field boundaries.
        let encoded = try JSONEncoder().encode(fields.map { Data($0.utf8) })
        let digest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: digest, directoryHint: .notDirectory)
    }

    enum Failure: LocalizedError {
        case pending, storage

        var errorDescription: String? {
            switch self {
            case .pending: "An earlier delivery to this terminal is unconfirmed. Inspect the output before sending again."
            case .storage: "RUWAC couldn’t verify its local delivery record. Terminal input is paused."
            }
        }
    }
}
