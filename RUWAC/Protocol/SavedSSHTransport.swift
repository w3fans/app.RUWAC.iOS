#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

enum SavedSSHError: LocalizedError, Equatable {
    case verifyFingerprint(String)
    case changedFingerprint
    case hostKeyUnavailable
    case authentication
    case connection
    case timeout
    case busy
    case commandUnavailable
    case remoteFailure
    case invalidReply

    var errorDescription: String? {
        switch self {
        case .verifyFingerprint: "Verify the SSH fingerprint before connecting."
        case .changedFingerprint: "The SSH host key no longer matches the saved fingerprint. Connection blocked."
        case .hostKeyUnavailable: "Couldn’t verify the SSH host key. Check the address and server key type."
        case .authentication: "The server refused SSH authentication. Check the password or enrolled phone key."
        case .connection: "Couldn’t reach the SSH server. Check the address, port, and network."
        case .timeout: "The SSH request timed out."
        case .busy: "Too many SSH requests are in progress."
        case .commandUnavailable: "RUWAC is unavailable at the saved executable path."
        case .remoteFailure: "Couldn’t read inventory from the existing RUWAC daemon. Check that it is running for this SSH account and socket."
        case .invalidReply: "The SSH server returned an invalid or oversized RUWAC reply."
        }
    }
    var requiresReconnect: Bool {
        switch self {
        case .connection, .authentication, .changedFingerprint, .hostKeyUnavailable, .timeout:
            true
        default:
            false
        }
    }
}

enum SSHCredential: Sendable {
    case password(String)
    case phoneKey(NIOSSHPrivateKey)
}

enum PhoneKeyComment {
    static func normalized(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 ._@+\-]{0,63}/) != nil else { return nil }
        return trimmed
    }
}

enum PhoneKeyEnrollmentError: LocalizedError {
    case unverifiedHost, helperUnavailable, invalidPublicKey, unconfirmedInstall, unconfirmedLogin

    var errorDescription: String? {
        switch self {
        case .unverifiedHost: "Verify this password-authenticated SSH host before enrolling a key."
        case .helperUnavailable: "The phone key enrollment helper is unavailable."
        case .invalidPublicKey: "The device didn’t return a valid Ed25519 public key."
        case .unconfirmedInstall: "The host didn’t confirm the key installation. Check authorized_keys before trying again."
        case .unconfirmedLogin: "The key may be installed, but the host didn’t accept a separate key login."
        }
    }
}

typealias SSHAuthenticationFeedback = @Sendable (Result<Void, SavedSSHError>) -> Void

final class SavedSSHTransport: RuwacTransport {
    let host: SavedHost
    private let connection: SSHConnection

    private let allowsTerminalInput: Bool

    init(host: SavedHost, credential: SSHCredential, allowsTerminalInput: Bool = false,
         authenticationFeedback: SSHAuthenticationFeedback? = nil) {
        self.allowsTerminalInput = allowsTerminalInput
        self.host = host
        connection = SSHConnection(host: host, credential: credential, authenticationFeedback: authenticationFeedback)
    }

    deinit { connection.disconnect() }

    func disconnect() { connection.disconnect() }

    static func fingerprint(for host: SavedHost) async throws -> String {
        try host.validate(requireUsername: true)
        guard host.fingerprint.isEmpty else { throw SavedSSHError.changedFingerprint }
        do {
            let probe = SSHConnection(host: host, credential: nil)
            defer { probe.disconnect() }
            _ = try await probe.run(input: Data(), command: "")
        } catch SavedSSHError.verifyFingerprint(let fingerprint) {
            return fingerprint
        }
        throw SavedSSHError.hostKeyUnavailable
    }

    /// Tests the device's present route to an already verified SSH endpoint.
    static func checkRoute(for host: SavedHost) async throws {
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        var probe = host
        probe.fingerprint = ""
        let presented = try await fingerprint(for: probe)
        try Task.checkCancellation()
        guard host.acceptsFingerprint(presented) else { throw SavedSSHError.changedFingerprint }
    }

    struct PaneChannel: RuwacTransport {
        let session: SavedSSHTransport
        let socket: String
        var allowsTerminalInput = false
        var allowsThreadPicker = false
        var allowsShellWindow = false

        func exchange(_ frame: Data) async throws -> Data {
            try await session.exchange(frame, allowsTerminalInput: allowsTerminalInput, allowsThreadPicker: allowsThreadPicker,
                                       allowsShellWindow: allowsShellWindow, socket: socket)
        }
    }

