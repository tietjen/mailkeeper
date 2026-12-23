import Foundation
import MailKeeperHTTP
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MailKeeperKit

/// The web view of one mail (ADR-0018): the clickable target of links from Paperless and
/// Kastelain. Read-only, like the connector, and on loopback only, behind an oauth2-proxy
/// sidecar in the same pod. The proxy logs the user in at Keycloak and passes the LLDAP name in
/// a header, which this listener believes only together with the proxy's secret (below).
///
/// A person sees only their own archive (ADR-0017 §3). Mail HTML is hostile: it is shown in a
/// sandboxed frame (no scripts, no forms, no same origin) under a CSP that loads nothing from
/// the network — inline images (`cid:`) are embedded from the mail itself, as in the app's
/// locked-down web view (ADR-0003). Attachments are only offered as downloads.
///
/// Loopback is shared by every container of the pod, so the header alone is not enough: the
/// proxy also sends a secret (`Authorization: Basic …:<secret>`, oauth2-proxy
/// `--pass-basic-auth` with `--basic-auth-password`), compared in constant time before anything
/// else is read.
public struct MailWebView: Sendable {
    /// Embedded `cid:` images: each at most this large, all together at most `maxInlineTotal`.
    static let maxInlineImage = 2 << 20
    static let maxInlineTotal = 8 << 20
    /// Larger HTML bodies are shown as text (a frame of many megabytes helps nobody).
    static let maxHTMLBytes = 4 << 20
    static let maxIdentity = 1_000
    /// base64url of `maxIdentity` bytes, rounded up.
    static let maxSegment = 1_400
    /// The parser caps the text at 1 MiB (MIMEParser.maxTextBytes); at the cap it says so.
    static let textCap = 1 << 20

    let archives: ArchiveAccess
    let users: [String: String]
    let host: String
    let userHeader: String
    let timeZone: TimeZone
    let log: @Sendable (String) -> Void
    let proxySecretDigest: [UInt8]
    /// Person and SHA-256 of an attachment → the address of its Paperless document, if any (ADR-0019).
    let paperlessLink: (@Sendable (String, String) -> String?)?
    let shortLinks: ShortLinks

    /// `users`: LLDAP name → person (the mcp section's map). `host`: the public name, without a
    /// port (`mail.dev.paranoidsecurity.de`). `userHeader`: where the proxy puts the LLDAP name.
    /// `proxySecret`: what the proxy sends as the Basic password (at least 32 characters).
    public init(archives: ArchiveAccess, users: [String: String], host: String,
                userHeader: String = "X-Forwarded-Preferred-Username", proxySecret: String, timeZone: TimeZone,
                log: @escaping @Sendable (String) -> Void, paperlessLink: (@Sendable (String, String) -> String?)? = nil) throws {
        guard proxySecret.count >= 32, !proxySecret.contains(where: { $0.isWhitespace || $0 == ":" }) else {
            throw Refusal("misconfigured", "the proxy secret must be at least 32 characters, without spaces or colons")
        }
        self.proxySecretDigest = Array(SHA256.hash(data: Data(proxySecret.utf8)))
        self.archives = archives
        self.users = users
        self.host = host.lowercased()
        self.userHeader = userHeader.lowercased()
        self.timeZone = timeZone
        self.log = log
        self.paperlessLink = paperlessLink
        self.shortLinks = ShortLinks(host: host.lowercased())
    }

