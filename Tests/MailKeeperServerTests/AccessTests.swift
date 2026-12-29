import Foundation
import Testing
import MailKeeperHTTP
@testable import MailKeeperKit
@testable import MailKeeperServer

private let adminToken = String(repeating: "t0ken", count: 8)
private let proxySecret = String(repeating: "p", count: 32)
private let apiHost = "access.example.ziti:8729", pageHost = "mail.example.org"
private let jansToken = "device-token-of-jans-mac-0123456789"
private let katjasToken = "device-token-of-katjas-mac-01234567"
private let unknownSHA = String(repeating: "0a", count: 32)
private let nothing = sha256Hex(Data())

private func mail(_ id: String, from: String = "shop@example.org", subject: String, body: String = "Hallo") -> Data {
    Data("From: \(from)\r\nTo: jan@example.org\r\nSubject: \(subject)\r\nDate: Tue, 03 Nov 2026 10:00:00 +0100\r\nMessage-ID: <\(id)>\r\n\r\n\(body)\r\n".utf8)
}

private extension HTTPResponse {
    func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name.lowercased() }?.1 }
    var text: String { String(decoding: body, as: UTF8.self) }
    func json<T: Decodable>(_ type: T.Type) throws -> T { try ServerStatus.decoder.decode(type, from: body) }
    /// Everything a caller can tell two answers apart by.
    var visible: String { "\(status) \(headers.map { "\($0.0): \($0.1)" }) \(text)" }
}

/// jan and katja with an archive each, and what the two listeners of `access` serve.
private struct Bench {
    let root: URL
    let lines = LogLines()
    let trigger = RunTrigger()
    let config: ServerConfig
    let devices: DeviceStore
    let api: AccessAPI
    let pages: DevicePages

    init(accounts: String = "[]", archives: Bool = true) async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-access-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appending(path: "mounted"), withIntermediateDirectories: true)
        let json = """
        {"intervalSeconds": 900, "secretsDirectory": "\(root.path)/mounted", "statusFile": "\(root.path)/status.json",
         "admin": {"listen": "127.0.0.1:8100", "allowedHosts": ["admin.example.ziti:8728"], "tokenFile": "/run/a/token",
                   "keyFile": "/run/a/key", "stateDirectory": "\(root.path)/admin"},
         "mcp": {"listen": "127.0.0.1:8000", "health": "0.0.0.0:8080", "allowedHosts": ["mcp.example.ziti:8727"], "audience": "mail",
                 "jwksURL": "https://broker.example.org/jwks.json", "users": {"jan": "jan", "katja": "katja"}, "directTokenFile": "/run/a/direct",
                 "directPerson": "jan", "timeZone": "UTC",
                 "web": {"listen": "127.0.0.1:8090", "host": "\(pageHost)", "proxySecretFile": "/run/a/proxy"}},
         "access": {"listen": "127.0.0.1:8110", "pagesListen": "127.0.0.1:8111", "allowedHosts": ["Access.example.ziti:8729"], "devicesFile": "\(root.path)/devices/devices.json"},
         "people": [{"id": "jan", "archive": "\(root.path)/jan", "accounts": \(accounts)},
                    {"id": "katja", "archive": "\(root.path)/katja", "accounts": \(accounts.replacingOccurrences(of: "jan@", with: "katja@"))}]}
        """
        config = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8))
        try config.validate()
        devices = try DeviceStore(file: root.appending(path: "devices/devices.json"))
        let lines = lines
        pages = try DevicePages(store: devices, web: config.mcp!.web!, users: config.mcp!.users, proxySecret: proxySecret,
                                    timeZone: TimeZone(identifier: "UTC")!) { lines.add($0) }
        api = try AccessAPI(config: config, devices: devices, trigger: trigger) { lines.add($0) }
        guard archives else { return }
        try await fill("jan", [mail("a@example.org", subject: "Rechnung"), mail("b@example.org", subject: "Geheim")])
        try await fill("katja", [mail("k@example.org", subject: "Befund")])
    }

    func layout(_ person: String) throws -> ArchiveLayout { try ArchiveLayout.open(at: root.appending(path: person), create: true) }

    /// Under the account "parasec". Returns the mails' SHA-256.
    @discardableResult
    func fill(_ person: String, _ mails: [Data]) async throws -> [String] {
        _ = try await ArchiveWriter(layout: layout(person)).ingest(mails.map { ($0, LocationInfo(account: "parasec", mailbox: "INBOX")) })
        return mails.map(sha256Hex)
    }

    @discardableResult
    func pair(_ token: String = jansToken, person: String = "jan") async throws -> Device {
        try await devices.approve(code: try await devices.request(name: "Mac", tokenDigest: sha256Hex(Data(token.utf8))).code, person: person)
    }

    func call(_ method: String, _ path: String, token: String? = jansToken, host: String = apiHost, body: String = "",
              headers extra: [String: String] = [:]) async -> HTTPResponse {
        var headers = ["host": host].merging(extra) { $1 }
        if let token { headers["authorization"] = "Bearer \(token)" }
        return await api.handle(HTTPRequest(method: method, path: path, headers: headers, body: Data(body.utf8)))
    }

    /// The same request on the other port.
    func callPages(_ method: String, _ path: String, host: String = pageHost, body: String = "", headers: [String: String]) async -> HTTPResponse {
        await pages.handle(HTTPRequest(method: method, path: path, headers: ["host": host].merging(headers) { $1 }, body: Data(body.utf8)))
    }

    func manifest(_ token: String = jansToken) async throws -> ArchiveManifest {
        try await call("GET", "/v1/archive", token: token).json(ArchiveManifest.self)
    }

    /// A journal file written by hand, in jan's archive.
    func journal(_ name: String, _ data: Data) throws -> URL {
        let url = try layout("jan").journalURL.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    func piece(_ name: String, from: Int, sha: String) async -> HTTPResponse { await call("GET", "/v1/journal/\(name)?from=\(from)&sha=\(sha)") }
}

