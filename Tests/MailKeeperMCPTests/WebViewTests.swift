import Foundation
import MailKeeperHTTP
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import MailKeeperKit
@testable import MailKeeperMCP
import MailKeeperServer

let webHost = "mail.dev.paranoidsecurity.de"
let pixelPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

/// An HTML mail with an inline image, a remote image, a script, a form and two attachments.
func htmlMail() -> Data {
    let html = #"<p>Hallo <b>Jan</b>, "zitiert" &amp; mehr.</p><img src="cid:logo@shop"><img src="https://tracker.test/p.gif">"#
        + #"<script>alert(1)</script><form action="https://evil.test"><input name=pw></form><a href="https://shop.test/x">Link</a>"#
    var s = "From: Shop <rechnung@shop.test>\r\nTo: Jan <jan@example.org>\r\nSubject: Ihre <Bestellung> & \"Rechnung\"\r\n"
    s += "Date: Fri, 06 Nov 2026 10:00:00 +0100\r\nMessage-ID: <h@shop.test>\r\nMIME-Version: 1.0\r\n"
    s += "Content-Type: multipart/mixed; boundary=\"m\"\r\n\r\n"
    s += "--m\r\nContent-Type: multipart/related; boundary=\"r\"\r\n\r\n"
    s += "--r\r\nContent-Type: multipart/alternative; boundary=\"a\"\r\n\r\n"
    s += "--a\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nHallo Jan, Text-Fassung.\r\n"
    s += "--a\r\nContent-Type: text/html; charset=utf-8\r\n\r\n\(html)\r\n--a--\r\n"
    s += "--r\r\nContent-Type: image/png\r\nContent-ID: <logo@shop>\r\nContent-Disposition: inline\r\nContent-Transfer-Encoding: base64\r\n\r\n"
    s += pixelPNG.base64EncodedString() + "\r\n--r--\r\n"
    s += "--m\r\nContent-Type: application/pdf; name=\"Rechnung.pdf\"\r\nContent-Transfer-Encoding: base64\r\n"
    s += "Content-Disposition: attachment; filename=\"Rechnung.pdf\"\r\n\r\n\(invoicePDF.base64EncodedString())\r\n"
    s += "--m\r\nContent-Type: text/html; name=\"seite.html\"\r\nContent-Transfer-Encoding: base64\r\n"
    s += "Content-Disposition: attachment; filename=\"seite.html\"\r\n\r\n\(Data("<script>x</script>".utf8).base64EncodedString())\r\n"
    s += "--m--\r\n"
    return Data(s.utf8)
}

/// An HTML mail with related parts (cid, type, bytes, inline?) and named attachments.
func relatedMail(id: String, html: String, related: [(cid: String, type: String, data: Data)] = [],
                 files: [(name: String, type: String, data: Data)] = []) -> Data {
    var s = "From: a@b.test\r\nTo: jan@example.org\r\nSubject: Test\r\nDate: Sat, 07 Nov 2026 10:00:00 +0100\r\n"
    s += "Message-ID: \(id)\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"m\"\r\n\r\n"
    s += "--m\r\nContent-Type: multipart/related; boundary=\"r\"\r\n\r\n"
    s += "--r\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
    s += Data(html.utf8).base64EncodedString(options: .lineLength76Characters) + "\r\n"
    for r in related {
        s += "--r\r\nContent-Type: \(r.type)\r\nContent-ID: <\(r.cid)>\r\nContent-Disposition: inline\r\nContent-Transfer-Encoding: base64\r\n\r\n"
        s += r.data.base64EncodedString(options: .lineLength76Characters) + "\r\n"
    }
    s += "--r--\r\n"
    for f in files {
        s += "--m\r\nContent-Type: \(f.type)\r\nContent-Transfer-Encoding: base64\r\n"
        s += "Content-Disposition: attachment; filename*=UTF-8''\(f.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)\r\n\r\n"
        s += f.data.base64EncodedString(options: .lineLength76Characters) + "\r\n"
    }
    return Data((s + "--m--\r\n").utf8)
}

func archive(with mails: [Data]) async throws -> [String: URL] {
    let root = tempDir()
    let jan = try ArchiveLayout.open(at: root.appending(path: "jan"), create: true)
    for m in mails { _ = try await ArchiveWriter(layout: jan).ingest(m, at: LocationInfo(account: "parasec", mailbox: "INBOX")) }
    return ["jan": root.appending(path: "jan")]
}

