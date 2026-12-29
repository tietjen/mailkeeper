import Foundation
import MailKeeperKit
import MailKeeperServer
import Observation

/// The connection to a MailKeeper server (ADR-0020). It belongs to this Mac, not to an archive:
/// the address is a preference, the token lives in the keychain under that address.
@MainActor @Observable
final class ServerModel {
    /// What to say to the user; the texts are complete sentences.
    struct Problem: Error, CustomStringConvertible, Equatable {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static let addressKey = "serverAddress"

    private(set) var address: URL?
    private(set) var snapshot: AdminSnapshot?
    /// Why the last look at the server failed; the snapshot is then the one before.
    private(set) var problem: String?

    private let credentials: CredentialStore
    private let defaults: UserDefaults
    private var client: AdminClient?
    /// Goes up with every connection and change: an answer asked for before that is out of date.
    private var version = 0

    init(credentials: CredentialStore = CredentialStore(), defaults: UserDefaults = .standard) {
        self.credentials = credentials
        self.defaults = defaults
        address = defaults.string(forKey: Self.addressKey).flatMap(URL.init(string:))
    }

    static func secretKey(_ address: URL) -> String {
        "admin:\(address.host() ?? ""):\(address.port ?? (address.scheme == "https" ? 443 : 80))"
    }

    // MARK: Connection

    /// Tries the server first; address and token are kept only when it answers.
    func connect(_ text: String, token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = try Self.address(text, example: "http://server.example.ziti:8728")
        guard let client = AdminClient(address: base, token: token) else {
            throw Problem(String(localized: "Das Token ist leer oder enthält unerlaubte Zeichen."))
        }
        do {
            let first = try await client.state()
            try credentials.saveSecret(token, key: Self.secretKey(base), label: "MailKeeper – Server \(base.host() ?? "")", description: "MailKeeper")
            snapshot = first
        } catch {
            client.close()
            throw Self.explain(error)
        }
        self.client?.close()
        self.client = client
        version += 1
        address = base
        problem = nil
        defaults.set(base.absoluteString, forKey: Self.addressKey)
    }

    /// Host and port as typed, if a token may go there.
    static func address(_ text: String, example: String) throws -> URL {
        guard let typed = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), let base = AdminClient.base(typed) else {
            throw Problem(String(localized: "Die Adresse muss so aussehen: \(example)"))
        }
        if let problem = AIConfig.transportProblem(base) { throw Problem(problem) }
        return base
    }

    /// Forgets address and token on this Mac. The server goes on as it is.
    func disconnect() throws {
        if let address { try credentials.deleteSecret(key: Self.secretKey(address)) }
        client?.close()
        client = nil
        version += 1
        address = nil
        snapshot = nil
        problem = nil
        defaults.removeObject(forKey: Self.addressKey)
    }

    private func connected() throws -> AdminClient {
        if let client { return client }
        guard let address else { throw Problem(String(localized: "Noch mit keinem Server verbunden.")) }
        guard let token = try credentials.secret(key: Self.secretKey(address)), let new = AdminClient(address: address, token: token) else {
            throw Problem(String(localized: "Das Token für diesen Server fehlt im Schlüsselbund – bitte trennen und neu verbinden."))
        }
        client = new
        return new
    }

    func refresh() async {
        guard address != nil else { return }
        let asked = version
        do {
            let new = try await connected().state()
            guard version == asked else { return }
            snapshot = new
            problem = nil
        } catch is CancellationError {
        } catch {
            guard version == asked else { return }
            problem = Self.explain(error).description
        }
    }

    func fetchNow() async throws { try await asking { try await $0.fetchNow() } }

    // MARK: Accounts

    func certificate(for draft: ServerConfig.AccountSpec, person: String) async throws -> String {
        try await asking { try await $0.certificate(for: draft, person: person) }
    }

    func folders(for draft: ServerConfig.AccountSpec, password: String?, person: String) async throws -> [AdminAPI.Folder] {
        try await asking { try await $0.folders(for: draft, password: password, person: person) }
    }

    /// Saves the account, then its password if one was typed. `base`: the settings the change was
    /// made from, nil for a new account — someone else's change in between is not written over.
    func save(_ spec: ServerConfig.AccountSpec, password: String?, person: String, base: ServerConfig.AccountSpec?) async throws {
        try await changing { client, now in
            let current = now.settings(spec.id, person: person)
            if base == nil, current != nil { throw Problem(String(localized: "Dieses Kürzel ist schon vergeben.")) }
            guard current == base else { throw Self.changedElsewhere }
            return try await client.put(spec, person: person, revision: now.revision)
        }
        guard let password else { return }
        do {
            try await changing { client, now in
                guard now.settings(spec.id, person: person) == spec else { throw Self.changedElsewhere }
                return try await client.setPassword(password, account: spec.id, person: person, revision: now.revision)
            }
        } catch let error as Problem {
            throw Problem(String(localized: "Das Konto ist gesichert, das Passwort nicht: \(error.description)"))
        }
    }