    func exchange(_ frame: Data) async throws -> Data {
        try await exchange(frame, allowsTerminalInput: allowsTerminalInput, socket: host.socket)
    }

    private func exchange(_ frame: Data, allowsTerminalInput: Bool, allowsThreadPicker: Bool = false,
                          allowsShellWindow: Bool = false, socket: String) async throws -> Data {
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        let request = try JSONDecoder().decode(RuwacRequest.self, from: ProtocolFrame.decode(frame))
        guard request.version == 0, permits(request, allowsTerminalInput: allowsTerminalInput && !socket.isEmpty,
                                             allowsThreadPicker: allowsThreadPicker, allowsShellWindow: allowsShellWindow) else {
            throw SavedSSHError.remoteFailure
        }
        let input = try JSONEncoder().encode(request)
        let output = try await connection.run(input: input, command: requestCommand(socket: socket))
        return try ProtocolFrame.encode(output)
    }

    func exchangeThreads(_ request: ThreadRequest) async throws -> Data {
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        let url = Bundle.main.url(forResource: "saved-threads", withExtension: "py")
        guard let url else { throw SavedThreadError.helperUnavailable }
        let helper = try String(contentsOf: url, encoding: .utf8)
        let input = try JSONEncoder().encode(request)
        guard input.count <= 16_384 else { throw SavedThreadError.invalidRequest }
        do {
            return try await connection.run(input: input, command: "exec python3 -c " + shellQuote(helper),
                                            timeout: .seconds(60))
        } catch SavedSSHError.commandUnavailable {
            throw SavedThreadError.pythonUnavailable
        }
    }

    func enrollPhoneKey(_ key: NIOSSHPrivateKey, comment: String = "RUWAC") async throws {
        try host.validate(requireUsername: true)
        guard host.auth == .password, !host.fingerprint.isEmpty else { throw PhoneKeyEnrollmentError.unverifiedHost }
        let url = Bundle.main.url(forResource: "enroll-phone-key", withExtension: "py")
        guard let url else { throw PhoneKeyEnrollmentError.helperUnavailable }
        let source = try String(contentsOf: url, encoding: .utf8)
        let publicKey = String(openSSHPublicKey: key.publicKey)
        guard publicKey.wholeMatch(of: /ssh-ed25519 [A-Za-z0-9+\/]{68}/) != nil,
              PhoneKeyComment.normalized(comment) == comment else {
            throw PhoneKeyEnrollmentError.invalidPublicKey
        }
        let output = try await connection.run(input: Data("\(publicKey) \(comment)\n".utf8),
                                              command: "exec python3 -c " + shellQuote(source), timeout: .seconds(30))
        guard output == Data("added".utf8) || output == Data("present".utf8) else {
            throw PhoneKeyEnrollmentError.unconfirmedInstall
        }
        var enrolledHost = host
        enrolledHost.auth = .phoneKey
        let verification = SavedSSHTransport(host: enrolledHost, credential: .phoneKey(key))
        defer { verification.disconnect() }
        do {
            let proof = try await verification.connection.run(input: Data(), command: "printf 'RUWAC_KEY_VERIFIED\\n'")
            guard proof == Data("RUWAC_KEY_VERIFIED".utf8) else { throw PhoneKeyEnrollmentError.unconfirmedLogin }
        } catch {
            throw PhoneKeyEnrollmentError.unconfirmedLogin
        }
    }

    func reviewableStoppedDaemon(on route: SavedHost) async throws -> SavedHost? {
        struct EngineStatus: Decodable {
            struct Result: Decodable {
                let installed_cli: String
                let socket: String
                let running: Bool
            }
            let version: Int
            let result: Result
        }
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        if route.socket.isEmpty {
            guard HostTabIdentity(route) == HostTabIdentity(host) else { throw ThreadPickerError.unknownRoute }
        } else {
            try validateWindowRoute(route)
        }
        let prefix = route.socket.isEmpty ? "" : " --socket \(shellQuote(route.socket))"
        let bytes = try await connection.run(input: Data(), command: executableCommand(arguments: prefix + " engine status --json"))
        let reply = try JSONDecoder().decode(EngineStatus.self, from: bytes)
        guard reply.version == 0, !reply.result.installed_cli.isEmpty, !reply.result.running,
              reply.result.socket.hasPrefix("/"), reply.result.socket.utf8.count <= 107,
              !reply.result.socket.containsISOControl,
              route.socket.isEmpty || route.socket.utf8.elementsEqual(reply.result.socket.utf8) else { return nil }
        var pinned = route
        pinned.socket = reply.result.socket
        try validateWindowRoute(pinned)
        return pinned
    }

