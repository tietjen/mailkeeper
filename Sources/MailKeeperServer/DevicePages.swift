import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MailKeeperHTTP
import MailKeeperKit

/// The page where people approve and revoke their own devices, behind the same sign-in proxy as
/// the web view of a mail:
///
///     GET  /geraete             their devices, and a field for a code
///     GET  /geraete?code=…      which device asks, with „Freigeben“ and „Ablehnen“
///     POST /geraete/freigeben   code, token
///     POST /geraete/ablehnen    code, token
///     POST /geraete/sperren     id, token
///
/// Who approves is decided by the proxy's header alone. A GET changes nothing, so a link someone
/// sends can only ask; each POST needs this page's `Origin` and a token made for exactly this
/// user, action and device.
public struct DevicePages: Sendable {
    enum Action: String { case approve, deny, revoke }

    static let maxForm = 4 << 10

    /// An answer other than the page asked for. `reason` is for the log.
    private struct Refused: Error {
        var status: Int
        var reason: String
        var title: String
        var message: String
        var allow: String?
    }

    /// What the log may name: never the code, the device's name or a token.
    private struct Entry {
        var action = "view"
        var person: String?
        var device: String?
    }

    let store: DeviceStore
    let host: String
    let userHeader: String
    let users: [String: String]
    let gate: ProxyGate
    /// Drawn at the start: a form does not outlive the process.
    let formKey = SymmetricKey(size: .bits256)
    let attempts = CodeAttempts()
    let strangers = ProbeGate()
    let timeZone: TimeZone
    let now: @Sendable () -> Date
    let log: @Sendable (String) -> Void

    /// `users`: login → person (`mcp.users`). `timeZone`: for the times shown (`mcp.timeZone`).
    public init(store: DeviceStore, web: MCPSettings.Web, users: [String: String], proxySecret: String,
                timeZone: TimeZone = .current, now: @escaping @Sendable () -> Date = Date.init,
                log: @escaping @Sendable (String) -> Void) throws {
        self.store = store
        host = web.host.lowercased()
        userHeader = web.userHeader
        self.users = users
        gate = try ProxyGate(secret: proxySecret)
        self.timeZone = timeZone
        self.now = now
        self.log = log
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        var entry = Entry(), reason = "", response: HTTPResponse
        do {
            response = try await route(request, &entry)
        } catch let refused as Refused {
            reason = " " + refused.reason
            response = page(refused.status, title: refused.title, body: "<h1>\(Self.escape(refused.title))</h1><p>\(Self.escape(refused.message))</p>"
                + (entry.person == nil ? "" : "<p><a href=\"/geraete\">Deine Geräte</a></p>"))
            if let allow = refused.allow { response.headers.append(("Allow", allow)) }
        } catch {
            reason = " \(type(of: error))"  // the type only: a message could quote a path
            response = page(500, title: "Fehler", body: "<h1>Fehler</h1><p>Das hat nicht geklappt. "
                + "Sieh bei deinen Geräten nach und versuche es später noch einmal.</p><p><a href=\"/geraete\">Deine Geräte</a></p>")
        }
        // Whoever is not signed in must not fill the log.
        if entry.person == nil ? await strangers.mayLogStranger() : (request.method != "GET" || response.status >= 400) {
            log("devices: \(entry.action)" + (entry.person.map { " person=\($0)" } ?? "") + (entry.device.map { " device=\($0)" } ?? "")
                + " → \(response.status)\(reason)")
        }
        return response
    }

    private func route(_ request: HTTPRequest, _ entry: inout Entry) async throws -> HTTPResponse {
        // DNS rebinding and stray traffic
        guard let name = request.header("host")?.lowercased(), name == host || MCPSettings.hostPort(name)?.host == host else {
            throw Refused(status: 421, reason: "bad_host", title: "Falscher Host", message: "Diese Adresse wird hier nicht bedient.")
        }
        guard gate.authorized(request.header("authorization")) else {
            throw Refused(status: 401, reason: "proxy_secret", title: "Nicht angemeldet", message: "Die Anmeldung fehlt.")
        }
        guard let user = request.header(userHeader), user.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            throw Refused(status: 401, reason: "missing_user", title: "Nicht angemeldet", message: "Die Anmeldung fehlt.")
        }
        guard let person = users[user] else {
            throw Refused(status: 403, reason: "unknown_user", title: "Kein Archiv", message: "Für dein Konto gibt es hier kein Mail-Archiv.")
        }
        entry.person = person

