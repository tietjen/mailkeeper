import Foundation
@testable import MailKeeperGUI
@testable import MailKeeperServer
import MailKeeperHTTP
import MailKeeperKit
import Testing

private typealias Spec = ServerConfig.AccountSpec

@Suite("Einstellungen › Server")
@MainActor
struct ServerSettingsTests {
    private let folders = [("INBOX", true), ("Archiv", true), ("Old", true), ("Trash", false)]
        .map { AdminAPI.Folder(name: $0.0, selected: true, available: $0.1) }

    @Test func allFoldersMeansFutureOnesToo() {
        var choice = FolderChoice(folders, include: nil, exclude: nil)
        #expect(!choice.onlyChosen && choice.rows.map(\.name) == ["INBOX", "Archiv", "Old"])  // the trash is never fetched
        #expect(choice.include == nil && choice.exclude == nil && choice.isUsable)
        choice.rows[2].on = false
        #expect(choice.include == nil && choice.exclude == ["Old"])
        choice.onlyChosen = true
        #expect(choice.include == ["INBOX", "Archiv"] && choice.exclude == nil)
    }

    @Test func nothingChosenCannotBeSaved() {
        for only in [true, false] {
            var choice = FolderChoice(folders, include: nil, exclude: nil)
            choice.onlyChosen = only
            for i in choice.rows.indices { choice.rows[i].on = false }
            #expect(!choice.isUsable, "\(only)")
        }
        #expect(!FolderChoice(folders, include: ["Gone"], exclude: nil).isUsable)
        #expect(FolderChoice([], include: nil, exclude: nil).isUsable)
    }

    @Test func aFolderTheServerLostStaysInTheSettings() {
        #expect(FolderChoice(folders, include: ["INBOX", "Gone"], exclude: nil).include == ["INBOX", "Gone"])
        // both lists set, and a name twice
        #expect(FolderChoice(folders, include: ["INBOX", "Gone", "Lost", "Lost", "Old"], exclude: ["Gone", "Old"]).include == ["INBOX", "Lost"])
        #expect(FolderChoice(folders, include: nil, exclude: ["Gone", "Old"]).exclude?.sorted() == ["Gone", "Old"])
    }

    @Test func settingsSurviveTheFormUnchanged() {
        let pin = String(repeating: "ab", count: 32)
        for spec in [Spec(id: "a", kind: .imap, username: "a@example.org", host: "h.example"),
                     Spec(id: "a", kind: .imap, username: "a@example.org", host: "h.example", port: 143, security: "startTLS", fingerprint: pin, include: ["INBOX"]),
                     Spec(id: "a", kind: .gmail, username: "a@gmail.com"),
                     Spec(id: "a", kind: .protonBridge, username: "a@proton.me", port: 1144, fingerprint: pin, exclude: ["Old"])] {
            #expect(ServerAccountForm(spec).spec == spec)
            #expect(ServerAccountForm(spec).isComplete)
        }
        var form = ServerAccountForm(Spec(id: "a", kind: .imap, username: "u", host: "h.example", security: "startTLS", fingerprint: pin))
        form.startTLS = false
        #expect(form.spec == Spec(id: "a", kind: .imap, username: "u", host: "h.example"))  // a pin goes with startTLS only
        for port in ["", "x", "0", "70000"] {
            form.port = port
            #expect(form.spec == nil && !form.isComplete, "\(port)")
        }
    }

    @Test func exportFieldsBecomeRules() {
        let rules = ExportRules(rule: "-is:junk", extensions: ["pdf", "docx"], minBytes: 10_240, minImageBytes: 30_000)
        #expect(ExportForm(rules).rules == rules)
        var form = ExportForm(rules)
        form.extensions = " .PDF; docx,,png "
        form.rule = "  "
        form.minImageBytes = ""
        #expect(form.rules == ExportRules(extensions: ["pdf", "docx", "png"], minBytes: 10_240))
        for bad in ["", "ten", "-1", "1.5"] {
            form.minBytes = bad
            #expect(form.rules == nil, "\(bad)")
        }
    }