    func startReviewedDaemon(on route: SavedHost) async throws {
        struct StartResult: Decodable {
            struct Result: Decodable { let ready: Bool }
            let version: Int
            let result: Result
        }
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        try validateWindowRoute(route)
        let bytes = try await connection.run(input: Data(), command: requestCommand(socket: route.socket, verb: .start),
                                             timeout: .seconds(30))
        let reply = try JSONDecoder().decode(StartResult.self, from: bytes)
        guard reply.version == 0, reply.result.ready else { throw SavedSSHError.invalidReply }
    }

    func createReviewedFirstSession(on route: SavedHost, operation: UUID) async throws -> String? {
        struct FirstSessionRequest: Encodable {
            let id: String
            let executable: String
            let socket: String
        }
        struct FirstSessionReply: Decodable {
            struct Result: Decodable {
                let session: String?
                let existing: Bool
            }
            let id: String?
            let result: Result?
        }
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        try validateWindowRoute(route)
        guard let helper = Bundle.main.url(forResource: "open-first-session", withExtension: "py") else {
            throw SavedSSHError.commandUnavailable
        }
        let source = try String(contentsOf: helper, encoding: .utf8)
        let request = FirstSessionRequest(id: operation.uuidString, executable: route.executable, socket: route.socket)
        let bytes = try await connection.run(input: JSONEncoder().encode(request),
                                             command: "exec python3 -c " + shellQuote(source), timeout: .seconds(48))
        let receipt = try JSONDecoder().decode(FirstSessionReply.self, from: bytes)
        guard receipt.id == request.id, let result = receipt.result else { throw SavedSSHError.invalidReply }
        if result.existing, result.session == nil { return nil }
        guard !result.existing, let session = result.session,
              session.wholeMatch(of: /session_[0-9a-f]{32}/) != nil else { throw SavedSSHError.invalidReply }
        return session
    }

    func inspectRemotePackages() async throws -> RemotePackageStatus {
        try await exchangePackages(.inspect, timeout: .seconds(45))
    }

    func checkFedoraUpdates() async throws -> FedoraPackageUpdates {
        try await exchangePackages(.inspectFedora, timeout: .seconds(110))
    }

    func inspectPerUserPackages() async throws -> RemotePackageStatus {
        try await exchangePackages(.inspectUser, timeout: .seconds(90))
    }

    func applyReviewedPackages(_ review: PackageReview) async throws -> RemotePackageReceipt {
        guard HostTabIdentity(review.verifiedHost) == HostTabIdentity(host),
              review.operation == .install || review.operation == .maintain else { throw RemotePackageError.unsupportedHost }
        let timeout = review.user?.buildsFromSource == true ? TimeAmount.seconds(2_250) : .seconds(420)
        return try await exchangePackages(review.operation, debian: review.debian, fedora: review.fedora,
                                          user: review.user, timeout: timeout)
    }

    private struct PackageRequest: Encodable {
        let id = UUID().uuidString.lowercased()
        let operation: String
        let debian: DebianPackageRelease?
        let fedora: FedoraPackageReview?
        let user: UserPackageReview?
    }

    private struct PackageResponse<T: Decodable>: Decodable {
        let id: String
        let result: T?
        let issue: String?
    }

    private func exchangePackages<T: Decodable>(_ operation: PackageReviewOperation,
                                               debian: DebianPackageRelease? = nil,
                                               fedora: FedoraPackageReview? = nil,
                                               user: UserPackageReview? = nil, timeout: TimeAmount) async throws -> T {
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty, host.executable == SavedHost.defaultExecutable else {
            throw RemotePackageError.unsupportedHost
        }
        guard let helper = Bundle.main.url(forResource: "remote-ruwac-packages", withExtension: "py") else {
            throw RemotePackageError.helperUnavailable
        }
        let source = try String(contentsOf: helper, encoding: .utf8)
        let request = PackageRequest(operation: operation.rawValue, debian: debian, fedora: fedora, user: user)
        let input = try JSONEncoder().encode(request)
        let data = try await connection.run(input: input, command: "exec python3 -c " + shellQuote(source), timeout: timeout)
        guard data.count <= 16_384, let receipt = try? JSONDecoder().decode(PackageResponse<T>.self, from: data),
              receipt.id == request.id else { throw RemotePackageError.unconfirmed }
        if let result = receipt.result, receipt.issue == nil { return result }
        if receipt.result == nil, let issue = receipt.issue { throw RemotePackageError.remote(issue) }
        throw RemotePackageError.unconfirmed
    }

