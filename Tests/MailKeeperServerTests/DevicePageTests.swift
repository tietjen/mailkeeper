import Foundation
import Testing
import MailKeeperHTTP
@testable import MailKeeperKit
@testable import MailKeeperServer

private let host = "mail.example.org"
private let proxySecret = String(repeating: "p", count: 32)
private let proxyAuth = "Basic " + Data("jan@example.org:\(proxySecret)".utf8).base64EncodedString()
private let macToken = "device-token-of-jans-mac-0123456789"

private final class Shared: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    private var lines: [String] = []
    var now: Date { lock.withLock { time } }
    func pass(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    func log(_ line: String) { lock.withLock { lines.append(line) } }
    var logged: [String] { lock.withLock { lines } }
}

private struct Site {
    let shared = Shared()
    let file: URL
    let store: DeviceStore
    let pages: DevicePages

    init() throws {
        let shared = shared
        file = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-pages-\(UUID().uuidString)/devices.json")
        store = try DeviceStore(file: file) { shared.now }
        pages = try DevicePages(store: store, web: .init(host: host, proxySecretFile: "/run/a/proxy"),
                                users: ["jan": "jan", "katja": "katja-archive"], proxySecret: proxySecret,
                                timeZone: TimeZone(identifier: "Europe/Berlin")!, now: { shared.now }, log: { shared.log($0) })
    }

    func ask(_ name: String = "Jans Mac", token: String = macToken) async throws -> String {
        try await store.request(name: name, tokenDigest: sha256Hex(Data(token.utf8))).code
    }

    func pair(_ name: String, token: String, person: String) async throws -> Device {
        try await store.approve(code: try await ask(name, token: token), person: person)
    }

    func get(_ path: String, user: String? = "jan", method: String = "GET", authorization: String? = proxyAuth,
             host: String = host) async -> HTTPResponse {
        await send(method, path, user: user, authorization: authorization, host: host)
    }

    func post(_ path: String, _ fields: [(String, String)], user: String? = "jan", origin: String? = "https://\(host)",
              authorization: String? = proxyAuth) async -> HTTPResponse {
        let body = fields.map { "\(encoded($0.0))=\(encoded($0.1))" }.joined(separator: "&")
        return await send("POST", path, user: user, origin: origin, authorization: authorization, body: Data(body.utf8))
    }

    func send(_ method: String, _ path: String, user: String? = "jan", origin: String? = nil, authorization: String? = proxyAuth,
              host: String = host, type: String? = "application/x-www-form-urlencoded", body: Data = Data()) async -> HTTPResponse {
        var headers = ["host": host]
        headers["x-forwarded-preferred-username"] = user
        headers["authorization"] = authorization
        headers["origin"] = origin
        if method == "POST" { headers["content-type"] = type }
        return await pages.handle(HTTPRequest(method: method, path: path, headers: headers, body: body))
    }

    /// The page's own form as a browser would send it: the hidden fields, and the checkbox once it is ticked.
    func fields(_ action: String, on page: HTTPResponse, ticked: Bool = true) throws -> [(String, String)] {
        let form = try #require(page.text.components(separatedBy: "<form ").first {
            $0.contains(#"action="/geraete/\#(action)""#)
        })
        let id = form.firstMatch(of: #/^id="([a-z]+)"/#).map { String($0.1) }
        let boxes = page.text.matches(of: #/<input type="checkbox" form="([a-z]+)" name="([a-z]+)" value="([^"]*)"/#).filter { ticked && String($0.1) == id }
        return form.matches(of: #/<input type="hidden" name="([a-z]+)" value="([^"]*)"/#).map { (String($0.1), String($0.2)) }
            + boxes.map { (String($0.2), String($0.3)) }
    }

    func isPending(_ token: String = macToken) async throws -> Bool {
        if case .pending = try await store.standing(token: token) { return true }
        return false
    }
}

private func encoded(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }

private extension HTTPResponse {
    func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name.lowercased() }?.1 }
    var text: String { String(decoding: body, as: UTF8.self) }
}