func frame(_ page: String) -> String? {
    guard let start = page.range(of: "srcdoc=\""), let end = page[start.upperBound...].range(of: "\"></iframe>") else { return nil }
    return String(page[start.upperBound..<end.lowerBound])
}

func webArchives() async throws -> [String: URL] {
    let (root, archives) = try await twoArchives()
    let jan = try ArchiveLayout.open(at: root.appending(path: "jan"), create: false)
    _ = try await ArchiveWriter(layout: jan).ingest(htmlMail(), at: LocationInfo(account: "parasec", mailbox: "INBOX"))
    return archives
}

let proxySecret = String(repeating: "p", count: 32)
let longID = String(repeating: "x", count: 980)  // mid:<…@y.test> ≈ 1 000 bytes, the longest identity the view takes
let proxyAuth = "Basic " + Data("jan@example.org:\(proxySecret)".utf8).base64EncodedString()

func webView(_ archives: [String: URL], lines: LockedLines = LockedLines()) throws -> MailWebView {
    try MailWebView(archives: ArchiveAccess(archives: archives), users: ["jan": "jan", "katja": "katja"], host: webHost,
                    proxySecret: proxySecret, timeZone: TimeZone(identifier: "Europe/Berlin")!, log: { lines.append($0) })
}

func webView(_ archives: [String: URL], paperless: @escaping @Sendable (String, String) -> String?) throws -> MailWebView {
    try MailWebView(archives: ArchiveAccess(archives: archives), users: ["jan": "jan", "katja": "katja"], host: webHost,
                    proxySecret: proxySecret, timeZone: TimeZone(identifier: "Europe/Berlin")!, log: { _ in }, paperlessLink: paperless)
}

func get(_ view: MailWebView, _ path: String, user: String? = "jan", host: String = webHost, method: String = "GET",
         authorization: String? = proxyAuth) async -> HTTPResponse {
    var headers = ["host": host]
    if let user { headers["x-forwarded-preferred-username"] = user }
    if let authorization { headers["authorization"] = authorization }
    return await view.handle(HTTPRequest(method: method, path: path, headers: headers, body: Data()))
}

extension HTTPResponse {
    func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name.lowercased() }?.1 }
    var text: String { String(decoding: body, as: UTF8.self) }
}