    func pickerTransport(on route: SavedHost) throws -> PaneChannel {
        try validateWindowRoute(route)
        return PaneChannel(session: self, socket: route.socket, allowsThreadPicker: true)
    }

    func shellWindowTransport(on route: SavedHost) throws -> PaneChannel {
        try validateWindowRoute(route)
        return PaneChannel(session: self, socket: route.socket, allowsShellWindow: true)
    }

    private func validateWindowRoute(_ route: SavedHost) throws {
        var expected = host
        expected.socket = route.socket
        guard HostTabIdentity(expected) == HostTabIdentity(route), !route.socket.isEmpty,
              host.socket.isEmpty || host.socket.utf8.elementsEqual(route.socket.utf8) else {
            throw ThreadPickerError.unknownRoute
        }
    }

    func resolvedPaneHost() async throws -> SavedHost {
        try host.validate(requireUsername: true)
        guard !host.fingerprint.isEmpty else { throw SavedSSHError.hostKeyUnavailable }
        guard host.socket.isEmpty else { return host }
        // The delimiter survives the SSH response handler's newline trimming.
        let command = #"if [ "${RUWAC_SOCKET+x}" = x ]; then printf '%s\000' "$RUWAC_SOCKET"; else "#
            + executableCommand(arguments: " engine status --json") + "; fi"
        let response: Data
        do {
            response = try await connection.run(input: Data(), command: command)
        } catch SavedSSHError.remoteFailure {
            return host
        }
        var pinned = host
        pinned.socket = try Self.paneSocket(from: response)
        return pinned
    }

    static func paneSocket(from response: Data) throws -> String {
        struct Engine: Decodable {
            struct Status: Decodable {
                struct Machine: Decodable {
                    let route_for_new_sessions: String
                }
                let machine: Machine?
            }
            let version: Int
            let result: Status
        }

        let path: String
        if response.last == 0 {
            guard let override = String(data: response.dropLast(), encoding: .utf8) else { throw SavedSSHError.invalidReply }
            path = override
        } else {
            guard let engine = try? JSONDecoder().decode(Engine.self, from: response),
                  engine.version == 0 else { throw SavedSSHError.invalidReply }
            guard let machine = engine.result.machine else { return "" }
            path = machine.route_for_new_sessions
        }
        guard path.hasPrefix("/"), path.utf8.count <= 107, !path.containsISOControl else { throw SavedSSHError.invalidReply }
        return path
    }

    func outputEvents(socket: String? = nil) throws -> OutputSubscription {
        let socket = socket ?? host.socket
        guard !host.fingerprint.isEmpty, socket.hasPrefix("/"), socket.utf8.count <= 107,
              !socket.containsISOControl else { throw SavedSSHError.remoteFailure }
        let id = UUID().uuidString
        let command = "exec python3 -u -c \(shellQuote(OutputEventRelay.script)) \(shellQuote(socket)) \(shellQuote(id))"
        return OutputSubscription { observed in
            _ = try await self.connection.run(input: Data(), command: command,
                                              events: .init(id: id, observed: observed))
        }
    }

    private func shellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func permits(_ request: RuwacRequest, allowsTerminalInput: Bool,
                         allowsThreadPicker: Bool, allowsShellWindow: Bool) -> Bool {
        if request.method == .sendText || request.method == .sendKey {
            return allowsTerminalInput && permitsInput(request)
        }
        if request.method == .openPicker {
            guard let operation = request.operation, UUID(uuidString: operation) != nil,
                  let session = request.params.session, session.wholeMatch(of: /session_[0-9a-fA-F]{32}/) != nil else {
                return false
            }
            if allowsShellWindow, request.params == .init(session: session) { return true }
            guard allowsThreadPicker else { return false }
            return ThreadProvider.allCases.contains { provider in
                request.params == .init(session: session, name: provider.windowTitle, argv: provider.arguments)
            }
        }
        guard request.operation == nil else { return false }
        switch request.method {
        case .sessions, .schema:
            return request.params == .init()
        case .windows, .panes:
            guard let session = request.params.session,
                  session.wholeMatch(of: /session_[0-9a-fA-F]{32}/) != nil else { return false }
            return request.params == .init(session: session)
        case .jobs:
            guard let offset = request.params.offset, (0..<DashboardPage.capacity).contains(offset) else { return false }
            return request.params == .init(offset: offset, limit: DashboardPage.size)
        case .capture:
            guard let pane = request.params.pane, pane.wholeMatch(of: /pane_[0-9a-fA-F]{32}/) != nil else {
                return false
            }
            return request.params == .init(
                pane: pane, lines: RuwacRequest.snapshotLines, buffer: "active", format: request.params.format
            )
        case .job, .probe:
            guard let pane = request.params.pane, pane.wholeMatch(of: /pane_[0-9a-fA-F]{32}/) != nil else {
                return false
            }
            return request.params == .init(pane: pane)
        case .openPicker, .sendText, .sendKey:
            return false
        }
    }

