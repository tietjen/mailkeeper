import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MailKeeperHTTP
import MailKeeperIMAP
import MailKeeperKit

/// The admin API over HTTP (ADR-0020): JSON in and out, on loopback behind the Ziti sidecar.
///
///     GET    /v1/state                                     settings, status, revision
///     PUT    /v1/people/{person}/accounts/{id}             add or change an account
///     DELETE /v1/people/{person}/accounts/{id}             stop fetching it (the archive stays)
///     PUT    /v1/people/{person}/accounts/{id}/password    set it; nothing reads it back
///     POST   /v1/people/{person}/accounts/{id}/certificate the server's fingerprint, no login
///     POST   /v1/people/{person}/accounts/{id}/folders     sign in and list the folders
///            both also with {"settings": …, "password": …}: an account not saved yet
///     PUT    /v1/export                                    the export rules
///     POST   /v1/export/preview                            what these rules would change, in numbers
///     POST   /v1/run                                       fetch now
///     GET    /v1/devices                                   who may read: approved devices
///     DELETE /v1/devices/{id}                              revoke one
///
/// PUT and DELETE of settings need `If-Match: <revision>`. Setting up is not reading: there is no
/// call that returns a mail, a subject or a password — folder names are the most it tells — and
/// none that approves a device.
public struct AdminAPI: Sendable {
    public struct Folder: Codable, Sendable, Equatable {
        public var name: String
        /// The account's settings would fetch it.
        public var selected: Bool
        /// It can be fetched at all: not the spam folder, the trash or a view of everything.
        public var available: Bool
    }

    public static let minimumTokenLength = 32
    static let maxBody = 256 << 10

    let state: AdminState
    let trigger: RunTrigger
    let statusURL: URL
    let allowedHosts: Set<String>
    let tokenDigest: [UInt8]
    let probes: ProbeGate
    /// Nil without the `access` section.
    let devices: DeviceStore?
    let log: @Sendable (String) -> Void
    var certificate: @Sendable (AccountConfig) async throws -> String = { try await SyncCoordinator.certificateFingerprint(for: $0) }
    var folders: @Sendable (AccountConfig, CredentialStore) async throws -> [Folder] = { account, credentials in
        let check = try await SyncCoordinator.check(account, credentials: credentials)
        var open = account.policy
        open.include = nil
        open.exclude = []
        let selected = Set(check.selected.map(\.name)), available = Set(open.select(check.mailboxes).map(\.name))
        return check.mailboxes.map { Folder(name: $0.name, selected: selected.contains($0.name), available: available.contains($0.name)) }
    }

    public init(state: AdminState, trigger: RunTrigger, settings: AdminSettings, token: String, statusFile: String,
                devices: DeviceStore? = nil, log: @escaping @Sendable (String) -> Void) throws {
        // an empty secret is a master key: compare("", "") is true (klartext lesson)
        guard token.count >= Self.minimumTokenLength, !token.contains(where: \.isWhitespace) else {
            throw ConfigError("admin: the token must have at least \(Self.minimumTokenLength) characters and no whitespace")
        }
        self.state = state
        self.trigger = trigger
        statusURL = URL(fileURLWithPath: statusFile)
        allowedHosts = Set(settings.allowedHosts.map { $0.lowercased() })
        tokenDigest = Self.digest(token)
        probes = ProbeGate()
        self.devices = devices
        self.log = log
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        var response: HTTPResponse
        do {
            try authorize(request)
            response = try await route(request)
        } catch let error as AdminError {
            response = Self.refusal(error)
        } catch {
            // The cause goes to the log, by type only: a message could quote a path or a server.
            let known = error is ConfigError || error is AccountError
            log("admin: interner Fehler: \(known ? Daemon.clean(error) : "\(type(of: error))")")
            response = Self.refusal(AdminError(500, "internal", "the server could not do that — see its log"))
        }
        response.headers.append(("X-Content-Type-Options", "nosniff"))
        // Whoever has no token must not fill the log either.
        let stranger = [401, 403, 421].contains(response.status)
        if stranger ? await probes.mayLogStranger() : (request.method != "GET" || response.status >= 400) {
            log("admin: \(Self.logged(request.method)) \(Self.logged(request.path)) → \(response.status)")
        }
        return response
    }

