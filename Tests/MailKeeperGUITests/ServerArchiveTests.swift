import AppKit
import Foundation
@testable import MailKeeperGUI
import MailKeeperHTTP
@testable import MailKeeperKit
@testable import MailKeeperServer
import SwiftUI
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

    private static func line(_ accounts: [Account], lastPass: Date? = at(14, 19), missing: Int = 0, progress: ArchiveSync.Progress? = nil,
                             unreachable: Bool = false) -> String {
        CopyStanding.line(accounts: accounts, lastPass: lastPass, missing: missing, progress: progress, unreachable: unreachable, now: at(14, 20),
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

    /// A copy with holes must not look like a whole one.
    @Test func missingMailsAreInTheLine() {
        let a = Self.account("a", Self.at(14, 5))
        #expect(Self.line([a], missing: 1) == "Stand 14:05 · 1 Mail fehlt")
        #expect(Self.line([a, Self.account("b", nil, failing: true)], missing: 3) == "Stand 14:05 · 3 Mails fehlen · 1 Konto wird nicht abgerufen")
        #expect(Self.line([a], missing: 1, unreachable: true) == "Server nicht erreichbar, Stand 14:05 · 1 Mail fehlt")
        #expect(Self.line([a], missing: 1, progress: .init(loaded: 1, total: 2)) == "Lädt 1 von 2 Mails")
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

    /// In the browser someone else may be signed in: then their archive must not end up on this Mac.
    @Test func nothingIsLoadedBeforeTheAnswer() async throws {
        let server = try await Server(), world = try World()
        defer { server.stop(); world.remove() }
        let app = world.app(), archive = app.serverArchive, before = app.archiveRoot
        func isUntouched() -> Bool {
            !archive.isConnected && app.archiveRoot == before && world.secrets.all.isEmpty
                && (try? FileManager.default.contentsOfDirectory(atPath: archive.folder.path))?.isEmpty ?? true
        }
        try await server.connect(app, as: "katja", loading: false)
        try #require(archive.approvedBy == "katja" && archive.connecting != nil)
        #expect(isUntouched())
        #expect(await server.devices.devices(person: "katja").count == 1)

        archive.cancelConnecting()
        await archive.connecting?.value
        #expect(archive.approvedBy == nil && archive.connectError == nil)
        #expect(isUntouched())
        #expect(await server.devices.devices(person: nil).isEmpty)  // the access is given back
        archive.loadApproved()  // too late: nothing happens
        #expect(isUntouched())

        // the answer and the end at the same moment: the end counts
        try await server.connect(app, as: "katja", loading: false)
        archive.loadApproved()
        archive.cancelConnecting()
        await archive.connecting?.value
        #expect(isUntouched())

        try await server.connect(app, as: "jan")
        #expect(archive.marker?.person == "jan" && archive.approvedBy == nil)
    }

    @Test func aQuestionNobodyAnswersEnds() async throws {
        let server = try await Server(), world = try World()
        defer { server.stop(); world.remove() }
        var pace = World.quick
        pace.answer = .milliseconds(300)
        let app = world.app(pace: pace), archive = app.serverArchive
        try await server.connect(app, as: "katja", loading: false)
        try await until("the end of the question") { archive.connecting == nil }
        #expect(archive.approvedBy == nil && archive.connectError?.contains("zehn Minuten") == true)
        #expect(!archive.isConnected && world.secrets.all.isEmpty)
        #expect(await server.devices.devices(person: nil).isEmpty)
    }

    @Test func anAccessThatCouldNotBeGivenBackIsSaid() async throws {
        let server = try await Server(), world = try World()
        defer { server.stop(); world.remove() }
        let app = world.app(), archive = app.serverArchive
        try await server.connect(app, as: "katja", loading: false)
        server.answer(503)
        archive.cancelConnecting()
        await archive.connecting?.value
        #expect(archive.connectError?.contains("Mac von Jan") == true && archive.connectError?.contains("katja") == true)
        #expect(!archive.isConnected && world.secrets.all.isEmpty)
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
        #expect(try await app.serverArchive.disconnect(.delete) == .done)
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
        #expect(try await app.serverArchive.disconnect(.keep) == .stillApproved(device: "Mac von Jan"))
        #expect(app.serverArchive.isConnected && !world.secrets.all.isEmpty)
        #expect(try await app.serverArchive.disconnect(.keep, evenIfUnreachable: true) == .done)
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
        #expect(try await app.serverArchive.disconnect(keep ? .keep : .delete) == .done)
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

    @Test func aMailThatCannotBeReadIsSaidAndStays() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(pace: World.slow), archive = app.serverArchive
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && archive.canKeep }
        let layout = try ArchiveLayout.openExisting(at: try #require(app.archiveRoot))
        let sha = try #require(server.shas.first), file = layout.blobs.url(for: sha)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        archive.verify()
        try await until("checked") { !archive.isWorking }
        #expect(archive.checked == "1 Mail ließ sich nicht lesen.")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try layout.blobs.verify(sha))
        await archive.stop()
    }

    @Test func checkingSaysWhatIsDamagedAndWhatWasNotRead() {
        func text(_ damaged: Int, _ unreadable: Int) -> String { ServerArchiveModel.checkedText(damaged: damaged, unreadable: unreadable) }
        #expect(text(0, 0) == "Alle Mails sind in Ordnung.")
        #expect(text(2, 0) == "2 Mails waren beschädigt und werden neu geladen.")
        #expect(text(0, 2) == "2 Mails ließen sich nicht lesen.")
        #expect(text(1, 1) == "1 Mail war beschädigt und wird neu geladen. 1 Mail ließ sich nicht lesen.")
    }

    /// The server lists a mail and cannot deliver it: the line says so, also after a restart, until it is here.
    @Test func aMailTheServerCannotDeliverIsSaid() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        try server.report(lastSuccess: Date())
        let lost = try #require(server.shas.first), notHere = AdminAPI.refusal(AdminError(404, "not_found", "no"))
        server.intercept { $0.path.hasPrefix("/v1/blobs/\(lost)") ? notHere : nil }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 2 && app.serverArchive.state.lastPass != nil }
        #expect(app.serverArchive.line.hasSuffix(" · 1 Mail fehlt") && app.serverArchive.lineHelp.contains("fragt"))
        #expect(app.serverArchive.trouble == nil && !app.serverArchive.isRevoked)
        await app.serverArchive.stop()
        let next = world.app()
        #expect(next.serverArchive.line.hasSuffix(" · 1 Mail fehlt"))
        server.intercept(nil)
        try await until("whole") { next.stats?.messages == 3 }
        #expect(!next.serverArchive.line.contains("fehlt") && !next.serverArchive.lineHelp.contains("fragt"))
        await next.serverArchive.stop()
    }

    // MARK: What must not go wrong

    /// The server's archive is older, and it fails before its journal is here: the copy is empty, and
    /// what it had may be only on this disk.
    @Test func anEmptiedCopyIsNotAWholeOne() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try server.backUp()
        try await server.add("weg@example.org", "Weg", uid: 9)
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 4 && app.serverArchive.canKeep }
        let failing = AdminAPI.refusal(AdminError(503, "unavailable", "not now"))
        server.intercept { $0.path.hasPrefix("/v1/journal/") ? failing : nil }
        try server.restore()
        try await until("emptied") { app.serverArchive.trouble != nil && app.stats?.messages == 0 }
        #expect(app.serverArchive.state.isIncomplete && !app.serverArchive.canKeep)
        #expect(app.serverArchive.state.mayHoldMore == true)
        await #expect(throws: ServerArchiveModel.Problem.self) { _ = try await app.serverArchive.disconnect(.keep, evenIfUnreachable: true) }
        #expect(app.serverArchive.isConnected && app.isServerCopy)
        await app.serverArchive.stop()

        let next = world.app()
        #expect(!next.serverArchive.canKeep && next.serverArchive.state.mayHoldMore == true)
        server.intercept(nil)
        // complete again: it can be kept, however long the old journal has been set aside
        try await until("whole again") { next.serverArchive.state.notice == 1 && next.stats?.messages == 3 }
        #expect(next.serverArchive.canKeep && next.serverArchive.state.mayHoldMore != true)
        #expect(try await next.serverArchive.disconnect(.keep) == .done)
        #expect(!next.isServerCopy)
    }

    /// The app ended in the middle of it, before it could note anything.
    @Test func anEmptiedCopyIsNoticedAtTheNextStart() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && app.serverArchive.canKeep }
        await app.serverArchive.stop()
        let copy = try #require(app.archiveRoot)
        try await Self.writer(of: copy).resetCopy(settingJournalAsideAs: "journal-20261229T120000Z")
        server.answer(503)
        // at once: the first pass has seen nothing yet
        let next = world.app()
        await #expect(throws: ServerArchiveModel.Problem.self) { _ = try await next.serverArchive.disconnect(.keep, evenIfUnreachable: true) }
        #expect(next.isServerCopy)
        await next.serverArchive.stop()
        let later = world.app()
        try await until("noticed") { !later.serverArchive.canKeep && later.serverArchive.state.mayHoldMore == true }
        await later.serverArchive.stop()
    }

    /// The server answers, only slowly: until its journal is here nobody knows which mails exist only
    /// on this disk. They do not go without a word.
    @Test func deletingDuringAStartOverAsksOnceMore() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(), archive = app.serverArchive
        try server.backUp()
        try await server.add("weg@example.org", "Weg", uid: 9)
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 4 && archive.canKeep }
        let copy = try #require(app.archiveRoot), told = archive.loss
        #expect(told == .init())
        server.intercept { request in
            if request.path.hasPrefix("/v1/journal/") { try? await Task.sleep(for: .seconds(3)) }
            return nil
        }
        try server.restore()
        try await until("set aside") { !Self.asides(copy).isEmpty }
        // the running pass says so at once
        for _ in 0..<50 where !archive.loss.mayHoldMore { try await Task.sleep(for: .milliseconds(10)) }
        #expect(archive.loss.mayHoldMore && archive.state.isIncomplete && !archive.canKeep)

        #expect(try await archive.disconnect(.delete, knowing: told) == .moreToLose)
        #expect(FileManager.default.fileExists(atPath: copy.path) && app.isServerCopy && archive.isConnected && archive.loss.mayHoldMore)
        #expect(await server.devices.devices(person: "jan").count == 1 && world.secrets.all.count == 1)

        // told now, and still wanted
        #expect(try await archive.disconnect(.delete, knowing: archive.loss) == .done)
        #expect(!FileManager.default.fileExists(atPath: copy.path) && !app.isServerCopy)
        #expect(await server.devices.devices(person: "jan").isEmpty && world.secrets.all.isEmpty)
    }

    /// The pass got through while the dialog was open: now there is a number, and it was not told.
    @Test func aLossFoundWhileAskingIsSaidFirst() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(), archive = app.serverArchive
        try server.backUp()
        try await server.add("weg@example.org", "Weg", uid: 9)
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 4 && archive.canKeep }
        let told = archive.loss
        try server.restore()
        try await until("noticed") { archive.state.notice == 1 }
        #expect(try await archive.disconnect(.delete, knowing: told) == .moreToLose)
        #expect(archive.isConnected && archive.loss == .init(mayHoldMore: false, onlyHere: 1))
        // whoever was told that some may go need not be asked again for the number
        #expect(try await archive.disconnect(.delete, knowing: .init(mayHoldMore: true)) == .done)
    }

    /// The app ended in the middle of it: the copy says it as soon as it is open, not after a pass.
    @Test func aSetAsideJournalIsKnownWhenTheCopyOpens() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && app.serverArchive.canKeep }
        await app.serverArchive.stop()
        let copy = try #require(app.archiveRoot)
        try await Self.writer(of: copy).resetCopy(settingJournalAsideAs: "journal-20261229T120000Z")
        server.answer(503)
        let next = world.app(), archive = next.serverArchive
        #expect(archive.loss.mayHoldMore && archive.state.isIncomplete && !archive.canKeep)
        #expect(try await archive.disconnect(.delete, evenIfUnreachable: true) == .moreToLose)
        #expect(FileManager.default.fileExists(atPath: copy.path) && archive.isConnected)
        #expect(try await archive.disconnect(.delete, knowing: archive.loss, evenIfUnreachable: true) == .done)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    /// Nobody can look into the copy: that is no proof that nothing is lost.
    @Test func aCopyThatCannotBeReadMayHoldMore() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(pace: World.slow), archive = app.serverArchive
        try await server.connect(app, as: "jan")
        try await until("loaded") { archive.canKeep }
        let copy = try #require(app.archiveRoot)
        await archive.stop()
        let other = try await Self.writer(of: copy)  // holds the lock
        #expect(try await archive.disconnect(.delete) == .moreToLose)
        #expect(FileManager.default.fileExists(atPath: copy.path) && archive.isConnected && archive.loss.mayHoldMore)
        #expect(!archive.state.isIncomplete && archive.canKeep)  // about that nothing was learned
        #expect(try await archive.disconnect(.delete, knowing: archive.loss) == .done)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        withExtendedLifetime(other) {}
    }

    /// The app ended before it could note the number, or its settings are gone: the copy still knows.
    @Test(arguments: [true, false])
    func aLossNobodyNotedIsFound(entryIsGone: Bool) async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        let copy = try await setAside(server, app)
        await app.serverArchive.stop()
        if entryIsGone { world.defaults.removeObject(forKey: "serverArchives") } else {
            try world.edit(copy) { $0["onlyHere"] = 0; $0["notice"] = nil }
        }
        server.answer(503)
        let next = world.app(pace: World.slow), archive = next.serverArchive
        if entryIsGone { #expect(archive.loss.mayHoldMore) }  // no number is not none
        // whatever was told: the number counts, and it is known now
        #expect(try await archive.disconnect(.delete, knowing: .init(), evenIfUnreachable: true) == .moreToLose)
        #expect(FileManager.default.fileExists(atPath: copy.path) && archive.isConnected && archive.loss == .init(mayHoldMore: false, onlyHere: 1))
        #expect(try await archive.disconnect(.delete, knowing: archive.loss, evenIfUnreachable: true) == .done)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    /// The app ended after it had noted the number, before the copy forgot that it was asked for.
    @Test func aLossIsNotCountedTwice() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        let copy = try await setAside(server, app)
        await app.serverArchive.stop()
        let layout = try ArchiveLayout.openExisting(at: copy)
        #expect(!layout.hasJournalSetAside())
        let name = try #require(Self.asides(copy).first)
        try Database(path: layout.indexURL.path).run("INSERT INTO copy_aside(name) VALUES (?)", [.text(name)])
        let next = world.app()
        try await until("noted") { !layout.hasJournalSetAside() }
        #expect(next.serverArchive.state.onlyHere == 1 && next.serverArchive.state.notice == 1)
        // and a mail that is back on the server is not only here any more
        try await server.add("weg@example.org", "Weg", uid: 9)
        try await until("back") { next.serverArchive.state.onlyHere == 0 && next.serverArchive.state.notice == 0 && next.stats?.messages == 4 }
        await next.serverArchive.stop()
    }

    /// A copy of four mails, one of which the server no longer has. Returns where it lies.
    private func setAside(_ server: Server, _ app: AppModel) async throws -> URL {
        try server.backUp()
        try await server.add("weg@example.org", "Weg", uid: 9)
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 4 && app.serverArchive.canKeep }
        try server.restore()
        try await until("noticed") { app.serverArchive.state.notice == 1 }
        return try #require(app.archiveRoot)
    }

    /// After a pass the app fills its own index, and has the archive for a moment longer.
    private static func writer(of copy: URL) async throws -> ArchiveWriter {
        for _ in 0..<200 {
            do { return try ArchiveWriter(layout: ArchiveLayout.openExisting(at: copy)) } catch ArchiveError.locked { try await Task.sleep(for: .milliseconds(10)) }
        }
        throw ArchiveError.locked(path: copy.path)
    }

    private static func asides(_ copy: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: copy.path)) ?? []).filter { $0.hasPrefix("journal-") }
    }

    @Test func deletingSaysWhatMayBeOnlyHere() {
        var state = ServerArchiveModel.Remembered()
        func text() -> String { ServerArchiveModel.deletionText(folder: "x", mails: 0, state: state) }
        #expect(text() == "Gelöscht wird der Ordner „x“ mit 0 Mails auf diesem Mac. Auf dem Server bleibt alles, wie es ist.")
        state.onlyHere = 2
        #expect(text().hasSuffix(" 2 Mails gibt es nur noch hier. Sie sind danach weg."))
        state.mayHoldMore = true
        // the list is empty now, so its number would be wrong
        #expect(text().hasPrefix("Gelöscht wird der Ordner „x“ mit allen Mails darin.") && !text().contains("0 Mails"))
        #expect(text().contains("Manche Mails gibt es vielleicht nur noch hier"))
    }

    /// What an earlier build wrote down is still understood.
    @Test func whatIsRememberedStaysReadable() throws {
        let old = Data(#"{"accounts":[],"isIncomplete":false,"onlyHere":2,"notice":1}"#.utf8)
        #expect(try JSONDecoder().decode(ServerArchiveModel.Remembered.self, from: old).onlyHere == 2)
    }

    /// The archive used before is opened, and prepared for this version, not skipped.
    @Test func leavingGoesBackToAnArchiveThatNeedsMigration() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        let before = try #require(app.archiveRoot)
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.canKeep }
        let db = try Database(path: ArchiveLayout.openExisting(at: before).indexURL.path)
        try db.execute("DROP TABLE placements; PRAGMA user_version = \(Schema.currentVersion - 1)")
        #expect(try await app.serverArchive.disconnect(.delete) == .done)
        #expect(app.archiveRoot.map(ServerArchiveModel.place) == ServerArchiveModel.place(before))
        try await until("prepared") { !app.preparingArchive && app.stats != nil }
        #expect(app.openError == nil && !app.isServerCopy)
    }

    @Test func nothingStartsWhileLeaving() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(pace: World.slow)
        let archive = app.serverArchive
        try await server.connect(app, as: "jan")
        try await until("loaded") { archive.canKeep }

        // refused: it stays connected, and goes on
        server.answer(503)
        #expect(try await archive.disconnect(.delete) == .stillApproved(device: "Mac von Jan"))
        server.answer(nil)
        try await server.add("neu@example.org", "Neu", uid: 9)
        app.syncAll()
        try await until("goes on") { app.stats?.messages == 4 }

        let isGoing = Mutex(false), asked = Mutex<[String]>([])
        server.intercept { request in
            if request.method == "DELETE" {
                isGoing.withLock { $0 = true }
                try? await Task.sleep(for: .milliseconds(500))
            } else if isGoing.withLock({ $0 }) { asked.withLock { $0.append(request.path) } }
            return nil
        }
        let leaving = Task { try await archive.disconnect(.delete) }
        try await until("leaving") { isGoing.withLock { $0 } }
        #expect(!archive.canFetch)
        app.syncAll()
        archive.verify()
        archive.rebuild()
        #expect(!archive.isFetching && !archive.isWorking)
        #expect(try await leaving.value == .done)
        #expect(asked.withLock { $0 } == [])
        #expect(!app.isServerCopy)
    }

    /// „Abrufen“: what is on the server already does not wait for the server's own round.
    @Test func fetchingTakesWhatIsThereAtOnce() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(pace: World.slow)
        try server.report(lastSuccess: Date(timeIntervalSince1970: 1_790_000_000))
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.stats?.messages == 3 && app.serverArchive.canKeep }
        try await server.add("neu@example.org", "Neu", uid: 9)
        app.syncAll()
        let start = ContinuousClock.now
        try await until("news") { app.stats?.messages == 4 }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(app.serverArchive.isFetching)  // the server has not begun yet
        // and what comes while it fetches follows
        try await server.add("neuer@example.org", "Neuer", uid: 10)
        try server.report(lastSuccess: Date(timeIntervalSince1970: 1_790_000_000), running: true)
        try await until("more") { app.stats?.messages == 5 }
        try await server.add("neuester@example.org", "Neuester", uid: 11)
        try server.report(lastSuccess: Date(timeIntervalSince1970: 1_790_000_900))
        try await until("done") { !app.serverArchive.isFetching }
        #expect(app.stats?.messages == 6)
        #expect(app.serverArchive.state.accounts.first?.lastSuccess == Date(timeIntervalSince1970: 1_790_000_900))
        await app.serverArchive.stop()
    }

    @Test func aRefusedFetchIsSaid() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.canKeep }
        let refusal = AdminAPI.refusal(AdminError(500, "internal", "no"))
        server.intercept { $0.path == "/v1/fetch" ? refusal : nil }
        app.syncAll()
        try await until("refused") { !app.serverArchive.isFetching }
        let last = app.serverArchive.state.lastPass
        try await until("passes later") { app.serverArchive.state.lastPass.map { $0 > last! + 0.2 } ?? false }
        #expect(app.serverArchive.trouble == "Der Server hat gerade ein Problem. MailKeeper versucht es weiter.")
        server.intercept(nil)
        app.syncAll()
        try await until("through") { app.serverArchive.trouble == nil }
        await app.serverArchive.stop()
    }

    /// A wish made while an ordinary pass runs is not lost with it.
    @Test func checkingDuringAPassStillHappens() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.canKeep }
        let isLoading = Mutex(false)
        server.intercept { request in
            guard request.path.hasPrefix("/v1/blobs/") else { return nil }
            isLoading.withLock { $0 = true }
            try? await Task.sleep(for: .milliseconds(200))
            return nil
        }
        try await server.add("neu@example.org", "Neu", uid: 9)
        try await until("loading") { isLoading.withLock { $0 } }
        app.serverArchive.verify()
        try await until("checked") { !app.serverArchive.isWorking }
        #expect(app.serverArchive.checked == "Alle Mails sind in Ordnung.")
        await app.serverArchive.stop()
    }

    @Test func aTokenThatStaysIsSaid() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.canKeep }
        world.secrets.keeps.withLock { $0 = true }
        await #expect { _ = try await app.serverArchive.disconnect(.delete) } throws: { "\($0)".contains("Schlüsselbund") }
        #expect(!app.isServerCopy && !world.secrets.all.isEmpty)  // left all the same
    }

    /// Neither the folder nor the token could be deleted: both are said.
    @Test func whatCouldNotBeDeletedIsAllSaid() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app(), copies = world.root.appending(path: "ServerArchives").path
        try await server.connect(app, as: "jan")
        try await until("loaded") { app.serverArchive.canKeep }
        world.secrets.keeps.withLock { $0 = true }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: copies)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copies) }
        await #expect { _ = try await app.serverArchive.disconnect(.delete) } throws: {
            "\($0)".contains("Schlüsselbund") && "\($0)".contains("Die Kopie ließ sich nicht löschen")
        }
        #expect(!app.isServerCopy)
    }

    /// The new copy does not open: „Dein bisheriges Archiv bleibt, wie es ist“.
    @Test func aCopyThatDoesNotOpenLeavesTheArchiveOpen() async throws {
        let server = try await Server()
        defer { server.stop() }
        let world = try World()
        defer { world.remove() }
        let app = world.app()
        let before = try #require(app.archiveRoot)
        let marker = CopyMarker(server: "http://127.0.0.1:\(server.port)", person: "jan", created: .now)
        let copy = try ArchiveLayout.createCopy(at: world.root.appending(path: "ServerArchives/jan@127.0.0.1_\(server.port)"), marker: marker)
        try Data(repeating: 0x41, count: 8192).write(to: copy.indexURL)
        try await server.connect(app, as: "jan")
        #expect(app.serverArchive.connectError?.isEmpty == false)
        #expect(app.archiveRoot == before && app.stats != nil && app.openError == nil && !app.isServerCopy)
        #expect(await server.devices.devices(person: "jan").isEmpty && world.secrets.all.isEmpty)
    }

    // MARK: The window

    /// The split view asks its columns how high they are at almost no width. A bar whose text insists
    /// on all its lines then needs 2,000 pt, and pushes the window's content out at the top.
    @Test func theBarsDoNotPushTheWindowApart() async throws {
        let world = try World()
        defer { world.remove() }
        let copy = world.root.appending(path: "ServerArchives/x")
        _ = try ArchiveLayout.createCopy(at: copy, marker: CopyMarker(server: "http://access.example.ziti:8729", person: "jan", created: .now))
        /// The app as it starts with that remembered.
        func start(notice: Int?, search: String) throws -> AppModel {
            var state = ServerArchiveModel.Remembered()
            state.notice = notice
            world.defaults.set([ServerArchiveModel.place(copy): try JSONEncoder().encode(state)], forKey: "serverArchives")
            let app = world.app(archive: copy)
            app.searchText = search
            return app
        }
        // each bar alone: the older archive, and the incomplete copy
        for app in try [start(notice: 12_345, search: ""), start(notice: nil, search: "rechnung")] {
            let bars = NSHostingController(rootView: ServerArchiveBars(model: app))
            func height(_ width: CGFloat) -> CGFloat { bars.sizeThatFits(in: CGSize(width: width, height: 10_000)).height }
            for width in [0, 1, 40, 100] as [CGFloat] { #expect(height(width) > 0 && height(width) < 150, "\(width)") }
            // The whole text at the smallest width of the column: with less room it still takes more lines.
            #expect(height(250) > height(420))
        }

        let app = try start(notice: 12_345, search: "rechnung")
        let content = NSHostingView(rootView: ContentView(model: app, tour: IntroTour(defaults: world.defaults), setup: SetupAssistant(defaults: world.defaults))
            .frame(minWidth: 900, minHeight: 520))
        content.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        for _ in 0..<5 {
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(content.fittingSize.height < 800)
        func split(_ view: NSView) -> NSSplitView? { view as? NSSplitView ?? view.subviews.lazy.compactMap(split).first }
        let columns = try #require(split(content)), place = columns.convert(columns.bounds, to: content)
        #expect(content.bounds.contains(place) && place.height < 800, "\(place)")  // the status bar has its room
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
    /// A path, not a name: a named domain leaves a file in ~/Library/Preferences even when it is removed.
    var suite: String { root.appending(path: "settings").path }
    let secrets = Memory()
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    static let quick = ServerArchiveModel.Pace(ask: .milliseconds(20), pass: .milliseconds(50), fetch: .milliseconds(20), fetchAtMost: .milliseconds(200))
    /// No pass comes by itself while the test runs.
    static let slow = ServerArchiveModel.Pace(ask: .milliseconds(20), pass: .seconds(600), fetch: .milliseconds(20), fetchAtMost: .seconds(10))

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // with a list of its own the app does not look for an archive at the standard place
        UserDefaults(suiteName: suite)!.set(Data("[]".utf8), forKey: "knownArchives")
    }

    @MainActor func app(archive: URL? = nil, bundleID: String = "de.example.MailKeeper.dev", pace: ServerArchiveModel.Pace = quick) -> AppModel {
        AppModel(defaults: UserDefaults(suiteName: suite)!, credentials: CredentialStore(backend: secrets),
                 environment: ["MAILKEEPER_ARCHIVE": (archive ?? root.appending(path: "local-archive")).path], bundleID: bundleID,
                 pace: pace, deviceName: "Mac von Jan")
    }

    /// Changes what the app has noted about a copy.
    func edit(_ copy: URL, _ change: (inout [String: Any]) -> Void) throws {
        let key = ServerArchiveModel.place(copy)
        var all = defaults.dictionary(forKey: "serverArchives") ?? [:]
        let old = try #require(all[key] as? Data)
        var entry = try #require(try JSONSerialization.jsonObject(with: old) as? [String: Any])
        change(&entry)
        all[key] = try JSONSerialization.data(withJSONObject: entry)
        defaults.set(all, forKey: "serverArchives")
    }

    func remove() {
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
    /// Sees a request first, and may answer it.
    typealias Hook = @Sendable (HTTPRequest) async -> HTTPResponse?
    /// What answers now: the API, or a status as if the server were in trouble.
    private final class Front: Sendable {
        let api: Mutex<AccessAPI>, status = Mutex<Int?>(nil), hook = Mutex<Hook?>(nil)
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
         "access": {"listen": "127.0.0.1:8110", "pagesListen": "127.0.0.1:8111", "allowedHosts": ["access.example.ziti:8729"], "devicesFile": "\(root.path)/devices/devices.json"},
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
                if let hook = front.hook.withLock({ $0 }), let answer = await hook(request) { return answer }
                var request = request
                request.headers["host"] = "access.example.ziti:8729"
                return await front.api.withLock { $0 }.handle(request)
            }
        }
        for await port in ports { self.port = port; break }
    }

    private static func api(_ config: ServerConfig, _ devices: DeviceStore) throws -> AccessAPI {
        try AccessAPI(config: config, devices: devices, trigger: RunTrigger()) { _ in }
    }

    func stop() {
        task?.cancel()
        try? FileManager.default.removeItem(at: root)
    }

    func answer(_ status: Int?) { front.status.withLock { $0 = status } }

    func intercept(_ hook: Hook?) { front.hook.withLock { $0 = hook } }

    /// What the server says about jan's account.
    func report(lastSuccess: Date, running: Bool = false) throws {
        var account = ServerStatus.AccountStatus(lastAttempt: lastSuccess, lastSuccess: lastSuccess, newMessages: 0)
        account.running = running
        try ServerStatus(accounts: ["jan/a": account]).write(to: root.appending(path: "status.json"))
    }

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

    /// Types the address, and approves the code as `person` would on the page. Returns when it is through,
    /// or without `loading` when the app asks whose archive it is.
    @MainActor func connect(_ app: AppModel, as person: String, again: Bool = false, loading: Bool = true) async throws {
        let archive = app.serverArchive
        if again { archive.connectAgain() } else { archive.connect(" http://127.0.0.1:\(port)/ ") }
        var code: String?
        for _ in 0..<500 where code == nil {
            code = archive.pairing?.code
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(archive.pairing?.url.host() == "mail.example.org")
        _ = try await devices.approve(code: try #require(code), person: person)
        for _ in 0..<500 where archive.approvedBy == nil && archive.connecting != nil { try await Task.sleep(for: .milliseconds(5)) }
        if again { try #require(archive.connecting == nil && archive.approvedBy == nil) }  // the copy says whose it is
        if archive.connecting != nil { #expect(archive.approvedBy == person && archive.pairing == nil) }
        guard loading else { return }
        archive.loadApproved()
        await archive.connecting?.value
    }
}

private final class Memory: SecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    /// It refuses to delete anything.
    let keeps = Mutex(false)
    var all: [String: Data] { lock.withLock { values } }
    func write(_ secret: Data, key: String, label _: String, description _: String) throws { lock.withLock { values[key] = secret } }
    func read(key: String) throws -> Data? { all[key] }
    func exists(key: String) throws -> Bool { all[key] != nil }
    func delete(key: String) throws {
        if keeps.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
        lock.withLock { values[key] = nil }
    }
}