    private func permitsInput(_ request: RuwacRequest) -> Bool {
        guard let pane = request.params.pane,
              pane.wholeMatch(of: /pane_[0-9a-fA-F]{32}/) != nil,
              let operation = request.operation else { return false }
        guard let separator = operation.lastIndex(of: "-"),
              UUID(uuidString: String(operation[..<separator])) != nil else { return false }
        let suffix = operation[separator...]
        if request.method == .sendText {
            guard let text = request.params.text, request.params == .init(pane: pane, text: text) else { return false }
            switch suffix {
            case "-paste": return TerminalInput.isBracketed(text)
            case "-key": return TerminalKey.allCases.contains { $0.escapeSequence == text }
            default: return false
            }
        }
        guard let rawKey = request.params.key, let key = TerminalKey(rawValue: rawKey),
              key.escapeSequence == nil, request.params == .init(pane: pane, key: rawKey) else { return false }
        return suffix == "-key" || (suffix == "-enter" && key == .enter)
    }

    func attachReviewedImage(_ review: PaneImageReview, session: RuwacSession, pane: RuwacPane) async throws -> PaneImageReceipt {
        let socket = review.host.socket
        var route = host
        route.socket = socket
        guard !socket.isEmpty, HostTabIdentity(route) == HostTabIdentity(review.host),
              host.socket.isEmpty || host.socket.utf8.elementsEqual(socket.utf8),
              !host.fingerprint.isEmpty else { throw TerminalInputError.targetChanged }
        let client = RuwacClient(transport: PaneChannel(session: self, socket: socket))
        let fresh = try await client.imageTarget(session: session, pane: pane, reviewedJob: review.agent.process)
        guard fresh == review.agent else { throw TerminalInputError.targetChanged }
        try Task.checkCancellation()
        let path = try await connection.run(input: Data(), command: "umask 077; exec mktemp -d /tmp/ruwac-ios-XXXXXXXXXX")
        guard let directory = String(data: path, encoding: .utf8) else { throw PaneImageError.staging }
        let upload = try PaneImageUpload(review: review, directory: directory)
        let bytes = try upload.framed(with: review.image)
        try Task.checkCancellation()
        do {
            let response = try await connection.run(input: bytes, command: requestCommand(socket: socket, verb: .image),
                                                    timeout: .seconds(90))
            let reply = try JSONDecoder().decode(Reply<PaneImageReceipt>.self, from: response)
            guard reply.version == 0, reply.id == upload.id else { throw WireError.invalidReply }
            let receipt = try reply.outcome.get()
            try receipt.verify(upload: upload, provider: fresh.provider)
            return receipt
        } catch { throw PaneImageError.uncertain }
    }

    private enum Verb: String {
        case request
        case image = "image-receive"
        case start
    }

    var command: String { requestCommand(socket: host.socket) }

    private func requestCommand(socket: String, verb: Verb = .request) -> String {
        let arguments = (socket.isEmpty ? "" : " --socket \(shellQuote(socket))") + " " + verb.rawValue
        return executableCommand(arguments: arguments)
    }

    private func executableCommand(arguments: String) -> String {
        guard host.executable == SavedHost.defaultExecutable else {
            return "exec \(shellQuote(host.executable))" + arguments
        }
        return #"for ruwac_bin in /usr/bin/ruwac /usr/local/bin/ruwac "$HOME/.local/bin/ruwac"; do "#
            + #"if [ -x "$ruwac_bin" ]; then exec "$ruwac_bin""# + arguments + "; fi; done; exec ruwac" + arguments
    }
}