    /// Runs against nothing: neither keychain nor preferences keep what never worked.
    @Test func anAddressIsKeptOnlyWhenTheServerAnswered() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-gui-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = UserDefaults(suiteName: folder.appending(path: "settings").path)!
        let store = Memory(), server = ServerModel(credentials: CredentialStore(backend: store), defaults: defaults)
        for address in ["", "server", "http://mail.example.org:1", "http://u:p@localhost:1", "http://localhost:1/x", "http://localhost:1"] {
            await #expect(throws: ServerModel.Problem.self, "\(address)") { try await server.connect(address, token: "t") }
        }
        #expect(server.address == nil && store.all.isEmpty && ServerModel(credentials: CredentialStore(backend: store), defaults: defaults).address == nil)
    }

    // MARK: Against the real API

    /// The API on a real connection; `hold` keeps back the next answer to GET /v1/state.
    private func served(_ test: (ServerModel, Hold) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-gui-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try JSONDecoder().decode(ServerConfig.self, from: Data("""
        {"intervalSeconds": 900, "secretsDirectory": "\(root.path)/mounted", "statusFile": "\(root.path)/status.json",
         "admin": {"listen": "127.0.0.1:8100", "allowedHosts": ["admin.example.ziti:8728"], "tokenFile": "/run/a/token", "keyFile": "/run/a/key",
                   "stateDirectory": "\(root.path)/admin"},
         "people": [{"id": "anna", "archive": "\(root.path)/anna", "accounts": []}]}
        """.utf8))
        let token = String(repeating: "t0ken", count: 8), hold = Hold()
        let sealed = SealedSecretBackend(directory: root.appending(path: "admin/secrets"), key: Data(repeating: 7, count: 32))
        let state = try AdminState(base: config, settings: config.admin!, secrets: ServerSecrets(mounted: root.appending(path: "mounted"), sealed: sealed), log: { _ in })
        let api = try AdminAPI(state: state, trigger: RunTrigger(), settings: config.admin!, token: token, statusFile: config.statusFile) { _ in }
        let (ports, bound) = AsyncStream.makeStream(of: Int.self)
        let task = Task {
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: AdminAPI.maxBody, bound: { bound.yield($0) }) { request in
                var r = request
                r.headers["host"] = "admin.example.ziti:8728"
                let answer = await api.handle(r)
                if request.method == "GET" { await hold.pass() }
                return answer
            }
        }
        defer { task.cancel() }
        var waiting = ports.makeAsyncIterator()
        let port = try #require(await waiting.next())
        let defaults = UserDefaults(suiteName: root.appending(path: "settings").path)!
        let server = ServerModel(credentials: CredentialStore(backend: Memory()), defaults: defaults)
        try await server.connect("http://127.0.0.1:\(port)", token: token)
        try await test(server, hold)
    }

    private let one = Spec(id: "one", kind: .imap, username: "a@example.org", host: "h.example")

    @Test func aLateAnswerDoesNotUndoAChange() async throws {
        try await served { server, hold in
            await hold.arm()
            let late = Task { await server.refresh() }  // answered with the state before the change
            await hold.waiting()
            try await server.save(one, password: "pw", person: "anna", base: nil)
            #expect(server.snapshot?.settings("one", person: "anna") == one)
            await hold.release()
            await late.value
            #expect(server.snapshot?.settings("one", person: "anna") == one)
            #expect(server.snapshot?.people[0].accounts[0].password == .stored)

            await hold.arm()
            let gone = Task { await server.refresh() }
            await hold.waiting()
            try server.disconnect()
            await hold.release()
            await gone.value
            #expect(server.snapshot == nil && server.problem == nil && server.address == nil)
        }
    }

    @Test func onlyTheEntryThatWasOpenedIsWrittenOver() async throws {
        try await served { server, _ in
            try await server.save(one, password: nil, person: "anna", base: nil)
            @MainActor func refusal(_ work: @MainActor () async throws -> Void) async -> String {
                do { try await work(); return "" } catch { return "\(error)" }
            }
            var changed = one
            changed.exclude = ["Old"]
            #expect(await refusal { try await server.save(changed, password: nil, person: "anna", base: nil) }.contains("vergeben"))
            var seen = one
            seen.exclude = ["Other"]  // what this window was opened with; the server has something else
            #expect(await refusal { try await server.save(changed, password: nil, person: "anna", base: seen) }.contains("geändert"))
            #expect(await refusal { try await server.remove(seen, person: "anna") }.contains("geändert"))
            #expect(server.snapshot?.settings("one", person: "anna") == one)
            // another account's change does not get in the way
            try await server.save(Spec(id: "two", kind: .gmail, username: "a@gmail.com"), password: nil, person: "anna", base: nil)
            #expect(await refusal { try await server.save(changed, password: "a\nb", person: "anna", base: one) }.contains("das Passwort nicht"))
            #expect(server.snapshot?.settings("one", person: "anna") == changed)
        }
    }

    @Test func aRefusalIsSaidInPlainWords() {
        let refused = { (code: String) in ServerModel.explain(AdminClient.Failure.refused(status: 400, code: code, message: "the sentence")).description }
        for code in ["unauthorized", "wrong_host", "stale", "no_password", "password_unreadable", "certificate_unconfirmed", "login_refused", "mail_server", "busy",
                     "other_mailbox"] {
            #expect(!refused(code).contains("the sentence"), "\(code)")
        }
        #expect(refused("invalid").contains("the sentence"))
    }
}

/// Holds back one answer until the test lets it go.
private actor Hold {
    private var armed = false
    private var held: CheckedContinuation<Void, Never>?
    private var watcher: CheckedContinuation<Void, Never>?

    func arm() { armed = true }
    func pass() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { held = $0; watcher?.resume(); watcher = nil }
    }
    func waiting() async { if held == nil { await withCheckedContinuation { watcher = $0 } } }
    func release() { held?.resume(); held = nil }
}

private final class Memory: SecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    var all: [String: Data] { lock.withLock { values } }
    func write(_ secret: Data, key: String, label _: String, description _: String) throws { lock.withLock { values[key] = secret } }
    func read(key: String) throws -> Data? { all[key] }
    func exists(key: String) throws -> Bool { all[key] != nil }
    func delete(key: String) throws { lock.withLock { values[key] = nil } }
}