    private func authorize(_ request: HTTPRequest) throws {
        guard let host = request.header("host")?.lowercased(), allowedHosts.contains(host) else {
            throw AdminError(421, "wrong_host", "Host is not one of this API's names")
        }
        guard request.header("origin") == nil else { throw AdminError(403, "forbidden", "not for web pages") }
        let parts = (request.header("authorization") ?? "").split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { throw AdminError(401, "unauthorized", "a bearer token is required") }
        var difference: UInt8 = 0
        for (a, b) in zip(Self.digest(String(parts[1])), tokenDigest) { difference |= a ^ b }
        guard difference == 0 else { throw AdminError(401, "unauthorized", "bearer token not accepted") }
    }

    private func route(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.body.count <= Self.maxBody else { throw AdminError(413, "too_large", "body too large") }
        let path = request.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        let revision = request.header("if-match")
        switch (request.method, path.count, path.first) {
        case ("GET", 2, "v1") where path[1] == "state":
            return try await currentState()
        case ("PUT", 2, "v1") where path[1] == "export":
            try await state.putExport(try Self.decode(ExportRules.self, request.body), revision: revision)
            return try await currentState()
        case ("POST", 3, "v1") where path[1] == "export" && path[2] == "preview":
            return try Self.json(200, try await preview(try Self.decode(ExportRules.self, request.body)))
        case ("POST", 2, "v1") where path[1] == "run":
            await trigger.request()
            return try Self.json(202, ["requested": true])
        case ("GET", 2, "v1") where path[1] == "devices":
            return try await deviceList(try deviceStore())
        case ("DELETE", 3, "v1") where path[1] == "devices":
            let store = try deviceStore()
            guard try await store.revoke(id: path[2], person: nil) else { throw AdminError(404, "not_found", "no such device") }
            return try await deviceList(store)
        case (let method, 5...6, "v1") where path[1] == "people" && path[3] == "accounts":
            return try await account(method, person: path[2], id: path[4], action: path.count == 6 ? path[5] : nil,
                                     body: request.body, revision: revision)
        default:
            throw AdminError(404, "not_found", "no such call")
        }
    }

    private func deviceStore() throws -> DeviceStore {
        guard let devices else { throw AdminError(404, "not_found", "this server hands no mail to devices (no access section)") }
        return devices
    }

    private func deviceList(_ store: DeviceStore) async throws -> HTTPResponse {
        try Self.json(200, ["devices": await store.devices(person: nil).map(\.info)])
    }

    private func account(_ method: String, person: String, id: String, action: String?, body: Data, revision: String?) async throws -> HTTPResponse {
        switch (method, action) {
        case ("PUT", nil):
            let spec = try Self.decode(ServerConfig.AccountSpec.self, body)
            guard spec.id == id else { throw AdminError(422, "invalid", "the account's id must be the one in the path") }
            let new = try await state.putAccount(spec, person: person, revision: revision)
            return try await currentState(status: new ? 201 : 200)
        case ("DELETE", nil):
            try await state.removeAccount(id, person: person, revision: revision)
            return try await currentState()
        case ("PUT", "password"):
            // no decoding error text: it could quote what was sent
            guard let password = try? JSONDecoder().decode(PasswordBody.self, from: body).password else {
                throw AdminError(422, "invalid", "expected {\"password\": \"…\"}")
            }
            try await state.setPassword(password, account: id, person: person, revision: revision)
            return try await currentState()
        case ("POST", "certificate"):
            let account = try await target(id, person: person, body: body).account
            guard account.security != .tls else {
                throw AdminError(422, "invalid", "with tls the certificate is checked against the system's authorities, there is nothing to confirm")
            }
            let fingerprint = try await probe("\(person)/\(id)") { try await certificate(account) }
            return try Self.json(200, ["fingerprint": fingerprint])
        case ("POST", "folders"):
            return try Self.json(200, ["folders": try await listFolders(id, person: person, body: body)])
        default:
            throw AdminError(404, "not_found", "no such call")
        }
    }