private func append(_ data: Data, to url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
}

/// The ways that need a token.
private let ways = [("GET", "/v1/me"), ("DELETE", "/v1/me"), ("GET", "/v1/archive"), ("GET", "/v1/journal/parasec/2026-01.jsonl?from=0"),
                    ("GET", "/v1/blobs/\(unknownSHA)"), ("POST", "/v1/fetch"), ("GET", "/v1/devices"), ("GET", "/v1/nothing"), ("GET", "/")]

@Suite("mailkeeperd: Archiv-Schnittstelle")
struct AccessTests {
    // MARK: Who may call

    @Test func pairedDeviceReadsTheManifestOfItsPersonOnly() async throws {
        let bench = try await Bench()
        try await ArchiveWriter(layout: bench.layout("jan")).setMailboxRoles(account: "parasec", [
            RemoteMailbox(name: "Spam", specialUse: [.junk]), RemoteMailbox(name: "INBOX")])
        var status = ServerStatus()
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        status.record("jan/parasec", at: time, newMessages: 2, error: nil)
        status.markRunning("jan/parasec", at: time)
        status.record("jan/zweitens", at: time, error: "LOGIN jan@example.org refused")
        status.record("katja/ihres", at: time, newMessages: 1, error: nil)
        try status.write(to: URL(fileURLWithPath: bench.config.statusFile))

        // asked for without a token, approved on the page's side
        let asked = await bench.call("POST", "/v1/devices", token: nil, body: #"{"name": "Jans Mac", "tokenDigest": "\#(sha256Hex(Data(jansToken.utf8)))"}"#)
        #expect(asked.status == 201)
        let pairing = try asked.json(AccessAPI.Pairing.self)
        #expect(pairing.url == "https://mail.example.org/geraete?code=\(pairing.code)" && pairing.protocolVersion == 1)
        #expect(pairing.code.count == 9 && pairing.expires > Date())
        let waiting = await bench.call("GET", "/v1/me")
        #expect(waiting.status == 202 && waiting.text.contains("pending"))
        #expect(await bench.call("GET", "/v1/archive").status == 401)  // asking is not reading
        let device = try await bench.devices.approve(code: pairing.code, person: "jan")
        let me = await bench.call("GET", "/v1/me")
        #expect(me.status == 200)
        #expect(try me.json(AccessAPI.Me.self) == .init(person: "jan", device: device.id, protocolVersion: 1))

        let answer = await bench.call("GET", "/v1/archive")
        #expect(answer.status == 200)
        let manifest = try answer.json(ArchiveManifest.self)
        #expect(manifest.protocolVersion == 1 && manifest.person == "jan" && manifest.messages == 2)
        #expect(manifest.bytes == Int64(mail("a@example.org", subject: "Rechnung").count + mail("b@example.org", subject: "Geheim").count))
        #expect(manifest.roles == ["parasec": ["Spam": ["junk"]]])
        #expect(manifest.accounts == [.init(id: "parasec", running: true, failing: false, lastSuccess: time),
                                      .init(id: "zweitens", running: false, failing: true, lastSuccess: nil)])
        let file = try #require(manifest.files.first)
        #expect(manifest.files.count == 1 && file.name.hasPrefix("parasec/"))
        let bytes = try Data(contentsOf: bench.layout("jan").journalURL.appending(path: file.name))
        #expect(file.size == bytes.count && file.sha256 == sha256Hex(bytes))
        #expect(!answer.text.contains("refused") && !answer.text.contains("ihres") && !answer.text.contains("katja"))

