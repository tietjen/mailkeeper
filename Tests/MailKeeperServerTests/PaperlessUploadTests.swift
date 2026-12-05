import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import MailKeeperKit
@testable import MailKeeperServer

private func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "mailkeeperd-upload-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func message(id: String, from: String = "Shop <rechnung@shop.test>", subject: String = "Ihre Rechnung",
                     date: String = "Mon, 07 Dec 2026 10:00:00 +0100", parts: [(String, String, Data)]) -> Data {
    var s = "From: \(from)\r\nTo: jan@example.org\r\nSubject: \(subject)\r\nDate: \(date)\r\nMessage-ID: \(id)\r\n"
    s += "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"b1\"\r\n\r\n--b1\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nAnbei.\r\n"
    for (name, type, data) in parts {
        s += "--b1\r\nContent-Type: \(type); name=\"\(name)\"\r\nContent-Transfer-Encoding: base64\r\n"
        s += "Content-Disposition: attachment; filename=\"\(name)\"\r\n\r\n\(data.base64EncodedString(options: .lineLength76Characters))\r\n"
    }
    return Data((s + "--b1--\r\n").utf8)
}

// MARK: - a Paperless on loopback, as far as the upload needs one

/// Answers the calls of `PaperlessClient` from a small in-memory state. One at a time: the
/// suites using it are serialized.
final class FakePaperless: URLProtocol, @unchecked Sendable {
    struct Call: Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var body: Data
        var authorization: String?
        var accept: String?
    }

    struct State {
        var calls: [Call] = []
        var tags = ["jan": 14, "mail": 21]
        var paths = ["privat": 4]
        var users = ["admin": 3]
        var fields: [String: (Int, String)] = ["Quell-Mail": (11, "url")]
        var correspondents: [String: Int] = ["rechnung@shop.test": 70]
        var nextDocument = 500
        var checksums: [String: Int] = [:]          // what Paperless already holds
        var tasks: [String: [String: Any]] = [:]   // task id → task JSON
        var owners: [Int: Int] = [:]
        /// Tasks stay pending this many polls.
        var pendingPolls = 0
        var polls: [String: Int] = [:]
        var refuseToken = false
        var refuseUploadsWith: Int?
        var failOwner = false
        var failTaskWith: String?
        /// The upload goes through but its answer is lost (a 502 after the fact).
        var loseUploadAnswer = false
        var ownerStatus: Int?            // answer PATCH owner with this status
        var correspondentStatus: Int?    // answer POST correspondents with this status
        var trash: Set<Int> = []
        /// The upload user's id: documents it owns are the ones it sees.
        let uploader = 9
        var fieldValues: [Int: [Int: String]] = [:]
    }

    static let lock = NSLock()
    nonisolated(unsafe) static var state = State()

    static func reset(_ change: (inout State) -> Void = { _ in }) {
        lock.lock(); defer { lock.unlock() }
        state = State()
        change(&state)
    }

    static func with<T>(_ body: (inout State) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&state)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { a, _ in a })
        // URLComponents keeps the trailing slash that URL.path drops
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        let call = Call(method: request.httpMethod ?? "GET", path: path, query: query, body: body,
                        authorization: request.value(forHTTPHeaderField: "Authorization"), accept: request.value(forHTTPHeaderField: "Accept"))
        let (status, object) = Self.with { s -> (Int, Any) in
            s.calls.append(call)
            return Self.answer(call, &s)
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    static func list(_ items: [[String: Any]]) -> [String: Any] { ["count": items.count, "results": items] }

    static func answer(_ call: Call, _ s: inout State) -> (Int, Any) {
        if s.refuseToken || call.authorization != "Token geheim" { return (401, ["detail": "Invalid token."]) }
        func lookup(_ table: [String: Int], _ key: String, _ field: String) -> (Int, Any) {
            let wanted = call.query[key] ?? ""
            return (200, list(table.filter { $0.key.lowercased() == wanted.lowercased() }.map { ["id": $0.value, field: $0.key] }))
        }
        switch (call.method, call.path) {
        case ("GET", "/api/tags/"): return lookup(s.tags, "name__iexact", "name")
        case ("GET", "/api/storage_paths/"): return lookup(s.paths, "name__iexact", "name")
        case ("GET", "/api/users/"): return lookup(s.users, "username__iexact", "username")
        case ("GET", "/api/correspondents/"): return lookup(s.correspondents, "name__iexact", "name")
        case ("GET", "/api/custom_fields/"):
            let wanted = call.query["name__iexact"] ?? ""
            return (200, list(s.fields.filter { $0.key.lowercased() == wanted.lowercased() }
                .map { ["id": $0.value.0, "name": $0.key, "data_type": $0.value.1] }))
        case ("POST", "/api/correspondents/"):
            if let status = s.correspondentStatus { return (status, ["name": ["too long"]]) }
            let object = (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
            let id = 100 + s.correspondents.count
            s.correspondents[object["name"] as? String ?? "?"] = id
            return (201, ["id": id])
        case ("POST", "/api/documents/post_document/"):
            if let status = s.refuseUploadsWith { return (status, ["document": ["refused"]]) }
            let file = multipartFile(call.body)
            let task = UUID().uuidString.lowercased()
            let sha = sha256Hex(file)
            var result: [String: Any]
            var status = "success"
            if let failure = s.failTaskWith {
                result = ["error_message": failure]
                status = "failure"
            } else if let existing = s.checksums[sha] {
                result = ["duplicate_of": existing, "duplicate_in_trash": s.trash.contains(existing)]
                status = "failure"
            } else {
                let id = s.nextDocument
                s.nextDocument += 1
                s.checksums[sha] = id
                s.owners[id] = s.uploader
                let fields = multipart(call.body).fields["custom_fields"]?.first.flatMap {
                    try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String]
                } ?? [:]
                s.fieldValues[id] = Dictionary(uniqueKeysWithValues: fields.compactMap { k, v in Int(k).map { ($0, v) } })
                result = ["document_id": id]
            }
            s.tasks[task] = ["task_id": task, "status": status, "result_data": result]
            if s.loseUploadAnswer { return (502, ["detail": "bad gateway"]) }
            return (200, task)
        case ("GET", "/api/tasks/"):
            let id = call.query["task_id"] ?? ""
            let polled = s.polls[id, default: 0]
            s.polls[id] = polled + 1
            guard var task = s.tasks[id] else { return (200, list([])) }
            if polled < s.pendingPolls { task["status"] = "started"; task["result_data"] = NSNull() }
            return (200, list([task]))
        default:
            if call.method == "GET", call.path.hasPrefix("/api/documents/") {
                let id = Int(call.path.split(separator: "/").last ?? "") ?? -1
                guard s.owners[id] == s.uploader else { return (404, ["detail": "No Document matches the given query."]) }
                let fields = (s.fieldValues[id] ?? [:]).map { ["field": $0.key, "value": $0.value] as [String: Any] }
                return (200, ["id": id, "owner": s.owners[id] as Any, "custom_fields": fields])
            }
            if call.method == "PATCH", call.path.hasPrefix("/api/documents/") {
                if s.failOwner { return (500, ["detail": "boom"]) }
                if let status = s.ownerStatus { return (status, ["detail": "Not found."]) }
                let id = Int(call.path.split(separator: "/").last ?? "") ?? -1
                let object = (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
                s.owners[id] = object["owner"] as? Int
                return (200, ["id": id])
            }
            return (404, ["detail": "Not found."])
        }
    }

    /// The fields of a multipart body (name → values) and the file part's bytes.
    static func multipart(_ body: Data) -> (fields: [String: [String]], file: Data) {
        guard let first = body.firstRange(of: Data("\r\n".utf8)) else { return ([:], Data()) }
        let boundary = body[body.startIndex..<first.lowerBound]
        var fields: [String: [String]] = [:], file = Data()
        var rest = body[first.upperBound...]
        while let end = rest.firstRange(of: Data("\r\n".utf8) + boundary) {
            let part = rest[rest.startIndex..<end.lowerBound]
            rest = rest[end.upperBound...]
            if rest.starts(with: Data("\r\n".utf8)) { rest = rest.dropFirst(2) }
            guard let split = part.firstRange(of: Data("\r\n\r\n".utf8)) else { continue }
            let head = String(decoding: part[part.startIndex..<split.lowerBound], as: UTF8.self)
            let value = part[split.upperBound...]
            guard let nameRange = head.range(of: #"name="([^"]*)""#, options: .regularExpression) else { continue }
            let name = String(head[nameRange].dropFirst(6).dropLast())
            if head.contains("filename=") { file = Data(value) } else { fields[name, default: []].append(String(decoding: value, as: UTF8.self)) }
        }
        return (fields, file)
    }

    static func multipartFile(_ body: Data) -> Data { multipart(body).file }
}

// MARK: - tests

@Suite("mailkeeperd: Paperless-Upload", .serialized)
struct PaperlessUploadTests {
    static let pdf = typed("pdf", 20_000, seed: 1)
    static let docx = typed("docx", 30_000, seed: 2)

    static let upload = PaperlessUpload(url: "http://paperless.test:8000", tokenFile: "/unused", sourceMailField: "Quell-Mail",
                                        sourceMailHost: "mail.dev.example.org", maxPerPass: 50, taskWaitSeconds: 10)
    static let person = PaperlessPerson(owner: "admin", tags: ["jan", "mail"], storagePath: "privat")

    struct Setup {
        var layout: ArchiveLayout
        var settings: PaperlessExport
        var dryRun: PaperlessDryRun
    }

    static func setup(_ mails: [(Data, String)]) async throws -> Setup {
        let root = tempDir()
        let layout = try ArchiveLayout.open(at: root.appending(path: "jan"), create: true)
        _ = try await ArchiveWriter(layout: layout).ingest(mails.map { ($0.0, LocationInfo(account: "parasec", mailbox: $0.1)) })
        let settings = PaperlessExport(mode: .upload, ledgerDirectory: root.appending(path: "export").path, rule: "-is:junk",
                                       since: "2026-01-01", timeZone: "Europe/Berlin", extensions: ["pdf", "docx"], minBytes: 1024,
                                       upload: upload)
        return Setup(layout: layout, settings: settings, dryRun: PaperlessDryRun(settings: settings, person: person, personID: "jan"))
    }

    static func client() -> PaperlessClient {
        PaperlessClient(base: URL(string: "http://paperless.test:8000")!, token: "geheim", timeout: 10, protocolClasses: [FakePaperless.self])
    }

    static func pass(_ s: Setup) async throws -> UploadCounts {
        let decided = try s.dryRun.decide(layout: s.layout)
        var uploader = PaperlessUploader(settings: s.settings, upload: upload, person: person, personID: "jan", client: client())
        uploader.pollInterval = .milliseconds(5)
        return try await uploader.run(layout: s.layout, pending: decided.toUpload, messages: decided.messages)
    }

    static func records(_ s: Setup) throws -> [UploadRecord] {
        try UploadStore.read(UploadStore.url(directory: s.settings.ledgerDirectory, person: "jan"))
    }

    @Test func attachmentsBecomeDocumentsWithThePersonModelAndALinkToTheMail() async throws {
        FakePaperless.reset()
        let s = try await Self.setup([
            (message(id: "<a1@shop.test>", parts: [("Rechnung 4711.pdf", "application/pdf", Self.pdf)]), "INBOX"),
            (message(id: "<s1@example.org>", from: "Jan <jan@example.org>", subject: "Vertrag",
                     parts: [("Vertrag.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", Self.docx)]), "Sent"),
        ])
        let counts = try await Self.pass(s)
        #expect(counts.created == 2 && counts.failed == 0 && counts.waiting == 0 && counts.unowned == 0 && counts.queued == 0)

        let calls = FakePaperless.with { $0.calls }
        #expect(calls.allSatisfy { $0.authorization == "Token geheim" && $0.accept == "application/json; version=10" })
        let uploads = calls.filter { $0.path == "/api/documents/post_document/" }.map { FakePaperless.multipart($0.body) }
        #expect(uploads.count == 2)
        let invoice = try #require(uploads.first { $0.fields["title"] == ["Rechnung 4711"] })
        #expect(invoice.file == Self.pdf)
        #expect(invoice.fields["created"] == ["2026-12-07"])
        #expect(invoice.fields["tags"]?.sorted() == ["14", "21"])
        #expect(invoice.fields["storage_path"] == ["4"])
        #expect(invoice.fields["correspondent"] == ["70"])  // the existing one, by address
        let link = PaperlessUploader.mailLink(host: "mail.dev.example.org", identity: "mid:<a1@shop.test>")
        #expect(invoice.fields["custom_fields"] == [#"{"11":"\#(link)"}"#.replacingOccurrences(of: "/", with: "\\/")]
                || invoice.fields["custom_fields"] == [#"{"11":"\#(link)"}"#])
        // mail the person sent: no correspondent (as in the dry run)
        let contract = try #require(uploads.first { $0.fields["title"] == ["Vertrag"] })
        #expect(contract.fields["correspondent"] == nil)

        // both handed to the owner, after which the upload user no longer sees them
        #expect(FakePaperless.with { $0.owners } == [500: 3, 501: 3])
        #expect(FakePaperless.with { $0.calls }.filter { $0.path == "/api/correspondents/" && $0.method == "POST" }.isEmpty)
        let records = try Self.records(s)
        #expect(records.map(\.state) == [.submitted, .created, .created, .submitted, .created, .created])
        #expect(records.filter { $0.owned == true }.compactMap(\.document).sorted() == [500, 501])
    }

    @Test func aSecondPassUploadsNothingAgain() async throws {
        FakePaperless.reset()
        let s = try await Self.setup([(message(id: "<a2@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        _ = try await Self.pass(s)
        let before = FakePaperless.with { $0.calls.count }
        let counts = try await Self.pass(s)
        #expect(counts.created == 1)
        #expect(FakePaperless.with { $0.calls.count } == before)  // not even the name lookups
    }

    @Test func whatPaperlessAlreadyHasIsRecordedWithItsDocumentAndLeftAlone() async throws {
        FakePaperless.reset { $0.checksums[sha256Hex(Self.pdf)] = 42 }
        let s = try await Self.setup([(message(id: "<a3@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let counts = try await Self.pass(s)
        #expect(counts.duplicate == 1 && counts.created == 0)
        #expect(try Self.records(s).last?.document == 42)
        #expect(FakePaperless.with { $0.owners }.isEmpty)  // not ours: the owner stays (and it is not shown to us)
    }

    @Test func aRefusedFileIsWrittenDownAndTheRestGoesOn() async throws {
        FakePaperless.reset { $0.refuseUploadsWith = 400 }
        let s = try await Self.setup([(message(id: "<a4@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let counts = try await Self.pass(s)
        #expect(counts.failed == 1)
        #expect(try Self.records(s).last?.error?.contains("HTTP 400") == true)
        FakePaperless.with { $0.refuseUploadsWith = nil }
        #expect(try await Self.pass(s).failed == 1)  // failed is final, not tried every run
    }

    @Test func aFailedTaskIsWrittenDown() async throws {
        FakePaperless.reset { $0.failTaskWith = "OCR kaputt" }
        let s = try await Self.setup([(message(id: "<a5@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        #expect(try await Self.pass(s).failed == 1)
        #expect(try Self.records(s).last?.error == "OCR kaputt")
    }

    @Test func aWrongTokenStopsThePassAndWritesNothing() async throws {
        FakePaperless.reset { $0.refuseToken = true }
        let s = try await Self.setup([(message(id: "<a6@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let error = await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(try Self.records(s).isEmpty)
        #expect(error.map { !"\($0)".contains("geheim") } == true)
    }

    @Test func unknownNamesStopThePassBeforeAnythingIsUploaded() async throws {
        FakePaperless.reset { $0.fields = ["Quell-Mail": (11, "string")] }
        let s = try await Self.setup([(message(id: "<a7@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(FakePaperless.with { $0.calls }.allSatisfy { $0.path != "/api/documents/post_document/" })
        FakePaperless.reset { $0.tags = ["jan": 14] }  // no tag "mail"
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(FakePaperless.with { $0.calls }.allSatisfy { $0.path != "/api/documents/post_document/" })
        FakePaperless.reset { $0.users = ["Admin": 3] }  // user names are case-sensitive
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(try Self.records(s).isEmpty)
    }

    @Test func aTaskStillRunningIsSettledNextPass() async throws {
        FakePaperless.reset { $0.pendingPolls = 1_000_000 }
        let s = try await Self.setup([
            (message(id: "<a8@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX"),
            (message(id: "<a9@shop.test>", parts: [("S.docx", "application/octet-stream", Self.docx)]), "INBOX"),
        ])
        var upload = Self.upload
        upload.taskWaitSeconds = 1  // below what the configuration allows, to keep the test short
        let decided = try s.dryRun.decide(layout: s.layout)
        var uploader = PaperlessUploader(settings: s.settings, upload: upload, person: Self.person, personID: "jan", client: Self.client())
        uploader.pollInterval = .milliseconds(20)
        let first = try await uploader.run(layout: s.layout, pending: decided.toUpload, messages: decided.messages)
        // Paperless' queue is backed up: one handed over, the other waits for the next pass
        #expect(first.waiting == 1 && first.queued == 1 && first.created == 0)
        FakePaperless.with { $0.pendingPolls = 0 }
        let second = try await Self.pass(s)
        #expect(second.created == 2 && second.waiting == 0 && second.queued == 0)
        #expect(FakePaperless.with { $0.calls }.filter { $0.path == "/api/documents/post_document/" }.count == 2)
    }

    @Test func aDocumentThatCouldNotBeHandedOverIsHandedOverNextPass() async throws {
        FakePaperless.reset { $0.failOwner = true }
        let s = try await Self.setup([(message(id: "<b1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }  // a 5xx: the pass stops
        #expect(try Self.records(s).last?.owned == false)
        FakePaperless.with { $0.failOwner = false }
        let counts = try await Self.pass(s)
        #expect(counts.created == 1 && counts.unowned == 0)
        #expect(FakePaperless.with { $0.owners } == [500: 3])
        #expect(FakePaperless.with { $0.calls }.filter { $0.path == "/api/documents/post_document/" }.count == 1)
    }

    @Test func atMostMaxPerPassFilesGoInOnePass() async throws {
        FakePaperless.reset()
        let s = try await Self.setup((0..<3).map { i in
            (message(id: "<m\(i)@shop.test>", parts: [("R\(i).pdf", "application/pdf", typed("pdf", 5_000, seed: UInt8(40 + i)))]), "INBOX")
        })
        var upload = Self.upload
        upload.maxPerPass = 2
        let decided = try s.dryRun.decide(layout: s.layout)
        var uploader = PaperlessUploader(settings: s.settings, upload: upload, person: Self.person, personID: "jan", client: Self.client())
        uploader.pollInterval = .milliseconds(5)
        let counts = try await uploader.run(layout: s.layout, pending: decided.toUpload, messages: decided.messages)
        #expect(counts.created == 2 && counts.queued == 1)
    }

    @Test func aRenamedWebPageIsNotADocument() async throws {
        FakePaperless.reset()
        let s = try await Self.setup([(message(id: "<c1@shop.test>", parts: [
            ("Rechnung.pdf", "application/pdf", Data("<html><body>login</body></html>".utf8) + Data(count: 2_000)),
        ]), "INBOX")])
        let decided = try s.dryRun.decide(layout: s.layout)
        #expect(decided.toUpload.isEmpty)
        #expect(decided.pass.skipped["content"] == 1)
    }

    @Test func ourOwnDocumentFromALostAnswerIsHandedOverNotLeftAsADuplicate() async throws {
        // review B1: Paperless took the file, the answer got lost — the next pass hands it over again
        FakePaperless.reset { $0.loseUploadAnswer = true }
        let s = try await Self.setup([(message(id: "<e1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(try Self.records(s).isEmpty)
        #expect(FakePaperless.with { $0.owners } == [500: 9])  // still the upload user's
        FakePaperless.with { $0.loseUploadAnswer = false }
        let counts = try await Self.pass(s)
        #expect(counts.created == 1 && counts.duplicate == 0 && counts.unowned == 0)
        #expect(FakePaperless.with { $0.owners } == [500: 3])
        #expect(try Self.records(s).last.map { $0.state == .created && $0.document == 500 && $0.owned == true } == true)
    }

    @Test func aDuplicateInTheTrashIsNotLinked() async throws {
        FakePaperless.reset { $0.checksums[sha256Hex(Self.pdf)] = 42; $0.trash = [42] }
        let s = try await Self.setup([(message(id: "<e2@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        #expect(try await Self.pass(s).duplicate == 1)
        #expect(PaperlessDocuments(directory: s.settings.ledgerDirectory).document(person: "jan", sha256: sha256Hex(Self.pdf)) == nil)
    }

    @Test func aNewSenderBecomesACorrespondentAndAnOddOneDoesNotStopTheExport() async throws {
        FakePaperless.reset()
        let long = String(repeating: "x", count: 130) + "@shop.test"
        let s = try await Self.setup([
            (message(id: "<f1@new.test>", from: "Neu <neu@new.test>", parts: [("A.pdf", "application/pdf", Self.pdf)]), "INBOX"),
            (message(id: "<f2@long.test>", from: "<\(long)>", parts: [("B.docx", "application/octet-stream", Self.docx)]), "INBOX"),
        ])
        let counts = try await Self.pass(s)
        #expect(counts.created == 2 && counts.failed == 0)
        let posts = FakePaperless.with { $0.calls }.filter { $0.path == "/api/correspondents/" && $0.method == "POST" }
        #expect(posts.count == 1)
        let body = try #require(try JSONSerialization.jsonObject(with: posts[0].body) as? [String: Any])
        #expect(body["name"] as? String == "neu@new.test" && body["owner"] is NSNull)
        let uploads = FakePaperless.with { $0.calls }.filter { $0.path == "/api/documents/post_document/" }.map { FakePaperless.multipart($0.body) }
        #expect(uploads.first { $0.fields["title"] == ["B"] }?.fields["correspondent"] == nil)  // too long: none
        // Paperless refusing a correspondent: the file goes without one
        FakePaperless.reset { $0.correspondentStatus = 400 }
        let t = try await Self.setup([(message(id: "<f3@other.test>", from: "o@other.test", parts: [("C.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        #expect(try await Self.pass(t).created == 1)
    }

    @Test func aSubmissionPaperlessForgotIsHandedOverAgainAfterADay() async throws {
        FakePaperless.reset()
        let s = try await Self.setup([(message(id: "<g1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let decided = try s.dryRun.decide(layout: s.layout)
        let item = try #require(decided.toUpload.first)
        let store = try UploadStore(url: UploadStore.url(directory: s.settings.ledgerDirectory, person: "jan"))
        try store.append(UploadRecord(sha256: item.attachment.sha256, identity: item.identity, filename: item.attachment.filename,
                                      at: Date().addingTimeInterval(-3600), state: .submitted, task: "unbekannt-1234"))
        #expect(try await Self.pass(s).waiting == 1)  // an hour old: still waited for
        let old = try UploadStore(url: store.url)
        try old.append(UploadRecord(sha256: item.attachment.sha256, identity: item.identity, filename: item.attachment.filename,
                                    at: Date().addingTimeInterval(-2 * 86_400), state: .submitted, task: "unbekannt-1234"))
        let counts = try await Self.pass(s)
        #expect(counts.created == 1 && counts.waiting == 0)
    }

    @Test func aDocumentGoneBeforeTheHandoverIsFinalAndStopsNothing() async throws {
        FakePaperless.reset { $0.ownerStatus = 404 }
        let s = try await Self.setup([(message(id: "<h1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let counts = try await Self.pass(s)
        #expect(counts.created == 1 && counts.unowned == 0)
        #expect(try Self.records(s).last?.error?.contains("nicht mehr erreichbar") == true)
        #expect(PaperlessDocuments(directory: s.settings.ledgerDirectory).document(person: "jan", sha256: sha256Hex(Self.pdf)) == nil)
        let patches = FakePaperless.with { $0.calls }.filter { $0.method == "PATCH" }.count
        _ = try await Self.pass(s)
        #expect(FakePaperless.with { $0.calls }.filter { $0.method == "PATCH" }.count == patches)  // not every run
    }

    @Test func oneMailWithFilesPaperlessCannotTakeDoesNotStopTheExport() async throws {
        // review round 3, S9: three refusals from one mail are about those files
        FakePaperless.reset { $0.refuseUploadsWith = 400 }
        let s = try await Self.setup([(message(id: "<p1@shop.test>", parts: [
            ("A.pdf", "application/pdf", typed("pdf", 5_000, seed: 81)), ("B.pdf", "application/pdf", typed("pdf", 5_000, seed: 82)),
            ("C.pdf", "application/pdf", typed("pdf", 5_000, seed: 83)), ("D.pdf", "application/pdf", typed("pdf", 5_000, seed: 84)),
        ]), "INBOX")])
        #expect(try await Self.pass(s).failed == 4)
    }

    @Test func aTaskFinishedWhileTheExportWasDownIsSettledEvenIfTheMailIsGone() async throws {
        // review round 3, S10: asked before giving up
        FakePaperless.reset()
        let s = try await Self.setup([(message(id: "<t1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let decided = try s.dryRun.decide(layout: s.layout)
        let item = try #require(decided.toUpload.first)
        // Paperless made document 500 for task t-1; the record is two days old, the mail no longer listed
        let file = Self.pdf
        FakePaperless.with { st in
            st.checksums[sha256Hex(file)] = 500
            st.owners[500] = st.uploader
            st.tasks["t-1234567"] = ["task_id": "t-1234567", "status": "success", "result_data": ["document_id": 500]]
        }
        let store = try UploadStore(url: UploadStore.url(directory: s.settings.ledgerDirectory, person: "jan"))
        try store.append(UploadRecord(sha256: item.attachment.sha256, identity: item.identity, filename: item.attachment.filename,
                                      at: Date().addingTimeInterval(-2 * 86_400), state: .submitted, task: "t-1234567"))
        var uploader = PaperlessUploader(settings: s.settings, upload: Self.upload, person: Self.person, personID: "jan", client: Self.client())
        uploader.pollInterval = .milliseconds(5)
        let counts = try await uploader.run(layout: s.layout, pending: decided.toUpload, messages: [:])
        #expect(counts.created == 1 && counts.failed == 0 && FakePaperless.with { $0.owners } == [500: 3])
    }

    @Test func aHandoverThePermissionsForbidStopsThePassAndStaysOpen() async throws {
        // review round 2, B3: 403 is a missing permission, never "handed over"
        FakePaperless.reset { $0.ownerStatus = 403 }
        let s = try await Self.setup([(message(id: "<h2@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(try Self.records(s).last.map { $0.state == .created && $0.owned == false } == true)
        FakePaperless.with { $0.ownerStatus = nil }
        let counts = try await Self.pass(s)
        #expect(counts.unowned == 0 && FakePaperless.with { $0.owners } == [500: 3])
    }

    @Test func threeRefusalsInARowStopThePass() async throws {
        FakePaperless.reset { $0.refuseUploadsWith = 400 }
        let s = try await Self.setup((0..<5).map { i in
            (message(id: "<r\(i)@shop.test>", parts: [("R\(i).pdf", "application/pdf", typed("pdf", 5_000, seed: UInt8(60 + i)))]), "INBOX")
        })
        await #expect(throws: PaperlessError.self) { try await Self.pass(s) }
        #expect(try Self.records(s).isEmpty)  // held back, then dropped: no file is marked for the request's fault
        // one file per pass (how switching on starts): the series counts across passes
        var upload = Self.upload
        upload.maxPerPass = 1
        func onePass() async throws -> UploadCounts {
            let decided = try s.dryRun.decide(layout: s.layout)
            var uploader = PaperlessUploader(settings: s.settings, upload: upload, person: Self.person, personID: "jan", client: Self.client())
            uploader.pollInterval = .milliseconds(5)
            return try await uploader.run(layout: s.layout, pending: decided.toUpload, messages: decided.messages)
        }
        #expect(try await onePass().failed == 1)
        #expect(try await onePass().failed == 2)
        await #expect(throws: PaperlessError.self) { try await onePass() }
        #expect(try Self.records(s).filter { $0.state == .failed }.count == 2)
        // something going through ends the series
        FakePaperless.with { $0.refuseUploadsWith = nil }
        #expect(try await onePass().created == 1)
        FakePaperless.with { $0.refuseUploadsWith = 400 }
        #expect(try await onePass().failed == 3)
        // a moment (429) is no verdict on the file: the pass stops, nothing is marked
        FakePaperless.reset { $0.refuseUploadsWith = 429 }
        let t = try await Self.setup([(message(id: "<q1@shop.test>", parts: [("Q.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        await #expect(throws: PaperlessError.self) { try await Self.pass(t) }
        #expect(try Self.records(t).isEmpty)
    }

    @Test func aMissingCopyWaitsForTheNextPass() async throws {
        FakePaperless.reset()
        let s = try await Self.setup([(message(id: "<k1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf)]), "INBOX")])
        let decided = try s.dryRun.decide(layout: s.layout)
        let blob = try #require(decided.messages.values.first?.primaryBlob)
        let path = s.layout.blobs.url(for: blob)
        let moved = path.appendingPathExtension("away")
        try FileManager.default.moveItem(at: path, to: moved)
        var uploader = PaperlessUploader(settings: s.settings, upload: Self.upload, person: Self.person, personID: "jan", client: Self.client())
        uploader.pollInterval = .milliseconds(5)
        let first = try await uploader.run(layout: s.layout, pending: decided.toUpload, messages: decided.messages)
        #expect(first.queued == 1 && first.unavailable == 1 && first.failed == 0)
        #expect(try Self.records(s).isEmpty)
        try FileManager.default.moveItem(at: moved, to: path)
        #expect(try await Self.pass(s).created == 1)
    }

    @Test func titlesAndNamesAreCutTheWayDjangoCounts() {
        let nfd = String(repeating: "a\u{0308}", count: 100)  // 100 graphemes, 200 code points in NFD
        #expect(PaperlessUploader.title(nfd).unicodeScalars.count == 100)  // NFC: one code point each
        #expect(PaperlessUploader.title(String(repeating: "x", count: 200)).unicodeScalars.count == 128)
        #expect(PaperlessUploader.correspondentName("  a@b.test ") == "a@b.test")
        #expect(PaperlessUploader.correspondentName("") == nil && PaperlessUploader.correspondentName(nil) == nil)
        #expect(PaperlessUploader.correspondentName(String(repeating: "x", count: 129)) == nil)
        #expect(PaperlessClient.quoted("a\"b\\c\r\nd.pdf") == "abcd.pdf")
        #expect(PaperlessClient.token("application/pdf") == "application/pdf")
        #expect(PaperlessClient.token("text/html\r\nX-Evil: 1") == "application/octet-stream")
    }

    @Test func theWebViewLearnsWhichDocumentHoldsAFile() async throws {
        FakePaperless.reset { $0.checksums[sha256Hex(Self.docx)] = 77 }
        let s = try await Self.setup([
            (message(id: "<d1@shop.test>", parts: [("R.pdf", "application/pdf", Self.pdf), ("S.docx", "application/octet-stream", Self.docx)]), "INBOX"),
        ])
        _ = try await Self.pass(s)
        let documents = PaperlessDocuments(directory: s.settings.ledgerDirectory)
        #expect(documents.document(person: "jan", sha256: sha256Hex(Self.pdf)) == 500)
        #expect(documents.document(person: "jan", sha256: sha256Hex(Self.docx)) == 77)
        #expect(documents.document(person: "katja", sha256: sha256Hex(Self.pdf)) == nil)
    }
}

@Suite("mailkeeperd: Inhaltsprüfung")
struct PaperlessContentTests {
    @Test func theFirstBytesMustFitTheExtension() {
        #expect(PaperlessContent.matches(extension: "pdf", data: typed("pdf", 100, seed: 1)) == true)
        #expect(PaperlessContent.matches(extension: "pdf", data: Data("  \n%PDF-1.4".utf8)) == true)  // a few bytes before it
        #expect(PaperlessContent.matches(extension: "pdf", data: Data("<!DOCTYPE html>".utf8)) == false)
        #expect(PaperlessContent.matches(extension: "docx", data: typed("docx", 100, seed: 1)) == true)
        #expect(PaperlessContent.matches(extension: "xlsx", data: Data("MZ\u{90}".utf8)) == false)
        #expect(PaperlessContent.matches(extension: "doc", data: Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0])) == true)
        #expect(PaperlessContent.matches(extension: "png", data: typed("png", 100, seed: 1)) == true)
        #expect(PaperlessContent.matches(extension: "jpg", data: typed("png", 100, seed: 1)) == false)
        #expect(PaperlessContent.matches(extension: "heic", data: Data([0, 0, 0, 24]) + Data("ftypheic".utf8) + Data(count: 8)) == true)
        #expect(PaperlessContent.matches(extension: "heic", data: Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 8)) == false)
        #expect(PaperlessContent.matches(extension: "csv", data: Data("a;b\n1;2\n".utf8)) == true)
        #expect(PaperlessContent.matches(extension: "txt", data: Data([0x41, 0x00, 0x42])) == false)
        #expect(PaperlessContent.matches(extension: "xyz", data: Data("anything".utf8)) == nil)
    }
}

@Suite("mailkeeperd: Upload-Konfiguration")
struct PaperlessUploadConfigTests {
    static func config(_ paperless: String, web: String? = nil) -> String {
        """
        {"intervalSeconds": 900, "secretsDirectory": "/run/secrets/x", "statusFile": "/data/status.json",
         "people": [{"id": "jan", "archive": "/data/jan", "accounts": [], "paperless": {"owner": "admin", "tags": ["jan", "mail"]}}],
         "paperless": \(paperless)\(web.map { #", "mcp": {"listen": "127.0.0.1:8000", "health": "0.0.0.0:8080", "allowedHosts": ["mcp.mail.ziti:8727"], "audience": "mail", "jwksURL": "http://kastelain-gateway.kastelain/.well-known/jwks.json", "directTokenFile": "/run/t", "directPerson": "jan", "users": {"jan": "jan"}, "timeZone": "Europe/Berlin", "web": \#($0)}"# } ?? "")}
        """
    }

    static let upload = #"{"mode": "upload", "ledgerDirectory": "/data/export", "since": "2026-12-07", "timeZone": "Europe/Berlin", "extensions": ["pdf"], "minBytes": 1024, "upload": {"url": "http://paperless.paperless.svc.cluster.local:8000", "tokenFile": "/run/secrets/paperless/token", "sourceMailField": "Quell-Mail", "sourceMailHost": "mail.dev.paranoidsecurity.de"}}"#

    func load(_ json: String) throws -> ServerConfig {
        let config = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8))
        try config.validate()
        return config
    }

    @Test func aValidUploadSectionLoads() throws {
        let config = try load(Self.config(Self.upload))
        let upload = try #require(config.paperless?.upload)
        #expect(config.paperless?.mode == .upload)
        #expect(upload.baseURL?.absoluteString == "http://paperless.paperless.svc.cluster.local:8000")
        #expect(upload.maxPerPass == 50 && upload.taskWaitSeconds == 300)
    }

    @Test func mistakesAreRefused() {
        func refused(_ json: String, _ why: Comment) { #expect(throws: (any Error).self, why) { try load(json) } }
        func with(_ a: String, _ b: String) -> String { Self.config(Self.upload.replacingOccurrences(of: a, with: b)) }
        refused(with(#""mode": "upload""#, #""mode": "uplaod""#), "a typo is no mode")
        refused(with(#""mode": "upload""#, #""mode": "dryRun""#), "an upload section in a dry run")
        refused(Self.config(#"{"mode": "upload", "ledgerDirectory": "/data/export", "since": "2026-12-07", "timeZone": "Europe/Berlin", "extensions": ["pdf"], "minBytes": 1024}"#),
                "upload without its section")
        refused(with(#""since": "2026-12-07", "#, ""), "uploading the whole history needs no since? it does")
        refused(with("http://paperless.paperless.svc.cluster.local:8000", "http://user:pw@paperless:8000"), "no user in the URL")
        refused(with("http://paperless.paperless.svc.cluster.local:8000", "http://paperless:8000/api"), "no path")
        refused(with("http://paperless.paperless.svc.cluster.local:8000", "ftp://paperless"), "http(s) only")
        refused(with("/run/secrets/paperless/token", "token"), "relative token file")
        refused(with("/run/secrets/paperless/token", "/data/jan/token"), "token inside the archive")
        refused(with(#", "sourceMailHost": "mail.dev.paranoidsecurity.de""#, ""), "field without host")
        refused(with("mail.dev.paranoidsecurity.de", "Mail.Dev:443"), "host with port or capitals")
        refused(with(#""tokenFile""#, #""maxPerPass": 0, "tokenFile""#), "maxPerPass 0")
        refused(with(#""tokenFile""#, #""tokne": 1, "tokenFile""#), "unknown field")
    }

    @Test func theWebViewLinksToPaperlessOnlyWithTheSection() throws {
        let web = #"{"host": "mail.dev.paranoidsecurity.de", "proxySecretFile": "/run/p", "paperlessURL": "https://paperless.dev.paranoidsecurity.de"}"#
        let config = try load(Self.config(Self.upload, web: web))
        #expect(config.mcp?.web?.paperlessBase == "https://paperless.dev.paranoidsecurity.de")
        #expect(throws: (any Error).self) {
            try load(Self.config(Self.upload, web: web.replacingOccurrences(of: "https://paperless.dev.paranoidsecurity.de", with: "http://paperless")))
        }
    }
}