    /// The saved account, or — with a body — one the app is still setting up, and the password
    /// typed for it.
    private func target(_ id: String, person: String, body: Data) async throws -> (account: AccountConfig, draft: Bool, password: String?) {
        guard !body.isEmpty else { return (try await state.account(id, person: person), false, nil) }
        let draft = try Self.decode(DraftBody.self, body)
        guard draft.settings.id == id else { throw AdminError(422, "invalid", "the account's id must be the one in the path") }
        let account = try await state.draft(draft.settings, person: person)
        return (account, true, try draft.password.map { try AdminState.usable($0, for: account) })
    }

    /// A sign-in with the stored password, or one typed for a draft. It keeps out while the server waits after a refused
    /// login, and after one refused here until the password changes or five minutes pass: a
    /// button pressed in anger must not get the address banned.
    private func listFolders(_ id: String, person: String, body: Data) async throws -> [Folder] {
        let key = "\(person)/\(id)"
        let (account, draft, typed) = try await target(id, person: person, body: body)
        let secretKey = CredentialStore.key(for: account)
        if case .startTLSPinned(nil) = account.security {
            throw AdminError(409, "certificate_unconfirmed", "confirm the server's certificate first (fingerprint)")
        }
        if let typed {
            return try await probe(key, secret: sha256Hex(Data("\(secretKey)|\(typed)".utf8))) {
                try await folders(account, CredentialStore(backend: TypedSecret(value: Data(typed.utf8))))
            }
        }
        if draft, try await !state.passwordFits(account, person: person) {
            throw AdminError(409, "no_password", "the stored password belongs to other settings — type it again")
        }
        switch try state.secrets.source(key: secretKey) {
        case .none: throw AdminError(409, "no_password", "no password is set")
        case .unreadable: throw AdminError(409, "password_unreadable", "the stored password does not open — set it again")
        case .mounted, .stored: break
        }
        let changed = state.secrets.modified(key: secretKey)
        if ServerStatus.load(from: statusURL).waiting(key, now: Date(), secretModified: changed) != nil {
            throw AdminError(429, "login_refused", "the mail server refused this password — set a new one or wait")
        }
        let credentials = CredentialStore(backend: state.secrets)
        return try await probe(key, secret: secretKey + "|" + (changed.map { "\($0.timeIntervalSince1970)" } ?? "")) {
            try await folders(account, credentials)
        }
    }

    private func probe<T: Sendable>(_ key: String, secret: String? = nil, _ work: @Sendable () async throws -> T) async throws -> T {
        try await probes.enter(key, secret: secret)
        do {
            let result = try await work()
            await probes.leave(key, refused: nil)
            return result
        } catch {
            var refused = false
            if case IMAPError.authentication = error { refused = true }
            await probes.leave(key, refused: refused ? secret : nil)
            if refused { throw AdminError(422, "login_refused", "the mail server refused the sign-in") }
            // What the other side said stays in the log: this is no tool for looking at ports.
            log("admin: [\(key)] Verbindungstest: \(Daemon.clean(error))")
            throw AdminError(502, "mail_server", "no usable connection to the mail server — the server's log says why")
        }
    }

