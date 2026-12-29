import Foundation
import MailKeeperKit

/// The export settings the app may change. Where documents go, with which token, since which day
/// and whether anything is uploaded at all stays with the deployment.
public struct ExportRules: Codable, Sendable, Equatable {
    public var rule: String?
    public var extensions: [String]
    public var minBytes: Int
    public var minImageBytes: Int?

    enum CodingKeys: String, CodingKey, CaseIterable { case rule, extensions, minBytes, minImageBytes }

    public init(rule: String? = nil, extensions: [String], minBytes: Int, minImageBytes: Int? = nil) {
        self.rule = rule
        self.extensions = extensions
        self.minBytes = minBytes
        self.minImageBytes = minImageBytes
    }

    init(_ export: PaperlessExport) {
        self.init(rule: export.rule, extensions: export.extensions, minBytes: export.minBytes, minImageBytes: export.minImageBytes)
    }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "export")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(rule: try c.decodeIfPresent(String.self, forKey: .rule), extensions: try c.decode([String].self, forKey: .extensions),
                  minBytes: try c.decode(Int.self, forKey: .minBytes), minImageBytes: try c.decodeIfPresent(Int.self, forKey: .minImageBytes))
    }
}

/// What the server itself keeps (`<stateDirectory>/managed.json`): accounts per person and the
/// export rules. Never a password.
struct ManagedConfig: Codable, Sendable, Equatable {
    static let version = 1

    var v = ManagedConfig.version
    var people: [String: [ServerConfig.AccountSpec]] = [:]
    var export: ExportRules?

    enum CodingKeys: String, CodingKey, CaseIterable { case v, people, export }

    init() {}

    init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "managed.json")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        guard v == Self.version else { throw ConfigError("managed.json: version \(v) is not known here") }
        people = try c.decode([String: [ServerConfig.AccountSpec]].self, forKey: .people)
        export = try c.decodeIfPresent(ExportRules.self, forKey: .export)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// A refusal of the admin API: an HTTP status, a stable code, a sentence for people.
public struct AdminError: Error, Equatable {
    public var status: Int
    public var code: String
    public var message: String

    init(_ status: Int, _ code: String, _ message: String) {
        self.status = status
        self.code = code
        self.message = message
    }
}