/// One pinned parent channel. Requests and the authentication state share its event loop.
private final class SSHConnection: @unchecked Sendable,
    NIOSSHClientServerAuthenticationDelegate, NIOSSHClientUserAuthenticationDelegate {

    struct EventRequest: Sendable {
        let id: String
        let observed: @Sendable (UInt64) -> Void
    }

    private final class Exchange: @unchecked Sendable {
        let id = UUID()
        let input: Data
        let command: String
        let reply: EventLoopPromise<Data>
        let timeout: TimeAmount
        let events: EventRequest?
        // Only accessed by the owning connection's event loop.
        var child: (any Channel)?
        var timer: Scheduled<Void>?
        var finished = false

        init(input: Data, command: String, timeout: TimeAmount, events: EventRequest?, loop: any EventLoop) {
            self.input = input
            self.command = command
            self.timeout = timeout
            self.events = events
            reply = loop.makePromise()
        }
    }

    private let loop = MultiThreadedEventLoopGroup.singleton.next()
    private let host: SavedHost
    private var credential: SSHCredential?
    private var parent: (any Channel)?
    private var handler: NIOSSHHandler?
    private var pendingOpens = 0
    private var connecting = false
    private var verifiedHostKey = false
    private var reachedSession = false
    private var authenticationFeedback: SSHAuthenticationFeedback?
    private var verificationError: SavedSSHError?
    private var connectionError: SavedSSHError?
    private var exchanges: [UUID: Exchange] = [:]

    init(host: SavedHost, credential: SSHCredential?, authenticationFeedback: SSHAuthenticationFeedback? = nil) {
        self.host = host
        self.credential = credential
        self.authenticationFeedback = authenticationFeedback
    }

    func run(input: Data, command: String, timeout: TimeAmount = .seconds(20),
             events: EventRequest? = nil) async throws -> Data {
        try Task.checkCancellation()
        let exchange = Exchange(input: input, command: command, timeout: timeout, events: events, loop: loop)
        return try await withTaskCancellationHandler {
            loop.execute { self.submit(exchange) }
            let reply = try await exchange.reply.futureResult.get()
            try Task.checkCancellation()
            return reply
        } onCancel: {
            loop.execute { self.cancel(exchange) }
        }
    }

    func disconnect() {
        loop.execute { self.close(.connection) }
    }

    private func submit(_ exchange: Exchange) {
        loop.preconditionInEventLoop()
        guard !exchange.finished else { return }
        if let connectionError {
            finish(exchange, .failure(connectionError))
            return
        }
        guard exchanges.count < 8, pendingOpens < 8 else {
            finish(exchange, .failure(SavedSSHError.busy))
            return
        }
        exchanges[exchange.id] = exchange
        exchange.timer = loop.scheduleTask(in: exchange.timeout) { [weak self, weak exchange] in
            guard let self, let exchange, !exchange.finished else { return }
            if exchange.child?.isActive != true {
                // Bound pending SSH channel-open requests as well as active children.
                self.close(.timeout)
            } else {
                self.finish(exchange, .failure(SavedSSHError.timeout))
            }
        }
        if let handler {
            open(exchange, using: handler)
        } else if !connecting {
            start()
        }
    }

    private func start() {
        connecting = true
        ClientBootstrap(group: loop)
            .connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.autoRead, value: false)
            .connect(host: host.hostname, port: host.port)
            .whenComplete { result in
                switch result {
                case .success(let channel):
                    guard self.connectionError == nil else {
                        channel.close(promise: nil)
                        return
                    }
                    self.setup(channel)
                case .failure:
                    self.close(.connection)
                }
            }
    }

    private func setup(_ channel: any Channel) {
        parent = channel
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            self.close(self.closedParentError)
        }
        let ssh = NIOSSHHandler(
            role: .client(.init(userAuthDelegate: self, serverAuthDelegate: self)),
            allocator: channel.allocator,
            inboundChildChannelInitializer: { child, _ in
                child.eventLoop.makeFailedFuture(SavedSSHError.remoteFailure)
            }
        )
        do {
            let pipeline = channel.pipeline.syncOperations
            try pipeline.addHandler(SSHParentErrors { [weak self] error in self?.close(error) })
            try pipeline.addHandler(ssh, position: .first)
            if !host.fingerprint.isEmpty {
                handler = ssh
                for exchange in Array(exchanges.values) { open(exchange, using: ssh) }
            }
            channel.setOption(ChannelOptions.autoRead, value: true)
                .whenFailure { _ in self.close(.connection) }
        } catch {
            close(.connection)
        }
    }

    private func open(_ exchange: Exchange, using ssh: NIOSSHHandler) {
        guard !exchange.finished else { return }
        let opened = loop.makePromise(of: Channel.self)
        pendingOpens += 1
        let deadline = loop.scheduleTask(in: .seconds(20)) { [weak self] in self?.close(.timeout) }
        opened.futureResult.whenComplete { [weak self] _ in
            deadline.cancel()
            self?.pendingOpens -= 1
        }
        ssh.createChannel(opened) { [weak self, weak exchange] child, type in
            guard let self, let exchange, !exchange.finished, self.connectionError == nil,
                  self.verifiedHostKey, type == .session else {
                return child.eventLoop.makeFailedFuture(SavedSSHError.remoteFailure)
            }
            self.reachedSession = true
            self.finishAuthentication(.success(()))
            exchange.child = child
            return child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMapThrowing {
                guard !exchange.finished else { throw CancellationError() }
                if let events = exchange.events {
                    try child.pipeline.syncOperations.addHandler(SSHOutputEvents(
                        command: exchange.command, requestID: events.id, observed: { [weak exchange] revision in
                            exchange?.timer?.cancel()
                            exchange?.timer = nil
                            events.observed(revision)
                        }, failed: { [weak self, weak exchange] error in
                            guard let self, let exchange else { return }
                            self.finish(exchange, .failure(error))
                        }
                    ))
                    return
                }
                try child.pipeline.syncOperations.addHandler(SSHDiscoveryReply(
                    command: exchange.command, input: exchange.input
                ) { [weak self, weak exchange] outcome in
                    guard let self, let exchange else { return }
                    if case .failure = outcome, self.parent?.isActive == false {
                        self.close(.connection)
                    } else {
                        self.finish(exchange, outcome)
                    }
                })
            }
        }
        opened.futureResult.whenFailure { [weak self, weak exchange] _ in
            guard let self, let exchange else { return }
            let reason = self.connectionError ?? self.verificationError
                ?? (self.reachedSession ? .remoteFailure : self.closedParentError)
            self.finish(exchange, .failure(reason))
        }
    }

    private func cancel(_ exchange: Exchange) {
        guard !exchange.finished else { return }
        let waitingForChild = exchanges[exchange.id] != nil && exchange.child?.isActive != true
        finish(exchange, .failure(CancellationError()))
        if waitingForChild && exchanges.isEmpty && !reachedSession { close(.connection) }
    }

    private var closedParentError: SavedSSHError {
        if reachedSession { return .connection }
        return verifiedHostKey ? .authentication : .hostKeyUnavailable
    }

    private func close(_ error: SavedSSHError) {
        loop.preconditionInEventLoop()
        guard connectionError == nil else { return }
        let reason = verificationError ?? error
        connectionError = reason
        finishAuthentication(.failure(reason))
        credential = nil
        handler = nil
        let channel = parent
        parent = nil
        for exchange in Array(exchanges.values) { finish(exchange, .failure(reason)) }
        channel?.close(promise: nil)
    }

    private func finishAuthentication(_ result: Result<Void, SavedSSHError>) {
        let feedback = authenticationFeedback
        authenticationFeedback = nil
        feedback?(result)
    }

    private func finish(_ exchange: Exchange, _ outcome: Result<Data, any Error>) {
        loop.preconditionInEventLoop()
        guard !exchange.finished else { return }
        exchange.finished = true
        exchanges.removeValue(forKey: exchange.id)
        exchange.timer?.cancel()
        exchange.timer = nil
        let child = exchange.child
        exchange.child = nil
        child?.close(promise: nil)
        exchange.reply.completeWith(outcome)
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        loop.preconditionInEventLoop()
        let encoded = String(openSSHPublicKey: hostKey).split(separator: " ", maxSplits: 1)
        guard encoded.count == 2, let bytes = Data(base64Encoded: String(encoded[1])) else {
            reject(SavedSSHError.hostKeyUnavailable, via: validationCompletePromise)
            return
        }
        let digest = Data(SHA256.hash(data: bytes)).base64EncodedString().dropLast()
        let fingerprint = "SHA256:\(digest)"
        if host.fingerprint.isEmpty {
            reject(SavedSSHError.verifyFingerprint(fingerprint), via: validationCompletePromise)
        } else if !host.acceptsFingerprint(fingerprint) {
            reject(SavedSSHError.changedFingerprint, via: validationCompletePromise)
        } else {
            verifiedHostKey = true
            validationCompletePromise.succeed(())
        }
    }

    private func reject(_ error: SavedSSHError, via promise: EventLoopPromise<Void>) {
        verificationError = error
        loop.execute { self.close(error) }
        promise.fail(error)
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        loop.preconditionInEventLoop()
        let offer: NIOSSHUserAuthenticationOffer.Offer
        switch credential {
        case .password(let password) where verifiedHostKey && connectionError == nil && availableMethods.contains(.password):
            offer = .password(.init(password: password))
        case .phoneKey(let key) where verifiedHostKey && connectionError == nil && availableMethods.contains(.publicKey):
            offer = .privateKey(.init(privateKey: key))
        default:
            nextChallengePromise.fail(SavedSSHError.authentication)
            return
        }
        credential = nil
        nextChallengePromise.succeed(.init(username: host.username, serviceName: "ssh-connection", offer: offer))
    }
}

