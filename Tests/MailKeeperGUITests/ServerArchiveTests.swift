import Foundation
@testable import MailKeeperGUI
import MailKeeperHTTP
@testable import MailKeeperKit
@testable import MailKeeperServer
import Synchronization
import Testing

@Suite("Server-Archiv: App", .timeLimit(.minutes(2)))
@MainActor
struct ServerArchiveTests {
    @Test func onlyTheDevelopmentBuildOffersIt() {
        #expect(ServerArchiveModel.isAvailable(bundleID: "de.example.MailKeeper.dev"))
        #expect(!ServerArchiveModel.isAvailable(bundleID: "de.example.MailKeeper"))
        #expect(!ServerArchiveModel.isAvailable(bundleID: nil))
    }

    // MARK: The status line — now = 14:20, last pass 14:19

    private typealias Account = ArchiveManifest.Account

    private static let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func at(_ hour: Int, _ minute: Int, day: Int = 29) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private static func account(_ id: String, _ success: Date?, failing: Bool = false) -> Account {
        Account(id: id, running: false, failing: failing, lastSuccess: success)
    }

    private static func line(_ accounts: [Account], lastPass: Date? = at(14, 19), progress: ArchiveSync.Progress? = nil, unreachable: Bool = false) -> String {
        CopyStanding.line(accounts: accounts, lastPass: lastPass, progress: progress, unreachable: unreachable, now: at(14, 20),
                          calendar: calendar, locale: Locale(identifier: "de_DE"))
    }

    @Test func standIsWhatTheServerFetchedLast() {
        #expect(Self.line([Self.account("a", Self.at(14, 5)), Self.account("b", Self.at(14, 10))]) == "Stand 14:05")
        // what was fetched since the last pass is not here yet
        #expect(Self.line([Self.account("a", Self.at(14, 18))], lastPass: Self.at(13, 0)) == "Stand 13:00")
    }

    @Test func aFailingAccountIsNamedNotHidden() {
        let a = Self.account("a", Self.at(14, 10))
        #expect(Self.line([a, Self.account("b", Self.at(9, 0), failing: true)]) == "Stand 14:10 · 1 Konto wird nicht abgerufen")
        #expect(Self.line([a, Self.account("b", nil, failing: true), Self.account("c", nil, failing: true)]) == "Stand 14:10 · 2 Konten werden nicht abgerufen")
        // none left to go by: the oldest there is
        #expect(Self.line([Self.account("b", Self.at(9, 0), failing: true)]) == "Stand 9:00 · 1 Konto wird nicht abgerufen")
        // a new account must not pass for fetched
        #expect(Self.line([a, Self.account("b", nil)]) == "Stand 14:10 · 1 Konto noch nie abgerufen")
    }

    @Test func neverFetchedIsNoTime() {
        #expect(Self.line([Self.account("a", nil)]) == "Noch kein Abruf auf dem Server")
        #expect(Self.line([]) == "Noch kein Abruf auf dem Server")
        #expect(Self.line([], lastPass: nil) == "Noch kein Abgleich mit dem Server")
    }

    @Test func anotherDayShowsTheDate() {
        let line = Self.line([Self.account("a", Self.at(14, 5, day: 28))])
        #expect(line.hasPrefix("Stand ") && line.contains("28.12.") && line.contains("14:05"))
    }

    @Test func loadingShowsProgress() {
        #expect(Self.line([Self.account("a", Self.at(14, 5))], progress: .init(loaded: 3200, total: 50_000)) == "Lädt 3.200 von 50.000 Mails")
    }

    @Test func unreachableKeepsTheStand() {
        #expect(Self.line([Self.account("a", Self.at(14, 5))], unreachable: true) == "Server nicht erreichbar, Stand 14:05")
        #expect(Self.line([], lastPass: nil, unreachable: true) == "Server nicht erreichbar")
    }

    // MARK: Small things

    @Test func theFolderNameIsSafe() {
        func name(_ person: String, _ address: String) -> String { ServerArchiveModel.folderName(person: person, server: URL(string: address)!) }
        #expect(name("jan", "http://access.example.ziti:8729") == "jan@access.example.ziti_8729")
        #expect(name("jan", "https://mail.example.org") == "jan@mail.example.org_443")
        #expect(name("jan", "http://[::1]:8729") == "jan@__1_8729")
        #expect(name("../jan/x", "http://a.example:1") == "___jan_x@a.example_1")
    }

