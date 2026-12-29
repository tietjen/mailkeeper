import Foundation
import MailKeeperKit
import MailKeeperServer
import Observation
import Synchronization

/// The archive a server keeps, shown from a copy on this Mac: pairing the device, keeping the copy
/// in step, and leaving the server again. What it knows about the connection it reads from the
/// copy that is open (`copy.json`), so it cannot be connected to something else than is shown.
@MainActor @Observable
final class ServerArchiveModel {
    typealias Problem = ServerModel.Problem

    /// What is worth knowing after a restart, per copy.
    struct Remembered: Codable, Equatable {
        var accounts: [ArchiveManifest.Account] = []
        var lastPass: Date?
        /// Mails wait, or the server could not deliver some.
        var isIncomplete = true
        /// Mails kept from journals that were set aside: the server has none of them.
        var onlyHere = 0
        /// The server's archive was older than the copy, with that many mails only here — until the
        /// person has closed the notice.
        var notice: Int?
        /// What this Mac is called on the server.
        var device: String?
    }

    struct Pace: Sendable {
        var ask: Duration = .seconds(3)
        var pass: Duration = .seconds(60)
        var fetch: Duration = .seconds(5)
        var fetchAtMost: Duration = .seconds(120)
    }

    enum Leaving { case keep, delete }

    private enum Job { case fetch, verify, rebuild }

    /// Until the last stage is there, only the development build has any of this.
    nonisolated static func isAvailable(bundleID: String?) -> Bool { bundleID?.hasSuffix(".dev") == true }

    nonisolated static var notYet: String { String(localized: "Kommt mit der nächsten Stufe: Entscheidungen am Server-Archiv") }

    let isAvailable: Bool
    @ObservationIgnored weak var app: AppModel?

    /// The open copy, nil for an ordinary archive.
    private(set) var marker: CopyMarker?
    private(set) var state = Remembered()
    private(set) var progress: ArchiveSync.Progress?
    private(set) var isUnreachable = false
    /// The server does not know this device (any more), or its token is not in the keychain.
    private(set) var isRevoked = false
    /// Something else is wrong. The copy stays readable, and it goes on trying.
    private(set) var trouble: String?
    /// „Abrufen“ was pressed: the server fetches, then the copy follows.
    private(set) var isFetching = false
    /// Checking or rebuilding, until the pass after it is through.
    private(set) var isWorking = false
    /// What „Kopie prüfen“ found.
    private(set) var checked: String?

    /// The code to be approved.
    private(set) var pairing: ArchiveClient.Pairing?
    private(set) var connecting: Task<Void, Never>?
    private(set) var connectError: String?
    private(set) var isLeaving = false

    /// Where copies lie.
    let folder: URL
    private let credentials: CredentialStore
    private let defaults: UserDefaults
    private let pace: Pace
    private let deviceName: String

    private var root: URL?
    /// The one task that talks to the server for this copy: never two passes at once.
    private var loop: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var wanted: Set<Job> = []
    /// As of the last pass that got through.
    private var manifest: ArchiveManifest?
    private var lastRun = ContinuousClock.now
    /// Which pass may show progress: a step can arrive after its end.
    private var pass = 0

    init(isAvailable: Bool, credentials: CredentialStore, defaults: UserDefaults, folder: URL, pace: Pace = Pace(), deviceName: String? = nil) {
        self.isAvailable = isAvailable
        self.credentials = credentials
        self.defaults = defaults
        self.folder = folder
        self.pace = pace
        self.deviceName = Self.shortened(deviceName ?? Host.current().localizedName ?? "")
        if isAvailable { Task.detached { Self.sweep(folder) } }
    }

    /// The page the person approves on shows this name.
    nonisolated static func shortened(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Mac" : String(name.prefix(60))
    }