        let parts = request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let action: Action?
        switch parts.first {
        case "/geraete": action = nil
        case "/geraete/freigeben": action = .approve
        case "/geraete/ablehnen": action = .deny
        case "/geraete/sperren": action = .revoke
        default: throw Refused(status: 404, reason: "not_found", title: "Nicht gefunden", message: "Diese Seite gibt es nicht.")
        }
        entry.action = action?.rawValue ?? "view"
        let method = action == nil ? "GET" : "POST"
        guard request.method == method else {
            throw Refused(status: 405, reason: "method", title: "Nicht erlaubt", message: "So geht das hier nicht. Fang bei deinen Geräten an.", allow: method)
        }
        guard let action else {
            guard let query = Self.form(parts.count > 1 ? parts[1] : "") else { throw Self.unreadable }
            let code = (query["code"] ?? "").trimmingCharacters(in: .whitespaces)
            return code.isEmpty ? list(await store.devices(person: person), user: user) : try await approval(code, user: user, person: person)
        }
        try await act(action, try fields(of: request), user: user, person: person, &entry)
        return HTTPResponse(status: 303, headers: [("Location", "/geraete")] + Self.headers, body: Data())
    }

    // MARK: Actions

    private func act(_ action: Action, _ fields: [String: String], user: String, person: String, _ entry: inout Entry) async throws {
        let value = fields[action == .revoke ? "id" : "code"] ?? ""
        guard let token = Data(base64Encoded: fields["token"] ?? ""),
              HMAC<SHA256>.isValidAuthenticationCode(token, authenticating: Self.signed(user, action, value), using: formKey) else {
            throw Refused(status: 403, reason: "form_token", title: "Nicht angenommen",
                          message: "Dieses Formular gilt nicht mehr. Fang bei deinen Geräten noch einmal an.")
        }
        switch action {
        case .approve:
            entry.device = try await looking(up: person) {
                do { return try await store.approve(code: value, person: person).id } catch DeviceError.unknownCode { return nil }
            }
        case .deny:
            await store.deny(code: value)
        case .revoke:
            guard try await store.revoke(id: value, person: person) else {
                throw Refused(status: 404, reason: "unknown_device", title: "Gerät unbekannt", message: "Dieses Gerät ist nicht (mehr) freigegeben.")
            }
            entry.device = value
        }
    }

    /// The fields of a form this page sent.
    private func fields(of request: HTTPRequest) throws -> [String: String] {
        guard request.header("origin") == "https://" + host else {
            throw Refused(status: 403, reason: "origin", title: "Nicht angenommen", message: "Diese Anfrage kam nicht von dieser Seite.")
        }
        let type = request.header("content-type")?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        guard type == "application/x-www-form-urlencoded" else {
            throw Refused(status: 415, reason: "content_type", title: "Nicht angenommen", message: "Das ist kein Formular dieser Seite.")
        }
        guard request.body.count <= Self.maxForm else {
            throw Refused(status: 413, reason: "too_large", title: "Nicht angenommen", message: "Das Formular ist zu groß.")
        }
        guard let text = String(data: request.body, encoding: .utf8), let fields = Self.form(text) else { throw Self.unreadable }
        return fields
    }

    /// Runs `find`, which answers nil for a code that does not exist. Ten of those a minute, then
    /// no code is looked up for this person: any answer about one is a guess tested.
    private func looking<T: Sendable>(up person: String, _ find: () async throws -> T?) async throws -> T {
        let time = now()
        guard await attempts.begin(person, at: time) else {
            throw Refused(status: 429, reason: "too_many_codes", title: "Zu viele falsche Codes",
                          message: "Warte eine Minute und versuche es dann noch einmal.")
        }
        let found: T?
        do { found = try await find() } catch DeviceError.tooManyDevices {
            await attempts.wasRight(person, at: time)
            throw Refused(status: 409, reason: "too_many_devices", title: "Zu viele Geräte",
                          message: "Du hast schon \(DeviceStore.maxDevices) Geräte freigegeben. Sperre erst eines, das du nicht mehr brauchst.")
        } catch {
            await attempts.wasRight(person, at: time)
            throw error
        }
        guard let found else {
            throw Refused(status: 404, reason: "unknown_code", title: "Code unbekannt",
                          message: "Diesen Code gibt es nicht. Ein Code gilt fünf Minuten und nur einmal. Vergleiche ihn mit dem auf deinem Gerät.")
        }
        await attempts.wasRight(person, at: time)
        return found
    }

    func formToken(user: String, action: Action, value: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Self.signed(user, action, value), using: formKey)).base64EncodedString()
    }

    /// Neither user nor action can contain the `|`, so no two triples read the same.
    private static func signed(_ user: String, _ action: Action, _ value: String) -> Data {
        Data("\(user)|\(action.rawValue)|\(value)".utf8)
    }

    private static let unreadable = Refused(status: 400, reason: "bad_form", title: "Nicht angenommen", message: "Die Angaben sind nicht lesbar.")

    /// `a=b&c=d`; nil when it is broken or names a field twice.
    static func form(_ text: String) -> [String: String]? {
        var fields: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding }
            guard let name = parts[0], let value = parts.count > 1 ? parts[1] : "", fields.updateValue(value, forKey: name) == nil else { return nil }
        }
        return fields
    }

    // MARK: Pages

    private func list(_ devices: [Device], user: String) -> HTTPResponse {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = timeZone
        format.dateFormat = "dd.MM.yyyy, HH:mm"
        var html = "<h1>Deine Geräte</h1>"
        if devices.isEmpty {
            html += "<p>Noch ist kein Gerät freigegeben.</p>"
        } else {
            html += "<p>Diese Geräte dürfen deine Mails lesen.</p><ul>"
            for device in devices {
                let name = Self.escape(device.name)
                html += "<li><div><h2><bdi>\(name)</bdi></h2><p>Freigegeben: \(format.string(from: device.created))<br>"
                    + "Zuletzt genutzt: \(device.lastUsed.map(format.string) ?? "noch nie")</p></div>"
                    + button("Sperren", .revoke, "id", device.id, user: user, path: "sperren", label: "\(name) sperren") + "</li>"
            }
            html += "</ul>"
        }
        html += """
        <h2>Gerät freigeben</h2><form class="ask" method="get" action="/geraete"><label for="code">Code, den dein Gerät anzeigt</label>\
        <div><input id="code" name="code" required maxlength="20" placeholder="XXXX-XXXX" autocomplete="off" autocapitalize="characters" spellcheck="false">\
        <button>Weiter</button></div></form>
        """
        return page(200, title: "Deine Geräte", body: html + signedIn(user))
    }

    private func approval(_ typed: String, user: String, person: String) async throws -> HTTPResponse {
        let name = try await looking(up: person) { await store.pending(code: typed)?.name }
        let code = DeviceStore.shown(DeviceStore.typed(typed))
        return page(200, title: "Gerät freigeben", body: """
        <h1>„<bdi>\(Self.escape(name))</bdi>“ möchte deine Mails lesen.</h1>\
        <p>Gib es nur frei, wenn auf dem Gerät vor dir genau dieser Code steht: <strong class="code">\(Self.escape(code))</strong>. </p>\
        <p>Hat dir jemand diesen Link geschickt, lehne ab.</p><div class="choice">\
        \(button("Freigeben", .approve, "code", code, user: user, path: "freigeben"))\
        \(button("Ablehnen", .deny, "code", code, user: user, path: "ablehnen"))</div>
        """ + signedIn(user))
    }

    /// `label` is HTML already.
    private func button(_ title: String, _ action: Action, _ field: String, _ value: String, user: String, path: String, label: String? = nil) -> String {
        "<form method=\"post\" action=\"/geraete/\(path)\"><input type=\"hidden\" name=\"\(field)\" value=\"\(Self.escape(value))\">"
            + "<input type=\"hidden\" name=\"token\" value=\"\(formToken(user: user, action: action, value: value))\">"
            + "<button\(label.map { " aria-label=\"\($0)\"" } ?? "")>\(title)</button></form>"
    }

    private func signedIn(_ user: String) -> String { "<footer>Angemeldet als \(Self.escape(user))</footer>" }

    static let headers = [
        ("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"),
        ("X-Content-Type-Options", "nosniff"),
        ("X-Frame-Options", "DENY"),
        // Not no-referrer: a browser then sends its forms with `Origin: null`, which is refused here.
        ("Referrer-Policy", "same-origin"),
        ("Cross-Origin-Opener-Policy", "same-origin"),
        ("Cross-Origin-Resource-Policy", "same-origin"),
        ("Cache-Control", "no-store"),
    ]

    private func page(_ status: Int, title: String, body: String) -> HTTPResponse {
        let html = "<!doctype html><html lang=\"de\"><head><meta charset=\"utf-8\">"
            + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
            + "<title>\(Self.escape(title))</title><style>\(Self.style)</style></head><body>\(body)</body></html>"
        return HTTPResponse(status: status, headers: [("Content-Type", "text/html; charset=utf-8")] + Self.headers, body: Data(html.utf8))
    }

    /// `overflow:hidden` on what holds a device's name: piled-up accents must not cover the warning.
    static let style = """
    :root{color-scheme:light dark;--fg:#1a1a1a;--muted:#666;--line:#ccc;--accent:#0a5bc4}
    @media (prefers-color-scheme:dark){:root{--fg:#eee;--muted:#aaa;--line:#555;--accent:#8ab8ff}}
    *{box-sizing:border-box}body{font:17px/1.5 system-ui,sans-serif;margin:0 auto;max-width:640px;padding:24px 16px;color:var(--fg)}
    h1{font-size:1.4em;line-height:1.3;margin:0 0 12px}h2{font-size:1.05em;margin:0}h1,h2{overflow:hidden;overflow-wrap:anywhere}
    p{margin:0 0 12px}a{color:var(--accent)}ul{list-style:none;margin:0 0 32px;padding:0}
    li{display:flex;gap:16px;align-items:center;justify-content:space-between;border-top:1px solid var(--line);padding:12px 0}
    li:last-child{border-bottom:1px solid var(--line)}li div{min-width:0}li p{margin:0;color:var(--muted);font-size:.85em}
    .code{font:600 1.8em/1.4 ui-monospace,monospace;white-space:nowrap}
    button,input{font:inherit;color:inherit;border:1px solid var(--line);border-radius:8px;padding:10px 16px;min-height:44px;background:transparent}
    button{cursor:pointer;border-color:var(--accent);color:var(--accent)}.choice{display:flex;flex-wrap:wrap;gap:12px;margin:24px 0}
    .choice form{flex:1 1 140px}.choice button{width:100%;font-weight:600}
    .ask{margin:8px 0}.ask div{display:flex;gap:12px;margin-top:4px}.ask input{flex:1;min-width:0}
    footer{color:var(--muted);font-size:.85em;margin-top:32px}
    """

    /// Text for HTML: element content and double-quoted attributes.
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }
}

/// Wrong codes of the last minute, per person. An attempt counts from its start and is taken back
/// when the code was right: otherwise a burst would be through before the first answer counted.
actor CodeAttempts {
    static let limit = 10
    static let period: TimeInterval = 60
    private var recent: [String: [Date]] = [:]

    func begin(_ person: String, at time: Date) -> Bool {
        let open = (recent[person] ?? []).filter { time.timeIntervalSince($0) < Self.period }
        recent[person] = open.count < Self.limit ? open + [time] : open
        return open.count < Self.limit
    }

    func wasRight(_ person: String, at time: Date) {
        if let i = recent[person]?.firstIndex(of: time) { recent[person]?.remove(at: i) }
    }
}
