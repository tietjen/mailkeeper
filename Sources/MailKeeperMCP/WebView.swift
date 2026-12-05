import Foundation
import MailKeeperKit

/// The web view of one mail (ADR-0018): the clickable target of links from Paperless and
/// Kastelain. Read-only, like the connector, and on loopback only — an oauth2-proxy sidecar in
/// the same pod is the only way in. It logs the user in at Keycloak and passes the LLDAP name in
/// a header; this listener trusts that header because nothing else can reach it.
///
/// A person sees only their own archive (ADR-0017 §3). Mail HTML is hostile: it is shown in a
/// sandboxed frame (no scripts, no forms, no same origin) under a CSP that loads nothing from
/// the network — inline images (`cid:`) are embedded from the mail itself, as in the app's
/// locked-down web view (ADR-0003). Attachments are only offered as downloads.
public struct MailWebView: Sendable {
    /// Embedded `cid:` images: each at most this large, all together at most `maxInlineTotal`.
    static let maxInlineImage = 2 << 20
    static let maxInlineTotal = 8 << 20
    /// Larger HTML bodies are shown as text (a frame of many megabytes helps nobody).
    static let maxHTMLBytes = 4 << 20
    static let maxIdentity = 1_000
    /// The parser caps the text at 1 MiB (MIMEParser.maxTextBytes); at the cap it says so.
    static let textCap = 1 << 20

    let archives: ArchiveAccess
    let users: [String: String]
    let host: String
    let userHeader: String
    let timeZone: TimeZone
    let log: @Sendable (String) -> Void

    /// `users`: LLDAP name → person (the mcp section's map). `host`: the public name, without a
    /// port (`mail.dev.paranoidsecurity.de`). `userHeader`: where the proxy puts the LLDAP name.
    public init(archives: ArchiveAccess, users: [String: String], host: String,
                userHeader: String = "X-Forwarded-Preferred-Username", timeZone: TimeZone,
                log: @escaping @Sendable (String) -> Void) {
        self.archives = archives
        self.users = users
        self.host = host.lowercased()
        self.userHeader = userHeader.lowercased()
        self.timeZone = timeZone
        self.log = log
    }

    /// The path of a mail's view: `/m/<identity>`, every character outside the unreserved set
    /// percent-encoded (an identity is `mid:<…@…>`, `h:<hex>` or `sha:<hex>`).
    public static func path(for identity: String) -> String {
        "/m/" + encode(identity)
    }

    /// The full link, as written into Paperless and the connector's `deep_link`.
    public static func link(host: String, identity: String) -> String {
        "https://" + host + path(for: identity)
    }

    static func encode(_ s: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    // MARK: HTTP

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let started = ContinuousClock.now
        var entry = WebLogEntry(action: "-", user: request.header(userHeader))
        let response = await route(request, &entry)
        entry.ms = Int((ContinuousClock.now - started) / .milliseconds(1))
        entry.status = response.status
        log(entry.line)
        return response
    }