    func remove(_ base: ServerConfig.AccountSpec, person: String) async throws {
        try await changing { client, now in
            guard now.settings(base.id, person: person) == base else { throw Self.changedElsewhere }
            return try await client.remove(base.id, person: person, revision: now.revision)
        }
    }

    // MARK: Export

    func preview(_ rules: ExportRules) async throws -> ExportPreview { try await asking { try await $0.preview(rules) } }

    func save(_ rules: ExportRules, base: ExportRules) async throws {
        try await changing { client, now in
            guard now.export?.rules == base else { throw Self.changedElsewhere }
            return try await client.put(rules, revision: now.revision)
        }
    }

    // MARK: Helpers

    private nonisolated static var changedElsewhere: Problem {
        Problem(String(localized: "Das wurde inzwischen an anderer Stelle geändert. Der neue Stand ist geladen – bitte die Eingabe verwerfen und noch einmal ansehen."))
    }

    private func asking<T: Sendable>(_ call: (AdminClient) async throws -> T) async throws -> T {
        do { return try await call(try connected()) } catch { throw Self.explain(error) }
    }

    /// A change is made from the state of this moment, not from the one on screen.
    private func changing(_ change: (AdminClient, AdminSnapshot) async throws -> AdminSnapshot) async throws {
        do {
            let client = try connected()
            version += 1
            let mine = version
            let now = try await client.state()
            if version == mine { snapshot = now }
            let new = try await change(client, now)
            guard version == mine else { return }  // disconnected, or another change is newer
            version += 1  // a refresh asked meanwhile may still bring the state before
            snapshot = new
            problem = nil
        } catch { throw Self.explain(error) }
    }

    /// The API's codes in the user's language. What it says about a wrong value stays as it is:
    /// it names the field.
    nonisolated static func explain(_ error: any Error) -> Problem {
        switch error {
        case let known as Problem: return known
        case AdminClient.Failure.unreachable(let why):
            return Problem(String(localized: "Der Server antwortet nicht. Läuft die Verbindung (z. B. OpenZiti)? \(why)"))
        case AdminClient.Failure.notTheAPI:
            return Problem(String(localized: "Unter dieser Adresse antwortet kein passender MailKeeper-Server – vielleicht hat er eine andere Version als die App."))
        case AdminClient.Failure.refused(_, let code, let message):
            switch code {
            case "unauthorized": return Problem(String(localized: "Der Server nimmt das Token nicht an."))
            case "wrong_host": return Problem(String(localized: "Der Server kennt sich unter dieser Adresse nicht – sie muss in seiner Konfiguration stehen (allowedHosts)."))
            case "stale": return changedElsewhere
            case "no_password": return Problem(String(localized: "Bitte das Passwort eintragen – für diese Einstellungen ist keines gespeichert."))
            case "password_unreadable": return Problem(String(localized: "Der Server kann das gespeicherte Passwort nicht öffnen – bitte neu eintragen."))
            case "certificate_unconfirmed": return Problem(String(localized: "Das Zertifikat ist noch nicht bestätigt."))
            case "login_refused": return Problem(String(localized: "Der Mailserver hat die Anmeldung abgelehnt. Bitte Benutzer und Passwort prüfen; mit demselben Passwort versucht es der Server erst später wieder."))
            case "mail_server": return Problem(String(localized: "Der Server erreicht den Mailserver nicht oder nicht sicher. Den Grund nennt sein Protokoll."))
            case "busy": return Problem(String(localized: "Es läuft schon eine Prüfung – bitte gleich noch einmal."))
            case "other_mailbox": return Problem(String(localized: "Unter diesem Kürzel liegen im Archiv schon Mails eines anderen Postfachs – bitte ein neues Kürzel wählen."))
            default: return Problem(String(localized: "Der Server lehnt das ab: \(DisplayText.safe(message))"))
            }
        default: return Problem(DisplayText.safe("\(error)"))
        }
    }
}

extension AdminSnapshot {
    func settings(_ id: String, person: String) -> ServerConfig.AccountSpec? {
        people.first { $0.id == person }?.accounts.first { $0.settings.id == id }?.settings
    }
}