@Suite("mailkeeper-mcp: Web-Ansicht und Paperless")
struct WebViewPaperlessTests {
    @Test func theFieldsLinkIsWhatTheViewReads() {
        for identity in ["mid:<a@shop.test>", "mid:<a/b+c%2Fd;e?f#g/../x@ü.test>", "h:ab12", "sha:" + String(repeating: "f", count: 64)] {
            #expect(PaperlessLink.mail(host: webHost, identity: identity) == MailWebView.link(host: webHost, identity: identity))
        }
        #expect(PaperlessLink.shortKey("mid:<x@y>") == ShortLinks.key("mid:<x@y>"))
        // computed outside Swift (bin/paperless-quellmail-backfill.sh in homelab-gitops uses the same rule)
        #expect(PaperlessLink.mail(host: webHost, identity: "mid:<" + String(repeating: "l", count: 150) + "@shop.test>")
                == "https://mail.dev.paranoidsecurity.de/i/e1eaaf1074056d37a617779dcaaa7803")
    }

    @Test func aLongMessageIDGetsAShortLinkThatLeadsToItsMailOnlyForItsOwner() async throws {
        let id = "<" + String(repeating: "l", count: 150) + "@shop.test>"
        let identity = "mid:" + id
        let link = PaperlessLink.mail(host: webHost, identity: identity)
        #expect(link.utf8.count <= PaperlessLink.maxURL && link.contains("/i/"))
        let (root, archives) = try await twoArchives()
        let jan = try ArchiveLayout.open(at: root.appending(path: "jan"), create: false)
        _ = try await ArchiveWriter(layout: jan).ingest(relatedMail(id: id, html: "<p>lang</p>"), at: LocationInfo(account: "parasec", mailbox: "INBOX"))
        let view = try webView(archives)
        let path = String(link.dropFirst("https://\(webHost)".count))
        let r = await get(view, path)
        #expect(r.status == 302 && r.header("Location") == MailWebView.path(for: identity))
        #expect(await get(view, r.header("Location") ?? "").status == 200)
        // katja has no such mail: the same key is unknown to her
        #expect(await get(view, path, user: "katja").status == 404)
        #expect(await get(view, "/i/" + String(repeating: "0", count: 32)).status == 404)
        #expect(await get(view, "/i/ABC").status == 404)
        // a mail that comes in after the keys were built resolves at once (review S1)
        let later = "<" + String(repeating: "n", count: 150) + "@shop.test>"
        _ = try await ArchiveWriter(layout: jan).ingest(relatedMail(id: later, html: "<p>neu</p>"), at: LocationInfo(account: "parasec", mailbox: "INBOX"))
        let laterPath = String(PaperlessLink.mail(host: webHost, identity: "mid:" + later).dropFirst("https://\(webHost)".count))
        #expect(await get(view, laterPath).header("Location") == MailWebView.path(for: "mid:" + later))
    }

    @Test func theLinkIsLongUpTo200CharactersAndShortAbove() {
        // prefix 39 characters; 120 bytes of identity → 199, 121 → 201: the step across the limit
        let at200 = "mid:<" + String(repeating: "a", count: 112) + "@y>"
        let over = "mid:<" + String(repeating: "a", count: 113) + "@y>"
        #expect(MailWebView.link(host: webHost, identity: at200).utf8.count == 199)
        #expect(MailWebView.link(host: webHost, identity: over).utf8.count == 201)
        #expect(PaperlessLink.mail(host: webHost, identity: at200) == MailWebView.link(host: webHost, identity: at200))
        #expect(PaperlessLink.mail(host: webHost, identity: over).contains("/i/"))
        #expect(ShortLinks.map([at200, over], host: webHost).values.sorted() == [over])  // only those that get a short link
    }

    @Test func anAttachmentPaperlessHoldsLinksToItsDocument() async throws {
        let archives = try await archive(with: [htmlMail()])
        let pdf = sha256Hex(invoicePDF)
        let view = try webView(archives) { person, sha in
            person == "jan" && sha == pdf ? "https://paperless.dev.paranoidsecurity.de/documents/500/details" : nil
        }
        let page = await get(view, MailWebView.path(for: "mid:<h@shop.test>")).text
        #expect(page.contains(#"<a href="https://paperless.dev.paranoidsecurity.de/documents/500/details" target="_blank" rel="noopener noreferrer">in Paperless</a>"#))
        #expect(page.components(separatedBy: "in Paperless").count == 2)  // only the PDF, not seite.html
        let none = try webView(archives) { _, _ in nil }
        #expect(!(await get(none, MailWebView.path(for: "mid:<h@shop.test>")).text.contains("in Paperless")))
    }
}

@Suite("mailkeeper-mcp: Web-Ansicht")
struct WebViewTests {
    let invoice = MailWebView.path(for: "mid:<a@shop.test>")
    let htmlOne = MailWebView.path(for: "mid:<h@shop.test>")

    @Test func pathsAreBase64URLAndRoundTrip() {
        #expect(MailWebView.path(for: "mid:<a@shop.test>") == "/m/bWlkOjxhQHNob3AudGVzdD4")
        #expect(MailWebView.link(host: webHost, identity: "h:ab12") == "https://mail.dev.paranoidsecurity.de/m/aDphYjEy")
        // what proxies mangle (slash, percent, plus, semicolon, dots) never appears in the segment
        let nasty = "mid:<a/b+c%2Fd;e?f#g/../x@ü.test>"
        let segment = String(MailWebView.path(for: nasty).dropFirst(3))
        #expect(segment.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } && !segment.contains("/"))
        #expect(MailWebView.identity(fromSegment: segment) == nasty)
        // one mail, one address: padding, other alphabets and stray bits are refused
        #expect(MailWebView.identity(fromSegment: segment + "=") == nil)
        #expect(MailWebView.identity(fromSegment: "aDphYjEz") == "h:ab13" && MailWebView.identity(fromSegment: "aDphYjF") == nil)  // stray bits in the last character
        #expect(MailWebView.identity(fromSegment: "a+b/") == nil && MailWebView.identity(fromSegment: "%41") == nil)
        #expect(MailWebView.identity(fromSegment: String(repeating: "A", count: 1_404)) == nil)
        #expect(MailWebView.identity(fromSegment: MailWebView.base64url(Data([0xEF, 0xBB, 0xBF]) + Data("h:1".utf8))) == nil)  // BOM
    }

