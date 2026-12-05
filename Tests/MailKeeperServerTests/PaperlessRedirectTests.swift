import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import MailKeeperServer

@Suite("mailkeeperd: Paperless-Client über eine echte Verbindung")
struct PaperlessRedirectTests {
    @Test("review S4: a redirect is not followed, on Linux too — the token stays where it was sent")
    func redirectsAreNotFollowed() async throws {
        let elsewhere = try LoopbackHTTPServer { _, send in
            _ = send(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8))
        }
        defer { elsewhere.stop() }
        let paperless = try LoopbackHTTPServer { _, send in
            _ = send(Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(elsewhere.port)/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        defer { paperless.stop() }
        let client = PaperlessClient(base: URL(string: "http://127.0.0.1:\(paperless.port)")!, token: "geheim", timeout: 10)
        defer { client.invalidate() }
        let error = await #expect(throws: PaperlessError.self) { _ = try await client.tag(named: "jan") }
        if case .http(302, _, _)? = error {} else { Issue.record("expected HTTP 302, got \(String(describing: error))") }
        #expect(paperless.requests.count == 1)
        #expect(elsewhere.requests.isEmpty, "\(elsewhere.requests)")
    }
}