    /// Beside a given archive, so that a test never comes near the real folder.
    nonisolated static func folder(environment: [String: String], isAvailable: Bool) -> URL {
        if isAvailable, let given = environment["MAILKEEPER_ARCHIVE"], !given.isEmpty {
            return URL(fileURLWithPath: (given as NSString).expandingTildeInPath).deletingLastPathComponent().appending(path: "ServerArchives")
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "MailKeeper/ServerArchives")
    }

    // MARK: What is shown

    var isConnected: Bool { isAvailable && marker != nil }
    var canFetch: Bool { isConnected && !isRevoked && !isFetching }

    var line: String {
        if isRevoked { return String(localized: "Dieses Gerät ist auf dem Server nicht freigegeben") }
        return CopyStanding.line(accounts: state.accounts, lastPass: state.lastPass, progress: progress, unreachable: isUnreachable, now: Date())
    }

    nonisolated static func noticeText(onlyHere: Int) -> String {
        let begin = String(localized: "Das Archiv auf dem Server ist älter als deine Kopie, vermutlich aus einem Backup. Die Kopie wurde neu aufgebaut.")
        switch onlyHere {
        case 0: return begin
        case 1: return begin + " " + String(localized: "1 Mail gibt es nur noch hier, sie ist aufgehoben.")
        default: return begin + " " + String(localized: "\(onlyHere) Mails gibt es nur noch hier, sie sind aufgehoben.")
        }
    }

    func closeNotice() { remember { $0.notice = nil } }

    // MARK: The open archive

    /// `AppModel` opened an archive, or went back to none.
    func opened(_ root: URL?, marker: CopyMarker?) {
        guard isAvailable, root != self.root || marker != self.marker else { return }
        loop?.cancel()  // it ends by itself; changing archives waits for it before (`disconnect`)
        loop = nil
        self.root = marker == nil ? nil : root
        self.marker = marker
        state = self.root.flatMap(remembered) ?? Remembered()
        (progress, manifest, trouble, checked) = (nil, nil, nil, nil)
        (isUnreachable, isRevoked, isFetching, isWorking) = (false, false, false, false)
        wanted = []
        follow()
    }

