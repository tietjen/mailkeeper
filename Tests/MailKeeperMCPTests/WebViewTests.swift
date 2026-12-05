import Foundation
import Testing
@testable import MailKeeperKit
@testable import MailKeeperMCP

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

func webArchives() async throws -> [String: URL] {
    let (root, archives) = try await twoArchives()
    let jan = try ArchiveLayout.open(at: root.appending(path: "jan"), create: false)
    _ = try await ArchiveWriter(layout: jan).ingest(htmlMail(), at: LocationInfo(account: "parasec", mailbox: "INBOX"))
    return archives
}

func webView(_ archives: [String: URL], lines: LockedLines = LockedLines()) -> MailWebView {
    MailWebView(archives: ArchiveAccess(archives: archives), users: ["jan": "jan", "katja": "katja"], host: webHost,
                timeZone: TimeZone(identifier: "Europe/Berlin")!, log: { lines.append($0) })
}

func get(_ view: MailWebView, _ path: String, user: String? = "jan", host: String = webHost, method: String = "GET") async -> HTTPResponse {
    var headers = ["host": host]
    if let user { headers["x-forwarded-preferred-username"] = user }
    return await view.handle(HTTPRequest(method: method, path: path, headers: headers, body: Data()))
}

extension HTTPResponse {
    func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name.lowercased() }?.1 }
    var text: String { String(decoding: body, as: UTF8.self) }
}

@Suite("mailkeeper-mcp: Web-Ansicht")
struct WebViewTests {
    let invoice = MailWebView.path(for: "mid:<a@shop.test>")
    let htmlOne = MailWebView.path(for: "mid:<h@shop.test>")

    @Test func pathsEncodeEverythingOutsideTheUnreservedSet() {
        #expect(MailWebView.path(for: "mid:<a@shop.test>") == "/m/mid%3A%3Ca%40shop.test%3E")
        #expect(MailWebView.link(host: webHost, identity: "h:ab12") == "https://mail.dev.paranoidsecurity.de/m/h%3Aab12")
        #expect(MailWebView.path(for: "mid:<a/../b?c#d>").contains("/") == false || MailWebView.path(for: "mid:<a/../b?c#d>").hasPrefix("/m/"))
        #expect(!MailWebView.encode("a/../b?c#d %").contains(where: { "/?# ".contains($0) }))
    }

    @Test func aPlainMailShowsHeadersTextAndAttachments() async throws {
        let view = webView(try await webArchives())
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
        let view = webView(try await webArchives())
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
        let view = webView(try await webArchives())
        let r = await get(view, htmlOne + "?ansicht=text")
        #expect(r.status == 200 && r.text.contains("Hallo Jan, Text-Fassung.") && !r.text.contains("<iframe"))
        #expect(r.text.contains(">Mit Formatierung anzeigen</a>"))
    }

    @Test func attachmentsAreDownloadsOnly() async throws {
        let view = webView(try await webArchives())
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
        let view = webView(try await webArchives())
        let katjas = MailWebView.path(for: "mid:<k@example.org>")
        let other = await get(view, katjas)
        let missing = await get(view, MailWebView.path(for: "mid:<gibt-es-nicht@x>"))
        #expect(other.status == 404 && missing.status == 404 && other.body == missing.body)  // not yours = does not exist
        #expect(await get(view, katjas + "/a/0").status == 404)
        #expect(await get(view, katjas, user: "katja").status == 200)
        #expect(await get(view, invoice, user: "katja").status == 404)
    }

    @Test func whoAndWhereAreChecked() async throws {
        let view = webView(try await webArchives())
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
        #expect(await get(view, "/m/" + String(repeating: "a", count: 1_001)).status == 404)
    }

    @Test func theLogNamesNeitherMailNorSubject() async throws {
        let lines = LockedLines()
        let view = webView(try await webArchives(), lines: lines)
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
        #expect(try await link(linked) == "https://mail.dev.paranoidsecurity.de/m/mid%3A%3Ca%40shop.test%3E")
    }
}