private final class SSHParentErrors: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let failure: (SavedSSHError) -> Void

    init(failure: @escaping (SavedSSHError) -> Void) { self.failure = failure }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        failure(error as? SavedSSHError ?? .connection)
    }
}

private final class SSHDiscoveryReply: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData
    let command: String
    private var input: Data?
    private let complete: (Result<Data, any Error>) -> Void
    private var output = Data()
    private var receivedBytes = 0
    private var exitStatus: Int?

    init(command: String, input: Data, complete: @escaping (Result<Data, any Error>) -> Void) {
        self.command = command
        self.input = input
        self.complete = complete
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true))
            .whenFailure { [channel] _ in channel.close(promise: nil) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            guard let input else { return }
            self.input = nil
            let channel = context.channel
            guard !input.isEmpty else {
                channel.close(mode: .output, promise: nil)
                return
            }
            let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: input)))
            let written = context.eventLoop.makePromise(of: Void.self)
            context.writeAndFlush(wrapOutboundOut(data), promise: written)
            written.futureResult.whenComplete { [channel] result in
                switch result {
                case .success: channel.close(mode: .output, promise: nil)
                case .failure: channel.close(promise: nil)
                }
            }
        case is ChannelFailureEvent:
            complete(.failure(SavedSSHError.remoteFailure))
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .byteBuffer(let bytes) = data.data else {
            complete(.failure(SavedSSHError.invalidReply))
            return
        }
        receivedBytes += bytes.readableBytes
        guard receivedBytes <= ProtocolFrame.maximumPayload + 2 else {
            complete(.failure(SavedSSHError.invalidReply))
            return
        }
        if data.type == .channel { output.append(contentsOf: bytes.readableBytesView) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        defer { context.fireChannelInactive() }
        if output.last == 10 { output.removeLast() }
        if output.last == 13 { output.removeLast() }
        switch exitStatus {
        case 0 where !output.isEmpty && output.count <= ProtocolFrame.maximumPayload:
            complete(.success(output))
        case 127:
            complete(.failure(SavedSSHError.commandUnavailable))
        case .some where !output.isEmpty && output.count <= ProtocolFrame.maximumPayload:
            // Linux writes correlated RPC errors to stdout before exiting nonzero.
            if let envelope = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
               envelope["error"] is [String: Any], envelope["result"] == nil {
                complete(.success(output))
            } else {
                complete(.failure(SavedSSHError.remoteFailure))
            }
        default:
            complete(.failure(SavedSSHError.remoteFailure))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        complete(.failure(SavedSSHError.remoteFailure))
    }
}