    /// The same folder can come as /private/var/… (from a bookmark) and as /var/….
    nonisolated static func place(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    private static let rememberedKey = "serverArchives"

    private func remembered(_ root: URL) -> Remembered? {
        let all = defaults.dictionary(forKey: Self.rememberedKey) ?? [:]
        return (all[Self.place(root)] as? Data).flatMap { try? JSONDecoder().decode(Remembered.self, from: $0) }
    }

    /// nil: forgets it.
    private func keep(_ state: Remembered?, for root: URL) {
        var all = defaults.dictionary(forKey: Self.rememberedKey) ?? [:]
        all[Self.place(root)] = state.flatMap { try? JSONEncoder().encode($0) }
        defaults.set(all, forKey: Self.rememberedKey)
    }

    private func remember(_ change: (inout Remembered) -> Void) {
        guard let root else { return }
        var new = state
        change(&new)
        guard new != state else { return }
        state = new
        keep(new, for: root)
    }

    // MARK: Keeping in step

    nonisolated static func secretKey(_ address: URL) -> String { "device:\(address.host() ?? ""):\(port(address))" }

    nonisolated private static func port(_ address: URL) -> Int { address.port ?? (address.scheme == "https" ? 443 : 80) }

    private func follow() {
        guard isConnected, loop == nil, let root, let marker else { return }
        let client: ArchiveClient
        do {
            guard let address = URL(string: marker.server), let token = try credentials.secret(key: Self.secretKey(address)),
                  let new = ArchiveClient(address: address, token: token) else {
                isRevoked = true
                return
            }
            client = new
        } catch {  // a keychain that does not open says nothing about the device
            trouble = "\(error)"
            return
        }
        isRevoked = false
        loop = Task { [weak self] in
            await self?.keepInStep(client, marker, root)
            client.close()  // every call has returned; one on a closed client would end the app
        }
    }

    /// Ends the pass that runs and waits for it: until then it writes into the copy.
    func stop() async {
        let running = loop
        running?.cancel()
        await running?.value
        loop = nil
        (progress, isFetching, isWorking) = (nil, false, false)
    }

    /// „Abrufen“: the server first, then the copy.
    func fetch() {
        guard canFetch else { return }
        isFetching = true
        want(.fetch)
    }

    /// „Kopie prüfen“: reads every mail, and loads the damaged ones again.
    func verify() {
        guard loop != nil, !isWorking else { return }
        (isWorking, checked) = (true, nil)
        want(.verify)
    }

    /// „Kopie neu aufbauen“: the index anew from the journal that is here.
    func rebuild() {
        guard loop != nil, !isWorking else { return }
        (isWorking, checked) = (true, nil)
        want(.rebuild)
    }

    private func want(_ job: Job) {
        if loop == nil { follow() }
        wanted.insert(job)
        nap?.cancel()
    }

    private func keepInStep(_ client: ArchiveClient, _ marker: CopyMarker, _ root: URL) async {
        while !Task.isCancelled {
            if wanted.remove(.fetch) != nil { await letTheServerFetch(client) }
            let ran = await takePass(client, marker, root)
            if !wanted.contains(.fetch) { isFetching = false }
            if wanted.isDisjoint(with: [.verify, .rebuild]) { isWorking = false }
            // A device that is not approved does not become so by asking. Now and then all the same:
            // the server may have been given back its list from a backup.
            if !ran || wanted.isEmpty { await rest(isRevoked ? .seconds(3600) : ran ? pace.pass : min(pace.pass, .seconds(5))) }
        }
    }

    private func rest(_ time: Duration) async {
        let nap = Task { _ = try? await Task.sleep(for: time) }
        self.nap = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
        self.nap = nil
    }

    /// The server only notes the wish, and waits up to a minute after its last round before it
    /// begins. So this ends when a fetch was seen and is over, not when none is running yet.
    private func letTheServerFetch(_ client: ArchiveClient) async {
        do {
            let before = try await client.manifest().accounts
            try await client.fetchNow()
            let end = ContinuousClock.now + pace.fetchAtMost
            var hasBegun = false
            while ContinuousClock.now < end {
                try await Task.sleep(for: pace.fetch)
                let accounts = try await client.manifest().accounts
                remember { $0.accounts = accounts }
                if accounts.contains(where: \.running) { hasBegun = true } else if hasBegun || accounts.isEmpty || accounts != before { return }
            }
        } catch { note(error) }
    }

    private struct Pass: Sendable {
        var result: Result<ArchiveSync.Outcome, any Error>
        var damaged: Int?
        /// Mails wait, or are missing.
        var isIncomplete = false
    }

    /// False: MailKeeper is busy with something else, and the archive with it.
    private func takePass(_ client: ArchiveClient, _ marker: CopyMarker, _ root: URL) async -> Bool {
        let verifies = wanted.contains(.verify)
        var rebuilds = wanted.contains(.rebuild)
        do {
            // A look costs one small answer, a pass stops the background indexing.
            let now = try await client.manifest()
            if !verifies, !rebuilds, isUpToDate(now) {
                remember { $0.accounts = now.accounts; $0.lastPass = Date() }
                noteReached()
                return true
            }
        } catch {
            // A check needs no server. Rebuilding does: without it the copy would show less than before.
            rebuilds = false
            wanted.remove(.rebuild)
            if !verifies || error is CancellationError {
                note(error)
                return true
            }
        }
        guard let app else { return true }
        pass += 1
        let this = pass, throttle = Mutex(Throttle(every: .milliseconds(250)))
        let show: @Sendable (ArchiveSync.Progress) -> Void = { [weak self] step in
            guard throttle.withLock({ $0.lets(.now) }) else { return }
            Task { @MainActor in self?.show(step, of: this) }
        }
        let done: Pass?
        do {
            done = try await app.withCopyWriter(root) { [rebuilds] writer in
                var damaged: Int?
                if verifies {
                    let shas = try await writer.verifyBlobs()
                    try await writer.reloadCopied(shas)
                    damaged = shas.count
                }
                if rebuilds { try await writer.resetCopy(settingJournalAsideAs: nil) }
                let sync = ArchiveSync(client: client, writer: writer, marker: marker) { Self.freeSpace(root) }
                var pass: Pass
                do { pass = Pass(result: .success(try await sync.run(progress: show)), damaged: damaged) } catch { pass = Pass(result: .failure(error), damaged: damaged) }
                if let counts = try? await writer.copyCounts() { pass.isIncomplete = counts.waiting + counts.missing > 0 }
                return pass
            }
        } catch { done = Pass(result: .failure(error)) }
        guard let done else { return false }  // the wishes stay
        pass += 1
        progress = nil
        wanted.subtract([.verify, .rebuild])
        lastRun = .now
        if let damaged = done.damaged, !Task.isCancelled { checked = Self.checkedText(damaged) }
        switch done.result {
        case .success(let outcome):
            let isNews = outcome.loaded > 0 || rebuilds || outcome.setAside != nil || !isSame(outcome.manifest)
            manifest = outcome.manifest
            remember {
                $0.accounts = outcome.manifest.accounts
                $0.lastPass = Date()
                $0.isIncomplete = outcome.missing > 0
                if outcome.setAside != nil {
                    $0.onlyHere += outcome.onlyHere
                    $0.notice = ($0.notice ?? 0) + outcome.onlyHere
                }
            }
            noteReached()
            if isNews { app.refresh() }
        case .failure(let error):
            remember { $0.isIncomplete = $0.isIncomplete || done.isIncomplete }
            manifest = nil
            note(error)
            if !(error is CancellationError) { app.refresh() }  // what arrived until then
        }
        app.startTextIndexing()
        return true
    }

    /// While the server cannot deliver some mails, they are asked for again, but not every minute.
    private func isUpToDate(_ now: ArchiveManifest) -> Bool {
        isSame(now) && (!state.isIncomplete || ContinuousClock.now - lastRun < pace.pass * 10)
    }

    private func isSame(_ other: ArchiveManifest) -> Bool {
        manifest.map { $0.person == other.person && $0.files == other.files && $0.roles == other.roles && $0.messages == other.messages } ?? false
    }

    private func noteReached() { (isUnreachable, isRevoked, trouble) = (false, false, nil) }

    /// Only a 401 means revoked. A server in trouble, or none at all, says nothing about the device.
    private func note(_ error: any Error) {
        switch error {
        case is CancellationError: return
        case AdminClient.Failure.unreachable: (isUnreachable, trouble) = (true, nil)
        case AdminClient.Failure.refused(status: 401, _, _): (isRevoked, isUnreachable, trouble) = (true, false, nil)
        default: (isUnreachable, trouble) = (false, Self.explain(error).description)
        }
    }

    nonisolated static func explain(_ error: any Error) -> Problem {
        switch error {
        case AdminClient.Failure.refused(_, code: "no_archive", _):
            Problem(String(localized: "Auf dem Server gibt es für dich kein Archiv mehr. Die Kopie bleibt lesbar."))
        case AdminClient.Failure.refused(status: 500..., _, _):
            Problem(String(localized: "Der Server hat gerade ein Problem. MailKeeper versucht es weiter."))
        case AdminClient.Failure.refused(status: 429, _, _):
            Problem(String(localized: "Auf dem Server warten gerade zu viele Geräte auf ihre Freigabe. Versuch es in fünf Minuten noch einmal."))
        default: ServerModel.explain(error)
        }
    }

    nonisolated private static func checkedText(_ damaged: Int) -> String {
        switch damaged {
        case 0: String(localized: "Alle Mails sind in Ordnung.")
        case 1: String(localized: "1 Mail war beschädigt und wird neu geladen.")
        default: String(localized: "\(damaged) Mails waren beschädigt und werden neu geladen.")
        }
    }

    nonisolated private static func freeSpace(_ root: URL) -> Int64? {
        (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private var lastShown = ContinuousClock.now

    /// The list fills while the first load runs, newest first. Reading it anew takes longer the
    /// more is in it, so the pause grows with that.
    private func show(_ step: ArchiveSync.Progress, of pass: Int) {
        guard pass == self.pass else { return }
        let begins = progress == nil
        progress = step
        if step.loaded < step.total { remember { $0.isIncomplete = true } }
        if begins { lastShown = .now }
        guard let app, ContinuousClock.now >= lastShown, step.loaded > 0, app.selectedMessageIDs.count < 2 else { return }
        let start = ContinuousClock.now
        app.refresh()
        lastShown = .now + max(.seconds(3), (.now - start) * 20)
    }

    // MARK: Connecting

    func connect(_ address: String) {
        begin { model in
            let base = try ServerModel.address(address, example: "http://server.example.ziti:8729")
            try await model.pair(base) { person, token in try await model.makeCopy(of: base, person: person, token: token) }
        }
    }

    /// Into the copy that is open: the same person on the same server.
    func connectAgain() {
        guard let marker, let base = URL(string: marker.server) else { return }
        begin { model in
            try await model.pair(base) { person, token in
                guard person == marker.person else {
                    throw Problem(String(localized: "Auf dem Server hat „\(DisplayText.safe(person))“ das Gerät freigegeben. Diese Kopie gehört „\(DisplayText.safe(marker.person))“. Bitte melde dich dort mit dem richtigen Konto an."))
                }
                try model.saveToken(token, for: base)
                await model.stop()
                model.remember { $0.device = model.deviceName }
                model.follow()
            }
        }
    }

    func cancelConnecting() { connecting?.cancel() }

    private func begin(_ work: @escaping @MainActor (ServerArchiveModel) async throws -> Void) {
        guard isAvailable, connecting == nil, !isLeaving else { return }
        connectError = nil
        connecting = Task {
            do { try await work(self) } catch is CancellationError {} catch { connectError = Self.explain(error).description }
            (connecting, pairing) = (nil, nil)
        }
    }

    private func pair(_ base: URL, then use: @MainActor (_ person: String, _ token: String) async throws -> Void) async throws {
        let token = ArchiveClient.newToken()
        guard let client = ArchiveClient(address: base, token: token) else { throw AdminClient.Failure.notTheAPI }
        defer { client.close() }
        let person = try await approval(client)
        pairing = nil
        do { try await use(person, token) } catch {
            // Nobody uses this access. In a task of its own: this one may have been cancelled.
            await Task { try? await client.revokeSelf() }.value
            throw error
        }
    }

    private func approval(_ client: ArchiveClient) async throws -> String {
        let asked = try await client.requestDevice(name: deviceName)
        guard Self.isSafePage(asked.url) else {
            throw Problem(String(localized: "Der Server nennt für die Freigabe keine sichere Adresse (https). Seine Konfiguration stimmt nicht."))
        }
        pairing = asked
        let expired = Problem(String(localized: "Der Code ist abgelaufen oder wurde abgelehnt. Versuch es noch einmal."))
        // By this Mac's own time: the two clocks may differ. The server's five minutes, and some.
        let end = ContinuousClock.now + .seconds(330)
        while ContinuousClock.now < end {
            try await Task.sleep(for: pace.ask)
            do {
                switch try await client.standing() {
                case .approved(let person):
                    guard AccountConfig.isValidID(person) else { throw AdminClient.Failure.notTheAPI }
                    return person
                case .refused: throw expired
                case .pending: break
                }
            } catch AdminClient.Failure.unreachable {} catch AdminClient.Failure.refused(status: 500..., _, _) {}  // later
        }
        throw expired
    }

    /// Only a page of the web, over https, is ever opened.
    nonisolated static func isSafePage(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host()?.isEmpty == false && url.user() == nil && url.password() == nil
    }

    private func saveToken(_ token: String, for base: URL) throws {
        try credentials.saveSecret(token, key: Self.secretKey(base), label: "MailKeeper – Server-Archiv \(base.host() ?? "")", description: "MailKeeper")
    }

    private func makeCopy(of base: URL, person: String, token: String) async throws {
        guard let app else { return }
        let url = folder.appending(path: Self.folderName(person: person, server: base))
        try Self.prepare(url, marker: CopyMarker(server: base.absoluteString, person: person, created: Date()))
        while app.archiveSwitchBlocked { try await Task.sleep(for: .seconds(1)) }  // a fetch or an action ends first
        try Task.checkCancellation()
        var known = remembered(url) ?? Remembered()
        known.device = deviceName
        keep(known, for: url)
        try saveToken(token, for: base)
        guard app.open(url, create: false) else {
            try? credentials.deleteSecret(key: Self.secretKey(base))
            throw Problem(app.openError ?? "")
        }
    }

    /// `jan@access.example.ziti_8729`, whatever a server may call a person.
    nonisolated static func folderName(person: String, server: URL) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        func safe(_ text: String) -> String {
            // No name begins with a dot, or it would be hidden, or lead out of the folder.
            let parts = text.map { allowed.contains($0) ? $0 : "_" }, dots = parts.prefix { $0 == "." }.count
            return String(repeating: "_", count: dots) + String(parts.dropFirst(dots))
        }
        let host = (server.host() ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return "\(safe(person))@\(safe(host))_\(port(server))"
    }

    /// A new folder, or the copy of the same archive that is there already. Anything else stays as it is.
    nonisolated private static func prepare(_ url: URL, marker: CopyMarker) throws {
        do {
            if let layout = try? ArchiveLayout.openExisting(at: url), let old = try layout.copyMarker(),
               old.server == marker.server, old.person == marker.person { return }
            _ = try ArchiveLayout.createCopy(at: url, marker: marker)
        } catch where FileManager.default.fileExists(atPath: url.path) {
            throw Problem(String(localized: "Unter „\(DisplayPath.tilde(url.path))“ liegt schon etwas anderes. Benenne den Ordner um und verbinde dich dann noch einmal."))
        }
    }

    // MARK: Leaving

    /// Whether „Kopie behalten“ is on offer: an archive with holes is none to go on with.
    var canKeep: Bool { !state.isIncomplete && state.lastPass != nil }

    /// nil: done. Otherwise the server did not answer and nothing has happened: the name of the
    /// device that stays approved there if the person goes on.
    func disconnect(_ how: Leaving, evenIfUnreachable: Bool = false) async throws -> String? {
        guard let app, let root, let marker, let address = URL(string: marker.server), !isLeaving else { return nil }
        guard !app.actionRunning, !app.importRunning else {
            throw Problem(String(localized: "MailKeeper ist gerade beschäftigt (Abruf, Import oder eine Aktion) – bitte gleich noch einmal."))
        }
        switch how {
        case .keep: guard canKeep else { throw Problem(String(localized: "Behalten lässt sich die Kopie erst, wenn sie vollständig ist.")) }
        case .delete: guard Self.mayDelete(root, in: folder) else {
            throw Problem(String(localized: "Diese Kopie liegt nicht im Ordner für Server-Archive. MailKeeper löscht sie deshalb nicht."))
        }
        }
        isLeaving = true
        defer { isLeaving = false }
        connecting?.cancel()
        await connecting?.value
        await stop()
        do {
            if let token = try credentials.secret(key: Self.secretKey(address)), let client = ArchiveClient(address: address, token: token) {
                defer { client.close() }
                do { try await client.revokeSelf() } catch where !evenIfUnreachable {
                    follow()
                    return state.device ?? deviceName
                } catch {}
            }
            if how == .keep {
                guard try await app.withCopyWriter(root, { try $0.layout.detachCopy() }) != nil else {
                    throw Problem(String(localized: "MailKeeper ist gerade beschäftigt (Abruf, Import oder eine Aktion) – bitte gleich noch einmal."))
                }
            }
        } catch {
            follow()
            throw error
        }
        try? credentials.deleteSecret(key: Self.secretKey(address))  // it opens nothing any more
        keep(nil, for: root)
        await app.leaveCopy(forget: how == .delete)
        if how == .delete { try await Self.delete(root, in: folder) }
        return nil
    }

    /// A copy directly in the folder for copies, not a link to somewhere else.
    nonisolated static func mayDelete(_ root: URL, in folder: URL) -> Bool {
        let root = root.standardizedFileURL
        guard place(root.deletingLastPathComponent()) == place(folder),
              let kind = try? FileManager.default.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType, kind == .typeDirectory,
              let layout = try? ArchiveLayout.openExisting(at: root) else { return false }
        return (try? layout.copyMarker()) != nil
    }

    /// Out of the way first: half a copy must not be found under the name of a whole one.
    nonisolated private static func delete(_ root: URL, in folder: URL) async throws {
        guard mayDelete(root, in: folder) else { return }
        try await Task.detached {
            let gone = folder.appending(path: deletedPrefix + UUID().uuidString)
            try FileManager.default.moveItem(at: root, to: gone)
            try FileManager.default.removeItem(at: gone)
        }.value
    }

    nonisolated private static let deletedPrefix = ".deleted-"

    /// What a deletion left behind that the app did not live to finish: mails the person believes gone.
    nonisolated static func sweep(_ folder: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(deletedPrefix) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }
}

/// The status line of a copy: never an old state as if it were the current one.
struct CopyStanding {
    static func line(accounts: [ArchiveManifest.Account], lastPass: Date?, progress: ArchiveSync.Progress?, unreachable: Bool, now: Date,
                     calendar: Calendar = .current, locale: Locale = .current) -> String {
        if let progress {
            let number = IntegerFormatStyle<Int>.number.locale(locale)
            return String(localized: "Lädt \(progress.loaded.formatted(number)) von \(progress.total.formatted(number)) Mails")
        }
        let stand = stand(accounts, lastPass).map { text($0, now: now, calendar: calendar, locale: locale) }
        if unreachable { return stand.map { String(localized: "Server nicht erreichbar, Stand \($0)") } ?? String(localized: "Server nicht erreichbar") }
        guard lastPass != nil else { return String(localized: "Noch kein Abgleich mit dem Server") }
        guard let stand else { return String(localized: "Noch kein Abruf auf dem Server") }
        var parts = [String(localized: "Stand \(stand)")]
        let failing = accounts.filter(\.failing).count, never = accounts.filter { !$0.failing && $0.lastSuccess == nil }.count
        if failing == 1 { parts.append(String(localized: "1 Konto wird nicht abgerufen")) }
        if failing > 1 { parts.append(String(localized: "\(failing) Konten werden nicht abgerufen")) }
        if never == 1 { parts.append(String(localized: "1 Konto noch nie abgerufen")) }
        if never > 1 { parts.append(String(localized: "\(never) Konten noch nie abgerufen")) }
        return parts.joined(separator: " · ")
    }

    /// The older of the last pass and the oldest fetch among the accounts that work.
    private static func stand(_ accounts: [ArchiveManifest.Account], _ lastPass: Date?) -> Date? {
        guard let lastPass else { return nil }
        let working = accounts.filter { !$0.failing }.compactMap(\.lastSuccess).min()
        return (working ?? accounts.compactMap(\.lastSuccess).min()).map { min($0, lastPass) }
    }

    private static func text(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: calendar.isDate(date, inSameDayAs: now) ? .omitted : .numeric, time: .shortened, locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }
}

/// Lets one through, then none until the pause is over.
struct Throttle: Sendable {
    let pause: Duration
    private var next: ContinuousClock.Instant?

    init(every pause: Duration) { self.pause = pause }

    mutating func lets(_ now: ContinuousClock.Instant) -> Bool {
        if let next, now < next { return false }
        next = now + pause
        return true
    }
}