    @Test func aPlainMailShowsHeadersTextAndAttachments() async throws {
        let view = try webView(try await webArchives())
        let r = await get(view, invoice)
        #expect(r.status == 200)
        #expect(r.header("Content-Security-Policy") == MailWebView.csp)
        #expect(r.header("X-Frame-Options") == "DENY" && r.header("Referrer-Policy") == "no-referrer")
        #expect(r.text.contains("<h1>Rechnung 4711</h1>") && r.text.contains("anbei Ihre Rechnung über 42 Euro"))
        #expect(r.text.contains("<pre>") && !r.text.contains("<iframe"))
        #expect(r.text.contains("href=\"\(invoice)/a/0\" download>Rechnung 4711.pdf</a>"))
        #expect(r.text.contains("parasec/INBOX"))
    }

    @Test func htmlIsFramedSandboxedAndEscaped() async throws {
        let view = try webView(try await webArchives())
        let r = await get(view, htmlOne)
        #expect(r.status == 200)
        let page = r.text
        // subject escaped in title and heading
        #expect(page.contains("<title>Ihre &lt;Bestellung&gt; &amp; &quot;Rechnung&quot;</title>"))
        #expect(!page.contains("<Bestellung>"))
        // one sandboxed frame: popups only — no scripts, forms or same origin
        #expect(page.contains(#"sandbox="allow-popups allow-popups-to-escape-sandbox""#))
        #expect(!page.contains("allow-scripts") && !page.contains("allow-same-origin") && !page.contains("allow-forms"))
        // the frame's document stays inside its attribute: no raw quote, no raw tag of the mail
        let start = try #require(page.range(of: "srcdoc=\""))
        let rest = page[start.upperBound...]
        let end = try #require(rest.range(of: "\"></iframe>"))
        let srcdoc = String(rest[..<end.lowerBound])
        #expect(!srcdoc.contains("\"") && !srcdoc.contains("<") && !srcdoc.contains(">"))
        #expect(!page.contains("<script>alert(1)</script>"))
        // inline image embedded from the mail, the remote one left to the CSP (img-src data: only)
        #expect(srcdoc.contains("data:image/png;base64,\(pixelPNG.base64EncodedString())"))
        #expect(!srcdoc.lowercased().contains("cid:logo@shop"))
        #expect(MailWebView.csp.contains("default-src 'none'") && MailWebView.csp.contains("img-src data:;"))
        #expect(srcdoc.contains("&lt;base target=&quot;_blank&quot;&gt;"))
        // the inline image is no listed attachment; the risky one is marked
        #expect(!page.contains(">logo") && page.contains("Rechnung.pdf"))
        #expect(page.contains("seite.html") && page.contains("Vorsicht: aktiver Inhalt"))
        #expect(page.contains("?ansicht=text\">Als Text anzeigen"))
    }

    @Test func theTextViewShowsTheTextPart() async throws {
        let view = try webView(try await webArchives())
        let r = await get(view, htmlOne + "?ansicht=text")
        #expect(r.status == 200 && r.text.contains("Hallo Jan, Text-Fassung.") && !r.text.contains("<iframe"))
        #expect(r.text.contains(">Mit Formatierung anzeigen</a>"))
    }

    @Test func attachmentsAreDownloadsOnly() async throws {
        let view = try webView(try await webArchives())
        let r = await get(view, invoice + "/a/0")
        #expect(r.status == 200 && r.body == invoicePDF)
        #expect(r.header("Content-Type") == "application/octet-stream" && r.header("X-Content-Type-Options") == "nosniff")
        #expect(r.header("Content-Disposition") == "attachment; filename=\"Rechnung 4711.pdf\"; filename*=UTF-8''Rechnung%204711.pdf")
        #expect(r.header("Content-Security-Policy") == "sandbox; default-src 'none'")
        // a web page stays a download, too
        let html = try #require(await get(view, htmlOne + "/a/2").header("Content-Type"))
        #expect(html == "application/octet-stream")
        for bad in ["/a/9", "/a/-1", "/a/01", "/a/x", "/a/0/x", "/b/0"] {
            #expect(await get(view, invoice + bad).status == 404, "\(bad)")
        }
    }

    @Test func aPersonSeesOnlyTheirOwnArchive() async throws {
        let view = try webView(try await webArchives())
        let katjas = MailWebView.path(for: "mid:<k@example.org>")
        let other = await get(view, katjas)
        let missing = await get(view, MailWebView.path(for: "mid:<gibt-es-nicht@x>"))
        #expect(other.status == 404 && missing.status == 404 && other.body == missing.body)  // not yours = does not exist
        #expect(await get(view, katjas + "/a/0").status == 404)
        #expect(await get(view, katjas, user: "katja").status == 200)
        #expect(await get(view, invoice, user: "katja").status == 404)
    }