    @Test func onlyAnHTTPSPageIsOpened() {
        for bad in ["http://mail.example.org/geraete", "file:///etc/passwd", "https://", "https://jan:pw@mail.example.org/", "javascript:alert(1)"] {
            #expect(URL(string: bad).map(ServerArchiveModel.isSafePage) != true, "\(bad)")
        }
        #expect(ServerArchiveModel.isSafePage(URL(string: "https://mail.example.org/geraete?code=ABCD")!))
    }

    @Test func progressIsShownAFewTimesASecond() {
        var throttle = Throttle(every: .milliseconds(250))
        let start = ContinuousClock.now
        let shown = (0..<1000).filter { throttle.lets(start + .milliseconds($0)) }
        #expect(shown == [0, 250, 500, 750])
    }

    @Test func theNoticeCountsOnlyWhatIsThere() {
        let begin = "Das Archiv auf dem Server ist älter als deine Kopie, vermutlich aus einem Backup. Die Kopie wurde neu aufgebaut."
        #expect(ServerArchiveModel.noticeText(onlyHere: 12) == begin + " 12 Mails gibt es nur noch hier, sie sind aufgehoben.")
        #expect(ServerArchiveModel.noticeText(onlyHere: 1) == begin + " 1 Mail gibt es nur noch hier, sie ist aufgehoben.")
        #expect(ServerArchiveModel.noticeText(onlyHere: 0) == begin)
    }

    /// A test, or a development build given another archive, stays away from the real folder.
    @Test func copiesLieBesideTheGivenArchive() {
        #expect(ServerArchiveModel.folder(environment: ["MAILKEEPER_ARCHIVE": "/tmp/x/local-archive"], isAvailable: true).path == "/tmp/x/ServerArchives")
        for (environment, available) in [([:], true), (["MAILKEEPER_ARCHIVE": ""], true), (["MAILKEEPER_ARCHIVE": "/tmp/x/a"], false)] {
            #expect(ServerArchiveModel.folder(environment: environment, isAvailable: available).path.hasSuffix("Application Support/MailKeeper/ServerArchives"))
        }
    }

    // MARK: The app on a copy

    @Test func aCopyRefusesPlansAndImports() async throws {
        let world = try World()
        defer { world.remove() }
        let copy = world.root.appending(path: "copy")
        _ = try ArchiveLayout.createCopy(at: copy, marker: CopyMarker(server: "http://access.example.ziti:8729", person: "jan", created: .now))
        for bundleID in ["de.example.MailKeeper.dev", "de.example.MailKeeper"] {
            let app = world.app(archive: copy, bundleID: bundleID)
            #expect(app.isServerCopy)
            #expect(await app.writeNow { _ in Issue.record("must not run") } == ServerArchiveModel.notYet)
            do {
                app.plan(.archiveDelete, filter: MessageFilter(), title: "x")
                #expect(app.pendingPlan == nil && app.actionError == ServerArchiveModel.notYet)
                app.askPlacement([1])
                app.startImport(.eml)
                app.syncAll()
                #expect(app.placing == nil && app.importStatus == nil && !app.importRunning)
                #expect(app.serverArchive.isConnected == bundleID.hasSuffix(".dev"))
                #expect(app.archiveSwitchBlocked == bundleID.hasSuffix(".dev"))
            }
            #expect(await app.saveNote(id: nil, kind: .preference, text: "x", subject: "", scope: "") == ServerArchiveModel.notYet)
            await app.serverArchive.stop()
        }
        #expect(try ArchiveLayout.openExisting(at: copy).copyMarker()?.person == "jan")
    }

    @Test func anOrdinaryArchiveIsAsBefore() async throws {
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        #expect(!app.isServerCopy && !app.serverArchive.isConnected && !app.archiveSwitchBlocked)
        #expect(await app.writeNow { _ = try await $0.register(AccountInfo(id: "a", kind: "imap", name: "a")) } == nil)
    }

    // MARK: The whole way, against a real server

