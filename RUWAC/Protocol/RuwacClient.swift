import Foundation

protocol RuwacTransport: Sendable {
    /// Exchanges one complete protocol v0 frame, including its length prefix.
    func exchange(_ request: Data) async throws -> Data
}

enum DemoHost: String, CaseIterable, Identifiable {
    case workbench, empty, unavailable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .workbench: "Workbench"
        case .empty: "Empty host"
        case .unavailable: "Unavailable host"
        }
    }
}

struct RuwacSession: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct RuwacWindow: Decodable, Identifiable {
    let id: String
    let name: String
    let panes: [String]
    let activePane: String?

    enum CodingKeys: String, CodingKey {
        case id, name, panes
        case activePane = "active_pane"
    }
}

struct RuwacPane: Decodable, Identifiable, Hashable {
    let id: String
    let window: String
    let ended: Bool
}

struct PaneSnapshot: Decodable {
    let pane: String
    let text: String
    let ended: Bool
    let buffer: String?
    let format: CaptureFormat?
}

enum CaptureFormat: String, Codable {
    case plain, ansi
}

struct RuwacClient: Sendable {
    let transport: any RuwacTransport

    func sessions() async throws -> [RuwacSession] {
        let rows: [RuwacSession] = try await request(.sessions)
        guard Set(rows.map(\.id)).count == rows.count else { throw WireError.invalidReply }
        return rows
    }

    func inventory(in session: RuwacSession) async throws -> [SessionWindow] {
        let parameters = RuwacRequest.Parameters(session: session.id)
        let windows: [RuwacWindow] = try await request(.windows, parameters)
        let panes: [RuwacPane] = try await request(.panes, parameters)
        let panesByID = Dictionary(grouping: panes, by: \.id)
        guard Set(windows.map(\.id)).count == windows.count,
              panesByID.values.allSatisfy({ $0.count == 1 }),
              windows.allSatisfy({ Set($0.panes).count == $0.panes.count }) else {
            throw WireError.invalidReply
        }
        return windows.compactMap { window in
            let members = window.panes.compactMap { id -> RuwacPane? in
                guard let pane = panesByID[id]?.first, pane.window == window.id else { return nil }
                return pane
            }
            return members.isEmpty ? nil : SessionWindow(id: window.id, name: window.name, panes: members,
                                                          activePane: window.activePane)
        }
    }

    func nextWindow(in session: RuwacSession, from pane: RuwacPane) async throws -> (RuwacPane, String)? {
        let windows = try await inventory(in: session)
        guard let current = windows.firstIndex(where: { $0.id == pane.window && $0.panes.contains(where: { $0.id == pane.id }) }) else {
            throw WindowNavigationError.changed
        }
        guard windows.count > 1 else { return nil }
        let next = windows[(current + 1) % windows.count]
        guard let active = next.panes.first(where: { $0.id == next.activePane })
            ?? next.panes.first(where: { !$0.ended }) ?? next.panes.first else {
            throw WindowNavigationError.changed
        }
        return (active, next.name.isEmpty ? next.id : next.name)
    }

    func createShellWindow(in session: RuwacSession, from pane: RuwacPane, operation: UUID) async throws -> RuwacPane {
        let windows = try await inventory(in: session)
        guard windows.contains(where: { $0.id == pane.window && $0.panes.contains(where: { $0.id == pane.id }) }) else {
            throw WindowNavigationError.changed
        }
        do {
            let opened: ThreadPickerResult = try await request(.openPicker, .init(session: session.id),
                                                               operation: operation.uuidString)
            guard opened.window.wholeMatch(of: /window_[0-9a-fA-F]{32}/) != nil,
                  opened.pane.wholeMatch(of: /pane_[0-9a-fA-F]{32}/) != nil,
                  !windows.contains(where: { $0.id == opened.window }), opened.pid > 0 else {
                throw WireError.invalidReply
            }
            let pane = RuwacPane(id: opened.pane, window: opened.window, ended: false)
            let current = try await terminalJob(session: session, pane: pane)
            guard current.pid == opened.pid else { throw WireError.invalidReply }
            return RuwacPane(id: pane.id, window: pane.window, ended: current.ended)
        } catch {
            throw WindowNavigationError.unconfirmed
        }
    }