    @Test func whoAndWhereAreChecked() async throws {
        let view = try webView(try await webArchives())
        #expect(await get(view, invoice, user: nil).status == 401)
        #expect(await get(view, invoice, user: "fremd").status == 403)
        #expect(await get(view, invoice, user: "jan\r\nX: y").status == 401)
        #expect(await get(view, invoice, host: "evil.test").status == 421)
        #expect(await get(view, invoice, host: "mail.dev.paranoidsecurity.de.evil.test").status == 421)
        #expect(await get(view, invoice, host: "MAIL.dev.paranoidsecurity.de:443").status == 200)
        let post = await get(view, invoice, method: "POST")
        #expect(post.status == 405 && post.header("Allow") == "GET")
        #expect(await get(view, "/").status == 200)
        #expect(await get(view, "/m/").status == 404)
        #expect(await get(view, "/x").status == 404)
        #expect(await get(view, "/m/" + String(repeating: "a", count: 1_401)).status == 404)
    }

    @Test func onlyTheProxyGetsIn() async throws {
        let lines = LockedLines()
        let view = try webView(try await webArchives(), lines: lines)
        // a neighbour on the pod's loopback knows the header name, not the secret
        #expect(await get(view, invoice, authorization: nil).status == 401)
        #expect(await get(view, invoice, authorization: "Basic " + Data("jan:falsch-falsch-falsch-falsch-falsch".utf8).base64EncodedString()).status == 401)
        #expect(await get(view, invoice, authorization: "Bearer \(proxySecret)").status == 401)
        #expect(await get(view, invoice, authorization: "Basic " + Data(proxySecret.utf8).base64EncodedString()).status == 401)  // no colon
        #expect(await get(view, invoice, authorization: "Basic !!!").status == 401)
        #expect(await get(view, invoice, authorization: "basic " + Data("x:\(proxySecret)".utf8).base64EncodedString()).status == 200)
        #expect(lines.all.first?.hasSuffix("result=proxy_secret") == true)
        #expect(throws: (any Error).self) {
            try MailWebView(archives: ArchiveAccess(archives: [:]), users: [:], host: webHost, proxySecret: "kurz",
                            timeZone: .current, log: { _ in })
        }
    }

    @Test func errorPagesCarryThePolicy() async throws {
        let view = try webView(try await webArchives())
        for r in [await get(view, invoice, user: nil), await get(view, invoice, user: "fremd"), await get(view, "/x"),
                  await get(view, invoice, host: "evil.test"), await get(view, invoice, authorization: nil)] {
            #expect(r.header("Content-Security-Policy") == MailWebView.csp && r.header("X-Frame-Options") == "DENY", "\(r.status)")
        }
    }

    @Test func trashedMailIsNotFound() async throws {
        let archives = try await webArchives()
        let writer = try ArchiveWriter(layout: try ArchiveLayout.open(at: archives["jan"]!, create: false))
        #expect(try await writer.trash(["mid:<a@shop.test>"]) == 1)
        let view = try webView(archives)
        #expect(await get(view, invoice).status == 404)
        #expect(await get(view, invoice + "/a/0").status == 404)
    }

    @Test func theLogNamesNeitherMailNorSubject() async throws {
        let lines = LockedLines()
        let view = try webView(try await webArchives(), lines: lines)
        _ = await get(view, invoice)
        _ = await get(view, invoice + "/a/0")
        _ = await get(view, invoice, user: "fremd")
        let all = lines.all
        #expect(all.count == 3)
        #expect(all[0].hasPrefix("web: view user=jan status=200 ms=") && all[0].hasSuffix("result=ok"))
        #expect(all[1].hasPrefix("web: attachment user=jan status=200"))
        #expect(all[2].contains("user=fremd status=403") && all[2].hasSuffix("result=unknown_user"))
        #expect(!all.joined().contains("shop.test") && !all.joined().contains("Rechnung"))
    }

    @Test func deepLinksPointAtTheWebViewWhenItIsConfigured() async throws {
        let archives = try await webArchives()
        let plain = try testServer(archives: archives)
        let identity = try IdentityResolver(verifier: AssertionVerifier(audience: "mail", keys: TestSigner().keys),
                                            users: ["jan": "jan"], directToken: directToken, directPerson: "jan")
        let linked = MCPServer(identity: identity, archives: ArchiveAccess(archives: archives), summarizer: nil,
                               timeZone: TimeZone(identifier: "Europe/Berlin")!, allowedHosts: ["mcp.mail.ziti:8727"], log: { _ in },
                               webHost: webHost)
        func link(_ server: MCPServer) async throws -> String? {
            let r = try await callTool(server, "search", ["query": "4711", "type": "received"])
            return r["structuredContent"]?["card"]?["items"]?.array?.first?["deep_link"]?.string
        }
        #expect(try await link(plain) == "mid:a@shop.test")
        #expect(try await link(linked) == "https://mail.dev.paranoidsecurity.de/m/bWlkOjxhQHNob3AudGVzdD4")
    }

    @Test func aRepeatedReferenceCannotMultiplyAnImage() async throws {
        let png = pixelPNG + Data(repeating: 0, count: 100_000)  // ~133 KB as base64
        let html = String(repeating: "<img src=\"cid:a\">", count: 10_000)
        let view = try webView(try await archive(with: [relatedMail(id: "<repeat@x.test>", html: html, related: [("a", "image/png", png)])]))
        let r = await get(view, MailWebView.path(for: "mid:<repeat@x.test>"))
        #expect(r.status == 200)
        // 8 MiB of embedded bytes at most, then the references stay as they are (blocked by the CSP)
        #expect(r.body.count < 2 * MailWebView.maxInlineTotal + 1_000_000)
        let page = r.text
        let embeddedCount = page.components(separatedBy: "data:image/png;base64,").count - 1
        #expect(embeddedCount > 0 && embeddedCount <= MailWebView.maxInlineTotal / 133_000 + 1)
        #expect(page.contains("cid:a"))
    }

    @Test func theScanIsLinear() {
        // 500 000 references in ~3.5 MB: quadratic would take minutes, linear well under a second
        let html = String(repeating: "cid:x ", count: 500_000)
        let message = MIMEParser.parse(relatedMail(id: "<lin@x.test>", html: "<p>x</p>"))
        let started = ContinuousClock.now
        let framed = MailWebView.frameDocument(html, message: message)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(framed.document.hasSuffix("cid:x ") && framed.embedded.isEmpty)
    }

    @Test func referencesMatchExactlyAndOddOnesAreListed() async throws {
        let one = pixelPNG, two = pixelPNG + Data([1])
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>".utf8)
        let big = Data(repeating: 7, count: MailWebView.maxInlineImage + 1)
        let html = #"<img src="cid:logo"><img src="CID:logo2"><img src="cid:vec"><img src="cid:big"><img src="cid:"><img src="cid:logo%40x">"#
        let mail = relatedMail(id: "<odd@x.test>", html: html, related: [("logo", "image/png", one), ("logo2", "image/png", two),
                                                                   ("vec", "image/svg+xml", svg), ("big", "image/jpeg", big)])
        let view = try webView(try await archive(with: [mail]))
        let page = await get(view, MailWebView.path(for: "mid:<odd@x.test>")).text
        let doc = try #require(frame(page))
        #expect(doc.contains("data:image/png;base64,\(one.base64EncodedString())&quot;"))  // logo, ends at its delimiter
        #expect(doc.contains("data:image/png;base64,\(two.base64EncodedString())&quot;"))  // logo2 is not logo + "2"
        #expect(!doc.contains("image/svg") && doc.contains("cid:vec") && doc.contains("cid:big"))
        #expect(doc.contains("cid:&quot;") && doc.contains("cid:logo%40x"))  // empty and unknown left alone
        // the SVG and the too large image are not visible in the frame: they are listed
        #expect(page.contains("image/svg+xml · Bild aus dem Text") && page.contains("image/jpeg · Bild aus dem Text"))
        // the text view embeds nothing and lists everything
        let text = await get(view, MailWebView.path(for: "mid:<odd@x.test>") + "?ansicht=text").text
        #expect(text.components(separatedBy: "Bild aus dem Text").count - 1 == 4)
    }

    @Test func hostileHTMLStaysInsideTheFrame() async throws {
        let html = #"x"></iframe><script>alert(1)</script>&quot;><img src=x onerror=alert(2)></srcdoc><a href="/oauth2/sign_out">y</a>"#
        let view = try webView(try await archive(with: [relatedMail(id: "<evil@x.test>", html: html)]))
        let page = await get(view, MailWebView.path(for: "mid:<evil@x.test>")).text
        #expect(page.components(separatedBy: "<iframe").count == 2 && page.components(separatedBy: "</iframe>").count == 2)
        #expect(!page.contains("<script") && !page.contains("<img"))
        let doc = try #require(frame(page))
        #expect(doc.contains("&lt;/iframe&gt;&lt;script&gt;") && doc.contains("&amp;quot;&gt;"))
    }

    @Test func oversizedHTMLIsShownAsText() async throws {
        let html = "<p>" + String(repeating: "a", count: MailWebView.maxHTMLBytes) + "</p>"
        let view = try webView(try await archive(with: [relatedMail(id: "<huge@x.test>", html: html)]))
        let page = await get(view, MailWebView.path(for: "mid:<huge@x.test>")).text
        #expect(!page.contains("<iframe") && page.contains("Die Formatierung ist zu groß"))
    }

    @Test func attachmentNamesAreQuotedSafely() async throws {
        let name = "Rech\"nung; x=1\r\nü.pdf"
        let view = try webView(try await archive(with: [relatedMail(id: "<file@x.test>", html: "<p>x</p>", files: [(name, "application/pdf", invoicePDF)])]))
        let r = await get(view, MailWebView.path(for: "mid:<file@x.test>") + "/a/0")
        let disposition = try #require(r.header("Content-Disposition"))
        #expect(r.status == 200 && !disposition.contains("\r") && !disposition.contains("\n"))
        let ascii = try #require(disposition.split(separator: "\"").dropFirst().first)
        #expect(!ascii.contains(";") && !ascii.contains("\\"))
        #expect(disposition.contains("filename*=UTF-8''") && disposition.contains("%C3%BC"))
    }

    /// Over a real socket: headers as NIO joins them, the body refused, the URI as long as a link gets.
    @Test func endToEndOverLoopback() async throws {
        let archives = try await webArchives()
        let jan = try ArchiveLayout.open(at: archives["jan"]!, create: false)
        _ = try await ArchiveWriter(layout: jan).ingest(relatedMail(id: "<\(longID)@y.test>", html: "<p>lang</p>"),
                                                        at: LocationInfo(account: "parasec", mailbox: "INBOX"))
        let view = try webView(archives)
        let (ports, bound) = AsyncStream.makeStream(of: Int.self)
        let task = Task {
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: 0, maxConnections: 8, bound: { bound.yield($0) }) { request in
                await view.handle(request)
            }
        }
        defer { task.cancel() }
        var waiting = ports.makeAsyncIterator()
        let port = try #require(await waiting.next())
        func fetch(_ path: String, user: String? = "jan", host: String = webHost) async throws -> (Int, String) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.setValue(host, forHTTPHeaderField: "Host")
            request.setValue(proxyAuth, forHTTPHeaderField: "Authorization")
            if let user { request.setValue(user, forHTTPHeaderField: "X-Forwarded-Preferred-Username") }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
        }
        let (status, page) = try await fetch(invoice)
        #expect(status == 200 && page.contains("Rechnung 4711"))
        #expect(try await fetch(invoice, user: nil).0 == 401)
        // the longest Message-ID still fits into the request line and is found
        #expect(try await fetch(MailWebView.path(for: "mid:<\(longID)@y.test>")).0 == 200)
        // two user headers are joined by the server and refused
        var twice = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(invoice)")!)
        twice.setValue(webHost, forHTTPHeaderField: "Host")
        twice.setValue(proxyAuth, forHTTPHeaderField: "Authorization")
        twice.addValue("jan", forHTTPHeaderField: "X-Forwarded-Preferred-Username")
        twice.addValue("katja", forHTTPHeaderField: "X-Forwarded-Preferred-Username")
        let (_, joined) = try await URLSession.shared.data(for: twice)
        #expect((joined as! HTTPURLResponse).statusCode == 401)
        // a body is refused before the handler sees it
        var post = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(invoice)")!)
        post.httpMethod = "POST"
        post.httpBody = Data("x".utf8)
        post.setValue(webHost, forHTTPHeaderField: "Host")
        let (_, refused) = try await URLSession.shared.data(for: post)
        #expect((refused as! HTTPURLResponse).statusCode == 413)
    }
}