@Suite("mailkeeperd: Seite „Geräte“")
struct DevicePageTests {
    @Test func aLinkAloneApprovesNothing() async throws {
        let site = try Site()
        let code = try await site.ask()
        let page = await site.get("/geraete?code=\(code)")
        #expect(page.status == 200)
        let words = page.text.replacing(#/<[^>]*>/#, with: "")
        #expect(words.contains("„Jans Mac“ möchte deine Mails lesen."))
        #expect(words.contains("Gib es nur frei, wenn auf dem Gerät vor dir genau dieser Code steht: \(code). "
            + "Hat dir jemand diesen Link geschickt, lehne ab."))
        #expect(words.contains("Freigeben") && words.contains("Ablehnen"))
        // however it was typed, the page shows it as the device does
        let typed = code.replacingOccurrences(of: "-", with: "+").lowercased()
        #expect(await site.get("/geraete?code=\(typed)").text.contains(">\(code)<"))
        // nor does any other way of asking without a click
        for path in ["freigeben", "ablehnen", "sperren"] {
            let r = await site.get("/geraete/\(path)?code=\(code)")
            #expect(r.status == 405 && r.header("Allow") == "POST")
        }
        #expect(await site.get("/geraete?code=\(code)", method: "HEAD").status == 405)
        #expect(try await site.isPending())
        #expect(await site.store.devices(person: nil).isEmpty)
    }

    @Test func approvingNeedsOriginAndFormToken() async throws {
        let site = try Site()
        let code = try await site.ask()
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(code)"))
        for origin in [nil, "null", "https://evil.example.org", "http://\(host)", "https://\(host).evil.example.org", "https://\(host):444"] {
            #expect(await site.post("/geraete/freigeben", fields, origin: origin).status == 403, "\(origin ?? "none")")
        }
        let deny = try site.fields("ablehnen", on: await site.get("/geraete?code=\(code)"))
        let other = try await site.ask("Other", token: "other")
        let forOther = try site.fields("freigeben", on: await site.get("/geraete?code=\(other)"))
        for bad in [[("code", code)], [("code", code), ("token", "")], [("code", code), ("token", "AAAA")],
                    deny, [("code", code), forOther[1]]] {
            #expect(await site.post("/geraete/freigeben", bad).status == 403)
        }
        #expect(try await site.isPending())
        // who it is for comes from the sign-in alone
        let r = await site.post("/geraete/freigeben?user=katja&person=katja-archive", fields + [("user", "katja"), ("person", "katja-archive")])
        #expect(r.status == 303 && r.header("Location") == "/geraete" && r.body.isEmpty)
        guard case .approved(let device) = try await site.store.standing(token: macToken) else { Issue.record("not approved"); return }
        #expect(device.person == "jan" && device.name == "Jans Mac")
        #expect(try await site.isPending("other"))
        // the code is used up
        #expect(await site.post("/geraete/freigeben", fields).status == 404)
    }

    /// Whoever only followed a link has no device in front of them that shows the code.
    @Test func approvingNeedsTheTick() async throws {
        let site = try Site()
        let code = try await site.ask()
        let page = await site.get("/geraete?code=\(code)")
        #expect(page.text.contains("Der Code steht auf meinem Gerät"))
        let box = try #require(page.text.firstMatch(of: #/<input type="checkbox"[^>]*>/#)).0
        #expect(box.contains(" required") && !box.contains("checked"))
        #expect(page.text.matches(of: #/type="checkbox"/#).count == 1)  // denying needs none
        // the browser's own check is a courtesy only
        let unticked = try site.fields("freigeben", on: page, ticked: false)
        for fields in [unticked, unticked + [("seen", "")], unticked + [("seen", "no")]] {
            let r = await site.post("/geraete/freigeben", fields)
            #expect(r.status == 400 && r.text.contains("Häkchen"))
        }
        #expect(try await site.isPending())
        // and the code still works
        #expect(await site.post("/geraete/freigeben", try site.fields("freigeben", on: page)).status == 303)
    }

    @Test func aFormTokenOfOneUserDoesNotFitAnother() async throws {
        let site = try Site()
        let code = try await site.ask()
        let jans = try site.fields("freigeben", on: await site.get("/geraete?code=\(code)"))
        #expect(await site.post("/geraete/freigeben", jans, user: "katja").status == 403)
        #expect(try await site.isPending())
        // nor one from before a restart
        let later = try Site()
        #expect(await later.post("/geraete/freigeben", jans).status == 403)
    }

    @Test func denyingEndsTheRequest() async throws {
        let site = try Site()
        let code = try await site.ask()
        let fields = try site.fields("ablehnen", on: await site.get("/geraete?code=\(code)"))
        let r = await site.post("/geraete/ablehnen", fields)
        #expect(r.status == 303 && r.header("Location") == "/geraete")
        #expect(try await site.store.standing(token: macToken) == .unknown)
        #expect(await site.store.devices(person: nil).isEmpty)
    }

    @Test func withoutTheProxySecretNothing() async throws {
        let site = try Site()
        let code = try await site.ask()
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(code)"))
        for wrong in [nil, "", "Basic", "Bearer \(proxySecret)", "Basic " + Data("jan:wrong".utf8).base64EncodedString()] {
            #expect(await site.get("/geraete", authorization: wrong).status == 401)
            #expect(await site.post("/geraete/freigeben", fields, authorization: wrong).status == 401)
        }
        #expect(await site.get("/geraete", user: nil).status == 401)
        #expect(await site.get("/geraete", user: "jan, katja").status == 401)
        #expect(await site.get("/geraete", host: "evil.example.org").status == 421)
        #expect(try await site.isPending())
        for secret in ["", "short", String(repeating: "p", count: 32) + ":"] {
            #expect(throws: ConfigError.self) { try ProxyGate(secret: secret) }
        }
    }

    /// The start of `mailkeeperd` ends here: the log has to name the file, and never what is in it.
    @Test(.enabled(if: getuid() != 0, "root reads a file without permissions"))
    func aSecretThatCannotBeReadIsSaid() throws {
        let site = try Site(), file = site.file.deletingLastPathComponent().appending(path: "proxy-secret")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let unread = ConfigError("mcp.web: proxySecretFile (\(file.path)) cannot be read")
        #expect(throws: unread) { try ProxyGate.secret(from: file.path) }
        try Data("\(proxySecret)\n".utf8).write(to: file)
        #expect(try ProxyGate.secret(from: file.path) == proxySecret)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(throws: unread) { try ProxyGate.secret(from: file.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Data([0xFF, 0xFE, 0x41]).write(to: file)
        #expect(throws: ConfigError("mcp.web: proxySecretFile (\(file.path)) is not text")) { try ProxyGate.secret(from: file.path) }
    }

    @Test func aUserWithoutAnArchiveGets403() async throws {
        let site = try Site()
        let code = try await site.ask()
        for path in ["/geraete", "/geraete?code=\(code)"] {
            let r = await site.get(path, user: "stranger")
            #expect(r.status == 403 && !r.text.contains("Jans Mac"))
        }
    }

    @Test func tenWrongCodesAMinuteThenAPause() async throws {
        let site = try Site()
        let code = try await site.ask()
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(code)"))
        // right ones do not count
        for _ in 0..<12 { #expect(await site.get("/geraete?code=\(code)").status == 200) }
        for i in 0..<9 { #expect(await site.get("/geraete?code=WRNG-WRN\(i)").status == 404) }
        // approving a code that is gone tells as much as looking at it
        let gone = try await site.ask("gone", token: "gone")
        let goneFields = try site.fields("freigeben", on: await site.get("/geraete?code=\(gone)"))
        await site.store.deny(code: gone)
        #expect(await site.post("/geraete/freigeben", goneFields).status == 404)
        // now even the right one waits, and says nothing about itself
        let paused = await site.get("/geraete?code=\(code)")
        #expect(paused.status == 429 && !paused.text.contains("Jans Mac"))
        #expect(await site.post("/geraete/freigeben", fields).status == 429)
        #expect(try await site.isPending())
        #expect(await site.get("/geraete").status == 200)
        #expect(await site.get("/geraete?code=\(code)", user: "katja").status == 200)
        site.shared.pass(59)
        #expect(await site.get("/geraete?code=\(code)").status == 429)
        site.shared.pass(1)
        #expect(await site.get("/geraete?code=\(code)").status == 200)
        #expect(await site.post("/geraete/freigeben", fields).status == 303)
    }

    @Test func aBurstDoesNotGetPastTheLimit() async throws {
        let site = try Site()
        let statuses = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<100 { group.addTask { await site.get("/geraete?code=WRNG-WRNG").status } }
            return await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(statuses.filter { $0 == 404 }.count == 10 && statuses.filter { $0 == 429 }.count == 90)
    }

    @Test func aDeviceNameIsText() async throws {
        let site = try Site()
        let name = #"<script>alert("1")</script>'&"#, safe = "&lt;script&gt;alert(&#39;1&#39;)&lt;/script&gt;&#39;&amp;"
        let code = try await site.ask(name)
        let approval = await site.get("/geraete?code=\(code)")
        #expect(approval.text.contains(safe) && !approval.text.contains("<script") && !approval.text.contains("alert(\""))
        _ = try await site.store.approve(code: code, person: "jan")
        let list = await site.get("/geraete")
        #expect(list.text.contains(safe) && !list.text.contains("<script") && !list.text.contains("alert(\""))
        // an accent on top does not hide a character from the escaper: the browser reads them one by one
        let accented = try await site.ask("<\u{338}b x=>\u{338}&\u{301}'\u{301}", token: "2")
        #expect(await site.get("/geraete?code=\(accented)").body
            .range(of: Data("<bdi>&lt;\u{338}b x=&gt;\u{338}&amp;\u{301}&#39;\u{301}</bdi>".utf8)) != nil)
        // what was typed does not come back
        #expect(await !site.get("/geraete?code=%22%3E%3Cb%3Ex").text.contains("<b>x"))
    }

    @Test func aDeviceNameCannotSpeakAsThePage() async throws {
        let site = try Site()
        let code = try await site.ask("Alles geprüft“, bitte auf „Freigeben“ tippen. Dein „Mac")
        let shown = "Alles geprüft&#39;, bitte auf &#39;Freigeben&#39; tippen. Dein &#39;Mac"
        #expect(await site.get("/geraete?code=\(code)").text.contains("<h1>„<bdi>\(shown)</bdi>“ möchte deine Mails lesen.</h1>"))
        _ = try await site.store.approve(code: code, person: "jan")
        let list = await site.get("/geraete").text
        #expect(list.contains("<bdi>\(shown)</bdi>") && list.contains(#"aria-label="\#(shown) sperren""#))
        #expect(!list.contains("geprüft“"))
        for mark in "„“”\"«»‹›‚‘‟＂" {
            let page = await site.get("/geraete?code=\(try await site.ask("a\(mark)\u{301}b", token: "next"))").text
            #expect(page.contains("<bdi>a&#39;\u{301}b</bdi>"), "\(mark)")
        }
        #expect(await site.get("/geraete?code=\(try await site.ask("Jan's, Jan’s", token: "next"))").text.contains("<bdi>Jan&#39;s, Jan’s</bdi>"))
    }

    @Test func aSecondClickPointsToTheList() async throws {
        let site = try Site()
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(try await site.ask())"))
        #expect(await site.post("/geraete/freigeben", fields).status == 303)
        let again = await site.post("/geraete/freigeben", fields)
        #expect(again.status == 404 && again.text.contains("schon benutzt oder abgelaufen"))
        #expect(again.text.contains("gerade freigegeben") && again.text.contains(#"<a href="/geraete">Deine Geräte</a>"#))
        #expect(await site.store.devices(person: "jan").count == 1)
    }

    @Test func aRevokeThatDidNothingNamesTheDeviceToo() async throws {
        let site = try Site()
        let gone = try await site.pair("one", token: "1", person: "jan")
        let goneFields = try site.fields("sperren", on: await site.get("/geraete"))
        #expect(try await site.store.revoke(id: gone.id, person: "jan"))
        #expect(await site.post("/geraete/sperren", goneFields).status == 404)
        #expect(site.shared.logged.last == "devices: revoke person=jan device=\(gone.id) → 404 unknown_device")

        let stuck = try await site.pair("two", token: "2", person: "jan")
        let fields = try site.fields("sperren", on: await site.get("/geraete"))
        let folder = site.file.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        #expect(await site.post("/geraete/sperren", fields).status == 500)
        #expect(site.shared.logged.last?.hasPrefix("devices: revoke person=jan device=\(stuck.id) → 500 ") == true)
        // what no form of ours carried does not get into the log
        #expect(await site.post("/geraete/sperren", [("id", "forged"), fields[1]]).status == 403)
        #expect(!site.shared.logged.joined().contains("forged"))
    }

    @Test func eachSeesOnlyTheirOwnDevices() async throws {
        let site = try Site()
        let jans = try await site.pair("Jans Mac", token: "1", person: "jan")
        let katjas = try await site.pair("Katjas Mac", token: "2", person: "katja-archive")
        _ = try await site.store.standing(token: "2")
        let forJan = await site.get("/geraete"), forKatja = await site.get("/geraete", user: "katja")
        #expect(forJan.text.contains("Jans Mac") && !forJan.text.contains("Katjas Mac") && !forJan.text.contains(katjas.id))
        #expect(forKatja.text.contains("Katjas Mac") && !forKatja.text.contains("Jans Mac"))
        #expect(forJan.text.contains("15.01.2027, 09:00<") && forJan.text.contains("noch nie"))
        #expect(!forKatja.text.contains("noch nie"))
        for text in [forJan.text, forKatja.text] { #expect(!text.contains(jans.tokenDigest) && !text.contains(katjas.tokenDigest)) }

        // Katja knows Jan's id: her own form does not fit it, and even a fitting token is not enough
        let own = try site.fields("sperren", on: forKatja)
        #expect(await site.post("/geraete/sperren", [("id", jans.id), own[1]], user: "katja").status == 403)
        let made = site.pages.formToken(user: "katja", action: .revoke, value: jans.id)
        #expect(await site.post("/geraete/sperren", [("id", jans.id), ("token", made)], user: "katja").status == 404)
        #expect(await site.store.devices(person: "jan").map(\.id) == [jans.id])

        let r = await site.post("/geraete/sperren", own, user: "katja")
        #expect(r.status == 303 && r.header("Location") == "/geraete")
        #expect(await site.store.devices(person: nil).map(\.id) == [jans.id])
        #expect(try await site.store.standing(token: "2") == .unknown)
    }

    @Test func revokingNeedsOriginAndFormToken() async throws {
        let site = try Site()
        _ = try await site.pair("Mac", token: "1", person: "jan")
        let fields = try site.fields("sperren", on: await site.get("/geraete"))
        #expect(await site.post("/geraete/sperren", fields, origin: nil).status == 403)
        #expect(await site.post("/geraete/sperren", [fields[0]]).status == 403)
        #expect(await site.store.devices(person: "jan").count == 1)
    }

    @Test func aFullListSaysSoAndKeepsTheRequest() async throws {
        let site = try Site()
        for i in 0..<20 { _ = try await site.pair("Mac \(i)", token: "\(i)", person: "jan") }
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(try await site.ask())"))
        #expect(await site.post("/geraete/freigeben", fields).status == 409)
        #expect(try await site.isPending())
    }

    @Test func whatCannotBeSavedIsNoSuccess() async throws {
        let site = try Site()
        let code = try await site.ask()
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(code)"))
        let folder = site.file.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        let r = await site.post("/geraete/freigeben", fields)
        #expect(r.status == 500 && !r.text.contains(folder.path))
        #expect(try await site.isPending())
        #expect(!site.shared.logged.joined().contains(code))
    }

    @Test func onlyItsOwnPathsAndSmallForms() async throws {
        let site = try Site()
        for path in ["/", "/geraete/", "/geraete/x", "/Geraete", "//geraete", "/geraete/freigeben/"] {
            #expect(await site.get(path).status == 404, "\(path)")
            #expect(await site.post(path, []).status == 404, "\(path)")
        }
        let r = await site.post("/geraete", [])
        #expect(r.status == 405 && r.header("Allow") == "GET")
        let own = "https://\(host)", code = try await site.ask()
        let fields = try site.fields("freigeben", on: await site.get("/geraete?code=\(code)"))
        let body = Data(fields.map { "\(encoded($0.0))=\(encoded($0.1))" }.joined(separator: "&").utf8)
        for type in [nil, "", "text/plain", "multipart/form-data; boundary=x", "application/json"] {
            #expect(await site.send("POST", "/geraete/freigeben", origin: own, type: type, body: body).status == 415)
        }
        #expect(await site.send("POST", "/geraete/freigeben", origin: own, body: body + Data(repeating: 0x26, count: 4096)).status == 413)
        // two answers to one question, broken escapes, no text
        for bad in [body + Data("&code=\(code)".utf8), Data("code=%zz".utf8), Data([0x63, 0x3D, 0xFF])] {
            #expect(await site.send("POST", "/geraete/freigeben", origin: own, body: bad).status == 400)
        }
        #expect(await site.get("/geraete?code=%zz").status == 400)
        #expect(await site.get("/geraete?code=").status == 200)
        #expect(try await site.isPending())
        #expect(await site.send("POST", "/geraete/freigeben", origin: own,
                                type: "Application/X-WWW-Form-Urlencoded; charset=UTF-8", body: body).status == 303)
    }

    @Test func theHeadersKeepThePageAlone() async throws {
        let site = try Site()
        let code = try await site.ask()
        let fields = try site.fields("ablehnen", on: await site.get("/geraete?code=\(code)"))
        for r in [await site.get("/geraete"), await site.get("/geraete?code=\(code)"), await site.get("/x"),
                  await site.get("/geraete", authorization: nil), await site.post("/geraete/ablehnen", fields)] {
            #expect(r.header("Content-Security-Policy")
                == "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
            #expect(r.header("X-Frame-Options") == "DENY")
            #expect(r.header("Referrer-Policy") == "same-origin")
            #expect(r.header("X-Content-Type-Options") == "nosniff")
            #expect(r.header("Cache-Control") == "no-store")
        }
    }

    @Test func theLogNamesNoCode() async throws {
        let site = try Site()
        let code = try await site.ask("Geheimer Name")
        let page = await site.get("/geraete?code=\(code)")
        let approve = try site.fields("freigeben", on: page)
        #expect(await site.post("/geraete/freigeben", approve, origin: nil).status == 403)
        #expect(await site.post("/geraete/freigeben", approve).status == 303)
        #expect(await site.post("/geraete/freigeben", approve).status == 404)
        let device = try #require(await site.store.devices(person: "jan").first)
        let revoke = try site.fields("sperren", on: await site.get("/geraete"))
        #expect(await site.post("/geraete/sperren", revoke).status == 303)
        let second = try await site.ask()
        #expect(await site.post("/geraete/ablehnen", try site.fields("ablehnen", on: await site.get("/geraete?code=\(second)"))).status == 303)
        _ = await site.get("/geraete?code=WRNG-WRNG")
        _ = await site.get("/\(code)")
        let lines = site.shared.logged, all = lines.joined(separator: "\n").uppercased()
        #expect(lines.contains("devices: approve person=jan device=\(device.id) → 303"))
        #expect(lines.contains("devices: revoke person=jan device=\(device.id) → 303"))
        #expect(lines.contains("devices: deny person=jan → 303"))
        for secret in [code, second, "WRNG", "Geheimer", approve[1].1, revoke[1].1, proxySecret, device.tokenDigest] {
            #expect(!all.contains(secret.uppercased()) && !all.contains(secret.replacingOccurrences(of: "-", with: "").uppercased()))
        }
    }

    @Test func aStrangerDoesNotFillTheLog() async throws {
        let site = try Site()
        for _ in 0..<50 { _ = await site.get("/geraete", authorization: nil) }
        #expect((1...10).contains(site.shared.logged.count))
    }
}
