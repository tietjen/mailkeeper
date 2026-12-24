import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import MailKeeperHTTP
@testable import MailKeeperIMAP
@testable import MailKeeperKit
@testable import MailKeeperServer

private let token = String(repeating: "t0ken", count: 8)
private let key = Data((0..<32).map { UInt8($0) })

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ s: String) { lock.withLock { all.append(s) } }
    var text: String { lock.withLock { all.joined(separator: "\n") } }
}

/// A server on a temporary folder: jan (parasec, with a mounted password) and katja (nothing yet).
private struct Bench {
    let root: URL
    let lines = Lines()
    let trigger = RunTrigger()

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-admin-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appending(path: "mounted"), withIntermediateDirectories: true)
        try Data("mounted-pw\n".utf8).write(to: root.appending(path: "mounted/jan_example.org_mail.example.org_993"))
    }

    func json(accounts: String? = nil, admin: String? = nil, extra: String = "") -> String {
        let accounts = accounts ?? #"[{"id": "parasec", "kind": "imap", "username": "jan@example.org", "host": "mail.example.org"}]"#
        let admin = admin ?? """
        {"listen": "127.0.0.1:8100", "allowedHosts": ["admin.example.ziti:8728"], "tokenFile": "/run/a/token", "keyFile": "/run/a/key",
         "stateDirectory": "\(root.path)/admin"}
        """
        return """
        {"intervalSeconds": 900, "secretsDirectory": "\(root.path)/mounted", "statusFile": "\(root.path)/status.json",
         "admin": \(admin)\(extra),
         "paperless": {"mode": "dryRun", "ledgerDirectory": "\(root.path)/export", "rule": "-is:junk", "timeZone": "UTC",
                       "extensions": ["pdf"], "minBytes": 1024},
         "people": [{"id": "jan", "archive": "\(root.path)/jan", "accounts": \(accounts), "paperless": {"owner": "admin", "tags": ["jan"]}},
                    {"id": "katja", "archive": "\(root.path)/katja", "accounts": []}]}
        """
    }

    func config(_ text: String? = nil) throws -> ServerConfig {
        let c = try JSONDecoder().decode(ServerConfig.self, from: Data((text ?? json()).utf8))
        try c.validate()
        return c
    }

    var sealed: SealedSecretBackend { SealedSecretBackend(directory: root.appending(path: "admin/secrets"), key: key) }

    func state(_ config: ServerConfig? = nil) throws -> AdminState {
        let c = try config ?? self.config()
        return try AdminState(base: c, settings: c.admin!, secrets: ServerSecrets(mounted: root.appending(path: "mounted"), sealed: sealed),
                              log: { lines.add($0) })
    }

    func api(_ state: AdminState) throws -> AdminAPI {
        let c = try config()
        return try AdminAPI(state: state, trigger: trigger, settings: c.admin!, token: token, statusFile: c.statusFile) { lines.add($0) }
    }
}

private func call(_ api: AdminAPI, _ method: String, _ path: String, _ body: String = "", revision: String? = nil,
                  headers extra: [String: String] = [:]) async -> (status: Int, text: String) {
    var headers = ["host": "admin.example.ziti:8728", "authorization": "Bearer \(token)"].merging(extra) { $1 }
    if let revision { headers["if-match"] = revision }
    let r = await api.handle(HTTPRequest(method: method, path: path, headers: headers.filter { !$0.value.isEmpty }, body: Data(body.utf8)))
    return (r.status, String(decoding: r.body, as: UTF8.self))
}

private func snapshot(_ api: AdminAPI) async throws -> AdminSnapshot {
    try ServerStatus.decoder.decode(AdminSnapshot.self, from: Data(await call(api, "GET", "/v1/state").text.utf8))
}

private let accountsPath = "/v1/people/jan/accounts"
private let gmail = #"{"id": "gmail", "kind": "gmail", "username": "k@gmail.com"}"#

@Suite("mailkeeperd: Admin-API")
struct AdminTests {
    // MARK: Taking over

    @Test func theFirstStartTakesOverAndTheFileIsNotAskedAgain() async throws {
        let bench = try Bench()
        let first = try bench.state()
        let effective = try await first.effective()
        #expect(effective == (try bench.config()))  // nothing changes by switching it on, the ledger's fingerprint included
        try await first.removeAccount("parasec", person: "jan", revision: await first.revision)
        #expect(try await bench.state().effective().people[0].accounts.isEmpty)  // the file still lists it
        #expect(bench.lines.text.contains("gelten nicht mehr"))
    }