/// Accounts and export rules, once they are the server's own (ADR-0020). The first start takes
/// them over from the configuration file; from then on that file is not asked again — a state
/// that cannot be read is an error, never a reason to fall back to it.
///
/// Every change names the revision it was made from. A stale one is refused: two apps, or an app
/// that was open for a day, must not write over each other.
public actor AdminState {
    let base: ServerConfig
    let file: URL
    public nonisolated let secrets: ServerSecrets
    private let log: @Sendable (String) -> Void
    private var managed: ManagedConfig
    private(set) var revision: String

    public init(base: ServerConfig, settings: AdminSettings, secrets: ServerSecrets, log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        let directory = URL(fileURLWithPath: settings.stateDirectory)
        let file = directory.appending(path: "managed.json")
        var managed = ManagedConfig(), known = false
        if FileManager.default.fileExists(atPath: file.path) {
            do { managed = try JSONDecoder().decode(ManagedConfig.self, from: Data(contentsOf: file)) } catch let error as ConfigError {
                throw error
            } catch { throw ConfigError("\(file.path) is unreadable — restore it from the backup") }
            known = true
        }
        var next = managed
        for person in base.people {
            if let accounts = managed.people[person.id] {
                if !person.accounts.isEmpty, accounts != person.accounts {
                    log("admin: \(person.id): die Konten der Konfigurationsdatei gelten nicht mehr, verwaltet werden \(accounts.count) Konten im Dienst")
                }
            } else {
                next.people[person.id] = person.accounts
                log("admin: \(person.id): \(person.accounts.count) Konten aus der Konfigurationsdatei übernommen")
            }
        }
        if let export = base.paperless.map(ExportRules.init) {
            if let own = managed.export {
                if own != export { log("admin: die Export-Regeln der Konfigurationsdatei gelten nicht mehr, verwaltet werden sie im Dienst") }
            } else {
                next.export = export
                log("admin: Export-Regeln aus der Konfigurationsdatei übernommen")
            }
        }
        let effective = try Self.effective(base, next)
        if !known || next != managed {
            try createPrivateDirectory(directory)
            try replaceDurably(try next.encoded(), at: file)
        }
        // Only beside a state that was there: without it nobody knows which passwords belong.
        if known {
            let keys = try next.people.values.joined().map { CredentialStore.key(for: try $0.accountConfig()) }
            secrets.sealed?.sweep(keeping: Set(keys))
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".part") {
                unlink(directory.appending(path: name).path)
            }
        }
        // Said at the start, not fatal: setting the password again is the way out, and needs the API.
        for person in effective.people {
            for spec in person.accounts where try secrets.source(key: CredentialStore.key(for: spec.accountConfig())) == .unreadable {
                log("admin: Achtung: [\(person.id)/\(spec.id)] das gespeicherte Passwort lässt sich nicht öffnen — beschädigt oder falsche admin.keyFile")
            }
        }
        self.log = log
        self.base = base
        self.file = file
        self.secrets = secrets
        self.managed = next
        revision = try Self.revision(of: next)
    }

    /// The configuration a run works with: the deployment's, with what is managed here.
    public func effective() throws -> ServerConfig { try Self.effective(base, managed) }

    static func effective(_ base: ServerConfig, _ managed: ManagedConfig) throws -> ServerConfig {
        var config = base
        for i in config.people.indices { config.people[i].accounts = managed.people[config.people[i].id] ?? [] }
        if let rules = managed.export {
            config.paperless?.rule = rules.rule
            config.paperless?.extensions = rules.extensions
            config.paperless?.minBytes = rules.minBytes
            config.paperless?.minImageBytes = rules.minImageBytes
        }
        try config.validate()
        return config
    }

    /// Of the content, not a counter: a restored state cannot carry a number already seen.
    static func revision(of managed: ManagedConfig) throws -> String { String(sha256Hex(try managed.encoded()).prefix(16)) }

    // MARK: Changes

    /// Adds an account or changes it. Returns whether it is new.
    @discardableResult
    func putAccount(_ spec: ServerConfig.AccountSpec, person: String, revision: String?) throws -> Bool {
        try requireRevision(revision)
        let old = try accounts(of: person).first { $0.id == spec.id }
        try commit(try proposal(spec, person: person))
        if let old { try forgetPassword(of: old, now: spec) }
        return old == nil
    }

    /// The state with this account in it — every check but the last one, `validated`.
    private func proposal(_ spec: ServerConfig.AccountSpec, person: String) throws -> ManagedConfig {
        try Self.check(spec)
        var accounts = try accounts(of: person)
        try refuseOtherMailbox(spec, person: person)
        if let i = accounts.firstIndex(where: { $0.id == spec.id }) { accounts[i] = spec } else { accounts.append(spec) }
        var next = managed
        next.people[person] = accounts
        return next
    }

    /// An account as the app would save it, checked the same way and not saved: folders are
    /// chosen before the first run fetches them all.
    func draft(_ spec: ServerConfig.AccountSpec, person: String) throws -> AccountConfig {
        try validated(try proposal(spec, person: person))
        return try spec.accountConfig()
    }

    /// Whether the password in use may go to `draft`: only to the server it was set for, proving
    /// itself the same way. Otherwise a draft would be a way to have it sent elsewhere.
    func passwordFits(_ draft: AccountConfig, person: String) throws -> Bool {
        guard let spec = try accounts(of: person).first(where: { $0.id == draft.id }) else { return false }
        let saved = try spec.accountConfig()
        return CredentialStore.key(for: saved) == CredentialStore.key(for: draft) && !Self.otherProof(saved, draft)
    }

    /// No longer fetched, and its stored password goes. What was archived stays (ADR-0015).
    func removeAccount(_ id: String, person: String, revision: String?) throws {
        try requireRevision(revision)
        var accounts = try accounts(of: person)
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { throw Self.unknownAccount }
        let old = accounts.remove(at: i)
        var next = managed
        next.people[person] = accounts
        try commit(next)
        try forgetPassword(of: old)
    }

    /// The revision matters here too: it proves the caller saw which server the password goes to.
    func setPassword(_ password: String, account id: String, person: String, revision: String?) throws {
        try requireRevision(revision)
        let account = try account(id, person: person)
        try CredentialStore(backend: secrets).save(try Self.usable(password, for: account), for: account)
    }

    static func usable(_ password: String, for account: AccountConfig) throws -> String {
        let clean = account.normalizedPassword(password)
        guard (1...1_024).contains(clean.utf8.count), !clean.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw AdminError(422, "invalid", "a password is one line of 1 to 1024 bytes")
        }
        return clean
    }

    func putExport(_ rules: ExportRules, revision: String?) throws {
        try requireRevision(revision)
        try commit(try proposal(rules))
    }

    private func proposal(_ rules: ExportRules) throws -> ManagedConfig {
        guard base.paperless != nil else { throw AdminError(404, "not_found", "this server exports nothing (no paperless section)") }
        var next = managed
        next.export = rules
        return next
    }

    /// The configuration now and with these rules, for `ExportPreview`.
    func draft(_ rules: ExportRules) throws -> (now: ServerConfig, then: ServerConfig) {
        (try effective(), try validated(try proposal(rules)))
    }

    // MARK: Reading

    func accounts(of person: String) throws -> [ServerConfig.AccountSpec] {
        guard base.people.contains(where: { $0.id == person }) else { throw AdminError(404, "not_found", "no such person") }
        return managed.people[person] ?? []
    }

    func account(_ id: String, person: String) throws -> AccountConfig {
        guard let spec = try accounts(of: person).first(where: { $0.id == id }) else { throw Self.unknownAccount }
        return try spec.accountConfig()
    }

    /// Everything the app shows, from one moment. No password, no mail content.
    func snapshot(status: ServerStatus?) throws -> AdminSnapshot {
        AdminSnapshot(revision: revision, statusUpdated: status?.updated, people: try base.people.map { person in
            AdminSnapshot.Person(id: person.id, accounts: try (managed.people[person.id] ?? []).map { spec in
                let key = CredentialStore.key(for: try spec.accountConfig())
                return AdminSnapshot.Account(settings: spec, password: try secrets.source(key: key),
                                             status: status?.accounts["\(person.id)/\(spec.id)"])
            }, export: status?.exports?[person.id])
        }, export: base.paperless.flatMap { paperless in
            managed.export.map { AdminSnapshot.Export(rules: $0, mode: paperless.mode.rawValue, since: paperless.since) }
        })
    }

    // MARK: Helpers

    private static let unknownAccount = AdminError(404, "not_found", "no such account")

    private func requireRevision(_ given: String?) throws {
        guard let given else { throw AdminError(428, "revision_required", "If-Match must name the revision the change was made from") }
        guard given == revision else { throw AdminError(409, "stale", "the settings changed in the meantime — load them again") }
    }

    /// Checked as a whole before anything is written: a state on disk always starts.
    private func commit(_ next: ManagedConfig) throws {
        try validated(next)
        guard next != managed else { return }
        try replaceDurably(try next.encoded(), at: file)
        managed = next
        revision = try Self.revision(of: next)
    }

    @discardableResult
    private func validated(_ next: ManagedConfig) throws -> ServerConfig {
        do { return try Self.effective(base, next) } catch let error as ConfigError { throw AdminError(422, "invalid", error.description) }
    }

    /// The server proves itself differently than before: another pin, another kind of TLS.
    /// Confirming a certificate for the first time is no such change.
    private static func otherProof(_ before: AccountConfig, _ now: AccountConfig) -> Bool {
        before.security != .startTLSPinned(fingerprint: nil) && now.security != before.security
    }

    /// A password whose mailbox no account names any more has no reason to stay.
    /// Nor does it go to a server that proves itself differently than when it was set.
    /// The change itself already holds, so a file that cannot be removed is logged, not an error.
    private func forgetPassword(of old: ServerConfig.AccountSpec, now: ServerConfig.AccountSpec? = nil) throws {
        let before = try old.accountConfig(), key = CredentialStore.key(for: before)
        let used = try managed.people.values.joined().contains { CredentialStore.key(for: try $0.accountConfig()) == key }
        let changed = try now.map { Self.otherProof(before, try $0.accountConfig()) } ?? false
        guard !used || changed else { return }
        do { try secrets.delete(key: key) } catch { log("admin: Achtung: ein nicht mehr gebrauchtes Passwort ließ sich nicht löschen: \(type(of: error))") }
    }

    /// An account id is a folder in the archive's journal. Another person's address under an id
    /// with history would mix two mailboxes in it for good; a moved server (host, port) is the
    /// same mailbox.
    private func refuseOtherMailbox(_ spec: ServerConfig.AccountSpec, person: String) throws {
        guard let archive = base.people.first(where: { $0.id == person })?.archive else { return }
        let root = URL(fileURLWithPath: archive)
        guard FileManager.default.fileExists(atPath: root.appending(path: "journal/\(spec.id)").path) else { return }
        let stored = try AccountStore(layout: ArchiveLayout.openExisting(at: root)).load().first { $0.id == spec.id }
        guard let stored, stored.username == spec.username, stored.kind == spec.kind else {
            throw AdminError(422, "other_mailbox", "the archive already holds mail of another mailbox under the id \"\(spec.id)\" — choose a new id")
        }
    }

    /// What `validate()` does not look at, because a deployment's file is written with care.
    private static func check(_ spec: ServerConfig.AccountSpec) throws {
        func bad(_ text: String) -> AdminError { AdminError(422, "invalid", "\(spec.id): \(text)") }
        func plain(_ s: String, max: Int) -> Bool {
            (1...max).contains(s.utf8.count) && !s.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }
        guard AccountConfig.isValidID(spec.id) else { throw AdminError(422, "invalid", "an account id has a–z, 0–9, - and _, at most 40") }
        guard plain(spec.username, max: 320), !spec.username.contains(where: \.isWhitespace) else { throw bad("username is not usable") }
        if let host = spec.host {
            guard host.range(of: #"^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$"#, options: .regularExpression) != nil else {
                throw bad("host must be a DNS name or an IPv4 address")
            }
            // Not a door to the pod's own listeners or a cloud's metadata; a bridge has its own
            // kind. inet_aton, because "127.1" and "2130706433" are loopback as well. A DNS name
            // that points there is not caught (ADR-0020).
            var address = in_addr()
            let numeric = inet_aton(host, &address) != 0, value = UInt32(bigEndian: address.s_addr)
            if host.lowercased() == "localhost" || host.lowercased().hasSuffix(".localhost")
                || (numeric && [0, 127].contains(value >> 24)) || (numeric && value >> 16 == 0xA9FE) {
                throw bad("host must not be this machine or a link-local address")
            }
        }
        for (what, list) in [("include", spec.include), ("exclude", spec.exclude)] {
            guard let list else { continue }
            guard list.count <= 1_000, list.allSatisfy({ plain($0, max: 1_000) }) else { throw bad("\(what) must list folder names") }
        }
        // An empty list would select no folder: the account would look healthy and archive nothing.
        if spec.include?.isEmpty == true { throw bad("include is empty — leave it out to take every folder") }
    }
}