    private func route(_ request: HTTPRequest, _ entry: inout WebLogEntry) async -> HTTPResponse {
        // DNS rebinding and stray traffic: only the public name (the proxy passes the Host on)
        guard let rawHost = request.header("host")?.lowercased(), Self.stripPort(rawHost) == host else {
            entry.result = "bad_host"
            return page(421, title: "Falscher Host", message: "Diese Adresse wird hier nicht bedient.")
        }
        guard request.method == "GET" else {
            entry.result = "method"
            var r = page(405, title: "Nicht erlaubt", message: "Hier wird nur gelesen.")
            r.headers.append(("Allow", "GET"))
            return r
        }
        // The proxy always sets the header; without it (or with a name we do not know) nobody is let in.
        guard let user = request.header(userHeader), user.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            entry.result = "missing_user"
            return page(401, title: "Nicht angemeldet", message: "Die Anmeldung fehlt.")
        }
        guard let person = users[user] else {
            entry.result = "unknown_user"
            return page(403, title: "Kein Archiv", message: "Für dein Konto gibt es hier kein Mail-Archiv.")
        }
        let (path, query) = Self.split(request.path)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // "", "m", <identity>[, "a", <n>]
        if path == "/" {
            entry.action = "home"
            entry.result = "ok"
            return home(user: user)
        }
        guard parts.count >= 3, parts[0] == "", parts[1] == "m",
              let identity = parts[2].removingPercentEncoding, !identity.isEmpty, identity.count <= Self.maxIdentity else {
            entry.result = "not_found"
            return notFound()
        }
        do {
            if parts.count == 3 {
                entry.action = "view"
                let r = try await view(person: person, identity: identity, asText: query.contains("ansicht=text"))
                entry.result = r.status == 200 ? "ok" : "not_found"
                return r
            }
            if parts.count == 5, parts[3] == "a", let index = Int(parts[4]), index >= 0, String(index) == parts[4] {
                entry.action = "attachment"
                let r = try await attachment(person: person, identity: identity, index: index)
                entry.result = r.status == 200 ? "ok" : "not_found"
                return r
            }
            entry.result = "not_found"
            return notFound()
        } catch let refusal as Refusal {
            entry.result = refusal.code
            entry.cause = refusal.hint
            return page(503, title: "Archiv nicht lesbar", message: "Das Archiv ist gerade nicht lesbar. Bitte später noch einmal versuchen.")
        } catch {
            entry.result = "internal"
            entry.cause = cause(error)
            return page(500, title: "Fehler", message: "Die Mail konnte nicht angezeigt werden.")
        }
    }

    static func stripPort(_ host: String) -> String {
        if host.hasPrefix("[") { return host }
        guard let colon = host.lastIndex(of: ":") else { return host }
        return String(host[..<colon])
    }

    static func split(_ uri: String) -> (path: String, query: String) {
        guard let q = uri.firstIndex(of: "?") else { return (uri, "") }
        return (String(uri[..<q]), String(uri[uri.index(after: q)...]))
    }

    // MARK: Pages

    struct Loaded: @unchecked Sendable {  // values only; MIMEPart holds no references
        var detail: MessageDetail
        var parsed: ParsedMessage
    }

    private func load(_ person: String, _ identity: String) async throws -> Loaded? {
        try await archives.read(person) { reader -> Loaded? in
            guard let row = try reader.rowID(identity: identity), let detail = try reader.detail(row),
                  let parsed = try reader.parsedMessage(row) else { return nil }
            return Loaded(detail: detail, parsed: parsed)
        }
    }

    func view(person: String, identity: String, asText: Bool) async throws -> HTTPResponse {
        guard let mail = try await load(person, identity) else { return notFound() }
        let p = mail.parsed
        let f = Formats(timeZone)
        let subject = oneLine(p.subject ?? "(ohne Betreff)", 300)
        var rows: [(String, String)] = []
        if !p.from.isEmpty { rows.append(("Von", p.from.map(\.display).joined(separator: ", "))) }
        if !p.to.isEmpty { rows.append(("An", oneLine(p.to.map(\.display).joined(separator: ", "), 2_000))) }
        if !p.cc.isEmpty { rows.append(("Cc", oneLine(p.cc.map(\.display).joined(separator: ", "), 2_000))) }
        if let d = mail.detail.summary.date { rows.append(("Datum", f.minute(d))) }
        rows.append(("Ablage", mail.detail.filed.map { "\($0.account)/\($0.mailbox)" }.joined(separator: ", ")))

        var html = "<header><h1>\(Self.escape(subject))</h1><dl>"
        for (k, v) in rows { html += "<dt>\(k)</dt><dd>\(Self.escape(v))</dd>" }
        html += "</dl></header>"

        let base = Self.path(for: identity)
        let listed = p.attachments.enumerated().filter { !$0.element.isInline }
        if !listed.isEmpty {
            html += "<section class=\"att\"><h2>Anhänge</h2><ul>"
            for (i, a) in listed {
                let name = AttachmentSafety.sanitizedFilename(a.filename, mimeType: a.mimeType)
                let risky = AttachmentSafety.isRisky(filename: name, mimeType: a.mimeType)
                html += "<li><a href=\"\(base)/a/\(i)\" download>\(Self.escape(name))</a> <span>\(Self.escape(f.size(a.size))) · \(Self.escape(a.mimeType))</span>"
                if risky { html += " <strong class=\"warn\">Vorsicht: aktiver Inhalt — nur öffnen, wenn du die Mail erwartet hast</strong>" }
                html += "</li>"
            }
            html += "</ul></section>"
        }

        let usable = p.html.flatMap { $0.utf8.count <= Self.maxHTMLBytes ? $0 : nil }
        if let body = usable, !asText {
            html += "<nav><a href=\"\(base)?ansicht=text\">Als Text anzeigen</a> · Bilder und Inhalte aus dem Netz sind gesperrt.</nav>"
            let frame = Self.frameDocument(body, message: p)
            html += "<iframe title=\"Inhalt der Mail\" sandbox=\"allow-popups allow-popups-to-escape-sandbox\" referrerpolicy=\"no-referrer\" srcdoc=\"\(Self.escape(frame))\"></iframe>"
        } else {
            if p.html != nil, usable != nil { html += "<nav><a href=\"\(base)\">Mit Formatierung anzeigen</a></nav>" }
            if p.html != nil, usable == nil { html += "<nav>Die Formatierung ist zu groß zum Anzeigen; hier steht der Text.</nav>" }
            html += "<pre>\(Self.escape(p.text))</pre>"
            if p.text.utf8.count >= Self.textCap { html += "<p class=\"note\">Der Text ist hier gekürzt.</p>" }
        }
        return document(200, title: subject, body: html)
    }

    /// The mail's HTML as the frame's own document: no referrer, links in a new tab, inline
    /// images from the mail as `data:` URLs (raster images only, bounded), nothing else.
    static func frameDocument(_ html: String, message: ParsedMessage) -> String {
        var body = html
        var budget = maxInlineTotal
        for a in message.attachments {
            guard var cid = a.contentID?.trimmingCharacters(in: .whitespaces), !cid.isEmpty else { continue }
            if cid.hasPrefix("<"), cid.hasSuffix(">") { cid = String(cid.dropFirst().dropLast()) }
            let mime = a.mimeType.lowercased()
            guard ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime),
                  body.range(of: "cid:" + cid, options: .caseInsensitive) != nil,
                  let data = message.data(of: a), data.count <= maxInlineImage, data.count <= budget else { continue }
            budget -= data.count
            body = body.replacingOccurrences(of: "cid:" + cid, with: "data:\(mime);base64,\(data.base64EncodedString())",
                                             options: .caseInsensitive)
        }
        let head = "<!doctype html><meta charset=\"utf-8\"><meta name=\"referrer\" content=\"no-referrer\">"
            + "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\"><base target=\"_blank\">"
            + "<style>body{font:15px/1.45 system-ui,sans-serif;margin:12px;word-wrap:break-word;color:#111;background:#fff}img{max-width:100%;height:auto}</style>"
        return head + body
    }

    func attachment(person: String, identity: String, index: Int) async throws -> HTTPResponse {
        guard let mail = try await load(person, identity), mail.parsed.attachments.indices.contains(index) else { return notFound() }
        let a = mail.parsed.attachments[index]
        guard let data = mail.parsed.data(of: a) else { return notFound() }
        let name = AttachmentSafety.sanitizedFilename(a.filename, mimeType: a.mimeType)
        let ascii = String(name.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 && !"\"\\;".unicodeScalars.contains($0) ? Character($0) : "_" })
        // always a download, never rendered: the type is not believed, the browser must not sniff
        return HTTPResponse(status: 200, headers: [
            ("Content-Type", "application/octet-stream"),
            ("Content-Disposition", "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(Self.encode(name))"),
            ("Content-Security-Policy", "sandbox; default-src 'none'"),
            ("X-Content-Type-Options", "nosniff"),
            ("Referrer-Policy", "no-referrer"),
            ("Cross-Origin-Resource-Policy", "same-origin"),
        ], body: data)
    }

    func home(user: String) -> HTTPResponse {
        document(200, title: "Mail-Archiv", body: "<header><h1>Mail-Archiv</h1></header><p>Angemeldet als \(Self.escape(user)). "
                 + "Links auf einzelne Mails kommen aus Paperless und Kastelain; eine Suche gibt es hier nicht.</p>"
                 + "<p><a href=\"/oauth2/sign_out\">Abmelden</a></p>")
    }

    func notFound() -> HTTPResponse {
        page(404, title: "Nicht gefunden", message: "Diese Mail gibt es nicht, oder sie ist für dich nicht sichtbar.")
    }

    func page(_ status: Int, title: String, message: String) -> HTTPResponse {
        document(status, title: title, body: "<header><h1>\(Self.escape(title))</h1></header><p>\(Self.escape(message))</p>")
    }

    /// The page around everything: nothing from the network, no scripts, no framing, no forms.
    /// The frame's document inherits this policy (`srcdoc`), so a mail cannot load anything either.
    static let csp = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; "
        + "frame-ancestors 'none'; base-uri 'none'; form-action 'none'"

    func document(_ status: Int, title: String, body: String) -> HTTPResponse {
        let html = "<!doctype html><html lang=\"de\"><head><meta charset=\"utf-8\">"
            + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta name=\"referrer\" content=\"no-referrer\">"
            + "<title>\(Self.escape(title))</title><style>\(Self.style)</style></head><body>\(body)</body></html>"
        return HTTPResponse(status: status, headers: [
            ("Content-Type", "text/html; charset=utf-8"),
            ("Content-Security-Policy", Self.csp),
            ("X-Content-Type-Options", "nosniff"),
            ("X-Frame-Options", "DENY"),
            ("Referrer-Policy", "no-referrer"),
            ("Cross-Origin-Opener-Policy", "same-origin"),
            ("Cross-Origin-Resource-Policy", "same-origin"),
        ], body: Data(html.utf8))
    }

    static let style = """
    :root{color-scheme:light dark;--fg:#1a1a1a;--muted:#666;--line:#ddd;--warn:#a40000}
    @media (prefers-color-scheme:dark){:root{--fg:#eee;--muted:#aaa;--line:#444;--warn:#ff8080}}
    body{font:15px/1.45 system-ui,sans-serif;margin:0 auto;max-width:1000px;padding:16px;color:var(--fg)}
    h1{font-size:1.3em;margin:0 0 8px;overflow-wrap:anywhere}h2{font-size:1em;margin:16px 0 4px}
    dl{display:grid;grid-template-columns:max-content 1fr;gap:2px 12px;margin:0}dt{color:var(--muted)}dd{margin:0;overflow-wrap:anywhere}
    ul{margin:0;padding-left:20px}li span{color:var(--muted)}.warn{color:var(--warn);font-weight:600}
    nav{margin:12px 0;color:var(--muted)}pre{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit;border-top:1px solid var(--line);padding-top:12px}
    iframe{width:100%;height:75vh;border:1px solid var(--line);border-radius:6px;background:#fff}.note{color:var(--muted)}
    """

    /// Text for HTML: element content and double-quoted attributes.
    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}

/// One line per request, like the connector's (ADR-0017 §7): no subject, address or path —
/// the path holds the Message-ID.
struct WebLogEntry {
    var action: String
    var user: String?
    var ms = 0
    var status = 0
    var result = "-"
    var cause: String?

    var line: String {
        "web: \(LogFields.safe(action)) user=\(LogFields.safe(user)) status=\(status) ms=\(ms) result=\(LogFields.safe(result))"
            + (cause.map { " cause=\(LogFields.safe($0))" } ?? "")
    }
}