    @Test func connectingLoadsAndTheNextStartGoesOn() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && app.serverArchive.state.isIncomplete == false }
        let folder = world.root.appending(path: "ServerArchives/jan@127.0.0.1_\(server.port)")
        #expect(app.archiveRoot?.standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(app.isServerCopy && app.archiveSwitchBlocked)
        #expect(world.secrets.all.keys.sorted() == ["device:127.0.0.1:\(server.port)"])
        #expect(app.serverArchive.pairing == nil)

        try await server.add("neu@example.org", "Neu", uid: 9)
        app.syncAll()  // „Abrufen“ asks the server
        try await until("news") { app.stats?.messages == 4 }
        await app.serverArchive.stop()

        // the next start: the copy again, and from there on
        try await server.add("neuer@example.org", "Neuer", uid: 10)
        let next = world.app()
        #expect(next.isServerCopy)
        try await until("the next start") { next.stats?.messages == 5 }
        await next.serverArchive.stop()
    }

    @Test func revokedStaysReadableAndConnectsAgain() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && app.serverArchive.state.lastPass != nil }

        server.answer(503)
        try await until("trouble") { app.serverArchive.trouble != nil }
        #expect(!app.serverArchive.isRevoked)  // in trouble is not revoked
        server.answer(nil)
        try await until("well again") { app.serverArchive.trouble == nil }

        try await server.revokeAll()
        try await until("revoked") { app.serverArchive.isRevoked }
        #expect(app.serverArchive.line == "Dieses Gerät ist auf dem Server nicht freigegeben")
        #expect(app.stats?.messages == 3)

        // another person is refused, and what they approved is given back
        try await server.connect(app, as: "katja", again: true)
        #expect(app.serverArchive.connectError?.contains("katja") == true)
        #expect(await server.devices.devices(person: "katja").isEmpty && app.serverArchive.isRevoked)

        try await server.add("neu@example.org", "Neu", uid: 9)
        try await server.connect(app, as: "jan", again: true)
        try await until("connected again") { app.stats?.messages == 4 && !app.serverArchive.isRevoked }

        // nothing is left to revoke, so nothing stands in the way of leaving
        try await server.revokeAll()
        try await until("revoked again") { app.serverArchive.isRevoked }
        #expect(try await app.serverArchive.disconnect(.delete) == nil)
        #expect(!app.isServerCopy)
    }

    @Test func unreachableIsNotRevoked() async throws {
        let server = try await Server()
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.state.lastPass != nil }
        server.stop()
        try await until("unreachable") { app.serverArchive.isUnreachable }
        #expect(!app.serverArchive.isRevoked && app.serverArchive.line.hasPrefix("Server nicht erreichbar"))
        // the device that stays approved is named, and nothing has happened yet
        #expect(try await app.serverArchive.disconnect(.keep) == "Mac von Jan")
        #expect(app.serverArchive.isConnected && !world.secrets.all.isEmpty)
        #expect(try await app.serverArchive.disconnect(.keep, evenIfUnreachable: true) == nil)
        #expect(!app.isServerCopy && world.secrets.all.isEmpty)
    }

    @Test(arguments: [true, false])
    func disconnecting(keep: Bool) async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        let before = app.archiveRoot
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.state.lastPass != nil }
        let copy = try #require(app.archiveRoot)
        #expect(try await app.serverArchive.disconnect(keep ? .keep : .delete) == nil)
        #expect(app.archiveRoot.map(ServerArchiveModel.place) == before.map(ServerArchiveModel.place))
        #expect(!app.isServerCopy && !app.archiveSwitchBlocked && world.secrets.all.isEmpty)
        #expect(await server.devices.devices(person: "jan").isEmpty)
        #expect(FileManager.default.fileExists(atPath: copy.path) == keep)
        #expect(app.knownArchives.contains { $0.path == copy.path } == keep)
        guard keep else { return }
        #expect(try ArchiveLayout.openExisting(at: copy).copyMarker() == nil)

        // the folder is taken now: said, not written over
        try await server.connect(app, as: "jan")
        #expect(app.serverArchive.connectError?.contains("jan@127.0.0.1_\(server.port)") == true)
        #expect(await server.devices.devices(person: "jan").isEmpty && world.secrets.all.isEmpty)
        #expect(app.archiveRoot.map(ServerArchiveModel.place) == before.map(ServerArchiveModel.place))
    }

    /// Only a copy below ServerArchives is ever deleted.
    @Test func deletingRefusesOtherFolders() async throws {
        let world = try World()
        defer { world.remove() }
        let fm = FileManager.default, base = world.root.appending(path: "ServerArchives")
        let marker = CopyMarker(server: "http://access.example.ziti:8729", person: "jan", created: .now)
        let good = base.appending(path: "good"), ordinary = base.appending(path: "ordinary"), elsewhere = world.root.appending(path: "elsewhere")
        for url in [good, elsewhere] { _ = try ArchiveLayout.createCopy(at: url, marker: marker) }
        _ = try ArchiveLayout.open(at: ordinary, create: true)
        try fm.createSymbolicLink(at: base.appending(path: "link"), withDestinationURL: elsewhere)
        #expect(ServerArchiveModel.mayDelete(good, in: base))
        for url in [ordinary, elsewhere, base, base.appending(path: "link"), base.appending(path: "../elsewhere")] {
            #expect(!ServerArchiveModel.mayDelete(url, in: base), "\(url.path)")
        }

        // what a deletion could not finish goes at the next start, and nothing else
        try fm.createDirectory(at: base.appending(path: ".deleted-1/mail"), withIntermediateDirectories: true)
        ServerArchiveModel.sweep(base)
        #expect(try Set(fm.contentsOfDirectory(atPath: base.path)) == ["good", "ordinary", "link"])
    }

    @Test func theNoticeStaysUntilItIsClosed() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try server.backUp()
        try await server.add("weg@example.org", "Weg", uid: 9)
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 4 && app.serverArchive.state.lastPass != nil }
        try server.restore()
        try await until("noticed") { app.serverArchive.state.notice == 1 }
        await app.serverArchive.stop()
        let next = world.app()
        #expect(next.serverArchive.state.notice == 1)
        next.serverArchive.closeNotice()
        #expect(next.serverArchive.state.onlyHere == 1)  // „Kopie löschen“ still says it
        await next.serverArchive.stop()
        #expect(world.app().serverArchive.state.notice == nil)
    }

    @Test func aDamagedMailIsLoadedAgain() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && app.serverArchive.state.lastPass != nil }
        let layout = try ArchiveLayout.openExisting(at: try #require(app.archiveRoot))
        let sha = try #require(server.shas.first), file = layout.blobs.url(for: sha)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Data("damaged".utf8).write(to: file)
        app.serverArchive.verify()
        try await until("checked") { app.serverArchive.checked != nil }
        #expect(app.serverArchive.checked?.hasPrefix("1 ") == true)
        #expect(try layout.blobs.verify(sha))
        app.serverArchive.rebuild()
        try await until("rebuilt") { !app.serverArchive.isWorking && app.stats?.messages == 3 }
        await app.serverArchive.stop()
    }

    /// Waits for something that happens in the background.
    private func until(_ what: String, at place: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        for _ in 0..<1500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("not in time: \(what)", sourceLocation: place)
        throw CancellationError()
    }
}