    /// One at a time, on a thread of its own: it reads mail for up to `ExportPreview.budget`.
    private func preview(_ rules: ExportRules) async throws -> ExportPreview {
        let (now, then) = try await state.draft(rules)
        try await probes.enter("preview", secret: nil)
        let result = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { [log] in done.resume(returning: ExportPreview(now: now, then: then, log: log)) }
        }
        await probes.leave("preview", refused: nil)
        return result
    }

    private func currentState(status code: Int = 200) async throws -> HTTPResponse {
        let status = FileManager.default.fileExists(atPath: statusURL.path) ? ServerStatus.load(from: statusURL) : nil
        return try Self.json(code, try await state.snapshot(status: status))
    }

    // MARK: Helpers

    static func digest(_ text: String) -> [UInt8] { Array(SHA256.hash(data: Data(text.utf8))) }

    static func json(_ status: Int, _ value: some Encodable) throws -> HTTPResponse { .json(status, try ServerStatus.encoder.encode(value)) }

    static func refusal(_ error: AdminError) -> HTTPResponse {
        (try? json(error.status, ["error": ["code": error.code, "message": error.message]])) ?? .empty(error.status)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ body: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: body) } catch let error as ConfigError {
            throw AdminError(422, "invalid", error.description)
        } catch DecodingError.keyNotFound(let key, _) {
            throw AdminError(422, "invalid", "missing field \(key.stringValue)")
        } catch DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context) {
            throw AdminError(422, "invalid", "wrong type: \(context.codingPath.map(\.stringValue).joined(separator: "."))")
        } catch { throw AdminError(422, "invalid", "the body is not the JSON expected here") }
    }

    /// Method and path come from outside: no forged log lines.
    static func logged(_ text: String) -> String {
        String(text.prefix(120).map { $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.".contains($0)) ? $0 : "?" })
    }
}

private struct PasswordBody: Decodable {
    var password: String

    enum CodingKeys: String, CodingKey, CaseIterable { case password }

    init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "password")
        password = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .password)
    }
}

/// An account not saved yet, for the connection test.
struct DraftBody: Codable {
    var settings: ServerConfig.AccountSpec
    var password: String?

    enum CodingKeys: String, CodingKey, CaseIterable { case settings, password }

    init(settings: ServerConfig.AccountSpec, password: String?) {
        self.settings = settings
        self.password = password
    }

    init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "draft")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(settings: try c.decode(ServerConfig.AccountSpec.self, forKey: .settings), password: try c.decodeIfPresent(String.self, forKey: .password))
    }
}

/// The one password typed for a connection test; it is never stored.
private struct TypedSecret: SecretBackend {
    let value: Data
    func write(_: Data, key _: String, label _: String, description _: String) throws { throw AccountError.readOnlySecretStore }
    func read(key _: String) throws -> Data? { value }
    func exists(key _: String) throws -> Bool { true }
    func delete(key _: String) throws { throw AccountError.readOnlySecretStore }
}

/// One connection per account at a time, four in all, and none with a password just refused.
actor ProbeGate {
    static let pause: TimeInterval = 300
    private var busy = Set<String>()
    private var refused: [String: (secret: String, until: Date)] = [:]

    func enter(_ key: String, secret: String?, now: Date = Date()) throws {
        if let secret, let entry = refused[key], entry.secret == secret, entry.until > now {
            throw AdminError(429, "login_refused", "the mail server refused this password — set a new one or wait")
        }
        guard busy.count < 4, busy.insert(key).inserted else { throw AdminError(429, "busy", "a connection test is already running") }
    }

    private var strangers = (since: Date.distantPast, count: 0)

    /// Ten refused callers a minute are written down.
    func mayLogStranger(now: Date = Date()) -> Bool {
        if now.timeIntervalSince(strangers.since) >= 60 { strangers = (now, 0) }
        strangers.count += 1
        return strangers.count <= 10
    }

    func leave(_ key: String, refused secret: String?, now: Date = Date()) {
        busy.remove(key)
        if let secret { refused[key] = (secret, now.addingTimeInterval(Self.pause)) }
    }
}
