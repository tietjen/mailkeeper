import Foundation
import Synchronization
import Testing
import MailKeeperHTTP
@testable import MailKeeperKit
@testable import MailKeeperServer

private let token = "device-token-of-jans-mac-0123456789"
private let apiHost = "access.example.ziti:8729"

private func mail(_ id: String, from: String = "shop@example.org", subject: String, body: String = "Hallo") -> Data {
    Data("From: \(from)\r\nTo: jan@example.org\r\nSubject: \(subject)\r\nDate: Tue, 03 Nov 2026 10:00:00 +0100\r\nMessage-ID: <\(id)>\r\n\r\n\(body)\r\n".utf8)
}

/// jan's archive on a server: the real `AccessAPI`, and a wire to it that can be cut.
private final class Server: @unchecked Sendable {
    enum Cut { case beforeTheAnswer, inTheMiddle }

    let root: URL
    let devices: DeviceStore
    let config: ServerConfig
    let trigger = RunTrigger()
    private(set) var writer: ArchiveWriter!
    private(set) var wire: LoopbackHTTPServer!
    private let lock = NSLock()
    private var api: AccessAPI
    private var seen: [String] = [], whole: [String] = []
    private var before: (@Sendable (_ number: Int, _ path: String) async throws -> Cut?)?
    private var change: (@Sendable (_ path: String, _ answer: HTTPResponse) -> HTTPResponse)?

    /// The paths asked for since the last `quiet`.
    var asked: [String] { lock.withLock { seen } }
    var askedMails: [String] { asked.filter { $0.hasPrefix("/v1/blobs/") } }
    /// The mails that went out to their last byte.
    var sentMails: [String] { lock.withLock { whole } }

    init(filled: Bool = true) async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-sync-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appending(path: "mounted"), withIntermediateDirectories: true)
        let json = """
        {"intervalSeconds": 900, "secretsDirectory": "\(root.path)/mounted", "statusFile": "\(root.path)/status.json",
         "mcp": {"listen": "127.0.0.1:8000", "health": "0.0.0.0:8080", "allowedHosts": ["mcp.example.ziti:8727"], "audience": "mail",
                 "jwksURL": "https://broker.example.org/jwks.json", "users": {"jan": "jan"}, "directTokenFile": "/run/a/direct",
                 "directPerson": "jan", "timeZone": "UTC",
                 "web": {"listen": "127.0.0.1:8090", "host": "mail.example.org", "proxySecretFile": "/run/a/proxy"}},
         "access": {"listen": "127.0.0.1:8110", "allowedHosts": ["\(apiHost)"], "devicesFile": "\(root.path)/devices/devices.json"},
         "people": [{"id": "jan", "archive": "\(root.path)/jan", "accounts": []}]}
        """
        config = try JSONDecoder().decode(ServerConfig.self, from: Data(json.utf8))
        devices = try DeviceStore(file: root.appending(path: "devices/devices.json"))
        api = try Self.api(config, devices, trigger)
        writer = try ArchiveWriter(layout: ArchiveLayout.open(at: archive, create: true))
        if filled { try await fill() }
        _ = try await devices.approve(code: try await devices.request(name: "Mac", tokenDigest: sha256Hex(Data(token.utf8))).code, person: "jan")
        wire = try LoopbackHTTPServer { [weak self] line, send in self?.answer(line, send) }
    }

    deinit { wire?.stop() }

    var archive: URL { root.appending(path: "jan") }

    private static func api(_ config: ServerConfig, _ devices: DeviceStore, _ trigger: RunTrigger) throws -> AccessAPI {
        let pages = try DevicePages(store: devices, web: config.mcp!.web!, users: config.mcp!.users, proxySecret: String(repeating: "p", count: 32),
                                    timeZone: TimeZone(identifier: "UTC")!) { _ in }
        return try AccessAPI(config: config, devices: devices, pages: pages, trigger: trigger) { _ in }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse { await lock.withLock { api }.handle(request) }

    // MARK: The wire

    func onRequest(_ before: (@Sendable (_ number: Int, _ path: String) async throws -> Cut?)?) { lock.withLock { self.before = before } }
    func onAnswer(_ change: (@Sendable (_ path: String, _ answer: HTTPResponse) -> HTTPResponse)?) { lock.withLock { self.change = change } }
    /// Works as it should again, and counts anew.
    func quiet() {
        lock.withLock {
            before = nil
            change = nil
            seen = []
        }
    }

    private func answer(_ line: String, _ send: (Data) -> Bool) {
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count == 3 else { return }
        let path = parts[1]
        let (number, before, change) = lock.withLock {
            seen.append(path)
            return (seen.count, self.before, self.change)
        }
        final class Box: @unchecked Sendable { var cut: Cut?, answer: HTTPResponse? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached { [self] in
            do { box.cut = try await before?(number, path) } catch { Issue.record(error) }
            box.answer = await handle(HTTPRequest(method: parts[0], path: path, headers: ["host": apiHost, "authorization": "Bearer \(token)"], body: Data()))
            done.signal()
        }
        done.wait()
        guard box.cut != .beforeTheAnswer, var answer = box.answer else { return }
        answer = change?(path, answer) ?? answer
        var head = "HTTP/1.1 \(answer.status) x\r\nConnection: close\r\nContent-Length: \(answer.body.count)\r\n"
        for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
        guard box.cut == nil else {
            _ = send(Data((head + "\r\n").utf8) + answer.body.dropLast(answer.body.count / 2 + 1))
            return
        }
        let sent = send(Data((head + "\r\n").utf8) + answer.body)
        if sent, answer.status == 200, let size = answer.headers.first(where: { $0.0 == "X-Mail-Size" })?.1, !answer.body.isEmpty,
           let from = path.split(separator: "=").last.flatMap({ Int($0) }), String(from + answer.body.count) == size { lock.withLock { whole.append(path) } }
    }

    // MARK: The archive

    /// Everything an archive can hold, but no mail that was classified and then purged: the
    /// server's own index keeps the example of such a mail, a rebuild there would not, nor does a copy.
    private func fill() async throws {
        try await writer.register(AccountInfo(id: "parasec", kind: "imap", name: "jan@example.org"))
        try await writer.register(AccountInfo(id: "Büro 1", kind: "imap", name: "büro@example.org"))
        for i in 1...6 { try await add(mail("\(i)@example.org", subject: "Mail \(i)"), uid: UInt32(i)) }
        try await add(mail("b@example.org", subject: "Büro"), account: "Büro 1", uid: 1)
        try await add(mail("2@example.org", subject: "Mail 2"), mailbox: "Ablage/Zwei", uid: 1)  // the same mail twice
        // two mails, one Message-ID
        try await add(mail("same@example.org", from: "a@example.org", subject: "Erste"), uid: 20)
        try await add(mail("same@example.org", from: "b@example.org", subject: "Zweite"), uid: 21)
        _ = try await writer.updateFlags(account: "parasec", mailbox: "INBOX", uidValidity: 7, [RemoteFlags(uid: 1, flags: ["\\Seen"])])
        _ = try await writer.markGone(account: "parasec", mailbox: "INBOX", uidValidity: 7, uids: [4, 5])
        _ = try await writer.trash([id(4), id(5)])
        _ = try await writer.purge([id(5)])
        try await writer.setUserClassification(identity: id(3), category: .newsletter)
        _ = try await writer.place(identities: [id(6)], mailbox: "Ablage/Sechs")
        try await writer.saveNote(kind: .preference, text: "Rechnungen zuerst")
        try await writer.setMailboxRoles(account: "parasec", [RemoteMailbox(name: "Spam", specialUse: [.junk]), RemoteMailbox(name: "INBOX")])
    }

    func id(_ i: Int) -> String { "mid:<\(i)@example.org>" }

    @discardableResult
    func add(_ data: Data, account: String = "parasec", mailbox: String = "INBOX", uid: UInt32) async throws -> String {
        _ = try await writer.ingest(data, at: LocationInfo(account: account, mailbox: mailbox, uidValidity: 7, uid: uid,
                                                           internalDate: Date(timeIntervalSince1970: 1_790_000_000 + Double(uid) * 60)))
        return sha256Hex(data)
    }

    /// Events of any month, as if `mailkeeperd` had run then.
    func write(_ events: [JournalEvent], mails: [Data] = []) async throws {
        try replacing {
            let layout = try ArchiveLayout.openExisting(at: archive)
            for mail in mails { try layout.blobs.put(mail) }
            let journal = Journal(root: layout.journalURL)
            for event in events { try journal.append(event) }
            try journal.sync()
        }
        _ = try await writer.rebuildIndex()
        try replacing {}  // no reader gets into a new index before its writer has looked into it
    }

    var files: [String] { get throws { try mailFiles(writer.layout) } }

    func backUp() throws {
        try replacing { try FileManager.default.copyItem(at: archive, to: root.appending(path: "backup")) }
    }

    func restore() throws {
        try replacing {
            try FileManager.default.removeItem(at: archive)
            try FileManager.default.copyItem(at: root.appending(path: "backup"), to: archive)
        }
    }

    /// The process is stopped for this, as it would be.
    private func replacing(_ body: () throws -> Void) throws {
        writer = nil
        let fresh = try Self.api(config, devices, trigger)
        lock.withLock { api = fresh }
        try body()
        writer = try ArchiveWriter(layout: ArchiveLayout.openExisting(at: archive))
    }
}

private func mailFiles(_ layout: ArchiveLayout) throws -> [String] {
    try FileManager.default.subpathsOfDirectory(atPath: layout.blobsURL.path).filter { $0.hasSuffix(".eml") }.sorted()
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [ArchiveSync.Progress] = []
    func add(_ step: ArchiveSync.Progress) { lock.withLock { steps.append(step) } }
    var all: [ArchiveSync.Progress] { lock.withLock { steps } }
}

/// The copy on the Mac.
private final class Copy: @unchecked Sendable {
    let layout: ArchiveLayout
    private(set) var writer: ArchiveWriter!
    let client: ArchiveClient
    let marker: CopyMarker
    let steps = Steps()

    init(of server: Server, person: String = "jan", client given: ArchiveClient? = nil) throws {
        let address = URL(string: "http://127.0.0.1:\(server.wire.port)")!
        marker = CopyMarker(server: address.absoluteString, person: person, created: Date(timeIntervalSince1970: 1_800_000_000))
        layout = try ArchiveLayout.createCopy(at: server.root.appending(path: "copy-\(UUID().uuidString)"), marker: marker)
        writer = try ArchiveWriter(layout: layout)
        client = try given ?? #require(ArchiveClient(address: address, token: token))
    }

    func sync(free: Int64? = nil) -> ArchiveSync { ArchiveSync(client: client, writer: writer, marker: marker) { free } }

    @discardableResult
    func run() async throws -> ArchiveSync.Outcome { try await sync().run { steps.add($0) } }

    /// Something happens to the files while the app is not running.
    func closed(_ body: () throws -> Void) throws {
        writer = nil
        try body()
        writer = try ArchiveWriter(layout: layout)
    }

    /// The same as the server has, to the last byte.
    func isLike(_ server: Server, at place: SourceLocation = #_sourceLocation) throws {
        let mine = try facts(writer), theirs = try facts(server.writer)
        for key in theirs.keys.sorted() { #expect(mine[key] == theirs[key], "\(key)", sourceLocation: place) }
        #expect(try mailFiles(layout) == server.files, sourceLocation: place)
        for file in try server.files { #expect(try layout.blobs.verify(String(file.suffix(68).dropLast(4))), sourceLocation: place) }
        for file in try FileManager.default.subpathsOfDirectory(atPath: server.writer.layout.journalURL.path) where file.hasSuffix(".jsonl") {
            #expect(try Data(contentsOf: layout.journalURL.appending(path: file)) == Data(contentsOf: server.writer.layout.journalURL.appending(path: file)),
                    sourceLocation: place)
        }
    }

    var asides: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: layout.root.path).filter { $0.hasPrefix("journal-") } } }
}