/// One Mac: a folder, settings and a keychain of its own.
private struct World {
    let root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-app-\(UUID().uuidString)").resolvingSymlinksInPath()
    let suite = "mailkeeper-test-\(UUID().uuidString)"
    let secrets = Memory()

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // with a list of its own the app does not look for an archive at the standard place
        UserDefaults(suiteName: suite)!.set(Data("[]".utf8), forKey: "knownArchives")
    }

    @MainActor func app(archive: URL? = nil, bundleID: String = "de.example.MailKeeper.dev") -> AppModel {
        AppModel(defaults: UserDefaults(suiteName: suite)!, credentials: CredentialStore(backend: secrets),
                 environment: ["MAILKEEPER_ARCHIVE": (archive ?? root.appending(path: "local-archive")).path], bundleID: bundleID,
                 pace: .init(ask: .milliseconds(20), pass: .milliseconds(50), fetch: .milliseconds(20), fetchAtMost: .milliseconds(200)),
                 deviceName: "Mac von Jan")
    }

    func remove() {
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

/// jan's and katja's archives behind the real `AccessAPI` on a loopback port.
private final class Server: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-server-\(UUID().uuidString)").resolvingSymlinksInPath()
    let devices: DeviceStore
    private(set) var port = 0
    private(set) var shas: [String] = []
    private var writer: ArchiveWriter?
    private let config: ServerConfig
    /// What answers now: the API, or a status as if the server were in trouble.
    private final class Front: Sendable {
        let api: Mutex<AccessAPI>, status = Mutex<Int?>(nil)
        init(_ api: AccessAPI) { self.api = Mutex(api) }
    }
    private let front: Front
    private var task: Task<Void, any Error>?

    init() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        config = try JSONDecoder().decode(ServerConfig.self, from: Data("""
        {"intervalSeconds": 900, "secretsDirectory": "\(root.path)/mounted", "statusFile": "\(root.path)/status.json",
         "mcp": {"listen": "127.0.0.1:8000", "health": "0.0.0.0:8080", "allowedHosts": ["mcp.example.ziti:8727"], "audience": "mail",
                 "jwksURL": "https://broker.example.org/jwks.json", "users": {"jan": "jan"}, "directTokenFile": "/run/a/direct",
                 "directPerson": "jan", "timeZone": "UTC",
                 "web": {"listen": "127.0.0.1:8090", "host": "mail.example.org", "proxySecretFile": "/run/a/proxy"}},
         "access": {"listen": "127.0.0.1:8110", "allowedHosts": ["access.example.ziti:8729"], "devicesFile": "\(root.path)/devices/devices.json"},
         "people": [{"id": "jan", "archive": "\(root.path)/jan", "accounts": []}, {"id": "katja", "archive": "\(root.path)/katja", "accounts": []}]}
        """.utf8))
        devices = try DeviceStore(file: root.appending(path: "devices/devices.json"))
        front = Front(try Self.api(config, devices))
        _ = try ArchiveWriter(layout: ArchiveLayout.open(at: root.appending(path: "katja"), create: true))
        writer = try ArchiveWriter(layout: ArchiveLayout.open(at: root.appending(path: "jan"), create: true))
        for i in 1...3 { try await add("\(i)@example.org", "Mail \(i)", uid: UInt32(i)) }
        let (ports, bound) = AsyncStream.makeStream(of: Int.self)
        task = Task { [front] in
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: AccessAPI.maxBody, bound: { bound.yield($0) }) { request in
                if let status = front.status.withLock({ $0 }) { return AdminAPI.refusal(AdminError(status, "unavailable", "not now")) }
                var request = request
                request.headers["host"] = "access.example.ziti:8729"
                return await front.api.withLock { $0 }.handle(request)
            }
        }
        for await port in ports { self.port = port; break }
    }

    private static func api(_ config: ServerConfig, _ devices: DeviceStore) throws -> AccessAPI {
        let pages = try DevicePages(store: devices, web: config.mcp!.web!, users: config.mcp!.users, proxySecret: String(repeating: "p", count: 32),
                                    timeZone: TimeZone(identifier: "UTC")!) { _ in }
        return try AccessAPI(config: config, devices: devices, pages: pages, trigger: RunTrigger()) { _ in }
    }

    func stop() {
        task?.cancel()
        try? FileManager.default.removeItem(at: root)
    }

    func answer(_ status: Int?) { front.status.withLock { $0 = status } }

    func add(_ id: String, _ subject: String, uid: UInt32) async throws {
        let mail = Data("From: shop@example.org\r\nTo: jan@example.org\r\nSubject: \(subject)\r\nDate: Tue, 03 Nov 2026 10:00:00 +0100\r\nMessage-ID: <\(id)>\r\n\r\nHallo\r\n".utf8)
        _ = try await writer!.ingest(mail, at: LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 7, uid: uid,
                                                            internalDate: Date(timeIntervalSince1970: 1_790_000_000 + Double(uid) * 60)))
        shas.append(sha256Hex(mail))
    }

    func backUp() throws { try replacing { try FileManager.default.copyItem(at: root.appending(path: "jan"), to: root.appending(path: "backup")) } }

    func restore() throws {
        try replacing {
            try FileManager.default.removeItem(at: root.appending(path: "jan"))
            try FileManager.default.copyItem(at: root.appending(path: "backup"), to: root.appending(path: "jan"))
        }
    }

    private func replacing(_ body: () throws -> Void) throws {
        answer(503)
        writer = nil
        let fresh = try Self.api(config, devices)
        front.api.withLock { $0 = fresh }
        try body()
        writer = try ArchiveWriter(layout: ArchiveLayout.openExisting(at: root.appending(path: "jan")))
        answer(nil)
    }

    func revokeAll() async throws {
        for device in await devices.devices(person: "jan") { _ = try await devices.revoke(id: device.id, person: "jan") }
    }

    /// Types the address, and approves the code as `person` would on the page. Returns when it is through.
    @MainActor func connect(_ app: AppModel, as person: String, again: Bool = false) async throws {
        let archive = app.serverArchive
        if again { archive.connectAgain() } else { archive.connect(" http://127.0.0.1:\(port)/ ") }
        var code: String?
        for _ in 0..<500 where code == nil {
            code = archive.pairing?.code
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(archive.pairing?.url.host() == "mail.example.org")
        _ = try await devices.approve(code: try #require(code), person: person)
        await archive.connecting?.value
    }
}

private final class Memory: SecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    var all: [String: Data] { lock.withLock { values } }
    func write(_ secret: Data, key: String, label _: String, description _: String) throws { lock.withLock { values[key] = secret } }
    func read(key: String) throws -> Data? { all[key] }
    func exists(key: String) throws -> Bool { all[key] != nil }
    func delete(key: String) throws { lock.withLock { values[key] = nil } }
}