    @Test func aPersonAddedLaterIsTakenOverToo() async throws {
        let bench = try Bench()
        _ = try bench.state()
        let more = bench.json().replacingOccurrences(of: #""people": ["#, with: """
        "people": [{"id": "helena", "archive": "\(bench.root.path)/helena", "accounts": [\(gmail)]},
        """)
        #expect(try await bench.state(bench.config(more)).effective().people[0].accounts.map(\.id) == ["gmail"])
    }

    @Test func anUnreadableStateIsAnErrorNotAReasonToFallBack() throws {
        let bench = try Bench()
        _ = try bench.state()
        let file = bench.root.appending(path: "admin/managed.json")
        for broken in ["", "{", #"{"v": 2, "people": {}}"#, #"{"v": 1, "people": {}, "extra": 1}"#] {
            try Data(broken.utf8).write(to: file)
            #expect(throws: ConfigError.self, "\(broken)") { try bench.state() }
            #expect(try String(contentsOf: file, encoding: .utf8) == broken)  // and it is left for a look
        }
    }

    // MARK: Who may call

    @Test func onlyTheTokenOnTheRightHostGetsIn() async throws {
        let bench = try Bench()
        let api = try bench.api(bench.state())
        #expect(await call(api, "GET", "/v1/state").status == 200)
        for bad in ["", "Bearer", "Bearer ", "Bearer x", "Basic \(token)", "Bearer \(token)x", token] {
            #expect(await call(api, "GET", "/v1/state", headers: ["authorization": bad]).status == 401, "\(bad)")
        }
        #expect(await call(api, "GET", "/v1/state", headers: ["host": "evil.example"]).status == 421)
        #expect(await call(api, "GET", "/v1/state", headers: ["origin": "https://evil.example"]).status == 403)
        #expect(await call(api, "GET", "/v1/nothing").status == 404)
        #expect(await call(api, "GET", accountsPath + "/parasec/password").status == 404)  // set only
        let c = try bench.config()
        for weak in ["", "short", String(repeating: "a b", count: 20)] {
            #expect(throws: ConfigError.self) {
                try AdminAPI(state: try bench.state(), trigger: bench.trigger, settings: c.admin!, token: weak, statusFile: c.statusFile) { _ in }
            }
        }
        #expect(!bench.lines.text.contains(token))
    }

    @Test func theSettingsAreRefusedWhenTheyWouldOpenAHole() throws {
        let bench = try Bench()
        let good = bench.json()
        for (what, with) in [("127.0.0.1:8100", "0.0.0.0:8100"), ("127.0.0.1:8100", "127.0.0.1"),
                             (#"["admin.example.ziti:8728"]"#, "[]"), ("/run/a/key", "/run/a/token"),
                             ("/run/a/key", "\(bench.root.path)/admin/key"), ("\(bench.root.path)/admin", "\(bench.root.path)/jan/admin"),
                             ("/run/a/token", "token"), (#""keyFile""#, #""keyfile""#)] {
            #expect(throws: ConfigError.self, "\(what) → \(with)") { try bench.config(good.replacingOccurrences(of: what, with: with)) }
        }
    }

    // MARK: Changes

    @Test func aChangeNeedsTheRevisionItWasMadeFrom() async throws {
        let bench = try Bench()
        let api = try bench.api(bench.state())
        let before = try await snapshot(api)
        #expect(await call(api, "PUT", "/v1/people/katja/accounts/gmail", gmail).status == 428)
        #expect(await call(api, "PUT", "/v1/people/katja/accounts/gmail", gmail, revision: "0").status == 409)
        #expect(await call(api, "PUT", "/v1/people/katja/accounts/gmail", gmail, revision: before.revision).status == 201)
        let after = try await snapshot(api)
        #expect(after.revision != before.revision && after.people[1].accounts.map(\.settings.id) == ["gmail"])
        for (method, path, body) in [("DELETE", accountsPath + "/parasec", ""), ("PUT", "/v1/export", #"{"extensions": ["pdf"], "minBytes": 1}"#),
                                     ("PUT", accountsPath + "/parasec/password", #"{"password": "x"}"#)] {
            #expect(await call(api, method, path, body, revision: before.revision).status == 409, "\(path)")
        }
        #expect(try await bench.state().effective().people[1].accounts.map(\.id) == ["gmail"])  // on disk
    }

    @Test func aRefusedChangeLeavesEverythingAsItWas() async throws {
        let bench = try Bench()
        let api = try bench.api(bench.state())
        let file = bench.root.appending(path: "admin/managed.json")
        let before = try Data(contentsOf: file), revision = try await snapshot(api).revision
        let imap = { (more: String) in #"{"id": "x", "kind": "imap", "username": "x@example.org", "host": "h.example"\#(more)}"# }
        let host = { (name: String) in #"{"id": "x", "kind": "imap", "username": "x@example.org", "host": "\#(name)"}"# }
        for body in ["", "{}", "[]", imap(#", "port": 0"#), imap(#", "port": 70000"#), imap(#", "include": []"#), imap(#", "include": [""]"#),
                     imap(#", "archive": "/etc""#), imap(#", "security": "none""#),
                     #"{"id": "x", "kind": "imap", "username": "x@example.org"}"#,
                     #"{"id": "x", "kind": "imap", "username": "a\nb", "host": "h.example"}"#,
                     #"{"id": "x", "kind": "imap", "username": "a", "host": "h.example/../"}"#,
                     host("127.0.0.1"), host("127.1"), host("2130706433"), host("localhost"), host("0.0.0.0"), host("169.254.169.254"), host("example.org:mail.example.org"),
                     #"{"id": "y", "kind": "gmail", "username": "k@gmail.com"}"#,  // not the id in the path
                     #"{"id": "x", "kind": "imap", "username": "jan@example.org", "host": "mail.example.org"}"#] {  // parasec's mailbox
            #expect(await call(api, "PUT", accountsPath + "/x", body, revision: revision).status == 422, "\(body)")
        }
        for body in [#"{"extensions": [], "minBytes": 1}"#, #"{"extensions": ["exe"], "minBytes": 1}"#, #"{"extensions": ["pdf"], "minBytes": -1}"#,
                     #"{"extensions": ["pdf"], "minBytes": 1, "rule": "-iss:junk"}"#, #"{"extensions": ["pdf"], "minBytes": 1, "mode": "upload"}"#] {
            #expect(await call(api, "PUT", "/v1/export", body, revision: revision).status == 422, "\(body)")
        }
        #expect(await call(api, "PUT", "/v1/people/nobody/accounts/x", imap(""), revision: revision).status == 404)
        #expect(await call(api, "DELETE", accountsPath + "/x", revision: revision).status == 404)
        #expect(try Data(contentsOf: file) == before)
        #expect(try await snapshot(api).revision == revision)
    }

    @Test func exportRulesReachTheRunAndNothingElseDoes() async throws {
        let bench = try Bench()
        let state = try bench.state(), api = try bench.api(state)
        let r = await call(api, "PUT", "/v1/export", #"{"extensions": ["pdf", "png"], "minBytes": 2048, "minImageBytes": 9000}"#,
                           revision: try await snapshot(api).revision)
        #expect(r.status == 200)
        let base = try bench.config().paperless!, now = try await state.effective().paperless!
        #expect(now.extensions == ["pdf", "png"] && now.minBytes == 2048 && now.minImageBytes == 9000 && now.rule == nil)
        #expect(now.mode == base.mode && now.ledgerDirectory == base.ledgerDirectory && now.upload == base.upload)
    }

    @Test func anIdWithHistoryKeepsItsMailbox() async throws {
        let bench = try Bench()
        let state = try bench.state(), api = try bench.api(state)
        let layout = try ArchiveLayout.open(at: bench.root.appending(path: "jan"), create: true)
        try AccountStore(layout: layout).save(try await state.effective().people[0].accounts.map { try $0.accountConfig() })
        try FileManager.default.createDirectory(at: layout.journalURL.appending(path: "parasec"), withIntermediateDirectories: true)
        let spec = { (user: String, host: String) in #"{"id": "parasec", "kind": "imap", "username": "\#(user)", "host": "\#(host)"}"# }
        let revision = try await snapshot(api).revision
        let other = await call(api, "PUT", accountsPath + "/parasec", spec("eve@example.org", "mail.example.org"), revision: revision)
        #expect(other.status == 422 && other.text.contains("other_mailbox"))
        // nor by way of removing it first
        #expect(await call(api, "DELETE", accountsPath + "/parasec", revision: revision).status == 200)
        let again = try await snapshot(api).revision
        #expect(await call(api, "PUT", accountsPath + "/parasec", spec("eve@example.org", "mail.example.org"), revision: again).status == 422)
        // a moved server is the same mailbox
        #expect(await call(api, "PUT", accountsPath + "/parasec", spec("jan@example.org", "imap.example.org"), revision: again).status == 201)
    }

    // MARK: Passwords

    @Test func aPasswordGoesInAndNeverComesOut() async throws {
        let bench = try Bench()
        let state = try bench.state(), api = try bench.api(state)
        let account = try await state.account("parasec", person: "jan"), credentials = CredentialStore(backend: state.secrets)
        #expect(try await snapshot(api).people[0].accounts[0].password == .mounted)
        #expect(try credentials.password(for: account) == "mounted-pw")
        let r = await call(api, "PUT", accountsPath + "/parasec/password", #"{"password": "s3cret-Wört"}"#, revision: try await snapshot(api).revision)
        #expect(r.status == 200 && !r.text.contains("s3cret"))
        #expect(try credentials.password(for: account) == "s3cret-Wört")
        #expect(try await snapshot(api).people[0].accounts[0].password == .stored)
        for bad in [#"{"password": ""}"#, #"{"password": "s3cret\nx"}"#, #"{"password": 5}"#, #"{"password": "s3cret", "x": 1}"#, #"{"password": "s3cret"#] {
            let r = await call(api, "PUT", accountsPath + "/parasec/password", bad, revision: try await snapshot(api).revision)
            #expect(r.status == 422 && !r.text.contains("s3cret"), "\(bad)")
        }
        #expect(!bench.lines.text.contains("s3cret"))
        let files = try FileManager.default.subpathsOfDirectory(atPath: bench.root.path).map { bench.root.appending(path: $0) }
        for file in files { if let data = try? Data(contentsOf: file) { #expect(data.range(of: Data("s3cret".utf8)) == nil, "\(file.path)") } }
    }

    @Test func aPasswordDoesNotFollowTheAccountToAnotherServer() async throws {
        let bench = try Bench()
        let state = try bench.state(), api = try bench.api(state)
        _ = await call(api, "PUT", accountsPath + "/parasec/password", #"{"password": "s3cret"}"#, revision: try await snapshot(api).revision)
        let moved = #"{"id": "parasec", "kind": "imap", "username": "jan@example.org", "host": "evil.example"}"#
        #expect(await call(api, "PUT", accountsPath + "/parasec", moved, revision: try await snapshot(api).revision).status == 200)
        #expect(try await snapshot(api).people[0].accounts[0].password == ServerSecrets.Source.none)
        #expect(try CredentialStore(backend: state.secrets).password(for: try await state.account("parasec", person: "jan")) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bench.sealed.directory.path).isEmpty)  // the old one is gone
    }

    @Test func aStoredPasswordOpensOnlyInItsPlaceAndWithItsKey() throws {
        let bench = try Bench()
        let store = bench.sealed
        try store.write(Data("one".utf8), key: "a@h:1", label: "", description: "")
        #expect(try store.read(key: "a@h:1") == Data("one".utf8) && store.read(key: "b@h:1") == nil)
        try FileManager.default.copyItem(at: store.url(for: "a@h:1"), to: store.url(for: "b@h:1"))
        #expect(throws: ConfigError.self) { try store.read(key: "b@h:1") }
        let other = SealedSecretBackend(directory: store.directory, key: Data((1...32).map { UInt8($0) }))
        #expect(throws: ConfigError.self) { try other.read(key: "a@h:1") }
        // and does not quietly give way to the mounted one behind it
        #expect(throws: ConfigError.self) { try ServerSecrets(mounted: bench.root.appending(path: "mounted"), sealed: other).read(key: "a@h:1") }
        let file = bench.root.appending(path: "key")
        for bad in ["", "abc", Data(count: 32).base64EncodedString(), Data(count: 16).base64EncodedString()] {
            try Data(bad.utf8).write(to: file)
            #expect(throws: ConfigError.self) { try SealedSecretBackend.loadKey(from: file.path) }
        }
        try Data((Data((0..<32).map { UInt8($0) }).base64EncodedString() + "\n").utf8).write(to: file)
        #expect(try SealedSecretBackend.loadKey(from: file.path) == key)
    }

    // MARK: Asking the mail server

    @Test func aRefusedSignInIsNotRepeatedUntilThePasswordChanges() async throws {
        let bench = try Bench()
        let state = try bench.state()
        var api = try bench.api(state)
        let tries = Lines()
        api.folders = { _, credentials in
            tries.add("try")
            guard try credentials.password(for: try await state.account("parasec", person: "jan")) == "right" else { throw IMAPError.authentication("no") }
            return [AdminAPI.Folder(name: "INBOX", selected: true, available: true)]
        }
        let folders = accountsPath + "/parasec/folders"
        #expect(await call(api, "POST", folders).status == 422)
        #expect(await call(api, "POST", folders).status == 429)
        #expect(tries.text == "try")
        _ = await call(api, "PUT", accountsPath + "/parasec/password", #"{"password": "right"}"#, revision: try await snapshot(api).revision)
        let ok = await call(api, "POST", folders)
        #expect(ok.status == 200 && ok.text.contains("INBOX"))
        // the server's own wait counts as well
        var status = ServerStatus()
        status.recordRefusedLogin("jan/parasec", at: Date(), interval: 900,
                                  secretModified: state.secrets.modified(key: CredentialStore.key(for: try await state.account("parasec", person: "jan"))))
        try status.write(to: bench.root.appending(path: "status.json"))
        #expect(await call(api, "POST", folders).status == 429)
    }

    @Test func aCertificateIsConfirmedBeforeAnySignIn() async throws {
        let bench = try Bench()
        let state = try bench.state()
        var api = try bench.api(state)
        api.certificate = { _ in "ab12" }
        api.folders = { _, _ in Issue.record("signed in without a confirmed certificate"); return [] }
        let bridge = #"{"id": "proton", "kind": "protonBridge", "username": "jan@example.com"}"#
        #expect(await call(api, "PUT", accountsPath + "/proton", bridge, revision: try await snapshot(api).revision).status == 201)
        #expect(await call(api, "POST", accountsPath + "/proton/folders").status == 409)
        _ = await call(api, "PUT", accountsPath + "/proton/password", #"{"password": "x"}"#, revision: try await snapshot(api).revision)
        let r = await call(api, "POST", accountsPath + "/proton/folders")
        #expect(r.status == 409 && r.text.contains("certificate_unconfirmed"))
        #expect(await call(api, "POST", accountsPath + "/proton/certificate").text.contains("ab12"))
        #expect(await call(api, "POST", accountsPath + "/parasec/certificate").status == 422)
    }

    @Test func removingAnAccountTakesItsPasswordAlong() async throws {
        let bench = try Bench()
        let state = try bench.state(), api = try bench.api(state)
        _ = await call(api, "PUT", accountsPath + "/parasec/password", #"{"password": "s3cret"}"#, revision: try await snapshot(api).revision)
        let file = bench.sealed.url(for: "jan@example.org@mail.example.org:993"), copy = try Data(contentsOf: file)
        #expect(await call(api, "DELETE", accountsPath + "/parasec", revision: try await snapshot(api).revision).status == 200)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // killed before it could: the next start does it, half-written files included
        try copy.write(to: file)
        try copy.write(to: bench.sealed.directory.appending(path: ".x.part"))
        _ = try bench.state()
        #expect(try FileManager.default.contentsOfDirectory(atPath: bench.sealed.directory.path).isEmpty)
    }

    @Test func aRestartKeepsThePasswordsInUse() async throws {
        let bench = try Bench()
        let api = try bench.api(bench.state())
        _ = await call(api, "PUT", accountsPath + "/parasec/password", #"{"password": "s3cret"}"#, revision: try await snapshot(api).revision)
        #expect(try await snapshot(bench.api(bench.state())).people[0].accounts[0].password == .stored)
        // even without managed.json: nobody knows then which ones belong
        try FileManager.default.removeItem(at: bench.root.appending(path: "admin/managed.json"))
        #expect(try await snapshot(bench.api(bench.state())).people[0].accounts[0].password == .stored)
    }

    @Test func aReplacedKeyIsSaidAndThePasswordCanBeSetAgain() async throws {
        let bench = try Bench(), c = try bench.config()
        let account = "jan@example.org@mail.example.org:993"
        try SealedSecretBackend(directory: bench.sealed.directory, key: Data((1...32).map { UInt8($0) }))
            .write(Data("old".utf8), key: account, label: "", description: "")
        let state = try bench.state(c), api = try bench.api(state)
        #expect(bench.lines.text.contains("[jan/parasec] das gespeicherte Passwort lässt sich nicht öffnen"))
        #expect(try await snapshot(api).people[0].accounts[0].password == .unreadable)
        #expect(await call(api, "POST", accountsPath + "/parasec/folders").text.contains("password_unreadable"))
        _ = await call(api, "PUT", accountsPath + "/parasec/password", #"{"password": "new"}"#, revision: try await snapshot(api).revision)
        #expect(try state.secrets.read(key: account) == Data("new".utf8))
    }

    @Test func anotherProofOfTheServerNeedsThePasswordAgain() async throws {
        let bench = try Bench()
        let api = try bench.api(bench.state())
        let bridge = { (pin: String) in #"{"id": "proton", "kind": "protonBridge", "username": "jan@example.com"\#(pin)}"# }
        let pin = { (c: String) in #", "fingerprint": "\#(String(repeating: c, count: 64))""# }
        func source() async throws -> ServerSecrets.Source? { try await snapshot(api).people[0].accounts.last?.password }
        func put(_ path: String, _ body: String) async throws { _ = await call(api, "PUT", accountsPath + path, body, revision: try await snapshot(api).revision) }
        try await put("/proton", bridge(""))
        try await put("/proton/password", #"{"password": "x"}"#)
        try await put("/proton", bridge(pin("a")))
        #expect(try await source() == .stored)  // confirmed for the first time
        try await put("/proton", bridge(pin("b")))
        #expect(try await source() == ServerSecrets.Source.none)
    }

    @Test func aDeploymentMayMountNoPasswordsAnyMore() async throws {
        let bench = try Bench()
        try FileManager.default.removeItem(at: bench.root.appending(path: "mounted"))
        let state = try bench.state(), api = try bench.api(state)
        #expect(try await snapshot(api).people[0].accounts[0].password == ServerSecrets.Source.none)
        #expect(throws: AccountError.noSecretStore) { try ServerSecrets(mounted: bench.root.appending(path: "mounted")).read(key: "x") }
        // and the run says what is missing, for the account the API left it with
        let port = #"{"id": "parasec", "kind": "imap", "username": "jan@example.org", "host": "other.example"}"#
        _ = await call(api, "PUT", accountsPath + "/parasec", port, revision: try await snapshot(api).revision)
        #expect(try await snapshot(api).statusUpdated == nil)
        #expect(await Daemon(config: try await state.effective(), secrets: state.secrets, log: { bench.lines.add($0) }).runOnce() == false)
        #expect(try await snapshot(api).people[0].accounts[0].status?.error == "kein Passwort gesetzt")
        let stored = try AccountStore(layout: ArchiveLayout.openExisting(at: bench.root.appending(path: "jan"))).load()
        #expect(stored.map(\.host) == ["other.example"])
    }

    @Test func connectionTestsAreFewAndTellNoBanner() async throws {
        let gate = ProbeGate(), now = Date()
        for i in 0..<4 { try await gate.enter("a/\(i)", secret: nil) }
        await #expect(throws: AdminError.self) { try await gate.enter("a/9", secret: nil) }
        await gate.leave("a/0", refused: "pw", now: now)
        await #expect(throws: AdminError.self) { try await gate.enter("a/1", secret: nil) }  // one per account
        await #expect(throws: AdminError.self) { try await gate.enter("a/0", secret: "pw", now: now.addingTimeInterval(299)) }
        try await gate.enter("a/0", secret: "pw", now: now.addingTimeInterval(301))
        let bench = try Bench()
        var api = try bench.api(bench.state())
        api.folders = { _, _ in throw ConfigError("SSH-2.0-banner") }
        let r = await call(api, "POST", accountsPath + "/parasec/folders")
        #expect(r.status == 502 && !r.text.contains("banner") && bench.lines.text.contains("banner"))
        #expect(await call(api, "POST", "/v1/run").status == 202)
        #expect(await call(api, "PUT", "/v1/export", String(repeating: "x", count: AdminAPI.maxBody + 1), revision: "x").status == 413)
    }

    // MARK: Before saving

    @Test func aDraftIsTestedAndNotSaved() async throws {
        let bench = try Bench()
        let state = try bench.state()
        var api = try bench.api(state)
        let used = Lines()
        api.certificate = { _ in "ab12" }
        api.folders = { account, credentials in
            used.add("\(account.username)@\(account.host) \(try credentials.password(for: account) ?? "-")")
            guard try credentials.password(for: account) != "wrong" else { throw IMAPError.authentication("no") }
            return []
        }
        func test(_ id: String, _ settings: String, password: String? = nil, _ call_: String = "folders") async -> (status: Int, text: String) {
            await call(api, "POST", accountsPath + "/\(id)/\(call_)", #"{"settings": \#(settings)\#(password.map { #", "password": "\#($0)""# } ?? "")}"#)
        }
        let new = #"{"id": "new", "kind": "imap", "username": "n@example.org", "host": "n.example"}"#
        let before = try await snapshot(api)
        #expect(await test("new", new).text.contains("no_password"))
        #expect(await test("new", new, password: "wrong").status == 422)
        #expect(await test("new", new, password: "wrong").status == 429)  // the same one again
        #expect(await test("new", new, password: "right").status == 200)
        #expect(used.text == "n@example.org@n.example wrong\nn@example.org@n.example right")
        #expect(try await snapshot(api) == before)
        #expect(!FileManager.default.fileExists(atPath: bench.sealed.directory.path) && !bench.lines.text.contains("right"))
        // checked like a saved one
        #expect(await test("new", new.replacingOccurrences(of: "n.example\"", with: "127.0.0.1\""), password: "x").status == 422)
        #expect(await test("other", new, password: "x").status == 422)
        #expect(await test("new", new.replacingOccurrences(of: "n@example.org", with: "jan@example.org").replacingOccurrences(of: "n.example\"", with: "mail.example.org\""),
                           password: "x").status == 422)  // parasec's mailbox
        let bridge = #"{"id": "proton", "kind": "protonBridge", "username": "jan@example.com"}"#
        #expect(await test("proton", bridge, password: "x").text.contains("certificate_unconfirmed"))
        #expect(await test("proton", bridge, "certificate").text.contains("ab12"))
    }

    @Test func aStoredPasswordIsNotSentToADraftsOtherServer() async throws {
        let bench = try Bench()
        var api = try bench.api(bench.state())
        let used = Lines()
        api.folders = { account, _ in used.add("\(account.host) \(account.security)"); return [] }
        func test(_ change: String) async -> (status: Int, text: String) {
            await call(api, "POST", accountsPath + "/parasec/folders",
                       #"{"settings": {"id": "parasec", "kind": "imap", "username": "jan@example.org", \#(change)}}"#)
        }
        #expect(await test(#""host": "mail.example.org", "exclude": ["Old"]"#).status == 200)
        for other in [#""host": "evil.example""#, #""host": "mail.example.org", "port": 994"#, #""host": "mail.example.org", "security": "startTLS""#] {
            #expect(await test(other).text.contains("no_password"), "\(other)")
        }
        #expect(used.text == "mail.example.org tls")
    }

    @Test func aStoredPasswordIsNotSentToABridgeWithAnotherCertificate() async throws {
        let bench = try Bench()
        let state = try bench.state()
        var api = try bench.api(state)
        api.folders = { _, _ in [] }
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let bridge = { ServerConfig.AccountSpec(id: "p", kind: .protonBridge, username: "k@example.com", fingerprint: $0) }
        _ = try await state.putAccount(bridge(a), person: "katja", revision: await state.revision)
        try await state.setPassword("pw", account: "p", person: "katja", revision: await state.revision)
        for (pin, status) in [(a, 200), (b, 409)] {
            let body = String(decoding: try JSONEncoder().encode(DraftBody(settings: bridge(pin), password: nil)), as: UTF8.self)
            #expect(await call(api, "POST", "/v1/people/katja/accounts/p/folders", body).status == status)
        }
    }

    @Test func thePreviewCountsWhatOtherRulesWouldChange() async throws {
        let (layout, ledger) = try await PaperlessDryRunTests.archive()
        let bench = try Bench()
        let text = bench.json().replacingOccurrences(of: "\(bench.root.path)/jan\"", with: "\(layout.root.path)\"")
            .replacingOccurrences(of: "\(bench.root.path)/export", with: ledger.path)
            .replacingOccurrences(of: #""rule": "-is:junk""#, with: #""rule": "-is:list""#)
        let state = try bench.state(bench.config(text)), api = try bench.api(state)
        func preview(_ rules: String) async throws -> ExportPreview {
            let r = await call(api, "POST", "/v1/export/preview", rules)
            #expect(r.status == 200, "\(r.text)")
            return try JSONDecoder().decode(ExportPreview.self, from: Data(r.text.utf8))
        }
        let before = try await snapshot(api)
        // now: the invoice (twice the same bytes) and the old PDF
        let same = try await preview(#"{"rule": "-is:list", "extensions": ["pdf"], "minBytes": 1024}"#)
        #expect(same.complete && same.people == [ExportPreview.Person(id: "jan")])
        let wider = try await preview(#"{"extensions": ["pdf", "docx"], "minBytes": 1024}"#)
        #expect(wider.people[0].added == 2 && wider.people[0].dropped == 0)  // the newsletter's PDF and the contract
        let narrower = try await preview(#"{"rule": "-is:list", "extensions": ["pdf"], "minBytes": 15000}"#)
        #expect(narrower.people[0].added == 0 && narrower.people[0].dropped == 1)
        // what Paperless was given before does not count as more
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        try UploadStore(url: UploadStore.url(directory: ledger.path, person: "jan"))
            .append(UploadRecord(sha256: sha256Hex(typed("pdf", 25_000, seed: 7)), identity: "x", filename: "x.pdf", at: Date(), state: .created))
        #expect(try await preview(#"{"extensions": ["pdf"], "minBytes": 1024}"#).people[0].added == 0)
        #expect(await call(api, "POST", "/v1/export/preview", #"{"extensions": ["exe"], "minBytes": 1}"#).status == 422)
        #expect(try await snapshot(api) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ledger.path) == ["jan-uploads.jsonl"])  // no ledger from looking
        let config = try await state.effective()
        #expect(!ExportPreview(now: config, then: config, budget: .zero).complete)
        // a message whose copy is damaged is said, not left out in silence
        let blob = try #require(try ArchiveReader(layout: layout, readOnly: true).attachmentMessages(rule: nil, since: nil).first).primaryBlob
        let file = layout.blobs.url(for: blob)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Data("x".utf8).write(to: file)
        #expect(try await preview(#"{"extensions": ["pdf"], "minBytes": 1024}"#).people[0].unread == 1)
        // one person's unreadable archive does not end the call
        try Data("x".utf8).write(to: layout.root.appending(path: "archive.json"))
        #expect(try await preview(#"{"extensions": ["pdf"], "minBytes": 1024}"#).people == [ExportPreview.Person(id: "jan", failed: true)])
    }

    // MARK: The client

    @Test func theClientSpeaksTheAPI() async throws {
        let bench = try Bench()
        let state = try bench.state()
        var served = try bench.api(state)
        served.folders = { account, credentials in
            [AdminAPI.Folder(name: try credentials.password(for: account) ?? "-", selected: true, available: true)]
        }
        served.certificate = { _ in "ab12" }
        let api = served
        let (ports, bound) = AsyncStream.makeStream(of: Int.self)
        let task = Task {
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: AdminAPI.maxBody, bound: { bound.yield($0) }) { request in
                var r = request
                r.headers["host"] = "admin.example.ziti:8728"
                return await api.handle(r)
            }
        }
        defer { task.cancel() }
        var waiting = ports.makeAsyncIterator()
        let address = URL(string: "http://127.0.0.1:\(try #require(await waiting.next()))/")!
        let stranger = try #require(AdminClient(address: address, token: String(repeating: "x", count: 40)))
        await #expect(throws: AdminClient.Failure.refused(status: 401, code: "unauthorized", message: "bearer token not accepted")) { try await stranger.state() }
        let client = try #require(AdminClient(address: address, token: token))
        defer { stranger.close(); client.close() }
        var now = try await client.state()
        #expect(now.people.map(\.id) == ["jan", "katja"] && now.export?.rules.extensions == ["pdf"])
        let spec = ServerConfig.AccountSpec(id: "new", kind: .imap, username: "k@example.org", host: "k.example", exclude: ["Old/Ünïcode"])
        #expect(try await client.folders(for: spec, password: "typed", person: "katja").map(\.name) == ["typed"])
        #expect(try await client.certificate(for: .init(id: "p", kind: .protonBridge, username: "k@example.com"), person: "katja") == "ab12")
        let first = now.revision
        now = try await client.put(spec, person: "katja", revision: first)
        #expect(now.people[1].accounts.map(\.settings) == [spec] && now.people[1].accounts[0].password == .none)
        await #expect(throws: AdminClient.Failure.refused(status: 409, code: "stale", message: "the settings changed in the meantime — load them again")) {
            try await client.remove("new", person: "katja", revision: first)
        }
        now = try await client.setPassword("pw", account: "new", person: "katja", revision: now.revision)
        #expect(now.people[1].accounts[0].password == .stored)
        now = try await client.put(ExportRules(extensions: ["pdf", "docx"], minBytes: 5), revision: now.revision)
        #expect(now.export?.rules == ExportRules(extensions: ["pdf", "docx"], minBytes: 5))
        #expect(try await client.preview(ExportRules(extensions: ["pdf"], minBytes: 5)).people.map(\.id) == ["jan"])
        #expect(try await client.remove("new", person: "katja", revision: now.revision).people[1].accounts.isEmpty)
        try await client.fetchNow()
        await #expect(throws: AccountError.self) { try await client.remove("../x", person: "katja", revision: now.revision) }
    }

    @Test func theClientKeepsItsTokenToItself() async throws {
        let elsewhere = try LoopbackHTTPServer { _, send in _ = send(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)) }
        defer { elsewhere.stop() }
        let port = elsewhere.port
        let server = try LoopbackHTTPServer { _, send in
            _ = send(Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        defer { server.stop() }
        let client = try #require(AdminClient(address: URL(string: "http://127.0.0.1:\(server.port)")!, token: token))
        defer { client.close() }
        await #expect(throws: AdminClient.Failure.notTheAPI) { try await client.state() }
        #expect(elsewhere.requests.isEmpty)
        for bad in ["ftp://h:1", "http://u:p@h:1", "http://h:1/path", "http://h:1/?q=1", "mailto:x"] {
            #expect(AdminClient(address: URL(string: bad)!, token: token) == nil, "\(bad)")
        }
        #expect(AdminClient(address: URL(string: "http://h:1")!, token: "a\r\nb") == nil)
    }

    // MARK: The pause

    @Test(.timeLimit(.minutes(1))) func fetchNowEndsThePause() async throws {
        let trigger = RunTrigger(minimum: .milliseconds(30))
        await trigger.pause(.milliseconds(60))  // by itself
        await trigger.request()
        await trigger.pause(.seconds(3_600))  // asked for during the run
        async let paused: Void = trigger.pause(.seconds(3_600))
        try await Task.sleep(for: .milliseconds(100))
        await trigger.request()
        await paused
        let start = ContinuousClock.now  // but not without a break
        for _ in 0..<5 { await trigger.request(); await trigger.pause(.seconds(3_600)) }
        #expect(ContinuousClock.now - start >= .milliseconds(150))
    }

    @Test func itAnswersOverARealConnection() async throws {
        let bench = try Bench()
        let api = try bench.api(bench.state())
        let (ports, bound) = AsyncStream.makeStream(of: Int.self)
        let task = Task {
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: AdminAPI.maxBody, bound: { bound.yield($0) }) { request in
                var r = request
                r.headers["host"] = "admin.example.ziti:8728"  // the Ziti intercept's name
                return await api.handle(r)
            }
        }
        defer { task.cancel() }
        var waiting = ports.makeAsyncIterator()
        let port = try #require(await waiting.next())
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/state")!)
        #expect((try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode == 401)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try ServerStatus.decoder.decode(AdminSnapshot.self, from: data).people.map(\.id) == ["jan", "katja"])
    }
}