/// `GET /v1/state` — also what the app decodes.
public struct AdminSnapshot: Codable, Sendable, Equatable {
    public struct Account: Codable, Sendable, Equatable {
        public var settings: ServerConfig.AccountSpec
        /// Whether there is one and where it comes from — never the password.
        public var password: ServerSecrets.Source
        public var status: ServerStatus.AccountStatus?
    }

    public struct Person: Codable, Sendable, Equatable {
        public var id: String
        public var accounts: [Account]
        public var export: ServerStatus.ExportStatus?
    }

    public struct Export: Codable, Sendable, Equatable {
        public var rules: ExportRules
        public var mode: String
        public var since: String?
    }

    public var revision: String
    /// Nil before the first run.
    public var statusUpdated: Date?
    public var people: [Person]
    public var export: Export?
}

/// Which run is due: everyone's in its interval, or before that the one a person asked for. A
/// person who keeps asking does not move the full run, so the others are fetched as ever.
public struct RunSchedule: Sendable {
    public enum Run: Sendable, Equatable { case all, only(Set<String>), wait(Duration) }

    let interval: Duration
    private var started = false
    /// Nil while a full run is on its way: the interval counts from its end.
    private var due: ContinuousClock.Instant?

    public init(interval: Duration) { self.interval = interval }

