import AppKit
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
        /// Mails the server lists and could not deliver. (Optional: an earlier build did not write it.)
        var missing: Int?
        /// Mails kept from journals that were set aside: the server has none of them. The total as last
        /// counted; nil: never counted.
        var onlyHere: Int?
        /// A journal was set aside and the server's is not complete yet, or could not be read: some mails
        /// may be only here, how many is not known. (Optional: an earlier build did not write it.)
        var mayHoldMore: Bool?
        /// The server's archive was older than the copy, with that many mails only here — until the
        /// person has closed the notice.
        var notice: Int?
        /// What this Mac is called on the server.
        var device: String?
    }

    struct Pace: Sendable {
        var ask: Duration = .seconds(3)
        /// How long the question whose archive it is stays open.
        var answer: Duration = .seconds(600)
        var pass: Duration = .seconds(60)
        var fetch: Duration = .seconds(5)
        var fetchAtMost: Duration = .seconds(120)
    }

    enum Leaving { case keep, delete }

    /// What deleting the copy would take away for good, as far as it is known.
    struct Loss: Equatable {
        var mayHoldMore = false
        var onlyHere = 0
    }

    enum Left: Equatable {
        case done
        /// The server did not answer, and nothing has happened: this device stays approved there if the
        /// person goes on.
        case stillApproved(device: String)
        /// More would be lost than the person was told, and nothing has happened: `loss` knows it now.
        case moreToLose
    }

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
    /// Who approved this Mac, while the app asks whether to load that person's archive.
    private(set) var approvedBy: String?
    private var agreement: AsyncStream<Void>.Continuation?
    private(set) var connecting: Task<Void, Never>?
    private(set) var connectError: String?
    private(set) var isLeaving = false

    /// Where copies lie.
    let folder: URL
    private let credentials: CredentialStore
    private let defaults: UserDefaults
    private let pace: Pace
    private let givenName: String?
    /// Only asked for when connecting: the system may take its time over it.
    @ObservationIgnored private lazy var deviceName = Self.shortened(givenName ?? Host.current().localizedName ?? "")

    private var root: URL?
    /// The one task that talks to the server for this copy: never two passes at once.
    private var loop: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var wanted: Set<Job> = []
    /// As of the last pass that got through.
    private var manifest: ArchiveManifest?
    private var lastRun = ContinuousClock.now
    /// Whether a pass has seen since the start what the copy holds.
    private var isLookedAt = false
    /// A refused „Abrufen“ is shown that long, although the passes after it get through.
    private var troubleUntil: ContinuousClock.Instant?
    /// Which pass may show progress: a step can arrive after its end.
    private var pass = 0

    init(isAvailable: Bool, credentials: CredentialStore, defaults: UserDefaults, folder: URL, pace: Pace = Pace(), deviceName: String? = nil) {
        self.isAvailable = isAvailable
        self.credentials = credentials
        self.defaults = defaults
        self.folder = folder
        self.pace = pace
        givenName = deviceName
        if isAvailable { Task.detached { Self.sweep(folder) } }
    }

    /// The page the person approves on shows this name.
    nonisolated static func shortened(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Mac" : String(name.prefix(60))
    }

    // MARK: What is shown

    var isConnected: Bool { isAvailable && marker != nil }
    var canFetch: Bool { isConnected && !isRevoked && !isFetching && !isLeaving }

    var line: String {
        if isRevoked { return String(localized: "Dieses Gerät ist auf dem Server nicht freigegeben") }
        return CopyStanding.line(accounts: state.accounts, lastPass: state.lastPass, missing: state.missing ?? 0, progress: progress,
                                 unreachable: isUnreachable, now: Date())
    }

    /// What there is to know about `line`.
    var lineHelp: String {
        if isRevoked { return String(localized: "Die Kopie bleibt lesbar. Neu verbinden: Einstellungen › Server") }
        let help = String(localized: "Was der Server zuletzt abgerufen hat und hier angekommen ist")
        guard progress == nil, (state.missing ?? 0) > 0 else { return help }
        return help + ". " + String(localized: "Fehlende Mails kann der Server gerade nicht liefern. MailKeeper fragt immer wieder nach.")
    }

    nonisolated static func noticeText(onlyHere: Int) -> String {
        let begin = String(localized: "Das Archiv auf dem Server ist älter als deine Kopie, vermutlich aus einem Backup. Die Kopie wurde neu aufgebaut.")
        switch onlyHere {
        case 0: return begin
        case 1: return begin + " " + String(localized: "1 Mail gibt es nur noch hier, sie ist aufgehoben.")
        default: return begin + " " + String(localized: "\(onlyHere) Mails gibt es nur noch hier, sie sind aufgehoben.")
        }
    }

    /// What „Kopie löschen“ takes away, by name and number.
    nonisolated static func deletionText(folder: String, mails: Int, state: Remembered) -> String {
        let folder = DisplayText.safe(folder), mayHoldMore = state.mayHoldMore == true
        // The list is being built anew then: its number would be wrong.
        var text = mayHoldMore
            ? String(localized: "Gelöscht wird der Ordner „\(folder)“ mit allen Mails darin. Auf dem Server bleibt alles, wie es ist.")
            : String(localized: "Gelöscht wird der Ordner „\(folder)“ mit \(mails.formatted()) Mails auf diesem Mac. Auf dem Server bleibt alles, wie es ist.")
        if mayHoldMore { text += " " + String(localized: "Der Abgleich ist noch nicht fertig: Manche Mails gibt es vielleicht nur noch hier. Sie sind danach weg.") }
        let onlyHere = state.onlyHere ?? 0
        if onlyHere == 1 { text += " " + String(localized: "1 Mail gibt es nur noch hier. Sie ist danach weg.") }
        if onlyHere > 1 { text += " " + String(localized: "\(onlyHere.formatted()) Mails gibt es nur noch hier. Sie sind danach weg.") }
        return text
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
        // The copy itself knows better than what was noted: the app may have ended in the middle.
        if let root = self.root {
            let layout = try? ArchiveLayout.openExisting(at: root)
            if layout?.hasJournalSetAside() ?? true { noteSetAside() }
            // Nor is a missing number none. The first pass counts, with or without the server.
            if state.onlyHere == nil, (try? layout?.keptJournals())?.isEmpty != true { remember { $0.mayHoldMore = true } }
        }
        (progress, manifest, trouble, troubleUntil, checked) = (nil, nil, nil, nil, nil)
        isLookedAt = false
        (isUnreachable, isRevoked, isFetching, isWorking) = (false, false, false, false)
        wanted = []
        follow()
    }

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

    private func noteSetAside() { remember { ($0.isIncomplete, $0.mayHoldMore) = (true, true) } }

    // MARK: Keeping in step

    nonisolated static func secretKey(_ address: URL) -> String { "device:\(address.host() ?? ""):\(port(address))" }

    private func follow() {
        guard isConnected, !isLeaving, loop == nil, let root, let marker else { return }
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
        guard loop != nil, !isWorking, !isLeaving else { return }
        (isWorking, checked) = (true, nil)
        want(.verify)
    }

    /// „Kopie neu aufbauen“: the index anew from the journal that is here.
    func rebuild() {
        guard loop != nil, !isWorking, !isLeaving else { return }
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
            let fetches = wanted.remove(.fetch) != nil
            let ran = await takePass(client, marker, root)  // what is there already comes at once
            if fetches, !isUnreachable, !isRevoked { await letTheServerFetch(client, marker, root) }
            if !wanted.contains(.fetch) { isFetching = false }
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
    /// begins. So this ends when a fetch was seen and is over, not when none is running yet. A pass
    /// at every look: it costs one small answer if nothing is new, and what is new comes right away.
    private func letTheServerFetch(_ client: ArchiveClient, _ marker: CopyMarker, _ root: URL) async {
        do {
            let before = try await client.manifest().accounts
            try await client.fetchNow()
            if troubleUntil != nil { (trouble, troubleUntil) = (nil, nil) }
            let end = ContinuousClock.now + pace.fetchAtMost
            var hasBegun = false
            while ContinuousClock.now < end {
                try await Task.sleep(for: pace.fetch)
                guard await takePass(client, marker, root) else { continue }
                if isUnreachable || isRevoked || trouble != nil { return }
                let accounts = state.accounts
                if accounts.contains(where: \.running) { hasBegun = true } else if hasBegun || accounts.isEmpty || accounts != before { return }
            }
        } catch {
            note(error)
            if trouble != nil { troubleUntil = .now + .seconds(60) }
        }
    }

    private struct Pass: Sendable {
        var result: Result<ArchiveSync.Outcome, any Error>
        /// What „Kopie prüfen“ found.
        var checked: String?
        var holes: Holes?
    }

    /// What a copy lacks.
    private struct Holes: Sendable {
        /// Mails wait, or are missing, or the journal is not here completely.
        var isIncomplete: Bool
        /// A journal was set aside, and no pass got through since then. What the copy had until then is
        /// on this disk, but maybe neither in its list nor in a queue.
        var hasAside: Bool
        /// Of all journals ever set aside, whatever was noted about them.
        var onlyHere: Int

        init(of writer: ArchiveWriter) async throws {
            let counts = try await writer.copyCounts()
            hasAside = try await !writer.journalsSetAside().isEmpty
            isIncomplete = hasAside || counts.waiting + counts.missing > 0
            onlyHere = try await writer.mailsOnly(in: writer.layout.keptJournals())
        }
    }

    /// False: MailKeeper is busy with something else, and the archive with it.
    private func takePass(_ client: ArchiveClient, _ marker: CopyMarker, _ root: URL) async -> Bool {
        let verifies = wanted.contains(.verify)
        var rebuilds = wanted.contains(.rebuild)
        defer { if wanted.isDisjoint(with: [.verify, .rebuild]) { isWorking = false } }
        do {
            // A look costs one small answer, a pass stops the background indexing.
            let now = try await client.manifest()
            if !verifies, !rebuilds, isUpToDate(now) {
                remember { $0.accounts = now.accounts; $0.lastPass = Date() }
                noteReached()
                return true
            }
        } catch {
            // A check needs no server, nor does the first look: the app may have ended while the copy was
            // being emptied. Rebuilding does: without it the copy could show less than before.
            rebuilds = false
            wanted.remove(.rebuild)
            if (!verifies && isLookedAt) || error is CancellationError {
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
        let startsOver: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, this == self.pass else { return }
                self.noteSetAside()
            }
        }
        let done: Pass?
        do {
            done = try await app.withCopyWriter(root) { [weak self, rebuilds] writer in
                var checked: String?
                if verifies {
                    let bad = try await writer.checkBlobs()
                    try await writer.reloadCopied(bad.damaged)
                    checked = Self.checkedText(damaged: bad.damaged.count, unreadable: bad.unreadable.count)
                }
                var sync = ArchiveSync(client: client, writer: writer, marker: marker) { Self.freeSpace(root) }
                sync.startsOver = startsOver
                if rebuilds { try await sync.readAnew() }
                do {
                    let outcome = try await sync.run(progress: show)
                    // Noted first: only then may the copy forget that there is something to tell.
                    if await self?.take(outcome, for: root) == true, outcome.setAside != nil { try await writer.forgetSetAside() }
                    return Pass(result: .success(outcome), checked: checked)
                } catch { return Pass(result: .failure(error), checked: checked, holes: try? await Holes(of: writer)) }
            }
        } catch { done = Pass(result: .failure(error)) }
        guard let done else { return false }  // the wishes stay
        pass += 1
        progress = nil
        // Only these: another may have been wished for meanwhile.
        if verifies { wanted.remove(.verify) }
        if rebuilds { wanted.remove(.rebuild) }
        lastRun = .now
        if let text = done.checked, !Task.isCancelled { checked = text }
        switch done.result {
        case .success(let outcome):
            isLookedAt = true
            let isNews = outcome.loaded > 0 || rebuilds || outcome.setAside != nil || !isSame(outcome.manifest)
            manifest = outcome.manifest
            noteReached()
            if isNews { app.refresh() }
        case .failure(let error):
            if done.holes != nil { isLookedAt = true }
            remember { state in
                guard let holes = done.holes else { return }
                state.isIncomplete = state.isIncomplete || holes.isIncomplete
                state.mayHoldMore = holes.hasAside ? true : nil
                if !holes.hasAside { state.onlyHere = holes.onlyHere }  // before the server's journal is here it would be too much
            }
            manifest = nil
            note(error)
            if !(error is CancellationError) { app.refresh() }  // what arrived until then
        }
        app.startTextIndexing()
        return true
    }

    /// What a pass that got through says about the copy. Again after a crash, it says the same: the
    /// numbers are totals. False: another archive is open by now, and nothing was noted.
    private func take(_ outcome: ArchiveSync.Outcome, for root: URL) -> Bool {
        guard root == self.root else { return false }
        (pass, progress) = (pass + 1, nil)  // a step that arrives now must not call the copy incomplete again
        remember {
            $0.accounts = outcome.manifest.accounts
            $0.lastPass = Date()
            $0.isIncomplete = outcome.missing > 0
            $0.missing = outcome.missingMails
            $0.mayHoldMore = outcome.onlyHere == nil ? true : nil
            guard let onlyHere = outcome.onlyHere else { return }
            $0.onlyHere = onlyHere
            if outcome.setAside != nil || $0.notice != nil { $0.notice = onlyHere }
        }
        return outcome.onlyHere != nil
    }

    /// While the server cannot deliver some mails, they are asked for again, but not every minute.
    private func isUpToDate(_ now: ArchiveManifest) -> Bool {
        isSame(now) && (!state.isIncomplete || ContinuousClock.now - lastRun < pace.pass * 10)
    }

    private func isSame(_ other: ArchiveManifest) -> Bool {
        manifest.map { $0.person == other.person && $0.files == other.files && $0.roles == other.roles && $0.messages == other.messages } ?? false
    }

    private func noteReached() {
        (isUnreachable, isRevoked) = (false, false)
        if let troubleUntil, ContinuousClock.now < troubleUntil { return }
        (trouble, troubleUntil) = (nil, nil)
    }

    /// Only a 401 means revoked. A server in trouble, or none at all, says nothing about the device.
    private func note(_ error: any Error) {
        switch error {
        case is CancellationError: return
        case AdminClient.Failure.unreachable: (isUnreachable, trouble) = (true, nil)
        case AdminClient.Failure.refused(status: 401, _, _): (isRevoked, isUnreachable, trouble) = (true, false, nil)
        default: (isUnreachable, trouble) = (false, Self.explain(error).description)
        }
        troubleUntil = nil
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

    nonisolated static func checkedText(damaged: Int, unreadable: Int) -> String {
        var parts: [String] = []
        if damaged == 1 { parts.append(String(localized: "1 Mail war beschädigt und wird neu geladen.")) }
        if damaged > 1 { parts.append(String(localized: "\(damaged) Mails waren beschädigt und werden neu geladen.")) }
        if unreadable == 1 { parts.append(String(localized: "1 Mail ließ sich nicht lesen.")) }
        if unreadable > 1 { parts.append(String(localized: "\(unreadable) Mails ließen sich nicht lesen.")) }
        return parts.isEmpty ? String(localized: "Alle Mails sind in Ordnung.") : parts.joined(separator: " ")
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
            try await model.pair(base) { person, token in
                try await model.agree(to: person)
                try await model.makeCopy(of: base, person: person, token: token)
            }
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

    /// The answer to `approvedBy`. The other one is `cancelConnecting()`, which gives the access back.
    func loadApproved() { agreement?.yield() }

    /// In the browser someone else may be signed in, and the app learns only now who it was: nothing is
    /// written to this Mac before the person here has seen the name.
    private func agree(to person: String) async throws {
        let (answers, agreement) = AsyncStream.makeStream(of: Void.self)
        (approvedBy, self.agreement) = (person, agreement)
        // Not for ever: until the answer this Mac holds an access to what may be someone else's mails.
        let end = Task { try await Task.sleep(for: pace.answer); agreement.finish() }
        defer { end.cancel(); (approvedBy, self.agreement) = (nil, nil) }
        NSApp?.requestUserAttention(.informationalRequest)  // the person is still in the browser
        for await _ in answers { return try Task.checkCancellation() }
        try Task.checkCancellation()
        throw Problem(String(localized: "Auf die Frage, ob MailKeeper das Archiv laden soll, kam zehn Minuten lang keine Antwort. Verbinde dich noch einmal, wenn du es laden willst."))
    }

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
            if await Task(operation: { (try? await client.revokeSelf()) != nil }).value { throw error }
            let before = error is CancellationError ? "" : Self.explain(error).description + " "
            throw Problem(before + String(localized: "Der Server war nicht zu erreichen: Dort steht „\(deviceName)“ weiter bei den Geräten von „\(DisplayText.safe(person))“, bis es jemand auf der Seite sperrt. Benutzen kann den Zugang niemand mehr."))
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

    nonisolated private static func secretLabel(_ address: URL) -> String { "MailKeeper – Server-Archiv \(address.host() ?? "")" }

    private func saveToken(_ token: String, for base: URL) throws {
        try credentials.saveSecret(token, key: Self.secretKey(base), label: Self.secretLabel(base), description: "MailKeeper")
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
        let before = app.archiveRoot
        guard app.open(url, create: false) else {
            let problem = Problem(app.openError ?? "")
            try? credentials.deleteSecret(key: Self.secretKey(base))
            if let before { app.open(before, create: false) }
            throw problem
        }
    }

    // MARK: Leaving

    /// Whether „Kopie behalten“ is on offer: an archive with holes is none to go on with.
    var canKeep: Bool { !state.isIncomplete && state.lastPass != nil }

    var loss: Loss { Loss(mayHoldMore: state.mayHoldMore == true, onlyHere: state.onlyHere ?? 0) }

    /// `knowing`: what the person was told would be lost, when they decided to delete.
    func disconnect(_ how: Leaving, knowing: Loss = Loss(), evenIfUnreachable: Bool = false) async throws -> Left {
        guard let app, let root, let marker, let address = URL(string: marker.server), !isLeaving else { return .done }
        guard !app.actionRunning, !app.importRunning else {
            throw Problem(String(localized: "MailKeeper ist gerade beschäftigt (Abruf, Import oder eine Aktion) – bitte gleich noch einmal."))
        }
        switch how {
        case .keep: guard canKeep else { throw notWhole }
        case .delete: guard Self.mayDelete(root, in: folder) else {
            throw Problem(String(localized: "Diese Kopie liegt nicht im Ordner für Server-Archive. MailKeeper löscht sie deshalb nicht."))
        }
        }
        isLeaving = true  // nothing starts on the copy from here on
        defer {
            isLeaving = false
            follow()  // if a copy is open: this one, because it did not work out, or the one used before
        }
        connecting?.cancel()
        await connecting?.value
        await stop()
        let isBusy = Problem(String(localized: "MailKeeper ist gerade beschäftigt (Abruf, Import oder eine Aktion) – bitte gleich noch einmal."))
        // The copy itself says what it lacks, not what was noted at the end of the last pass.
        switch how {
        case .keep:
            guard let holes = try await app.withCopyWriter(root, { try await Holes(of: $0) }) else { throw isBusy }
            guard !holes.isIncomplete else {
                remember { ($0.isIncomplete, $0.mayHoldMore) = (true, holes.hasAside ? true : nil) }
                throw notWhole
            }
        case .delete:
            let mayHoldMore: Bool
            do {
                guard let holes = try await app.withCopyWriter(root, { try await Holes(of: $0) }) else { throw isBusy }
                mayHoldMore = holes.hasAside
                if mayHoldMore { noteSetAside() } else { remember { ($0.onlyHere, $0.mayHoldMore) = (holes.onlyHere, nil) } }
            } catch let busy as Problem { throw busy } catch {
                mayHoldMore = true  // unread is not empty
                remember { $0.mayHoldMore = true }
            }
            // Who was told that some mails may go has been told enough; otherwise the number counts.
            guard knowing.mayHoldMore || (!mayHoldMore && loss.onlyHere <= knowing.onlyHere) else { return .moreToLose }
        }
        if let token = try credentials.secret(key: Self.secretKey(address)), let client = ArchiveClient(address: address, token: token) {
            defer { client.close() }
            do { try await client.revokeSelf() } catch where !evenIfUnreachable {
                return .stillApproved(device: state.device ?? deviceName)
            } catch {}
        }
        if how == .keep {
            guard try await app.withCopyWriter(root, { try $0.layout.detachCopy() }) != nil else { throw isBusy }
        }
        let tokenStays: Bool
        do {
            try credentials.deleteSecret(key: Self.secretKey(address))
            tokenStays = false
        } catch { tokenStays = true }
        keep(nil, for: root)
        await app.leaveCopy(forget: how == .delete)
        var left: [String] = []
        if tokenStays {
            left.append(String(localized: "Die Verbindung ist getrennt. Der Zugang ließ sich aber nicht aus dem Schlüsselbund löschen: „\(Self.secretLabel(address))“. Du kannst ihn in der Schlüsselbundverwaltung selbst löschen."))
        }
        if how == .delete {
            do { try await Self.delete(root, in: folder) } catch {
                left.append(String(localized: "Die Kopie ließ sich nicht löschen: \(error.localizedDescription)"))
            }
        }
        guard left.isEmpty else { throw Problem(left.joined(separator: " ")) }
        return .done
    }

    private var notWhole: Problem { Problem(String(localized: "Behalten lässt sich die Kopie erst, wenn sie vollständig ist.")) }
}