    func dashboardJobs() async throws -> [DashboardJob] {
        do {
            return try await readDashboardInventory()
        } catch DashboardError.inventoryChanged {
            try Task.checkCancellation()
            return try await readDashboardInventory()
        }
    }

    private func readDashboardInventory() async throws -> [DashboardJob] {
        var rows: [DashboardJob] = []
        var membership: String?
        var total: Int?
        while rows.count < DashboardPage.capacity {
            let page: DashboardPage = try await request(.jobs, .init(offset: rows.count, limit: DashboardPage.size))
            guard page.total <= DashboardPage.capacity else { throw DashboardError.capacityExceeded }
            guard page.offset == rows.count, page.total >= 0,
                  page.jobs.count <= DashboardPage.size, !page.membership.isEmpty,
                  page.jobs.allSatisfy(\.validRoute) else { throw WireError.invalidReply }
            guard membership == nil || membership == page.membership, total == nil || total == page.total else {
                throw DashboardError.inventoryChanged
            }
            membership = page.membership
            total = page.total
            rows.append(contentsOf: page.jobs)
            guard rows.count <= page.total, Set(rows.map(\.pane)).count == rows.count else {
                throw WireError.invalidReply
            }
            if page.nextOffset == nil, rows.count == page.total { return rows }
            guard !page.jobs.isEmpty, page.nextOffset == rows.count, rows.count < page.total else {
                throw WireError.invalidReply
            }
        }
        throw WireError.invalidReply
    }

    func snapshot(
        of pane: RuwacPane, format: CaptureFormat = .plain
    ) async throws -> PaneSnapshot {
        var parameters = RuwacRequest.Parameters(
            pane: pane.id, lines: RuwacRequest.snapshotLines, buffer: "active", format: format == .ansi ? .ansi : nil
        )
        let snapshot: PaneSnapshot
        do {
            snapshot = try await request(.capture, parameters)
        } catch let error as RPCError where format == .ansi && error.code == "INVALID_PARAMS" {
            // Older engines may reject the format selector. Retry only the same read without it.
            parameters.format = nil
            snapshot = try await request(.capture, parameters)
        }
        guard snapshot.pane == pane.id,
              snapshot.buffer == nil || snapshot.buffer == "active",
              parameters.format == .ansi || snapshot.format != .ansi else {
            throw WireError.invalidReply
        }
        return snapshot
    }

    private func request<Result: Decodable>(
        _ method: RuwacRequest.Method, _ params: RuwacRequest.Parameters = .init(),
        operation: String? = nil
    ) async throws -> Result {
        try Task.checkCancellation()
        let query = RuwacRequest(version: 0, id: UUID().uuidString, method: method, params: params, operation: operation)
        let requestFrame = try ProtocolFrame.encode(JSONEncoder().encode(query))
        let replyFrame = try await transport.exchange(requestFrame)
        try Task.checkCancellation()
        return try decodeReply(ProtocolFrame.decode(replyFrame), id: query.id)
    }

    func openThreadPicker(_ provider: ThreadProvider, in session: RuwacSession, operation: UUID) async throws -> RuwacPane {
        let sessions = try await self.sessions()
        guard sessions.contains(where: { $0.id == session.id }) else { throw ThreadPickerError.sessionChanged }
        let opened: ThreadPickerResult
        do {
            opened = try await request(.openPicker, .init(session: session.id, name: provider.windowTitle,
                                                          argv: provider.arguments), operation: operation.uuidString)
            guard opened.window.wholeMatch(of: /window_[0-9a-fA-F]{32}/) != nil,
                  opened.pane.wholeMatch(of: /pane_[0-9a-fA-F]{32}/) != nil, opened.pid > 0 else {
                throw WireError.invalidReply
            }
        } catch let error as RPCError where ["STALE_ID", "SPAWN", "INVALID_REQUEST", "INVALID_PARAMS",
                                             "VERSION", "METHOD_NOT_FOUND", "LIMIT"].contains(error.code) {
            throw error
        } catch {
            throw ThreadPickerError.uncertain
        }
        let pane = RuwacPane(id: opened.pane, window: opened.window, ended: false)
        do {
            let job = try await terminalJob(session: session, pane: pane)
            guard job.pid == opened.pid else { throw ThreadPickerError.uncertain }
            return RuwacPane(id: pane.id, window: pane.window, ended: job.ended)
        } catch {
            // Window creation already succeeded. A failed lookup must not invite another launch.
            throw ThreadPickerError.uncertain
        }
    }

