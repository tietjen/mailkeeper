import Foundation
import MailKeeperKit

/// One sync of a copy with its server, from what is new there to the last mail. Broken off
/// anywhere it goes on from there the next time: journal pieces and mails are kept as they arrive.
/// One at a time per copy.
public struct ArchiveSync: Sendable {
    /// In mail files. Neither number ever goes down; `total` grows when the server has more.
    public struct Progress: Sendable, Equatable {
        public var loaded: Int
        public var total: Int

        public init(loaded: Int, total: Int) {
            self.loaded = loaded
            self.total = total
        }
    }

    public struct Outcome: Sendable {
        /// The latest one: `accounts` says how fresh the server's own archive is.
        public var manifest: ArchiveManifest
        /// Mails that came from the server in this run.
        public var loaded: Int
        /// Places whose mail the server could not deliver, or only damaged. The next run asks again.
        /// 0: the copy has everything.
        public var missing: Int
        /// The same in mails.
        public var missingMails: Int
        /// The folder with this copy's old journal, if the server's was another one (a server from a
        /// backup). Also when an earlier run set it aside, but did not get through; the latest of several.
        /// Every run says so again until the caller has noted it and called `ArchiveWriter.forgetSetAside`:
        /// done here, a crash in between would lose it.
        public var setAside: String?
        /// Mails that are here, but no longer in the server's archive, and were not deleted there: all of
        /// them, from every journal ever set aside, as of now. nil: one of those could not be read.
        public var onlyHere: Int?
    }

    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// The token opens another person's archive than this copy's.
        case wrongPerson
        case serverTooOld, appTooOld
        case notEnoughSpace(needed: Int64, free: Int64)
        /// The server's journal does not fit what is here, and starting over did not help or was done
        /// not long ago. The copy shows what is here.
        case keepsDiverging

        public var description: String {
            switch self {
            case .wrongPerson: String(localized: "Diese Kopie gehört zum Archiv einer anderen Person. Es wurde nichts geladen.")
            case .serverTooOld: String(localized: "Der MailKeeper-Server ist älter als diese App. Bitte den Server aktualisieren; die Kopie bleibt lesbar.")
            case .appTooOld: String(localized: "Der MailKeeper-Server ist neuer als diese App. Bitte MailKeeper aktualisieren; die Kopie bleibt lesbar.")
            case .notEnoughSpace(let needed, let free):
                String(localized: "Für die Kopie ist zu wenig Platz: Nötig sind \(Self.size(needed)), frei sind \(Self.size(free)).")
            case .keepsDiverging: String(localized: "Das Archiv auf dem Server passt im Moment nicht zur Kopie. Sie bleibt lesbar, der nächste Abgleich versucht es wieder.")
            }
        }