    /// The path of a mail's view: `/m/<base64url of the identity>`. Not percent-encoding:
    /// Message-IDs carry `/`, `%`, `+`, `;`, and proxies and routers treat encoded slashes and
    /// dots differently (decode, clean, refuse). base64url has none of them — the link written
    /// into Paperless must survive every hop unchanged.
    public static func path(for identity: String) -> String {
        "/m/" + base64url(Data(identity.utf8))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The identity in a path segment, or nil. Only the canonical encoding is accepted (no padding,
    /// no stray bits), so one mail has exactly one address.
    static func identity(fromSegment segment: String) -> String? {
        guard !segment.isEmpty, segment.count <= maxSegment,
              segment.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" })
        else { return nil }
        var b64 = segment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), base64url(data) == segment,
              let identity = String(data: data, encoding: .utf8), Data(identity.utf8) == data,  // Darwin drops a BOM
              !identity.isEmpty, identity.utf8.count <= maxIdentity else { return nil }
        return identity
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
        // the proxy, not a neighbour on the pod's loopback: before any header is believed
        guard proxyAuthorized(request.header("authorization")) else {
            entry.result = "proxy_secret"
            return page(401, title: "Nicht angemeldet", message: "Die Anmeldung fehlt.")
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
        // "", "i", <key>: the short form a Paperless field gets for a long Message-ID — resolved in
        // the reader's own archive only, so another person's key is as unknown as a wrong one
        if parts.count == 3, parts[0] == "", parts[1] == "i", parts[2].range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil {
            entry.action = "short"
            do {
                guard let identity = try await shortLinks.resolve(parts[2], person: person, archives: archives) else {
                    entry.result = "not_found"
                    return notFound()
                }
                entry.result = "ok"
                return HTTPResponse(status: 302, headers: [("Location", Self.path(for: identity)), ("Cache-Control", "no-store"),
                                                           ("Referrer-Policy", "no-referrer"), ("Content-Length", "0")], body: Data())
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
        guard parts.count >= 3, parts[0] == "", parts[1] == "m", let identity = Self.identity(fromSegment: parts[2]) else {
            entry.result = "not_found"
            return notFound()
        }
        do {
            if parts.count == 3 {
                entry.action = "view"
                let r = try await view(person: person, identity: identity, asText: query.split(separator: "&").contains("ansicht=text"))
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

    /// `Basic base64(<user>:<secret>)`; only the secret counts (the user part is the proxy's).
    func proxyAuthorized(_ authorization: String?) -> Bool {
        guard let authorization, authorization.count < 4_096 else { return false }
        let parts = authorization.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "basic",
              let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
              let colon = decoded.lastIndex(of: UInt8(ascii: ":")) else { return false }  // the secret has none
        let got = Array(SHA256.hash(data: decoded[decoded.index(after: colon)...]))
        var diff: UInt8 = 0
        for (a, b) in zip(got, proxySecretDigest) { diff |= a ^ b }
        return diff == 0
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
        let usable = p.html.flatMap { $0.utf8.count <= Self.maxHTMLBytes ? $0 : nil }
        let framed = (asText ? nil : usable).map { Self.frameDocument($0, message: p) }
        // everything that is not visible in the frame is listed — an inline image too large, of
        // another type, or in the text view would otherwise vanish
        let listed = p.attachments.enumerated().filter { !(framed?.embedded.contains($0.offset) ?? false) }
        if !listed.isEmpty {
            html += "<section class=\"att\"><h2>Anhänge</h2><ul>"
            for (i, a) in listed {
                let name = AttachmentSafety.sanitizedFilename(a.filename, mimeType: a.mimeType)
                let risky = AttachmentSafety.isRisky(filename: name, mimeType: a.mimeType)
                html += "<li><a href=\"\(base)/a/\(i)\" download>\(Self.escape(name))</a> <span>\(Self.escape(f.size(a.size))) · \(Self.escape(a.mimeType))"
                    + (a.isInline ? " · Bild aus dem Text" : "") + "</span>"
                // inline pictures never go to Paperless — not worth decoding and hashing them
                if let paperlessLink, !a.isInline, let data = p.data(of: a), let link = paperlessLink(person, sha256Hex(data)) {
                    // the address comes from the configuration and a number — no mail content in it
                    html += " · <a href=\"\(Self.escape(link))\" target=\"_blank\" rel=\"noopener noreferrer\">in Paperless</a>"
                }
                if risky { html += " <strong class=\"warn\">Vorsicht: aktiver Inhalt — nur öffnen, wenn du die Mail erwartet hast</strong>" }
                html += "</li>"
            }
            html += "</ul></section>"
        }

        if let framed {
            html += "<nav><a href=\"\(base)?ansicht=text\">Als Text anzeigen</a> · Bilder und Inhalte aus dem Netz sind gesperrt.</nav>"
            html += "<iframe title=\"Inhalt der Mail\" sandbox=\"allow-popups allow-popups-to-escape-sandbox\" referrerpolicy=\"no-referrer\" srcdoc=\"\(Self.escape(framed.document))\"></iframe>"
        } else {
            if p.html != nil, usable != nil { html += "<nav><a href=\"\(base)\">Mit Formatierung anzeigen</a></nav>" }
            if p.html != nil, usable == nil { html += "<nav>Die Formatierung ist zu groß zum Anzeigen; hier steht der Text.</nav>" }
            html += "<pre>\(Self.escape(p.text))</pre>"
            if p.text.utf8.count >= Self.textCap { html += "<p class=\"note\">Der Text ist hier gekürzt.</p>" }
        }
        return document(200, title: subject, body: html)
    }

    struct Framed {
        var document: String
        /// Indices of the attachments shown inside the frame.
        var embedded: Set<Int>
    }

    static let embeddable: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]  // never SVG

    /// The mail's HTML as the frame's own document: no referrer, links in a new tab, inline
    /// images from the mail as `data:` URLs, nothing else. One pass over the HTML: each `cid:`
    /// reference is read up to its delimiter and matched exactly; the budget counts the bytes put
    /// INTO the document, so a reference repeated a million times cannot multiply an image.
    static func frameDocument(_ html: String, message: ParsedMessage) -> Framed {
        var byCID: [String: Int] = [:]
        for (i, a) in message.attachments.enumerated() where embeddable.contains(a.mimeType.lowercased()) {
            guard var cid = a.contentID?.trimmingCharacters(in: .whitespaces) else { continue }
            if cid.hasPrefix("<"), cid.hasSuffix(">") { cid = String(cid.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces) }
            guard !cid.isEmpty else { continue }
            if byCID[cid.lowercased()] == nil { byCID[cid.lowercased()] = i }
        }
        // Over the UTF-8 bytes: `cid:` and every delimiter are ASCII, and an ASCII byte never occurs
        // inside a multi-byte sequence, so cutting there keeps the text valid — and the scan is
        // linear on every platform, whatever Foundation's string search costs.
        let bytes = Array(html.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var budget = maxInlineTotal
        var uris: [Int: [UInt8]] = [:]
        var embedded = Set<Int>()
        let delimiters = Set("\"'()<>\\ \t\r\n;,".utf8)
        func isCID(at i: Int) -> Bool {
            i + 4 <= bytes.count && bytes[i] | 0x20 == UInt8(ascii: "c") && bytes[i + 1] | 0x20 == UInt8(ascii: "i")
                && bytes[i + 2] | 0x20 == UInt8(ascii: "d") && bytes[i + 3] == UInt8(ascii: ":")
        }
        var i = 0
        while i < bytes.count {
            guard isCID(at: i) else {
                out.append(bytes[i])
                i += 1
                continue
            }
            var end = i + 4
            while end < bytes.count, !delimiters.contains(bytes[end]) { end += 1 }
            let raw = String(decoding: bytes[(i + 4)..<end], as: UTF8.self)
            let key = (raw.removingPercentEncoding ?? raw).lowercased()  // RFC 2392: cid URLs are %-encoded
            if !key.isEmpty, let index = byCID[key] {
                let a = message.attachments[index]
                let estimate = (a.size + 2) / 3 * 4 + 32
                if uris[index] == nil, a.size <= maxInlineImage, estimate <= budget, let data = message.data(of: a),
                   data.count <= maxInlineImage {
                    uris[index] = Array("data:\(a.mimeType.lowercased());base64,\(data.base64EncodedString())".utf8)
                }
                if let uri = uris[index], uri.count <= budget {
                    out += uri
                    budget -= uri.count
                    embedded.insert(index)
                    i = end
                    continue
                }
            }
            out += bytes[i..<end]  // left as it is: the CSP blocks it
            i = end
        }
        let head = "<!doctype html><meta charset=\"utf-8\"><meta name=\"referrer\" content=\"no-referrer\">"
            + "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\"><base target=\"_blank\">"
            + "<style>body{font:15px/1.45 system-ui,sans-serif;margin:12px;word-wrap:break-word;color:#111;background:#fff}img{max-width:100%;height:auto}</style>"
        return Framed(document: head + String(decoding: out, as: UTF8.self), embedded: embedded)
    }

    func attachment(person: String, identity: String, index: Int) async throws -> HTTPResponse {
        guard let mail = try await load(person, identity), mail.parsed.attachments.indices.contains(index) else { return notFound() }
        let a = mail.parsed.attachments[index]
        guard let data = mail.parsed.data(of: a) else { return notFound() }
        let name = AttachmentSafety.sanitizedFilename(a.filename, mimeType: a.mimeType)
        let ascii = String(name.unicodeScalars.map { $0.isASCII && $0.value >= 0x20 && $0.value < 0x7F && !"\"\\;".unicodeScalars.contains($0) ? Character($0) : "_" })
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
            ("X-DNS-Prefetch-Control", "off"),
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

/// Short key → identity per person, for the mails whose long link would not fit Paperless' field
/// (only those get a short link; the rest never needs resolving). Rebuilt when the archive
/// changed — a cheap count asked on every miss, so a mail that just came in resolves at once —
/// and one build per person at a time: concurrent misses wait for it (review S1, S2).
actor ShortLinks {
    let host: String
    private var maps: [String: (signal: String, keys: [String: String])] = [:]
    private var building: [String: Task<(String, [String: String]), Error>] = [:]

    init(host: String) { self.host = host }

    func resolve(_ key: String, person: String, archives: ArchiveAccess) async throws -> String? {
        if let hit = maps[person]?.keys[key] { return hit }
        if let running = building[person] { return try await running.value.1[key] }
        let signal = try await archives.read(person) { try $0.identitiesSignal() }
        if let map = maps[person], map.signal == signal { return nil }
        if let running = building[person] { return try await running.value.1[key] }
        let host = self.host
        let task = Task { () throws -> (String, [String: String]) in
            let (signal, identities) = try await archives.read(person) { r in (try r.identitiesSignal(), try r.identities()) }
            return (signal, Self.map(identities, host: host))
        }
        building[person] = task
        defer { building[person] = nil }
        let (built, keys) = try await task.value
        maps[person] = (built, keys)
        return keys[key]
    }

    /// Only identities that get a short link and that the view can show (at most `maxIdentity`
    /// bytes); a key two of them share resolves to neither (review N1, N3).
    static func map(_ identities: [String], host: String) -> [String: String] {
        var keys: [String: String] = [:], clash = Set<String>()
        for identity in identities where identity.utf8.count <= MailWebView.maxIdentity
            && MailWebView.link(host: host, identity: identity).utf8.count > PaperlessLinkRule.maxURL {
            let k = key(identity)
            if keys[k] != nil { clash.insert(k) } else { keys[k] = identity }
        }
        for k in clash { keys[k] = nil }
        return keys
    }

    /// The same as `PaperlessLink.shortKey` (held together by a test).
    static func key(_ identity: String) -> String { String(sha256Hex(Data(identity.utf8)).prefix(32)) }
}

/// Paperless keeps a URL field in 200 characters; `PaperlessLink.maxURL` in the server says the same.
enum PaperlessLinkRule { static let maxURL = 200 }