private func edited(_ answer: HTTPResponse, _ edit: (inout [String: Any]) -> Void) -> HTTPResponse {
    guard var json = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any] else { return answer }
    edit(&json)
    var other = answer
    other.body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
    return other
}

private func isUnreachable(_ error: any Error) -> Bool {
    if case AdminClient.Failure.unreachable = error { true } else { false }
}

@Suite("Server-Archiv: Abgleich", .timeLimit(.minutes(2)))
struct ArchiveSyncTests {
    // MARK: Loading

    @Test func aFirstRunCopiesEverything() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let outcome = try await copy.run()
        try copy.isLike(server)
        let mails = try server.files.count
        #expect(mails == 8)
        #expect(outcome.loaded == mails && outcome.missing == 0 && outcome.setAside == nil && outcome.onlyHere == 0)
        #expect(outcome.manifest.person == "jan" && outcome.manifest.messages == mails)
        #expect(server.askedMails.count == mails && Set(server.askedMails).count == mails)
        // decisions first, or the trash would show up among the mails while they load
        #expect(server.asked[1].hasPrefix("/v1/journal/_archive/"))
        // newest first; four at a time, so not strictly
        let newest = [mail("same@example.org", from: "a@example.org", subject: "Erste"), mail("same@example.org", from: "b@example.org", subject: "Zweite"),
                      mail("6@example.org", subject: "Mail 6"), mail("4@example.org", subject: "Mail 4")].map(sha256Hex)
        #expect(server.askedMails.prefix(4).allSatisfy { path in newest.contains { path.contains($0) } })
        let steps = copy.steps.all
        #expect(steps.first == .init(loaded: 0, total: mails))
        #expect(steps.last == .init(loaded: mails, total: mails))
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0.loaded <= $1.loaded && $0.total <= $1.total } && steps.allSatisfy { $0.loaded <= $0.total })
    }

    @Test func aSecondRunAsksForNothingButTheManifest() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        server.quiet()
        let steps = copy.steps.all.count
        let outcome = try await copy.run()
        #expect(server.asked == ["/v1/archive"] && outcome.loaded == 0 && copy.steps.all.count == steps)
        // only a flag and a place that is gone: the mails are here, their identities known
        _ = try await server.writer.updateFlags(account: "parasec", mailbox: "INBOX", uidValidity: 7, [RemoteFlags(uid: 2, flags: ["\\Seen"])])
        _ = try await server.writer.markGone(account: "parasec", mailbox: "INBOX", uidValidity: 7, uids: [3])
        server.quiet()
        #expect(try await copy.run().loaded == 0)
        #expect(server.asked.count == 2 && server.askedMails.isEmpty)
        try copy.isLike(server)
    }

    /// At every single request, not only at a few.
    @Test(arguments: [Server.Cut.beforeTheAnswer, .inTheMiddle])
    fileprivate func cutOffAnywhereItGoesOn(how: Server.Cut) async throws {
        let server = try await Server()
        try await server.add(mail("big@example.org", subject: "Groß", body: String(repeating: "x", count: 9 << 20)), uid: 30)  // two pieces
        var requests = 0
        while true {
            let copy = try Copy(of: server), sent = server.sentMails.count, answered = requests
            server.quiet()
            server.onRequest { number, _ in number > answered ? how : nil }
            do {
                try await copy.run()
                break  // more requests than there are
            } catch { #expect(isUnreachable(error), "\(answered): \(error)") }
            server.quiet()
            let outcome = try await copy.run()
            #expect(outcome.missing == 0 && outcome.setAside == nil)
            try copy.isLike(server)
            let once = server.sentMails.dropFirst(sent)
            #expect(Set(once).count == once.count, "\(answered): a mail was loaded twice")
            requests += 1
        }
        #expect(requests > 12)
    }

    @Test func newMailWhileLoadingIsPickedUp() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        server.onRequest { [weak server] number, path in
            guard number == 6, let server else { return nil }
            #expect(path.hasPrefix("/v1/blobs/"))
            try await server.writer.register(AccountInfo(id: "neu", kind: "imap", name: "neu@example.org"))
            try await server.add(mail("n@example.org", subject: "Neu"), account: "neu", uid: 1)
            return nil
        }
        var sync = copy.sync()
        sync.lookAgain = .zero  // a first run can take hours: it looks again now and then
        let outcome = try await sync.run { copy.steps.add($0) }
        try copy.isLike(server)
        #expect(outcome.loaded == 9 && Set(server.askedMails).count == server.askedMails.count)
        #expect(copy.steps.all.first?.total == 8 && copy.steps.all.last == .init(loaded: 9, total: 9))

        // or by the next run, and nothing else then
        try await server.add(mail("n2@example.org", subject: "Neu 2"), account: "neu", uid: 2)
        server.quiet()
        #expect(try await copy.run().loaded == 1)
        #expect(server.askedMails.count == 1)
        try copy.isLike(server)
    }

    @Test func aMailPurgedMeanwhileDoesNotStopIt() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let gone = sha256Hex(mail("4@example.org", subject: "Mail 4"))  // in the trash
        server.onRequest { [weak server] _, path in
            if path.contains(gone), let server { _ = try await server.writer.purge([server.id(4)]) }
            return nil
        }
        let outcome = try await copy.run()
        #expect(outcome.missing == 1 && outcome.loaded == 7)
        #expect(try await copy.run().missing == 0)  // the purge has arrived
        try copy.isLike(server)
    }

    @Test func aDamagedAnswerIsNotKept() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let hit = sha256Hex(mail("1@example.org", subject: "Mail 1"))
        server.onAnswer { path, answer in
            guard path.contains(hit) else { return answer }
            var damaged = answer
            damaged.body[10] ^= 1
            return damaged
        }
        let outcome = try await copy.run()
        #expect(outcome.missing == 1 && outcome.loaded == 7)
        #expect(!copy.layout.blobs.contains(hit))
        #expect(server.askedMails.filter { $0.contains(hit) }.count == 2)  // once more, then no longer
        #expect(copy.steps.all.last == .init(loaded: 7, total: 8))
        #expect(try mailFiles(copy.layout).count == 7)
        server.quiet()
        let healed = try await copy.run()
        #expect(healed.missing == 0 && healed.loaded == 1)
        try copy.isLike(server)
    }

    /// Damaged once on the way: nobody needs to hear about it.
    @Test func aMailDamagedOnTheWayIsAskedForOnceMore() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        server.onAnswer { [weak server] path, answer in
            guard path.hasPrefix("/v1/blobs/"), server?.asked.filter({ $0 == path }).count == 1 else { return answer }
            var damaged = answer
            damaged.body.append(0)
            return damaged
        }
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    // MARK: A server from a backup

    @Test(arguments: [false, true])
    func aServerFromABackupSetsTheJournalAside(goesOn: Bool) async throws {
        let server = try await Server()
        try server.backUp()
        let x = try await server.add(mail("x@example.org", subject: "X"), uid: 40)
        let y = try await server.add(mail("y@example.org", subject: "Y"), uid: 41)
        let copy = try Copy(of: server)
        try await copy.run()
        let before = try mailFiles(copy.layout)
        let old = try Data(contentsOf: copy.layout.journalURL.appending(path: "parasec/\(Journal.month(Date().timeIntervalSince1970)).jsonl"))

        try server.restore()
        var expected = 2
        if goesOn {
            // other mails under the same UIDs; one of the two comes back, one is deleted there
            try await server.add(mail("z@example.org", subject: "Z"), uid: 40)
            try await server.add(mail("y@example.org", subject: "Y"), uid: 42)
            _ = try await server.writer.purge([server.id(4)])
            expected = 1
        }
        server.quiet()
        let outcome = try await copy.run()
        let name = try #require(outcome.setAside)
        #expect(outcome.onlyHere == expected && outcome.missing == 0)
        #expect(name.wholeMatch(of: /journal-\d{8}T\d{6}Z/) != nil)
        #expect(try copy.asides == [name])
        #expect(try Data(contentsOf: copy.layout.root.appending(path: name).appending(path: "parasec/\(Journal.month(Date().timeIntervalSince1970)).jsonl")) == old)
        // no mail file is gone but the one deleted there
        let now = try mailFiles(copy.layout), gone = Set(before).subtracting(now)
        #expect(gone.count == (goesOn ? 1 : 0) && now.contains { $0.contains(x) } && now.contains { $0.contains(y) })
        let mine = try facts(copy.writer), theirs = try facts(server.writer)
        for key in theirs.keys.sorted() { #expect(mine[key] == theirs[key], "\(key)") }
        #expect(server.askedMails.count == (goesOn ? 1 : 0))  // the rest is here

        // The app ends before it has noted that: said again, and not twice as many.
        let again = try await copy.run()
        #expect(again.setAside == name && again.onlyHere == expected)
        try await copy.writer.forgetSetAside()
        let next = try await copy.run()
        #expect(next.setAside == nil && next.onlyHere == expected)
        // one that comes back no longer counts
        try await server.add(mail("x@example.org", subject: "X"), uid: 50)
        #expect(try await copy.run().onlyHere == expected - 1)
    }

    /// The person has to hear of it even if the line breaks before the run is through.
    @Test func whatWasSetAsideIsToldByTheRunThatGetsThrough() async throws {
        let server = try await Server()
        try server.backUp()
        try await server.add(mail("x@example.org", subject: "X"), uid: 40)
        let full = try Copy(of: server)
        try await full.run()
        try full.closed {
            for part in ["journal", "blobs", "index.sqlite"] {
                try FileManager.default.copyItem(at: full.layout.root.appending(path: part), to: server.root.appending(path: "full-" + part))
            }
        }
        try server.restore()
        try await server.add(mail("z@example.org", subject: "Z"), uid: 40)
        var answered = 1
        while true {
            // the same copy as above, without loading it again
            let copy = try Copy(of: server)
            try copy.closed {
                for part in ["journal", "blobs", "index.sqlite"] {
                    try? FileManager.default.removeItem(at: copy.layout.root.appending(path: part))
                    try FileManager.default.copyItem(at: server.root.appending(path: "full-" + part), to: copy.layout.root.appending(path: part))
                }
            }
            let limit = answered
            server.quiet()
            server.onRequest { number, _ in number > limit ? .beforeTheAnswer : nil }
            let sync = copy.sync(free: 0)  // no question of space
            var outcome = try? await sync.run { _ in }
            let through = outcome != nil
            if !through {
                server.quiet()
                outcome = try await sync.run { _ in }
            }
            #expect(outcome?.setAside != nil && outcome?.onlyHere == 1 && outcome?.missing == 0, "\(answered)")
            #expect(try copy.asides.count == 1)
            #expect(try facts(copy.writer) == facts(server.writer))
            if through { break }
            answered += 1
        }
        #expect(answered > 3)
    }

    /// The folder is renamed, the index not emptied yet.
    @Test func aCrashWhileSettingAsideIsToldToo() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        let name = "journal-20261229T140500Z"
        try copy.closed {
            let fm = FileManager.default
            try Database(path: copy.layout.indexURL.path).run("INSERT INTO copy_aside(name) VALUES (?)", [.text(name)])
            try fm.moveItem(at: copy.layout.journalURL, to: copy.layout.root.appending(path: name))
            try fm.createDirectory(at: copy.layout.journalURL, withIntermediateDirectories: false)
        }
        server.quiet()
        let outcome = try await copy.sync(free: 0).run { _ in }  // the mails are here: no question of space
        #expect(outcome.setAside == name && outcome.onlyHere == 0 && server.askedMails.isEmpty)
        try copy.isLike(server)
    }

    /// A crash while the very first piece was written: as many bytes as there, but not the same.
    @Test func bytesThatDifferAreADivergence() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let name = "parasec/\(Journal.month(Date().timeIntervalSince1970)).jsonl"
        var bytes = try Data(contentsOf: server.writer.layout.journalURL.appending(path: name))
        bytes[3] ^= 1
        let url = copy.layout.journalURL.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        #expect(try await copy.run().setAside != nil)
        try copy.isLike(server)
    }

    @Test func aSecondDivergenceInOneRunIsAnError() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        server.onAnswer { path, answer in
            guard path == "/v1/archive" else { return answer }
            return edited(answer) { json in
                json["files"] = (json["files"] as? [[String: Any]])?.map { $0.merging(["sha256": String(repeating: "0", count: 64)]) { $1 } }
            }
        }
        await #expect(throws: ArchiveSync.Problem.keepsDiverging) { try await copy.run() }
        #expect(server.asked.filter { $0 == "/v1/archive" }.count == 2)
        server.quiet()
        try await copy.run()
        try copy.isLike(server)
    }

    // MARK: What is here already

    /// The index is lost, journal and mails are not: only the identities are asked for.
    @Test func aLostIndexCostsOnlyQuestions() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        try copy.closed {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: copy.layout.indexURL.path + suffix) }
            // one mail is damaged so that the server's is longer, one so that it is shorter
            let short = copy.layout.blobs.url(for: sha256Hex(mail("1@example.org", subject: "Mail 1")))
            let long = copy.layout.blobs.url(for: sha256Hex(mail("2@example.org", subject: "Mail 2")))
            try Data("kurz".utf8).write(to: short)
            try (Data(contentsOf: long) + Data("mehr".utf8)).write(to: long)
            // and one keeps its size
            let same = copy.layout.blobs.url(for: sha256Hex(mail("3@example.org", subject: "Mail 3")))
            var bytes = try Data(contentsOf: same)
            bytes[5] ^= 1
            try bytes.write(to: same)
        }
        server.quiet()
        let outcome = try await copy.run()
        #expect(outcome.loaded == 3 && outcome.missing == 0 && outcome.setAside == nil)
        #expect(!server.asked.contains { $0.hasPrefix("/v1/journal") })
        #expect(server.askedMails.filter { $0.hasSuffix("from=0") }.count == 3)
        try copy.isLike(server)
    }

    /// The same while the server is inconsistent, with a damaged file that cannot be deleted.
    @Test func aFileThatCannotBeDeletedDoesNotHoldTheRun() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        _ = try await server.writer.updateFlags(account: "parasec", mailbox: "INBOX", uidValidity: 7, [RemoteFlags(uid: 2, flags: ["\\Seen"])])
        let file = copy.layout.blobs.url(for: sha256Hex(mail("2@example.org", subject: "Mail 2"))), folder = file.deletingLastPathComponent().path
        try Data("kaputt".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        server.onAnswer { path, answer in
            guard path == "/v1/archive" else { return answer }
            return edited(answer) { json in
                json["files"] = (json["files"] as? [[String: Any]] ?? []) + [["name": "zzz/2026-01.jsonl", "size": 5, "sha256": String(repeating: "0", count: 64)]]
            }
        }
        await #expect(throws: ArchiveSync.Problem.keepsDiverging) { try await copy.run() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    /// A disk that does not keep what it is given must not hold the run for ever.
    @Test func aFileThatIsNeverRightDoesNotStopTheRun() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let hit = copy.layout.blobs.url(for: sha256Hex(mail("1@example.org", subject: "Mail 1")))
        // two others are damaged on the server: the count goes on when this one comes again, and with it the damage
        let others = [6, 2].map { sha256Hex(mail("\($0)@example.org", subject: "Mail \($0)")) }
        server.onAnswer { path, answer in
            guard others.contains(where: path.contains) else { return answer }
            return HTTPResponse(status: 200, headers: answer.headers, body: answer.body.dropLast())
        }
        let outcome = try await copy.sync().run { _ in
            if FileManager.default.fileExists(atPath: hit.path) { try? Data("kaputt".utf8).write(to: hit) }
        }
        #expect(server.askedMails.filter { $0.contains(hit.deletingPathExtension().lastPathComponent) }.count == 2)
        #expect(outcome.missing == 4 && outcome.missingMails == 3)  // places and mails: one of the others is in two folders
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    @Test func mailsReportedDamagedAreLoadedAgain() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        let sha = sha256Hex(mail("1@example.org", subject: "Mail 1"))
        try Data("kaputt".utf8).write(to: copy.layout.blobs.url(for: sha))
        try await copy.writer.reloadCopied([sha])
        server.quiet()
        #expect(try await copy.run().loaded == 1)
        #expect(server.askedMails.count == 1)
        try copy.isLike(server)
    }

    // MARK: Refusals

    @Test func anotherPersonsArchiveIsRefused() async throws {
        let server = try await Server()
        let copy = try Copy(of: server, person: "katja")
        let before = try FileManager.default.subpathsOfDirectory(atPath: copy.layout.root.path).sorted()
        await #expect(throws: ArchiveSync.Problem.wrongPerson) { try await copy.run() }
        #expect(server.asked == ["/v1/archive"])
        #expect(try FileManager.default.subpathsOfDirectory(atPath: copy.layout.root.path).sorted() == before)
        let tables = try Database(path: copy.layout.indexURL.path).query("SELECT name FROM sqlite_master WHERE name LIKE 'copy_%'") { $0.text(0) ?? "" }
        #expect(tables.isEmpty)
    }

    @Test func tooLittleSpaceIsSaidBefore() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let manifest = try await copy.client.manifest(), bytes = manifest.files.reduce(manifest.bytes) { $0 + $1.size }, needed = bytes + bytes / 4 + (1 << 30)
        server.quiet()
        await #expect(throws: ArchiveSync.Problem.notEnoughSpace(needed: needed, free: needed - 1)) {
            try await copy.sync(free: needed - 1).run { _ in }
        }
        #expect(server.asked == ["/v1/archive"])
        // whatever the server says, it is a number
        server.onAnswer { _, answer in edited(answer) { $0["bytes"] = Int64.max } }
        await #expect(throws: ArchiveSync.Problem.notEnoughSpace(needed: .max, free: 5)) { try await copy.sync(free: 5).run { _ in } }
        server.quiet()
        _ = try await copy.sync(free: needed).run { _ in }
        // later only what is new comes, and that is little
        _ = try await copy.sync(free: 0).run { _ in }
        try copy.isLike(server)
    }

    @Test(arguments: [0, 2])
    func anOlderOrNewerServerIsNamed(version: Int) async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let problem: ArchiveSync.Problem = version == 0 ? .serverTooOld : .appTooOld
        for changed in [false, true] {  // another version may look different altogether
            server.onAnswer { _, answer in
                edited(answer) { json in
                    json["protocolVersion"] = version
                    if changed { json["person"] = ["name": "jan"] }
                }
            }
            await #expect(throws: problem) { try await copy.run() }
            await #expect(throws: problem) { try await copy.client.standing() }
        }
        #expect(try mailFiles(copy.layout).isEmpty)
    }

    // MARK: A server that is wrong

    private enum Wrong: CaseIterable { case checksums, aFileThatIsNotThere, aFileOfOursThatIsNotThere }

    /// The app asks every minute. That must neither fill the disk nor leave the person without mails.
    @Test(arguments: Wrong.allCases)
    private func aServerThatStaysInconsistentDoesNotEmptyTheCopy(how: Wrong) async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        _ = try await server.writer.updateFlags(account: "parasec", mailbox: "INBOX", uidValidity: 7, [RemoteFlags(uid: 2, flags: ["\\Seen"])])
        let whole = try facts(server.writer)
        func isBad() {
            server.quiet()
            server.onAnswer { path, answer in
                if how == .aFileOfOursThatIsNotThere, path.hasPrefix("/v1/journal/parasec/") { return AdminAPI.refusal(AdminError(404, "not_found", "no")) }
                guard path == "/v1/archive", how != .aFileOfOursThatIsNotThere else { return answer }
                return edited(answer) { json in
                    let files = json["files"] as? [[String: Any]] ?? []
                    let zeros = String(repeating: "0", count: 64)
                    json["files"] = how == .checksums ? files.map { $0.merging(["sha256": zeros]) { $1 } }
                        : [["name": "aaa/2026-01.jsonl", "size": 5, "sha256": zeros]] + files
                }
            }
        }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // only checksums speak against the journal here; starting over is no use for the others
        let asides = how == .checksums ? [1, 1, 1, 2, 2] : [0, 0, 0, 0, 0]
        for (minutes, expected) in zip([0.0, 1, 300, 361, 362], asides) {
            isBad()
            var sync = copy.sync()
            sync.now = { start + minutes * 60 }
            await #expect(throws: ArchiveSync.Problem.keepsDiverging) { try await sync.run { _ in } }
            #expect(try copy.asides.count == expected, "\(minutes)")
            let now = try facts(copy.writer)
            for key in ["messages", "files", "decisions", "placements"] { #expect(now[key] == whole[key], "\(minutes) \(key)") }
            #expect(server.askedMails.isEmpty)
        }
        // healthy again: at once, not only after six hours
        server.quiet()
        var sync = copy.sync()
        sync.now = { start + 363 * 60 }
        let outcome = try await sync.run { _ in }
        #expect((outcome.setAside != nil) == (how == .checksums) && outcome.onlyHere == 0 && outcome.missing == 0)
        try copy.isLike(server)
        try await copy.writer.forgetSetAside()
        #expect(try await copy.run().setAside == nil)
    }

    // MARK: Months

    private static let january = 1_799_539_200.0, february = 1_802_217_600.0, march = 1_804_636_800.0
    private static let monthMails = (1...5).map { mail("m\($0)@example.org", subject: "Monat \($0)") }

    private static func seen(_ i: Int, _ time: Double, flags: [String] = []) -> JournalEvent {
        .seen(LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: UInt32(i), internalDate: Date(timeIntervalSince1970: january + Double(i)), flags: flags),
              sha256: sha256Hex(monthMails[i - 1]), time: time)
    }

    private static func ofJanuary() -> [JournalEvent] {
        [.account("a", kind: "imap", name: "a", time: january), seen(1, january), seen(2, january + 1), seen(3, january + 2),
         .trash(.trashed, identity: "mid:<m2@example.org>", time: january + 3)]
    }

    /// Takes back what January did: nothing of it may be undone when January comes later.
    private static func ofFebruary() -> [JournalEvent] {
        [.gone(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 1, time: february), seen(3, february, flags: ["\\Seen"]), seen(4, february + 1),
         .trash(.untrashed, identity: "mid:<m2@example.org>", time: february + 2)]
    }

    @Test(arguments: [404, 409])
    func aMonthThatComesLateChangesNothingOfTheNext(status: Int) async throws {
        let server = try await Server(filled: false)
        try await server.write(Self.ofJanuary() + Self.ofFebruary(), mails: Array(Self.monthMails.prefix(4)))
        let copy = try Copy(of: server)
        for _ in 0..<2 {
            server.onAnswer { path, answer in path.contains("/2027-01.jsonl") ? AdminAPI.refusal(AdminError(status, "code", "no")) : answer }
            await #expect(throws: ArchiveSync.Problem.keepsDiverging) { try await copy.run() }
        }
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
        #expect(Set(server.askedMails).count == 4 && server.askedMails.count == 4)
        server.quiet()
        _ = try await copy.run()
        #expect(server.asked == ["/v1/archive"])
    }

    enum Break: CaseIterable { case none, line, crash }

    /// The first run gets through without January. Then it is there, and all is read anew, even if
    /// something breaks before that.
    @Test(arguments: Break.allCases)
    func aMonthThatWasNotListedIsReadInItsPlace(how: Break) async throws {
        let server = try await Server(filled: false)
        try await server.write(Self.ofJanuary() + Self.ofFebruary(), mails: Array(Self.monthMails.prefix(4)))
        let copy = try Copy(of: server)
        server.onAnswer { path, answer in
            guard path == "/v1/archive" else { return answer }
            return edited(answer) { json in json["files"] = (json["files"] as? [[String: Any]])?.filter { !("\($0["name"] ?? "")".hasSuffix("2027-01.jsonl")) } }
        }
        #expect(try await copy.run().loaded == 2)
        let loaded = server.askedMails
        server.quiet()
        switch how {
        case .none: break
        case .line:  // one of the two late files is here, the other is not
            server.onRequest { number, _ in number > 2 ? .beforeTheAnswer : nil }
            await #expect { try await copy.run() } throws: { isUnreachable($0) }
            server.quiet()
        case .crash:
            for folder in ["_archive", "a"] {
                let name = folder + "/2027-01.jsonl"
                try await copy.writer.appendCopied(try Data(contentsOf: server.writer.layout.journalURL.appending(path: name)), to: name, at: 0)
            }
            try copy.closed {}
        }
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
        #expect(Set(server.askedMails).isDisjoint(with: loaded) && server.askedMails.count == 2)
    }

    /// Reading anew empties the index. What is on this disk is back in it before anything is asked for.
    @Test(arguments: [false, true])
    func aBreakAfterReadingAnewHidesNothing(asked: Bool) async throws {
        let server = try await Server(filled: false)
        try await server.write(Self.ofJanuary() + Self.ofFebruary(), mails: Array(Self.monthMails.prefix(4)))
        // more than one step: only the first is asked for, and the mail that is new is in it
        for i in 0..<220 { try await server.add(mail("o\(i)@example.org", subject: "Andere \(i)"), account: "b", uid: UInt32(i + 1)) }
        let copy = try Copy(of: server)
        if !asked {  // a month that comes late, or the person's own wish
            server.onAnswer { path, answer in
                guard path == "/v1/archive" else { return answer }
                return edited(answer) { json in json["files"] = (json["files"] as? [[String: Any]])?.filter { !("\($0["name"] ?? "")".hasSuffix("2027-01.jsonl")) } }
            }
        }
        try await copy.run()
        func visible() throws -> Int { try facts(copy.writer)["files"]!.count }
        let before = try visible()
        #expect(before == (asked ? 224 : 222))
        if asked { try await copy.writer.resetCopy(settingJournalAsideAs: nil) }
        try await server.add(mail("n@example.org", subject: "Neu"), account: "b", uid: 900)
        server.quiet()
        server.onRequest { _, path in path.hasPrefix("/v1/blobs/") ? .beforeTheAnswer : nil }
        await #expect { try await copy.run() } throws: { isUnreachable($0) }
        #expect(try visible() >= before)
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
        #expect(server.askedMails.count == (asked ? 1 : 3))
    }

    /// The person's own wish: the server is not needed for it, so a line that breaks right after it, or
    /// a restart without the server, changes nothing.
    @Test func readingAnewNeedsNoServer() async throws {
        let server = try await Server()
        for i in 100..<320 { try await server.add(mail("o\(i)@example.org", subject: "Andere \(i)"), uid: UInt32(i)) }
        let copy = try Copy(of: server)
        try await copy.run()
        let before = try facts(copy.writer)
        server.quiet()
        server.onRequest { _, _ in .beforeTheAnswer }
        try await copy.sync().readAnew()
        #expect(try facts(copy.writer) == before && server.asked.isEmpty)
        await #expect { try await copy.run() } throws: { isUnreachable($0) }
        #expect(try facts(copy.writer) == before)
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
        #expect(server.askedMails.isEmpty)
    }

    /// Said while the old journal is still in its place, and only when there is a reason.
    @Test func startingOverIsSaidBeforehand() async throws {
        let server = try await Server()
        try server.backUp()
        try await server.add(mail("x@example.org", subject: "X"), uid: 340)
        let copy = try Copy(of: server), asidesThen = Mutex<[Int]>([])
        var sync = copy.sync()
        let root = copy.layout.root.path
        sync.startsOver = {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            asidesThen.withLock { $0.append(names.filter { $0.hasPrefix("journal-") }.count) }
        }
        _ = try await sync.run { _ in }
        #expect(asidesThen.withLock { $0 } == [])
        try server.restore()
        #expect(try await sync.run { _ in }.setAside != nil)
        #expect(asidesThen.withLock { $0 } == [0])
    }

    /// The same after a journal was set aside, also if the line breaks before the new one is complete.
    @Test(arguments: [false, true])
    func aBreakAfterSettingAsideHidesNothing(inTheJournal: Bool) async throws {
        let server = try await Server()
        for i in 100..<320 { try await server.add(mail("o\(i)@example.org", subject: "Andere \(i)"), uid: UInt32(i)) }
        try server.backUp()
        try await server.add(mail("x@example.org", subject: "X"), uid: 340)
        let copy = try Copy(of: server)
        try await copy.run()
        try server.restore()
        for i in 350..<353 { try await server.add(mail("n\(i)@example.org", subject: "Neu \(i)"), uid: UInt32(i)) }
        server.quiet()
        if inTheJournal {
            server.onRequest { number, _ in number > 5 ? .beforeTheAnswer : nil }
            await #expect { try await copy.run() } throws: { isUnreachable($0) }
            #expect(try copy.asides.count == 1 && server.askedMails.isEmpty)
            server.quiet()
        }
        server.onRequest { _, path in path.hasPrefix("/v1/blobs/") ? .beforeTheAnswer : nil }
        await #expect { try await copy.run() } throws: { isUnreachable($0) }
        #expect(try facts(copy.writer)["files"]!.count == 228)  // all but the one the server does not know
        server.quiet()
        #expect(try await copy.run().onlyHere == 1)
        #expect(try facts(copy.writer) == facts(server.writer))
    }

    /// The rest of the old month comes before the new one: nothing to read anew.
    @Test func theTurnOfTheMonthIsNothingSpecial() async throws {
        let server = try await Server(filled: false)
        try await server.write(Self.ofJanuary(), mails: Self.monthMails)
        let copy = try Copy(of: server)
        let index = copy.layout.indexURL.path
        // a row the journal knows nothing about: gone when the index is made anew
        server.onRequest { [weak server] number, path in
            guard number == 4, let server else { return nil }
            #expect(path.hasPrefix("/v1/blobs/"))
            try Database(path: index).run("INSERT INTO accounts(id, kind, display_name, created) VALUES ('sentinel', 'x', 'x', 0)")
            try await server.write([Self.seen(5, Self.january + 9)] + Self.ofFebruary())
            return nil
        }
        var sync = copy.sync()
        sync.lookAgain = .zero
        #expect(try await sync.run { _ in }.missing == 0)
        #expect(server.asked.contains { $0.contains("2027-02") })
        // and once more between two runs
        server.quiet()
        try await server.write([.gone(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 4, time: Self.february + 9), Self.seen(3, Self.march)])
        try await copy.run()
        let db = try Database(path: index)
        #expect(try db.queryOne("SELECT 1 FROM accounts WHERE id = 'sentinel'") { _ in true } == true)
        try db.run("DELETE FROM accounts WHERE id = 'sentinel'")
        try copy.isLike(server)
    }

    /// What is listed is checked before anything here is judged by it.
    @Test func aListThatCannotBeRightChangesNothing() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        let good: [String: Any] = ["name": "neu/2026-01.jsonl", "size": 5, "sha256": sha256Hex(Data())]
        let bad: [[[String: Any]]] = [("name", "../2026-01.jsonl"), ("name", "a/../b.jsonl"), ("name", ""), ("size", -1), ("sha256", "x")].map { (field: String, value: Any) in
            [good.merging([field: value]) { $1 }]
        } + [[good, good]]
        for files in bad {
            for alone in [false, true] {
                server.quiet()
                server.onAnswer { [data = try JSONSerialization.data(withJSONObject: files)] _, answer in
                    edited(answer) { json in
                        let more = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
                        json["files"] = (alone ? [] : json["files"] as? [[String: Any]] ?? []) + more
                    }
                }
                await #expect(throws: AdminClient.Failure.notTheAPI, "\(files)") { try await copy.run() }
                #expect(server.asked == ["/v1/archive"])
            }
        }
        for field in ["bytes", "messages"] {
            server.onAnswer { _, answer in edited(answer) { $0[field] = -1 } }
            await #expect(throws: AdminClient.Failure.notTheAPI) { try await copy.run() }
        }
        #expect(try copy.asides.isEmpty)
        try copy.isLike(server)
    }

    /// That mail is missing, the others are here.
    @Test(arguments: ["huge", "changes", "empty piece", "no identity"])
    func aMailDescribedWronglyDoesNotStopTheOthers(what: String) async throws {
        let server = try await Server()
        let big = try await server.add(mail("big@example.org", subject: "Groß", body: String(repeating: "x", count: 9 << 20)), uid: 30)
        let copy = try Copy(of: server)
        server.onAnswer { path, answer in
            guard path.contains(big) else { return answer }
            var other = answer
            func set(_ name: String, _ value: String) { other.headers = other.headers.map { $0.0 == name ? (name, value) : $0 } }
            let isFirst = path.hasSuffix("from=0")
            switch what {
            case "huge": set("X-Mail-Size", String(2 << 30))
            case "changes": if !isFirst { set("X-Mail-Size", String(20 << 20)) }
            case "empty piece": if !isFirst { other.body = Data() }
            default: set("X-Mail-Identity", "")
            }
            return other
        }
        let outcome = try await copy.run()
        #expect(outcome.missing == 1 && outcome.loaded == 8)
        #expect(server.askedMails.filter { $0.contains(big) }.count <= 4)
        #expect(!copy.layout.blobs.contains(big))
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    @Test func answersHaveALimit() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        for part in ["/v1/archive", "/v1/journal/", "/v1/blobs/"] {
            server.onAnswer { path, answer in
                guard path.hasPrefix(part) else { return answer }
                return HTTPResponse(status: 200, headers: answer.headers, body: answer.body + Data(repeating: 0x0A, count: 10 << 20))
            }
            await #expect(throws: AdminClient.Failure.notTheAPI, "\(part)") { try await copy.run() }
        }
        server.onAnswer { path, answer in
            guard path.hasPrefix("/v1/blobs/") else { return answer }
            return HTTPResponse(status: 200, headers: answer.headers.map { $0.0 == "X-Mail-Size" ? ($0.0, "-1") : $0 }, body: answer.body)
        }
        await #expect(throws: AdminClient.Failure.notTheAPI) { try await copy.run() }
        server.quiet()
        try await copy.run()
        try copy.isLike(server)

        // one that never ends and does not say so
        final class Count: @unchecked Sendable { let lock = NSLock(); var megabytes = 0 }
        let count = Count(), limit = 300
        let endless = try LoopbackHTTPServer { _, send in
            _ = send(Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8))
            let megabyte = Data(repeating: 0x20, count: 1 << 20)
            for _ in 0..<limit where send(megabyte) { count.lock.withLock { count.megabytes += 1 } }
        }
        defer { endless.stop() }
        let client = try #require(ArchiveClient(address: URL(string: "http://127.0.0.1:\(endless.port)")!, token: token))
        defer { client.close() }
        await #expect(throws: AdminClient.Failure.notTheAPI) { try await client.manifest() }
        #expect(count.lock.withLock { count.megabytes } < 100)
    }

    /// One mail the server cannot read is that mail's trouble, three are the server's.
    @Test(arguments: [1, 2, 3])
    func aMailTheServerCannotReadIsMissing(count: Int) async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let hit = [1, 3, 6].prefix(count).map { sha256Hex(mail("\($0)@example.org", subject: "Mail \($0)")) }
        server.onAnswer { path, answer in
            hit.contains(where: path.contains) ? AdminAPI.refusal(AdminError(503, "unavailable", "no")) : answer
        }
        if count < 3 {
            let outcome = try await copy.run()
            #expect(outcome.missing == count && outcome.loaded == 8 - count)
            for sha in hit { #expect(server.askedMails.filter { $0.contains(sha) }.count == 2) }
        } else {
            await #expect(throws: AdminClient.Failure.refused(status: 503, code: "unavailable", message: "no")) { try await copy.run() }
        }
        server.quiet()
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    /// Three are enough to end every run, and they are the newest. The others get here all the same.
    @Test func mailsTheServerCannotReadDoNotHideTheOthers() async throws {
        let server = try await Server()
        for i in 50..<70 { try await server.add(mail("o\(i)@example.org", subject: "Andere \(i)"), uid: UInt32(i)) }
        var broken: [String] = []
        for i in 101...103 { broken.append(try await server.add(mail("k\(i)@example.org", subject: "Kaputt \(i)"), uid: UInt32(i))) }
        let copy = try Copy(of: server)
        server.onAnswer { [broken] path, answer in
            broken.contains(where: path.contains) ? AdminAPI.refusal(AdminError(503, "unavailable", "no")) : answer
        }
        func visible() throws -> Int { try facts(copy.writer)["files"]!.count }
        for run in 1...3 {
            await #expect(throws: AdminClient.Failure.refused(status: 503, code: "unavailable", message: "no")) { try await copy.run() }
            #expect(try visible() == mailFiles(copy.layout).count && visible() > 0, "\(run)")
            if run > 1 { #expect(try visible() == 28, "\(run)") }
        }
        server.quiet()
        #expect(try await copy.run().loaded == 3)
        try copy.isLike(server)
    }

    /// In trouble only for a moment.
    @Test func aMailRefusedOnceIsAskedForOnceMore() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        server.onAnswer { [weak server] path, answer in
            guard path.hasPrefix("/v1/blobs/"), server?.asked.filter({ $0 == path }).count == 1 else { return answer }
            return AdminAPI.refusal(AdminError(503, "unavailable", "no"))
        }
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    /// The index is lost and the mail is here, undamaged. What the server says about it decides.
    @Test(arguments: ["gone", "longer", "shorter"])
    func aGoodFileWaitsOnlyForItsIdentity(there: String) async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        try await copy.run()
        try copy.closed {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: copy.layout.indexURL.path + suffix) }
        }
        let data = mail("1@example.org", subject: "Mail 1"), file = server.writer.layout.blobs.url(for: sha256Hex(data))
        switch there {
        case "gone": try FileManager.default.removeItem(at: file)
        case "longer": try (data + data).write(to: file)
        default: try data.dropLast(9).write(to: file)
        }
        let outcome = try await copy.run()
        #expect(outcome.missing == (there == "gone" ? 1 : 0) && outcome.loaded == 0)
        #expect(try copy.layout.blobs.verify(sha256Hex(data)))
        if there != "gone" { #expect(try facts(copy.writer) == facts(server.writer)) }
        // the server is repaired
        try data.write(to: file)
        #expect(try await copy.run().missing == 0)
        try copy.isLike(server)
    }

    /// Revoked, or in trouble: the run ends and says so, what is here stays.
    @Test(arguments: [401, 503])
    func aRefusalInTheMiddleEndsTheRun(status: Int) async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        server.onAnswer { [weak server] path, answer in
            guard path.hasPrefix("/v1/blobs/"), server?.askedMails.count ?? 0 > 3 else { return answer }
            return AdminAPI.refusal(AdminError(status, "code", "no"))
        }
        await #expect(throws: AdminClient.Failure.refused(status: status, code: "code", message: "no")) { try await copy.run() }
        #expect(try mailFiles(copy.layout).count == 3)
        #expect(server.askedMails.count <= (status == 401 ? 7 : 15))  // a 503 is asked once more; the third mail with one is the last
        server.quiet()
        #expect(try await copy.run().loaded == 5)
        try copy.isLike(server)
    }

    /// Cancelled before it began, a call can be over before anybody waits for it.
    @Test func aCallThatEndsBeforeAnybodyWaitsReturns() async throws {
        let answers = Answers(), task = URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:9/")!)
        await #expect {
            _ = try await answers.answer(to: task) { answers.urlSession(.shared, task: task, didCompleteWithError: URLError(.cancelled)) }
        } throws: { ($0 as? URLError)?.code == .cancelled }
    }

    @Test func aCancelledRunStopsAndGoesOnLater() async throws {
        let server = try await Server()
        let copy = try Copy(of: server)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        server.onRequest { _, path in
            guard path.hasPrefix("/v1/blobs/") else { return nil }
            start.yield()
            try? await Task.sleep(for: .milliseconds(300))
            return nil
        }
        let run = Task { try await copy.run() }
        var waiting = started.makeAsyncIterator()
        await waiting.next()
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(server.askedMails.count <= 4)
        server.quiet()
        try await copy.run()
        try copy.isLike(server)
    }

    // MARK: The client

    @Test func noRedirectNoProxy() async throws {
        let elsewhere = try LoopbackHTTPServer { _, send in _ = send(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)) }
        defer { elsewhere.stop() }
        let port = elsewhere.port
        let server = try LoopbackHTTPServer { _, send in
            _ = send(Data("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        defer { server.stop() }
        let client = try #require(ArchiveClient(address: URL(string: "http://127.0.0.1:\(server.port)")!, token: token))
        defer { client.close() }
        await #expect(throws: AdminClient.Failure.notTheAPI) { try await client.manifest() }
        await #expect(throws: AdminClient.Failure.notTheAPI) { try await client.blob(String(repeating: "0a", count: 32), from: 0) }
        #expect(elsewhere.requests.isEmpty)
        for bad in ["ftp://h:1", "http://u:p@h:1", "http://h:1/path", "http://h:1/?q=1", "mailto:x"] {
            #expect(ArchiveClient(address: URL(string: bad)!, token: token) == nil, "\(bad)")
        }
        #expect(ArchiveClient(address: URL(string: "http://h:1")!, token: "a\r\nb") == nil)
        // over http a proxy of the system would read token and mails
        #expect(ServerLine.settings(scheme: "http", idle: 60).connectionProxyDictionary?.isEmpty == true)
        #expect(ServerLine.settings(scheme: "https", idle: 60).connectionProxyDictionary == nil)
    }

    @Test func aSlowAnswerArrivesADeadLineIsNoticed() async throws {
        let sha = String(repeating: "0a", count: 32)
        let slow = try LoopbackHTTPServer { _, send in
            _ = send(Data("HTTP/1.1 200 OK\r\nX-Mail-Size: 8\r\nX-Mail-Identity: eA\r\nContent-Length: 8\r\nConnection: close\r\n\r\n".utf8))
            for _ in 0..<8 {
                Thread.sleep(forTimeInterval: 0.3)
                _ = send(Data("x".utf8))
            }
        }
        defer { slow.stop() }
        let client = try #require(ArchiveClient(address: URL(string: "http://127.0.0.1:\(slow.port)")!, token: token, idle: 1))
        defer { client.close() }
        let answer = try await client.blob(sha, from: 0)
        #expect(answer.data.count == 8 && answer.size == 8 && answer.identity == "x")

        let dead = try LoopbackHTTPServer { _, _ in Thread.sleep(forTimeInterval: 8) }
        defer { dead.stop() }
        let other = try #require(ArchiveClient(address: URL(string: "http://127.0.0.1:\(dead.port)")!, token: token, idle: 1))
        defer { other.close() }
        let start = ContinuousClock.now
        await #expect { try await other.blob(sha, from: 0) } throws: { isUnreachable($0) }
        #expect(ContinuousClock.now - start < .seconds(6))
    }

    @Test func tokensAreLongAndNeverTheSame() {
        let tokens = Set((0..<50).map { _ in ArchiveClient.newToken() })
        #expect(tokens.count == 50)
        #expect(tokens.allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil })
    }

    /// From asking to revoking, over the listener the server really has; with the largest identity a
    /// mail can have, which is a header of 1.4 MB, and a decision about it, a journal line of 6 MB.
    @Test func theWholeWayOverTheRealListener() async throws {
        let server = try await Server()
        // the parser reads headers up to 1 MiB; libcurl (Linux, where no app runs) takes no more than 100 KB of one
        #if canImport(Darwin)
        let count = (1 << 20) - 200
        #else
        let count = 50_000
        #endif
        let id = String(repeating: "\u{1}", count: count) + "@example.org"
        try await server.add(mail(id, subject: "x"), uid: 50)
        _ = try await server.writer.markGone(account: "parasec", mailbox: "INBOX", uidValidity: 7, uids: [50])
        #expect(try await server.writer.trash(["mid:<\(id)>"]) == 1)

        let (ports, bound) = AsyncStream.makeStream(of: Int.self)
        let listener = Task {
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: AccessAPI.maxBody, bound: { bound.yield($0) }) { request in
                var r = request
                r.headers["host"] = apiHost
                return await server.handle(r)
            }
        }
        defer { listener.cancel() }
        var waiting = ports.makeAsyncIterator()
        let address = URL(string: "http://127.0.0.1:\(try #require(await waiting.next()))/")!
        let client = try #require(ArchiveClient(address: address, token: ArchiveClient.newToken()))
        defer { client.close() }
        #expect(try await client.standing() == .refused)
        let pairing = try await client.requestDevice(name: "Jans Mac")
        #expect(pairing.url.absoluteString == "https://mail.example.org/geraete?code=\(pairing.code)" && pairing.expires > Date())
        #expect(try await client.standing() == .pending)
        _ = try await server.devices.approve(code: pairing.code, person: "jan")
        #expect(try await client.standing() == .approved(person: "jan"))

        let copy = try Copy(of: server, client: client)
        let outcome = try await copy.run()
        #expect(outcome.missing == 0 && outcome.loaded == 9)
        try copy.isLike(server)

        try await client.fetchNow()
        #expect(await server.trigger.takeRequest() == ["jan"])
        try await client.revokeSelf()
        #expect(try await client.standing() == .refused)
        await #expect { try await client.manifest() } throws: { if case AdminClient.Failure.refused(status: 401, _, _) = $0 { true } else { false } }
        try await client.revokeSelf()  // out already is out
    }
}