    func terminalJob(session: RuwacSession, pane: RuwacPane) async throws -> TerminalJob {
        let job: TerminalJob = try await request(.job, .init(pane: pane.id))
        guard job.session == session.id, job.window == pane.window, job.pane == pane.id else {
            throw TerminalInputError.targetChanged
        }
        return job
    }

    func imageTarget(session: RuwacSession, pane: RuwacPane, reviewedJob: TerminalJob) async throws -> PaneImageTarget {
        struct Schema: Decodable { let methods: [String] }
        let schema: Schema = try await request(.schema)
        guard schema.methods.contains("pane.attachImage"), schema.methods.contains("agent.probe") else {
            throw PaneImageError.unsupported
        }
        let job = try await terminalJob(session: session, pane: pane)
        guard job.acceptsInput, job == reviewedJob else { throw TerminalInputError.targetChanged }
        let probe: PaneImageProbe = try await request(.probe, .init(pane: pane.id))
        guard probe.pane == pane.id, probe.selected, probe.processDetected,
              let provider = ImageProvider(rawValue: probe.adapter), let pid = probe.foregroundPID,
              pid > 0, job.foreground?.pid == pid else { throw PaneImageError.agentUnavailable }
        return PaneImageTarget(process: job, foregroundPID: pid, provider: provider)
    }

    func submit(_ input: TerminalInput, to target: TerminalJob, session: RuwacSession, pane: RuwacPane) async throws {
        try await verify(target, session: session, pane: pane)
        let operation = UUID().uuidString
        do {
            switch input {
            case .text(let draft, let sendEnter):
                guard let paste = TerminalInput.bracketed(draft) else { throw TerminalInputError.invalidDraft }
                try await queueText(paste, pane: pane, operation: operation + "-paste")
                if sendEnter {
                    do {
                        try await verify(target, session: session, pane: pane)
                    } catch {
                        throw TerminalInputError.pasteQueuedWithoutEnter
                    }
                    try await queueKey(.enter, pane: pane, operation: operation + "-enter")
                }
            case .key(let key):
                try await queueKey(key, pane: pane, operation: operation + "-key")
            }
        } catch let error as TerminalInputError where error == .invalidDraft || error == .pasteQueuedWithoutEnter {
            throw error
        } catch {
            throw TerminalInputError.deliveryUncertain
        }
    }

    private func queueText(_ text: String, pane: RuwacPane, operation: String) async throws {
        let receipt: PasteReceipt = try await request(.sendText, .init(pane: pane.id, text: text), operation: operation)
        guard receipt.queuedBytes == text.utf8.count else { throw WireError.invalidReply }
    }

    private func queueKey(_ key: TerminalKey, pane: RuwacPane, operation: String) async throws {
        if let sequence = key.escapeSequence {
            try await queueText(sequence, pane: pane, operation: operation)
        } else {
            let receipt: KeyReceipt = try await request(.sendKey, .init(pane: pane.id, key: key.rawValue), operation: operation)
            guard receipt.queued else { throw WireError.invalidReply }
        }
    }

    func verify(_ target: TerminalJob, session: RuwacSession, pane: RuwacPane) async throws {
        let current = try await terminalJob(session: session, pane: pane)
        try target.verifyInputTarget(current)
    }

    private struct PasteReceipt: Decodable {
        let queuedBytes: Int
        enum CodingKeys: String, CodingKey { case queuedBytes = "queued_bytes" }
    }