private final class SSHOutputEvents: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let command: String
    private let observed: (UInt64) -> Void
    private let failed: (any Error) -> Void
    private var buffer = ByteBuffer()
    private var decoder: OutputEventDecoder

    init(command: String, requestID: String, observed: @escaping (UInt64) -> Void,
         failed: @escaping (any Error) -> Void) {
        self.command = command
        self.observed = observed
        self.failed = failed
        decoder = OutputEventDecoder(requestID: requestID)
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true))
            .whenFailure { [channel] _ in channel.close(promise: nil) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let incoming = unwrapInboundIn(data)
        guard incoming.type == .channel, case .byteBuffer(var bytes) = incoming.data else { return }
        buffer.writeBuffer(&bytes)
        do {
            while let size = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) {
                guard (1...OutputEventDecoder.maximumPayload).contains(Int(size)) else {
                    throw WireError.invalidFrame
                }
                guard buffer.readableBytes >= 4 + Int(size) else { break }
                buffer.moveReaderIndex(forwardBy: 4)
                guard let payload = buffer.readBytes(length: Int(size)) else { throw WireError.invalidFrame }
                if let revision = try decoder.receive(Data(payload)) { observed(revision) }
            }
            buffer.discardReadBytes()
        } catch {
            failed(error)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelFailureEvent {
            failed(SavedSSHError.remoteFailure)
        } else if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            failed(SavedSSHError.remoteFailure)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        failed(SavedSSHError.remoteFailure)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        failed(error)
    }
}