/// Which folders an account fetches, as the switches in the sheet show them. Two ways: all but
/// the ones switched off (a new folder on the server comes along), or only the ones switched on.
struct FolderChoice: Equatable {
    struct Row: Identifiable, Equatable {
        var name: String
        var on: Bool
        /// Named in the settings, but the mail server has no such folder (any more).
        var missing = false
        var id: String { name }
    }

    var onlyChosen: Bool
    var rows: [Row]

    init(_ folders: [AdminAPI.Folder], include: [String]?, exclude: [String]?) {
        onlyChosen = include != nil
        let excluded = Set(exclude ?? []), included = include.map(Set.init)
        rows = folders.filter(\.available).map { Row(name: $0.name, on: (included?.contains($0.name) ?? true) && !excluded.contains($0.name)) }
        // A name that is not there stays in the settings unless switched over: the folder may come back.
        let known = Set(folders.map(\.name))
        for name in include ?? exclude ?? [] where !known.contains(name) && !rows.contains(where: { $0.name == name }) {
            rows.append(Row(name: name, on: include != nil && !excluded.contains(name), missing: true))
        }
    }

    /// At least one folder of the server is fetched, or none is there to choose from yet.
    var isUsable: Bool { rows.contains { $0.on && !$0.missing } || (!onlyChosen && rows.allSatisfy(\.missing)) }

    var include: [String]? { onlyChosen ? rows.filter(\.on).map(\.name) : nil }
    var exclude: [String]? {
        let off = rows.filter { !$0.on }.map(\.name)
        return onlyChosen || off.isEmpty ? nil : off
    }
}

/// The fields of the account sheet and the settings they stand for.
struct ServerAccountForm: Equatable {
    var id = ""
    var kind: AccountConfig.Kind = .imap
    var username = ""
    var host = ""
    var port = "993"
    var startTLS = false
    var fingerprint: String?
    var include: [String]?
    var exclude: [String]?

    init() {}

    init(_ spec: ServerConfig.AccountSpec) {
        id = spec.id
        kind = spec.kind
        username = spec.username
        host = spec.host ?? ""
        port = spec.port.map(String.init) ?? Self.defaultPort(spec.kind)
        startTLS = spec.security?.lowercased() == "starttls"
        fingerprint = spec.fingerprint
        include = spec.include
        exclude = spec.exclude
    }

    static func defaultPort(_ kind: AccountConfig.Kind) -> String { kind == .protonBridge ? "1143" : "993" }

    /// Nil while the port is no number. Fields that do not belong to the kind are left out — the
    /// server refuses them.
    var spec: ServerConfig.AccountSpec? {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines), host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        var spec = ServerConfig.AccountSpec(id: id, kind: kind, username: user, include: include, exclude: exclude)
        guard kind != .gmail else { return spec }
        guard let number = Int(port.trimmingCharacters(in: .whitespaces)), (1...65_535).contains(number) else { return nil }
        spec.port = String(number) == Self.defaultPort(kind) ? nil : number
        if kind == .imap {
            spec.host = host
            spec.security = startTLS ? "startTLS" : nil
        }
        spec.fingerprint = kind == .protonBridge || startTLS ? fingerprint : nil
        return spec
    }

    /// The server proves itself with a confirmed certificate instead of an authority's: always the
    /// bridge, and an IMAP server that was set up that way.
    var isPinned: Bool { kind == .protonBridge || (kind == .imap && startTLS && fingerprint != nil) }

    var isComplete: Bool {
        AccountConfig.isValidID(id) && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (kind != .imap || !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) && spec != nil
    }
}

/// The export rules as text fields.
struct ExportForm: Equatable {
    var rule = ""
    var extensions = ""
    var minBytes = ""
    var minImageBytes = ""

    init(_ rules: ExportRules) {
        rule = rules.rule ?? ""
        extensions = rules.extensions.joined(separator: ", ")
        minBytes = String(rules.minBytes)
        minImageBytes = rules.minImageBytes.map(String.init) ?? ""
    }

    /// Nil while a size is no number.
    var rules: ExportRules? {
        let image = minImageBytes.trimmingCharacters(in: .whitespaces)
        guard let least = Int(minBytes.trimmingCharacters(in: .whitespaces)), least >= 0 else { return nil }
        var leastImage: Int?
        if !image.isEmpty {
            guard let n = Int(image), n >= 0 else { return nil }
            leastImage = n
        }
        let text = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = extensions.lowercased().split(whereSeparator: { ", ;\n\t".contains($0) })
            .map { String($0.drop { $0 == "." }) }.filter { !$0.isEmpty }
        return ExportRules(rule: text.isEmpty ? nil : text, extensions: list, minBytes: least, minImageBytes: leastImage)
    }
}