    private struct KeyReceipt: Decodable { let queued: Bool }
}

struct SessionWindow: Identifiable {
    let id: String
    let name: String
    let panes: [RuwacPane]
    let activePane: String?
}

enum WindowNavigationError: LocalizedError {
    case changed, unconfirmed

    var errorDescription: String? {
        switch self {
        case .changed: "This window changed. Refresh Sessions and choose it again."
        case .unconfirmed: "The new window couldn’t be confirmed. Check Sessions before creating another."
        }
    }
}

struct RuwacRequest: Codable {
    static let snapshotLines = 200

    enum Method: String, Codable {
        case jobs = "job.list"
        case sessions = "session.list"
        case windows = "window.list"
        case panes = "pane.list"
        case capture = "pane.capture"
        case schema
        case probe = "agent.probe"
        case job = "job.query"
        case sendText = "pane.sendText"
        case sendKey = "pane.sendKey"
        case openPicker = "window.create"
    }

    struct Parameters: Codable, Equatable {
        var offset: Int? = nil
        var limit: Int? = nil
        var session: String? = nil
        var pane: String? = nil
        var lines: Int? = nil
        var buffer: String? = nil
        var format: CaptureFormat? = nil
        var text: String? = nil
        var key: String? = nil
        var name: String? = nil
        var argv: [String]? = nil
    }

    let version: Int
    let id: String
    let method: Method
    let params: Parameters
    var operation: String? = nil

    enum CodingKeys: String, CodingKey {
        case version, id, method, params
        case operation = "idempotency_key"
    }
}

struct RPCError: LocalizedError, Codable, Equatable {
    let code: String
    let message: String

    var errorDescription: String? {
        switch code {
        case "STALE_ID": "This session or pane is no longer available. Go back and refresh the list."
        case "VERSION": "This host uses an incompatible RUWAC protocol version."
        case "LIMIT": "The host returned too much data for this request."
        default: "The host could not complete this request."
        }
    }
}

func decodeReply<Value: Decodable>(_ payload: Data, id: String) throws -> Value {
    let reply: Reply<Value>
    do {
        reply = try JSONDecoder().decode(Reply<Value>.self, from: payload)
    } catch {
        throw WireError.invalidReply
    }
    guard reply.version == 0, reply.id == id else { throw WireError.invalidReply }
    return try reply.outcome.get()
}

enum WireError: LocalizedError, Equatable {
    case invalidFrame, invalidReply

    var errorDescription: String? {
        switch self {
        case .invalidFrame: "The host returned an invalid or incomplete message."
        case .invalidReply: "The host reply did not match this RUWAC request."
        }
    }
}

struct Reply<Value: Decodable>: Decodable {
    let version: Int
    let id: String
    let outcome: Result<Value, RPCError>

    enum CodingKeys: String, CodingKey { case version, id, result, error }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        id = try fields.decode(String.self, forKey: .id)
        switch (fields.contains(.result), fields.contains(.error)) {
        case (true, false): outcome = .success(try fields.decode(Value.self, forKey: .result))
        case (false, true): outcome = .failure(try fields.decode(RPCError.self, forKey: .error))
        default: throw WireError.invalidReply
        }
    }
}

enum ProtocolFrame {
    static let maximumPayload = 1_048_576
    private static let headerSize = 4

    static func encode(_ payload: Data) throws -> Data {
        guard (1...maximumPayload).contains(payload.count) else { throw WireError.invalidFrame }
        var length = UInt32(payload.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(payload)
        return frame
    }

    static func decode(_ frame: Data) throws -> Data {
        guard frame.count >= headerSize else { throw WireError.invalidFrame }
        let length = frame.prefix(headerSize).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...maximumPayload).contains(length), frame.count - headerSize == length else {
            throw WireError.invalidFrame
        }
        let payload = Data(frame.dropFirst(headerSize))
        guard String(data: payload, encoding: .utf8) != nil else { throw WireError.invalidFrame }
        return payload
    }
}