        try await bench.pair(katjasToken, person: "katja")
        let hers = try await bench.manifest(katjasToken)
        #expect(hers.person == "katja" && hers.messages == 1 && hers.accounts.map(\.id) == ["ihres"] && hers.roles.isEmpty)
    }

    @Test func anotherPersonsMailIsNotThere() async throws {
        let bench = try await Bench()
        try await bench.pair()
        try await bench.pair(katjasToken, person: "katja")
        let hers = sha256Hex(mail("k@example.org", subject: "Befund"))
        #expect(await bench.call("GET", "/v1/blobs/\(hers)", token: katjasToken).status == 200)
        let made = await bench.call("GET", "/v1/blobs/\(unknownSHA)")
        #expect(made.status == 404)
        for path in ["/v1/blobs/\(hers)", "/v1/blobs/\(hers)?from=0", "/v1/blobs/\(hers)?from=5", "/v1/blobs/x", "/v1/blobs/\(hers.uppercased())"] {
            #expect(await bench.call("GET", path).visible == made.visible, "\(path)")
        }
        // a journal of hers, too
        try await ArchiveWriter(layout: bench.layout("katja")).register(AccountInfo(id: "ihres", kind: "imap", name: "x"))
        let name = try #require(try await bench.manifest(katjasToken).files.first { $0.name.hasPrefix("ihres/") }).name
        #expect(await bench.call("GET", "/v1/journal/\(name)", token: katjasToken).status == 200)
        let month = name.split(separator: "/")[1]
        #expect(await bench.call("GET", "/v1/journal/\(name)").visible == bench.call("GET", "/v1/journal/erfunden/\(month)").visible)
    }

    @Test func theAdminTokenReadsNothing() async throws {
        let bench = try await Bench()
        try await bench.pair()
        for (method, path) in ways {
            #expect(await bench.call(method, path, token: adminToken).status == 401, "\(method) \(path)")
            #expect(await bench.call(method, path, token: nil).status == 401, "\(method) \(path)")
            #expect(await bench.call(method, path, token: nil, headers: ["authorization": "Basic \(jansToken)"]).status == 401)
        }
        #expect(await bench.devices.devices(person: nil).count == 1)
    }

    @Test func aDeviceTokenDoesNotAdminister() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let state = try AdminState(base: bench.config, settings: bench.config.admin!, secrets: ServerSecrets(mounted: bench.root.appending(path: "mounted")))
        let admin = try AdminAPI(state: state, trigger: bench.trigger, settings: bench.config.admin!, token: adminToken,
                                 statusFile: bench.config.statusFile, devices: bench.devices) { _ in }
        for (method, path) in [("GET", "/v1/state"), ("GET", "/v1/devices"), ("POST", "/v1/run"), ("PUT", "/v1/export")] {
            let r = await admin.handle(HTTPRequest(method: method, path: path, headers: ["host": "admin.example.ziti:8728", "authorization": "Bearer \(jansToken)"], body: Data()))
            #expect(r.status == 401, "\(path)")
        }
    }

    @Test func aRevokedDeviceGets401AtOnce() async throws {
        let bench = try await Bench()
        let device = try await bench.pair()
        #expect(await bench.call("GET", "/v1/archive").status == 200)
        #expect(try await bench.devices.revoke(id: device.id, person: "jan"))
        for (method, path) in ways { #expect(await bench.call(method, path).status == 401, "\(path)") }
        // or by itself, and only itself
        try await bench.pair()
        try await bench.pair(katjasToken, person: "katja")
        let gone = await bench.call("DELETE", "/v1/me")
        #expect(gone.status == 204 && gone.body.isEmpty)
        #expect(await bench.call("GET", "/v1/me").status == 401)
        #expect(await bench.call("GET", "/v1/me", token: katjasToken).status == 200)
    }

    /// The app takes a 401 for "revoked" and would give up its token.
    @Test func aStoreThatCannotWriteIsNoRevocation() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let folder = bench.root.appending(path: "devices")
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        for path in ["/v1/me", "/v1/archive", "/v1/blobs/\(unknownSHA)"] {
            let r = await bench.call("GET", path)
            #expect(r.status == 503 && !r.text.contains(bench.root.path), "\(path)")
        }
        #expect(bench.lines.all.contains { $0.contains("503") } && !bench.lines.all.joined().contains(bench.root.path))
    }

    @Test func webPagesAndForeignHostsAreRefused() async throws {
        let bench = try await Bench()
        try await bench.pair()
        #expect(await bench.call("GET", "/v1/me", host: "ACCESS.example.ziti:8729").status == 200)
        for origin in ["https://evil.example.org", "null", "https://mail.example.org"] {
            #expect(await bench.call("GET", "/v1/me", headers: ["origin": origin]).status == 403)
            #expect(await bench.call("POST", "/v1/devices", token: nil, headers: ["origin": origin]).status == 403)
        }
        for host in ["evil.example.org", "", "access.example.ziti", "access.example.ziti:1", "mail.example.org.", "127.0.0.1:8110",
                     "\(apiHost), \(pageHost)", "\(pageHost), \(apiHost)"] {
            #expect(await bench.call("GET", "/v1/me", host: host).status == 421, "\(host)")
            #expect(await bench.call("POST", "/v1/devices", token: nil, host: host).status == 421, "\(host)")
        }
    }

    /// The overlay forwards the port of the device API as it is, and the caller writes the `Host`: with the
    /// proxy's secret as well, whoever reaches that port could approve a device for anybody.
    @Test func thePortOfTheDevicesHasNoApprovalPage() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let code = try await bench.devices.request(name: "Fremd", tokenDigest: unknownSHA).code
        let signedIn = ["authorization": "Basic " + Data("x:\(proxySecret)".utf8).base64EncodedString(), "x-forwarded-preferred-username": "jan"]
        let own = signedIn.merging(["origin": "https://\(pageHost)", "content-type": "application/x-www-form-urlencoded"]) { $1 }
        for host in [apiHost, pageHost, "Mail.Example.org:443", "mail.example.org:8110", "127.0.0.1:8110"] {
            for (token, headers) in [(nil, signedIn), (nil, own), (nil, [:]), (jansToken, [:]), (jansToken, ["x-forwarded-preferred-username": "jan"])] {
                for (method, path) in [("GET", ""), ("GET", "?code=\(code)"), ("POST", "/freigeben"), ("POST", "/ablehnen"), ("POST", "/sperren")] {
                    let body = "code=\(code)&token=x"
                    let r = await bench.call(method, "/geraete" + path, token: token, host: host, body: body, headers: headers)
                    let nothing = await bench.call(method, "/gibtsnicht" + path, token: token, host: host, body: body, headers: headers)
                    #expect(r.visible == nothing.visible && r.status >= 400, "\(host) \(method) \(path)")
                }
            }
        }
        #expect(await bench.devices.devices(person: nil).count == 1)
    }

    @Test func thePortOfThePageHasNoDeviceInterface() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let signedIn = ["authorization": "Basic " + Data("x:\(proxySecret)".utf8).base64EncodedString(), "x-forwarded-preferred-username": "jan"]
        for host in [pageHost, "Mail.Example.org:443"] {
            let page = await bench.callPages("GET", "/geraete", host: host, headers: signedIn)
            #expect(page.status == 200 && page.text.contains("Deine Geräte"))
        }
        let digest = #"{"name": "Mac", "tokenDigest": "\#(unknownSHA)"}"#
        for (method, path) in ways + [("POST", "/v1/devices")] where path != "/" {
            for headers in [signedIn, ["authorization": "Bearer \(jansToken)"], [:]] {
                for host in [pageHost, apiHost] {
                    let r = await bench.callPages(method, path, host: host, body: path == "/v1/devices" ? digest : "", headers: headers)
                    let nothing = await bench.callPages(method, "/gibtsnicht", host: host, headers: headers)
                    #expect(r.visible == nothing.visible && r.status >= 400, "\(host) \(method) \(path)")
                }
            }
        }
        #expect(await bench.devices.devices(person: "jan").count == 1)
    }

    @Test func aFullPoolIsSaidAndSeen() async throws {
        let bench = try await Bench()
        func ask(_ i: Int) async -> HTTPResponse {
            await bench.call("POST", "/v1/devices", token: nil, body: #"{"name": "Geheimer Name", "tokenDigest": "\#(sha256Hex(Data("\(i)".utf8)))"}"#)
        }
        for i in 0..<10 { #expect(await ask(i).status == 201) }
        let r = await ask(10)
        #expect(r.status == 429 && r.text.contains("too_many_requests"))
        let text = bench.lines.all.joined(separator: "\n")
        #expect(bench.lines.all.last?.contains("429") == true)
        #expect(!text.contains("Geheimer") && !text.contains(sha256Hex(Data("10".utf8))))
        for i in 0..<100 { _ = await ask(100 + i) }  // and whoever has no token does not fill the log
        #expect(bench.lines.all.count <= 21)
        for bad in ["", "{}", #"{"name": "x"}"#, #"{"name": "", "tokenDigest": "\#(unknownSHA)"}"#, #"{"name": "x", "tokenDigest": "x"}"#] {
            #expect(await bench.call("POST", "/v1/devices", token: nil, body: bad).status == 422, "\(bad)")
        }
        #expect(await ask(3).status == 201)  // the same device asks again
    }

    @Test func aPairedTokenDoesNotAskAgain() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let r = await bench.call("POST", "/v1/devices", token: nil, body: #"{"name": "x", "tokenDigest": "\#(sha256Hex(Data(jansToken.utf8)))"}"#)
        #expect(r.status == 409 && r.text.contains("already_paired"))
    }

    @Test func noArchiveYetIsNoEmptyArchive() async throws {
        let bench = try await Bench(archives: false)
        try await bench.pair()
        #expect(await bench.call("GET", "/v1/archive").status == 503)
        #expect(await bench.call("GET", "/v1/blobs/\(unknownSHA)").status == 503)
        #expect(await bench.call("GET", "/v1/me").status == 200)
        try await bench.fill("jan", [mail("a@example.org", subject: "x")])
        #expect(try await bench.manifest().messages == 1)
        // a person the configuration no longer has
        try await bench.pair("former", person: "helena")
        #expect(await bench.call("GET", "/v1/archive", token: "former").status == 403)
        #expect(await bench.call("DELETE", "/v1/me", token: "former").status == 204)
    }

    // MARK: Journal

    @Test func journalPiecesAddUpToTheFile() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let line = Data((#"{"k":"seen","a":"alt","mb":"Größe \#(String(repeating: "x", count: 900))"}"# + "\n").utf8)
        var whole = Data()
        while whole.count < 9 << 20 { whole.append(line) }
        _ = try bench.journal("alt/2025-01.jsonl", whole)
        let listed = try #require(try await bench.manifest().files.first { $0.name == "alt/2025-01.jsonl" })
        #expect(listed.size == whole.count && listed.sha256 == sha256Hex(whole))
        var got = Data(), pieces = 0
        while got.count < listed.size {
            let r = await bench.piece("alt/2025-01.jsonl", from: got.count, sha: sha256Hex(got))
            try #require(r.status == 200 && !r.body.isEmpty)
            #expect(r.body.last == 0x0A && r.body.count <= 4 << 20)
            got.append(r.body)
            pieces += 1
        }
        #expect(got == whole && pieces == 3)
        let end = await bench.piece("alt/2025-01.jsonl", from: whole.count, sha: listed.sha256)
        #expect(end.status == 200 && end.body.isEmpty)
        // at the beginning there is nothing to prove
        for query in ["", "?from=0", "?from=0&sha=\(nothing)", "?sha=\(nothing)"] {
            #expect(await bench.call("GET", "/v1/journal/alt/2025-01.jsonl" + query).body.count > 4_000_000, "\(query)")
        }
    }

    /// A mail's Message-ID may be long, and JSON makes six bytes of a control character. The journal
    /// only grows: a line that is never handed out would stop every copy for good.
    @Test func aLongLineComesAlone() async throws {
        let bench = try await Bench()
        try await bench.pair()
        func line(_ count: Int) -> Data { Data(repeating: 0x78, count: count - 1) + Data([0x0A]) }
        let limit = 8 << 20
        let lines = [line(10), line(5 << 20), line(20), line(30), line(limit), line(40)]
        let whole = lines.reduce(Data(), +), name = "alt/2025-01.jsonl"
        _ = try bench.journal(name, whole)
        var pieces: [Data] = [], got = Data()
        while got.count < whole.count {
            let r = await bench.piece(name, from: got.count, sha: sha256Hex(got))
            try #require(r.status == 200 && !r.body.isEmpty)
            pieces.append(r.body)
            got.append(r.body)
        }
        #expect(got == whole)
        #expect(pieces.map(\.count) == [10, 5 << 20, 50, limit, 40])

        // longer than any answer may be: an error that says so, and no part of the line
        _ = try bench.journal(name, line(10) + line(limit + 1) + line(20))
        #expect(await bench.piece(name, from: 0, sha: nothing).body.count == 10)
        let before = bench.lines.all.count
        let r = await bench.piece(name, from: 10, sha: sha256Hex(line(10)))
        #expect(r.status == 503 && r.body.count < 1_000)
        let logged = bench.lines.all.dropFirst(before)
        #expect(logged.count == 1 && logged.first?.hasSuffix("→ 503 a journal line is longer than 8 MiB") == true)
        #expect(logged.first?.contains("alt") == false && logged.first?.contains("xxx") == false)
    }

    /// The whole way: such a mail, put into the trash.
    @Test func aMailWithAHugeMessageIDDoesNotStopACopy() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let id = String(repeating: "\u{1}", count: 720_000) + "@example.org"
        let writer = try ArchiveWriter(layout: bench.layout("jan"))
        _ = try await writer.ingest(mail(id, subject: "x"), at: LocationInfo(account: "parasec", mailbox: "INBOX"))
        #expect(try await writer.trash(["mid:<\(id)>"]) == 1)
        let file = try #require(try await bench.manifest().files.first { $0.name.hasPrefix("_archive/") })
        #expect(file.size > 4 << 20)
        let r = await bench.piece(file.name, from: 0, sha: nothing)
        #expect(r.status == 200 && sha256Hex(r.body) == file.sha256)
    }

    @Test func aTornLastLineIsHeldBack() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let whole = Data("{\"k\":\"a\"}\n{\"k\":\"b\"}\n".utf8)
        let url = try bench.journal("alt/2025-01.jsonl", whole + Data(#"{"k":"c"#.utf8))
        func listed() async throws -> ArchiveManifest.File? { try await bench.manifest().files.first { $0.name == "alt/2025-01.jsonl" } }
        #expect(try await listed() == .init(name: "alt/2025-01.jsonl", size: Int64(whole.count), sha256: sha256Hex(whole)))
        #expect(await bench.piece("alt/2025-01.jsonl", from: 0, sha: nothing).body == whole)
        #expect(await bench.piece("alt/2025-01.jsonl", from: whole.count, sha: sha256Hex(whole)).body.isEmpty)
        // finished later
        try append(Data("\"}\n".utf8), to: url)
        let now = try Data(contentsOf: url)
        #expect(try await listed()?.sha256 == sha256Hex(now))
        #expect(await bench.piece("alt/2025-01.jsonl", from: whole.count, sha: sha256Hex(whole)).body == Data("{\"k\":\"c\"}\n".utf8))
        // nothing but a torn line is nothing yet
        _ = try bench.journal("alt/2025-02.jsonl", Data("{".utf8))
        #expect(try await bench.manifest().files.map(\.name).contains("alt/2025-02.jsonl") == false)
    }

    @Test func anotherBeginningIs409() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let whole = Data("{\"k\":\"a\"}\n{\"k\":\"b\"}\n".utf8), name = "alt/2025-01.jsonl"
        _ = try bench.journal(name, whole)
        let other = await bench.piece(name, from: 10, sha: sha256Hex(Data("{\"k\":\"x\"}\n".utf8)))
        #expect(other.status == 409 && other.text.contains("diverged"))
        #expect(await bench.piece(name, from: whole.count + 10, sha: unknownSHA).status == 409)  // shorter here
        #expect(await bench.piece(name, from: 0, sha: unknownSHA).status == 409)
        #expect(await bench.piece(name, from: 10, sha: sha256Hex(whole.prefix(10))).body == whole.dropFirst(10))
        // what no copy would ask
        #expect(await bench.piece(name, from: 5, sha: sha256Hex(whole.prefix(5))).status == 400)  // not at the start of a line
        for query in ["from=-1&sha=\(nothing)", "from=x&sha=\(nothing)", "from=10", "from=10&sha=", "from=10&sha=abc", "from=1&from=2",
                      "from=99999999999999999999&sha=\(nothing)", "from=%zz"] {
            #expect(await bench.call("GET", "/v1/journal/\(name)?\(query)").status == 400, "\(query)")
        }
    }

    /// The hash is remembered; what is remembered must be the file's.
    @Test func aReplacedFileIsHashedAgain() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let name = "alt/2025-01.jsonl", first = Data("{\"k\":\"a\"}\n{\"k\":\"b\"}\n".utf8)
        let url = try bench.journal(name, first)
        func sha() async throws -> String? { try await bench.manifest().files.first { $0.name == name }?.sha256 }
        let time = Date(timeIntervalSince1970: 1_700_000_000)  // whole seconds: exactly the same for both
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        #expect(try await sha() == sha256Hex(first))
        // from a backup: same size, same time, other content
        let second = Data("{\"k\":\"a\"}\n{\"k\":\"c\"}\n".utf8), staged = bench.root.appending(path: "staged")
        try second.write(to: staged)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: staged.path)
        #expect(rename(staged.path, url.path) == 0)
        #expect(try await sha() == sha256Hex(second))
        #expect(truncate(url.path, 10) == 0)
        #expect(try await sha() == sha256Hex(second.prefix(10)))
        try append(Data("{\"k\":\"d\"}\n".utf8), to: url)
        #expect(try await sha() == sha256Hex(Data("{\"k\":\"a\"}\n{\"k\":\"d\"}\n".utf8)))
        try FileManager.default.removeItem(at: url)
        #expect(try await sha() == nil)
    }

    /// While mailkeeperd writes, everything that is handed out is a true beginning of the file.
    @Test func whatIsBeingWrittenIsReadInWholeLines() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let name = "alt/2025-01.jsonl", url = try bench.journal(name, Data("{\"n\":0}\n".utf8))
        let writer = Task.detached {
            for i in 1...400 {  // each line in two writes
                try append(Data("{\"n\":".utf8), to: url)
                try append(Data("\(i)}\n".utf8), to: url)
            }
        }
        var seen: [ArchiveManifest.File] = [], got = Data()
        for _ in 0..<60 {
            seen.append(try #require(try await bench.manifest().files.first { $0.name == name }))
            let r = await bench.piece(name, from: got.count, sha: sha256Hex(got))
            #expect(r.status == 200 && (r.body.isEmpty || r.body.last == 0x0A))
            got.append(r.body)
        }
        try await writer.value
        let whole = try Data(contentsOf: url)
        #expect(whole.starts(with: got))
        for file in seen { #expect(file.sha256 == sha256Hex(whole.prefix(Int(file.size))) && whole[Int(file.size) - 1] == 0x0A) }
    }

    @Test func namesFromThePathAreNoPath() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let name = try #require(try await bench.manifest().files.first).name
        let parts = name.split(separator: "/").map(String.init), month = parts[1]
        #expect(await bench.call("GET", "/v1/journal/\(name)").status == 200)
        #expect(await bench.call("GET", "/v1/journal/%70arasec/\(month)").status == 200)  // the same name, only escaped
        _ = try bench.journal("alt/notes.txt", Data("x\n".utf8))
        let absent = await bench.call("GET", "/v1/journal/none/\(month)")
        #expect(absent.status == 404)
        for path in ["..%2f..%2fkatja%2fjournal%2fparasec/\(month)", "..%2fjournal%2fparasec/\(month)", "parasec%2f\(month)/", "parasec/..%2fparasec%2f\(month)",
                     "parasec%00/\(month)", "parasec/\(month)%00", "%2e%2e/\(month)", "../parasec/\(month)", "./parasec/\(month)", "parasec//\(month)",
                     "/parasec/\(month)", "parasec/%zz", "parasec/", "parasec", "", "parasec/*", "alt/notes.txt", "..%2f/archive.json"] {
            let r = await bench.call("GET", "/v1/journal/\(path)")
            #expect(r.status == 404, "\(path)")
        }
        for path in ["..%2f..%2farchive.json", "%00", "", "..", "\(unknownSHA)%00", "\(unknownSHA)/x"] {
            #expect(await bench.call("GET", "/v1/blobs/\(path)").status == 404, "\(path)")
        }
    }

    // MARK: Mails

    @Test func aBigMailComesInPieces() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let filler = Data(repeating: 0x41, count: 75) + Data([0x0A])
        var big = Data("From: a@example.org\r\nSubject: big\r\nMessage-ID: <big@example.org>\r\nContent-Type: application/octet-stream; name=\"a.bin\"\r\nContent-Disposition: attachment\r\n\r\n".utf8)
        while big.count < 20 << 20 { big.append(filler) }
        let sha = try await bench.fill("jan", [big])[0]
        var got = Data(), answers = 0
        while got.count < big.count {
            let r = await bench.call("GET", "/v1/blobs/\(sha)?from=\(got.count)")
            try #require(r.status == 200 && !r.body.isEmpty)
            #expect(r.body.count <= 8 << 20 && r.header("X-Mail-Size") == "\(big.count)")
            got.append(r.body)
            answers += 1
        }
        #expect(answers == 3 && sha256Hex(got) == sha)
        // only what is known about it
        let end = await bench.call("GET", "/v1/blobs/\(sha)?from=\(big.count)")
        #expect(end.status == 200 && end.body.isEmpty && end.header("X-Mail-Size") == "\(big.count)")
        #expect(identity(end) == "mid:<big@example.org>")
        for query in ["from=\(big.count + 1)", "from=-1", "from=x"] { #expect(await bench.call("GET", "/v1/blobs/\(sha)?\(query)").status == 400) }
    }

    private func identity(_ r: HTTPResponse) -> String? {
        guard let text = r.header("X-Mail-Identity"), !text.contains(where: { "+/=".contains($0) }) else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func theIdentityIsTheIndexs() async throws {
        let bench = try await Bench()
        try await bench.pair()
        let shas = try await bench.fill("jan", [mail("same@example.org", subject: "Eins"), mail("same@example.org", from: "other@example.org", subject: "Zwei")])
        let one = await bench.call("GET", "/v1/blobs/\(shas[0])"), two = await bench.call("GET", "/v1/blobs/\(shas[1])")
        #expect(identity(one) == "mid:<same@example.org>")
        #expect(identity(two)?.hasPrefix("mid:<same@example.org>|h:") == true)
        #expect(one.header("Content-Type") == "application/octet-stream" && one.header("X-Content-Type-Options") == "nosniff")
        // here, but not in the index (yet): no guess
        let stray = try bench.layout("jan").blobs.put(mail("stray@example.org", subject: "x")).sha256
        let r = await bench.call("GET", "/v1/blobs/\(stray)")
        #expect(r.visible == (await bench.call("GET", "/v1/blobs/\(unknownSHA)")).visible)
        // and in the index, but not here
        #expect(unlink(try bench.layout("jan").blobs.url(for: shas[0]).path) == 0)
        #expect(await bench.call("GET", "/v1/blobs/\(shas[0])").visible == r.visible)
    }

    // MARK: Log

    @Test func theLogHoldsNoMail() async throws {
        let bench = try await Bench()
        let device = try await bench.pair()
        let a = mail("a@example.org", subject: "Rechnung"), b = mail("b@example.org", subject: "Geheim")
        let name = try #require(try await bench.manifest().files.first).name
        for m in [a, b] { #expect(await bench.call("GET", "/v1/blobs/\(sha256Hex(m))").body == m) }
        _ = await bench.call("GET", "/v1/blobs/\(sha256Hex(a))?from=\(a.count)")  // only its identity: not loaded again
        _ = await bench.call("GET", "/v1/blobs/\(unknownSHA)")
        #expect(await bench.piece(name, from: 3, sha: unknownSHA).status == 409)
        #expect(await bench.call("GET", "/v1/blobs/\(sha256Hex(a))?from=x").status == 400)
        #expect(await bench.call("GET", "/v1/blobs/\(sha256Hex(a))", token: "stranger").status == 401)
        #expect(await bench.call("POST", "/v1/fetch").status == 202)
        _ = try await bench.manifest()
        _ = try await bench.manifest()
        let lines = bench.lines.all
        #expect(lines.last == "access: archive device=\(device.id) mails=0 bytes=0 missing=0 → 200")
        #expect(lines.dropLast().last == "access: archive device=\(device.id) mails=2 bytes=\(a.count + b.count) missing=1 → 200")
        #expect(lines.contains("access: journal device=\(device.id) → 409 diverged"))
        #expect(lines.contains("access: fetch device=\(device.id) → 202"))
        for secret in [sha256Hex(a), sha256Hex(b), unknownSHA, "parasec", "Rechnung", "Geheim", "@example.org", ".jsonl", jansToken, "stranger",
                       device.tokenDigest, bench.root.path] {
            #expect(!lines.joined(separator: "\n").contains(secret), "\(secret)")
        }
        for _ in 0..<50 { _ = await bench.call("GET", "/v1/me", token: "x") }
        #expect(bench.lines.all.count <= lines.count + 10)
    }

    // MARK: Fetching

    @Test func fetchForOneRunsOnlyThatPerson() async throws {
        let bench = try await Bench(accounts: #"[{"id": "parasec", "kind": "imap", "username": "jan@example.org", "host": "127.0.0.1", "port": 9}]"#,
                                    archives: false)
        try await bench.pair()
        #expect(await bench.trigger.takeRequest() == [])
        #expect(await bench.call("POST", "/v1/fetch").status == 202)
        let requested = await bench.trigger.takeRequest()
        #expect(requested == ["jan"])

        let statusURL = URL(fileURLWithPath: bench.config.statusFile), before = Date(timeIntervalSince1970: 1_800_000_000)
        var status = ServerStatus()
        for key in ["jan/parasec", "katja/parasec"] { status.record(key, at: before, newMessages: 1, error: nil) }
        try status.write(to: statusURL)
        let lines = LogLines()
        #expect(await Daemon(config: bench.config) { lines.add($0) }.runOnce(only: requested) == false)
        let after = ServerStatus.load(from: statusURL)
        #expect(after.accounts["katja/parasec"] == status.accounts["katja/parasec"])
        #expect(after.accounts["jan/parasec"]?.error != nil && after.accounts["jan/parasec"]?.lastSuccess == before)
        #expect(!FileManager.default.fileExists(atPath: bench.root.appending(path: "katja").path))
        #expect(lines.all.allSatisfy { !$0.contains("katja") })
        await Daemon(config: bench.config) { _ in }.runOnce()
        #expect(ServerStatus.load(from: statusURL).accounts["katja/parasec"]?.error != nil)
    }

    @Test func requestsAddUpUntilTheyAreTaken() async throws {
        let trigger = RunTrigger(minimum: .milliseconds(1))
        await trigger.request(person: "jan")
        await trigger.request(person: "katja")
        await trigger.request(person: "jan")
        await trigger.pause(.seconds(3_600))  // asked for during a run: ends the pause, and is still there after it
        #expect(await trigger.takeRequest() == ["jan", "katja"])
        #expect(await trigger.takeRequest() == [])
        await trigger.request(person: "jan")
        await trigger.request()  // everyone, whatever else is asked for
        await trigger.request(person: "katja")
        #expect(await trigger.takeRequest() == nil)
        #expect(await trigger.takeRequest() == [])
    }

    @Test func oneImpatientPersonDoesNotHoldUpTheOthers() {
        var schedule = RunSchedule(interval: .seconds(900))
        let start = ContinuousClock.now
        #expect(schedule.next(now: start, requested: []) == .all)
        let ended = start + .seconds(100)  // the pause counts from the end of a full run, as ever
        #expect(schedule.next(now: ended, requested: []) == .wait(.seconds(900)))
        var now = ended, pause = Duration.seconds(900), runs = 0
        while true {  // asked for all the time: `RunTrigger` pauses for its minimum, each run takes 5 s
            now += min(.seconds(60), pause)
            let next = schedule.next(now: now, requested: ["jan"])
            if next == .all { break }
            #expect(next == .only(["jan"]))
            runs += 1
            now += .seconds(5)
            guard case .wait(let left) = schedule.next(now: now, requested: []), now < ended + .seconds(900) else {
                Issue.record("no full run")
                return
            }
            pause = left
        }
        #expect(now - ended == .seconds(900) && runs == 13)
        // left alone, `pause` wakes the loop when it is due, not a minute later
        #expect(schedule.next(now: now, requested: []) == .wait(.seconds(900)))
        #expect(schedule.next(now: now + .seconds(890), requested: ["jan"]) == .only(["jan"]))
        #expect(schedule.next(now: now + .seconds(895), requested: []) == .wait(.seconds(5)))
        #expect(schedule.next(now: now + .seconds(900), requested: ["jan"]) == .all)
        // everyone asked for: a full run, and the interval starts anew
        #expect(schedule.next(now: now + .seconds(901), requested: []) == .wait(.seconds(900)))
        #expect(schedule.next(now: now + .seconds(1_000), requested: nil) == .all)
        #expect(schedule.next(now: now + .seconds(1_001), requested: []) == .wait(.seconds(900)))
    }
}