        private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    }

    /// The server's journal and what is here of it.
    private enum Fit {
        case good
        /// The server does not deliver what it lists itself: no reason to doubt the journal here.
        case unclear
        /// The server's does not begin with what is here.
        case diverged
    }

    private enum Answer: Sendable {
        case mail(identity: String, loaded: Bool)
        case missing
        /// 5xx, twice.
        case refused(AdminClient.Failure)
    }

    /// What the server says about a mail cannot be right: that mail is missing, the others go on.
    private struct Undeliverable: Error {}

    private static let step = 200, atOnce = 4
    /// The archive reads no larger file.
    private static let maxMail: Int64 = 1 << 30
    /// One mail the server cannot read is that mail's trouble; with this many it is the server's.
    private static let maxRefused = 3
    /// While no run gets through, a journal is set aside no more often than this: each time costs a
    /// folder, and until all of the server's journal is here the copy shows less than it has.
    private static let startOverAgain: TimeInterval = 6 * 3600

    private let client: ArchiveClient
    private let writer: ArchiveWriter
    private let marker: CopyMarker
    private let freeSpace: @Sendable () -> Int64?
    /// A first run can take hours: this often it looks what is new on the server, newest mails first.
    var lookAgain: Duration = .seconds(600)
    /// Called before the journal here is set aside: from then until the end of the run the copy may
    /// have mails nobody can count, that are nowhere else.
    public var startsOver: @Sendable () -> Void = {}
    /// For tests.
    var now: @Sendable () -> Date = { Date() }

    /// `freeSpace`: bytes left where the copy is; nil: unknown, then nothing is checked.
    public init(client: ArchiveClient, writer: ArchiveWriter, marker: CopyMarker, freeSpace: @escaping @Sendable () -> Int64?) {
        self.client = client
        self.writer = writer
        self.marker = marker
        self.freeSpace = freeSpace
    }

    /// Throws `Problem`, `AdminClient.Failure` (a 401 means: revoked), `CancellationError` or an
    /// `ArchiveError`. What was applied until then stays.
    public func run(progress: @Sendable (Progress) -> Void) async throws -> Outcome {
        // The person before anything is written, even before a crash is put right.
        var manifest = try await look()
        try await writer.prepareCopy()
        try await checkSpace(for: manifest)
        try await writer.retryMissing()

        var pass = Pass()
        // The journal alone can take minutes over a slow line. A first guess at the numbers.
        let here = try await writer.copyFileCounts().here
        // An earlier run may have ended in the middle of it, or the person asked for it (`resetCopy`).
        pass.isIndexEmptied = try await !writer.journalsSetAside().isEmpty || (here == 0 && hasMails)
        if manifest.messages > here { pass.show(here, of: manifest.messages, progress) }
        while true {
            let lately = try await startedOverLately(), mayStartOver = !pass.startedOver && !lately
            switch try await takeJournal(manifest, mayStartOver: mayStartOver) {
            case .good: break
            case .diverged where mayStartOver:
                pass.startedOver = true
                pass.isIndexEmptied = true
                startsOver()
                try await writer.resetCopy(settingJournalAsideAs: nameForAside())
                manifest = try await look()
                continue
            case .diverged, .unclear:
                await applyWhatIsHere()
                try Task.checkCancellation()
                throw Problem.keepsDiverging
            }
            // Only now: until the journal is complete, a month could still be missing in between.
            if try await writer.journalArrivedLate() {
                try await writer.resetCopy(settingJournalAsideAs: nil)
                pass.offers = Offers()
                pass.isIndexEmptied = true
            }
            // Reading anew emptied the index. What is on this disk goes back into it before anything is
            // asked for: if the line breaks now, the copy shows as much as before.
            if pass.isIndexEmptied {
                pass.isIndexEmptied = false
                await applyWhatIsHere()
                try await writer.retryMissing()
            }
            try await writer.setMailboxRoles(manifest.roles)
            if try await loadMails(&pass, progress) { break }
            manifest = try await look()
        }

        let missing = try await writer.copyCounts().missing, missingMails = try await writer.missingMails()
        let asides = try await writer.journalsSetAside()
        // Counted anew each time: what comes back to the server no longer counts.
        let onlyHere = try? await writer.mailsOnly(in: writer.layout.keptJournals())
        return Outcome(manifest: manifest, loaded: pass.loaded, missing: missing, missingMails: missingMails, setAside: asides.last, onlyHere: onlyHere)
    }

    /// Reads the journal that is here anew. The server is not needed for it: the copy shows afterwards
    /// what it showed before, whatever happens to the next run.
    public func readAnew() async throws {
        try await writer.resetCopy(settingJournalAsideAs: nil)
        await applyWhatIsHere()
    }

    /// What one run keeps in mind.
    private struct Pass {
        var startedOver = false
        var isIndexEmptied = false
        var loaded = 0
        /// Mails the server answered with a 5xx.
        var refused = 0
        var shown = Progress(loaded: 0, total: 0)
        var offers = Offers()

        mutating func show(_ loaded: Int, of total: Int, _ progress: (Progress) -> Void) {
            let total = max(total, shown.total)
            let next = Progress(loaded: max(min(loaded, total), shown.loaded), total: total)
            guard next != shown else { return }
            shown = next
            progress(next)
        }
    }

    /// An item stays in the queue if its file turned out damaged. Then it is loaded anew, but only
    /// once: a disk that does not keep what it is given must not hold the run for ever.
    private struct Offers {
        /// How often the items of the last step were offered in a row.
        private var counts: [String: Int] = [:]

        /// The files of the items offered too often. Called once per step.
        mutating func hopeless(among items: [CopyItem]) -> Set<String> {
            counts = Dictionary(items.map { ($0.key, (counts[$0.key] ?? 0) + 1) }) { $1 }
            return Set(items.filter { counts[$0.key]! > 2 }.flatMap(\.shas))
        }
    }

    private func look() async throws -> ArchiveManifest {
        let manifest = try await client.manifest()
        guard manifest.person == marker.person else { throw Problem.wrongPerson }
        return manifest
    }

    /// Only before a first load. Later little comes at a time; and after a journal was set aside
    /// the mails are here already.
    private func checkSpace(for manifest: ArchiveManifest) async throws {
        guard try await writer.copiedFiles().isEmpty, !hasMails, let free = freeSpace() else { return }
        let bytes = manifest.files.reduce(manifest.bytes) { Self.sum($0, $1.size) }
        let needed = Self.sum(Self.sum(bytes, bytes / 4), 1 << 30)  // the index, and room to work
        guard free >= needed else { throw Problem.notEnoughSpace(needed: needed, free: free) }
    }

    private var hasMails: Bool {
        !((try? FileManager.default.contentsOfDirectory(atPath: writer.layout.blobsURL.path)) ?? []).isEmpty
    }

    /// The numbers are the server's: one too large must not end the app.
    private static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, tooLarge) = a.addingReportingOverflow(b)
        return tooLarge ? .max : sum
    }

    // MARK: Starting over

    /// In UTC, so that they sort.
    private static func aside(_ time: Date) -> String {
        "journal-" + time.formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
    }

    /// And no run got through since then. A name from the future (the clock was wrong) does not count.
    private func startedOverLately() async throws -> Bool {
        let now = now(), latest = Self.aside(now), earliest = Self.aside(now - Self.startOverAgain)
        return try await writer.journalsSetAside().map { $0.prefix(latest.count) }.contains { $0 > earliest && $0 <= latest }
    }

    /// The copy shows everything that is on this disk, whatever the server does. An error here must not
    /// hide the reason why the run ends.
    private func applyWhatIsHere() async {
        var offers = Offers()
        do {
            while !Task.isCancelled {
                let items = try await writer.nextCopyItems(limit: Self.step)
                guard !items.isEmpty else { return }
                let shas = items.flatMap(\.shas), identified = try await writer.knownFiles(among: shas).identified
                // Out of the way of the others until the next run.
                let notHere = shas.filter { !identified.contains($0) || !writer.layout.blobs.contains($0) }
                try await writer.applyCopied(items, identities: [:], missing: offers.hopeless(among: items).union(notHere))
            }
        } catch {}
    }

    /// A second one within a second gets a number.
    private func nameForAside() -> String {
        let first = Self.aside(now())
        var name = first, number = 1
        while FileManager.default.fileExists(atPath: writer.layout.root.appending(path: name).path) {
            number += 1
            name = "\(first)-\(number)"
        }
        return name
    }

    // MARK: Journal

    /// Fetches what is new. If the run may start over, it ends at the first file that has diverged;
    /// otherwise the other files are still brought up to date.
    private func takeJournal(_ manifest: ArchiveManifest, mayStartOver: Bool) async throws -> Fit {
        let known = try await writer.copiedFiles()
        let there = Dictionary(manifest.files.map { ($0.name, $0) }) { $1 }
        var fit = known.allSatisfy { there[$0.key]?.size ?? -1 >= $0.value.size } ? Fit.good : .diverged
        // Decisions first: no mail shows up that is in the trash.
        let isAboutMails = { (name: String) in !name.hasPrefix(JournalEvent.archiveAccount + "/") }
        let files = there.values.sorted { isAboutMails($0.name) == isAboutMails($1.name) ? $0.name < $1.name : isAboutMails($1.name) }
        for file in files {
            if fit == .diverged, mayStartOver { return fit }
            switch try await take(file, from: known[file.name] ?? CopiedFile(size: 0, sha256: sha256Hex(Data()))) {
            case .good: break
            case .unclear: if fit == .good { fit = .unclear }
            case .diverged: fit = .diverged
            }
        }
        return fit
    }

    private func take(_ file: ArchiveManifest.File, from start: CopiedFile) async throws -> Fit {
        var here = start
        while here.size < file.size {
            try Task.checkCancellation()
            let piece: Data
            do { piece = try await client.journal(file.name, from: here.size, sha: here.sha256) }
            catch AdminClient.Failure.refused(status: 404, _, _) { return .unclear }
            catch AdminClient.Failure.refused(status: 409, _, _) { return .diverged }
            guard !piece.isEmpty else { return .unclear }
            try await writer.appendCopied(piece, to: file.name, at: here.size)
            guard let now = try await writer.copiedFiles()[file.name], now.size > here.size else { return .unclear }
            here = now
        }
        // Also for a file with nothing new. Beyond that size the server has written meanwhile (or its
        // file is shorter than this one, which was seen before).
        return here.size > file.size || here.sha256 == file.sha256 ? .good : .diverged
    }

    // MARK: Mails

    /// Until nothing waits any more (true), or it is time to look for news.
    private func loadMails(_ pass: inout Pass, _ progress: @Sendable (Progress) -> Void) async throws -> Bool {
        let start = ContinuousClock.now
        let counts = try await writer.copyFileCounts(), total = counts.here + counts.waiting
        var done = counts.here, isFirst = true
        while true {
            let items = try await writer.nextCopyItems(limit: Self.step)
            guard isFirst || ContinuousClock.now - start < lookAgain else { return false }
            guard !items.isEmpty else { return true }
            isFirst = false
            try Task.checkCancellation()

            var missing = pass.offers.hopeless(among: items)
            let shas = Set(items.flatMap(\.shas)).subtracting(missing)
            let known = try await writer.knownFiles(among: Array(shas))
            let blobs = writer.layout.blobs
            let ready = shas.filter { known.identified.contains($0) && blobs.contains($0) }
            if !shas.isSubset(of: known.indexed) {
                done += ready.subtracting(known.indexed).count
                pass.show(done, of: total, progress)
            }

            var identities: [String: String] = [:], refused: Set<String> = []
            // In the order of the items: newest first here, too.
            var asked = ready
            let open = items.flatMap(\.shas).filter { shas.contains($0) && asked.insert($0).inserted }
            do {
                try await ask(for: open) { sha, answer in
                    switch answer {
                    case .missing: missing.insert(sha)
                    case .refused(let refusal):
                        refused.insert(sha)
                        pass.refused += 1
                        guard pass.refused < Self.maxRefused else { throw refusal }
                        missing.insert(sha)
                    case .mail(let identity, let loaded):
                        identities[sha] = identity
                        if loaded { pass.loaded += 1 }
                        guard !known.indexed.contains(sha) else { return }
                        done += 1
                        pass.show(done, of: total, progress)
                    }
                }
            } catch {
                // What arrived shows up all the same: the next runs may end in this step again. The
                // reason why this one ends counts, not what goes wrong here.
                if !(error is CancellationError), !Task.isCancelled {
                    let complete = items.filter { $0.shas.allSatisfy { ready.contains($0) || identities[$0] != nil } }
                    try? await writer.applyCopied(complete, identities: identities, missing: [])
                    try? await postpone(items, with: refused)
                }
                throw error
            }
            try await writer.applyCopied(items, identities: identities, missing: missing)
            try await postpone(items, with: refused)
        }
    }

    private func postpone(_ items: [CopyItem], with refused: Set<String>) async throws {
        guard !refused.isEmpty else { return }
        try await writer.postpone(items.filter { !refused.isDisjoint(with: $0.shas) })
    }

    /// A few at a time. After an error nothing new is asked for, but what is under way may arrive:
    /// it would have to be loaded again otherwise.
    private func ask(for shas: [String], _ take: (String, Answer) throws -> Void) async throws {
        try await withThrowingTaskGroup(of: (String, Answer).self) { group in
            var waiting = shas.makeIterator(), failure: (any Error)?
            for sha in (0..<Self.atOnce).compactMap({ _ in waiting.next() }) { group.addTask { (sha, try await ask(for: sha)) } }
            while let result = await group.nextResult() {
                switch result {
                case .failure(let error): failure = failure ?? error
                case .success(let (sha, answer)):
                    do { try take(sha, answer) } catch { failure = failure ?? error }
                    if failure == nil, let next = waiting.next() { group.addTask { (next, try await ask(for: next)) } }
                }
            }
            if let failure { throw failure }
        }
    }

    /// Twice, if need be: a mail may be damaged on the way, or the server in trouble for a moment.
    private func ask(for sha: String) async throws -> Answer {
        var refusal: AdminClient.Failure?
        for _ in 0..<2 {
            refusal = nil
            do {
                if let identity = try await identityOfFileHere(sha) { return .mail(identity: identity, loaded: false) }
                if let identity = try await load(sha) { return .mail(identity: identity, loaded: true) }
            } catch is Undeliverable { return .missing }
            catch AdminClient.Failure.refused(status: 404, _, _) { return .missing }
            catch let error as AdminClient.Failure {
                guard case .refused(let status, _, _) = error, status >= 500 else { throw error }
                refusal = error
            }
        }
        return refusal.map(Answer.refused) ?? .missing
    }

    /// The mail is here, but which message it is got lost with the index. nil: to be loaded.
    private func identityOfFileHere(_ sha: String) async throws -> String? {
        let blobs = writer.layout.blobs
        let attributes = try? FileManager.default.attributesOfItem(atPath: blobs.url(for: sha).path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value, size > 0 else { return nil }
        var answer: (data: Data, size: Int64, identity: String)?
        do { answer = try await client.blob(sha, from: size) } catch AdminClient.Failure.refused(status: 400, _, _) {}  // smaller there
        if answer?.size != size {
            // One of the two is damaged. If it is the server's, only the identity is wanted.
            guard (try? blobs.verify(sha)) == true else { return nil }
            if answer == nil { answer = try await client.blob(sha, from: 0) }
        }
        guard let identity = answer?.identity, !identity.isEmpty else { throw Undeliverable() }
        return identity
    }

    /// nil: what came is not this mail.
    private func load(_ sha: String) async throws -> String? {
        var mail = Data(), size: Int64?
        while true {
            try Task.checkCancellation()
            let piece: (data: Data, size: Int64, identity: String)
            do { piece = try await client.blob(sha, from: Int64(mail.count)) }
            catch AdminClient.Failure.refused(status: 400, _, _) { return nil }  // became shorter
            guard piece.size <= Self.maxMail, size == nil || size == piece.size, !piece.identity.isEmpty else { throw Undeliverable() }
            size = piece.size
            mail.append(piece.data)
            if mail.count >= piece.size || piece.data.isEmpty { return try writer.storeCopied(mail, as: sha) ? piece.identity : nil }
        }
    }
}