    /// Asked again after every run and every pause. `requested`: as `RunTrigger.takeRequest` gives it.
    public mutating func next(now: ContinuousClock.Instant, requested: Set<String>?) -> Run {
        if started, due == nil { due = now + interval }
        guard let due, let requested, now < due else {
            started = true
            self.due = nil
            return .all
        }
        return requested.isEmpty ? .wait(due - now) : .only(requested)
    }
}

/// The pause between two runs, which "fetch now" ends early. A request during a run counts for
/// the pause after it: the run under way may already be past the account that was changed.
public actor RunTrigger {
    private var requested = false
    /// Whose accounts were asked for since `takeRequest`; nil: everyone's.
    private var people: Set<String>? = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var round = 0

    /// Between the end of a run and the next one at least this: a button pressed again and again
    /// must not sign in at every mail server without a break. (Less only if the pause itself is
    /// shorter: a full run that is due does not wait for a person's.)
    let minimum: Duration

    public init(minimum: Duration = .seconds(60)) { self.minimum = minimum }

    /// `person` nil: everyone.
    public func request(person: String? = nil) {
        if let person { people?.insert(person) } else { people = nil }
        if let waiter {
            self.waiter = nil
            waiter.resume()
        } else {
            requested = true
        }
    }

    /// Who was asked for since the last call; nil: everyone, empty: nobody.
    public func takeRequest() -> Set<String>? {
        defer {
            people = []
            requested = false
        }
        return people
    }

    /// One caller only: the loop.
    public func pause(_ duration: Duration) async {
        precondition(waiter == nil)
        try? await Task.sleep(for: min(minimum, duration))
        if requested {
            requested = false
            return
        }
        round += 1
        let this = round
        let timer = Task {
            try? await Task.sleep(for: max(.zero, duration - min(minimum, duration)))
            if !Task.isCancelled { self.expire(this) }
        }
        await withCheckedContinuation { waiter = $0 }
        timer.cancel()
    }

    private func expire(_ which: Int) {
        guard which == round, let waiter else { return }
        self.waiter = nil
        waiter.resume()
    }
}
