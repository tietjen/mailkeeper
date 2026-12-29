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
        /// Mails the server could not deliver, or only damaged. The next run asks again.
        public var missing: Int
        /// The folder with this copy's old journal, if the server's was another one (a server from a
        /// backup). Also when an earlier run set it aside, but did not get through; the latest of several.
        public var setAside: String?
        /// Mails that are here, but no longer in the server's archive, and were not deleted there.
        public var onlyHere: Int
    }

    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// The token opens another person's archive than this copy's.
        case wrongPerson
        case serverTooOld, appTooOld
        case notEnoughSpace(needed: Int64, free: Int64)
        /// The server's journal was another one again after starting over.
        case keepsDiverging

        public var description: String {
            switch self {
            case .wrongPerson: String(localized: "Diese Kopie gehört zum Archiv einer anderen Person. Es wurde nichts geladen.")
            case .serverTooOld: String(localized: "Der MailKeeper-Server ist älter als diese App. Bitte den Server aktualisieren; die Kopie bleibt lesbar.")
            case .appTooOld: String(localized: "Der MailKeeper-Server ist neuer als diese App. Bitte MailKeeper aktualisieren; die Kopie bleibt lesbar.")
            case .notEnoughSpace(let needed, let free):
                String(localized: "Für die Kopie ist zu wenig Platz: Nötig sind \(Self.size(needed)), frei sind \(Self.size(free)).")
            case .keepsDiverging: String(localized: "Das Archiv auf dem Server passt auch nach einem neuen Anfang nicht zur Kopie. Der nächste Abgleich versucht es wieder.")
            }
        }

        private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    }

    /// The server's journal does not begin with what is here.
    private struct Diverged: Error {}

    private enum Answer: Sendable {
        case mail(identity: String, loaded: Bool)
        case missing
    }

    private static let step = 200, atOnce = 4

    private let client: ArchiveClient
    private let writer: ArchiveWriter
    private let marker: CopyMarker
    private let freeSpace: @Sendable () -> Int64?
    /// A first run can take hours: this often it looks what is new on the server, newest mails first.
    var lookAgain: Duration = .seconds(600)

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
        if manifest.messages > here { pass.show(here, of: manifest.messages, progress) }
        while true {
            do { try await takeJournal(manifest) } catch is Diverged {
                guard !pass.startedOver else { throw Problem.keepsDiverging }
                pass.startedOver = true
                try await writer.resetCopy(settingJournalAsideAs: nameForAside())
                manifest = try await look()
                continue
            }
            try await writer.setMailboxRoles(manifest.roles)
            if try await loadMails(&pass, progress) { break }
            manifest = try await look()
        }

        let missing = try await writer.copyFileCounts().missing
        let aside = try await writer.setAside()
        if !aside.names.isEmpty { try await writer.forgetSetAside() }
        return Outcome(manifest: manifest, loaded: pass.loaded, missing: missing, setAside: aside.names.last, onlyHere: aside.onlyHere)
    }

    /// What one run keeps in mind.
    private struct Pass {
        var startedOver = false
        var loaded = 0
        var shown = Progress(loaded: 0, total: 0)
        /// How often the items of the last step were offered in a row.
        var offered: [String: Int] = [:]

        mutating func show(_ loaded: Int, of total: Int, _ progress: (Progress) -> Void) {
            let total = max(total, shown.total)
            let next = Progress(loaded: max(min(loaded, total), shown.loaded), total: total)
            guard next != shown else { return }
            shown = next
            progress(next)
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
        let hasMails = !((try? FileManager.default.contentsOfDirectory(atPath: writer.layout.blobsURL.path)) ?? []).isEmpty
        guard try await writer.copiedFiles().isEmpty, !hasMails, let free = freeSpace() else { return }
        let bytes = min(max(manifest.bytes, 0), .max / 4)
        let needed = bytes + bytes / 4 + (1 << 30)  // the index, and room to work
        guard free >= needed else { throw Problem.notEnoughSpace(needed: needed, free: free) }
    }

    /// In UTC, so that they sort; a second one within a second gets a number.
    private func nameForAside() -> String {
        let first = "journal-" + Date().formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
        var name = first, number = 1
        while FileManager.default.fileExists(atPath: writer.layout.root.appending(path: name).path) {
            number += 1
            name = "\(first)-\(number)"
        }
        return name
    }

    // MARK: Journal

    private func takeJournal(_ manifest: ArchiveManifest) async throws {
        let known = try await writer.copiedFiles()
        let there = Dictionary(manifest.files.map { ($0.name, $0) }) { $1 }
        for (name, here) in known {
            guard let file = there[name], file.size >= here.size else { throw Diverged() }
        }
        // Decisions first: no mail shows up that is in the trash.
        let isAboutMails = { (name: String) in !name.hasPrefix(JournalEvent.archiveAccount + "/") }
        let files = there.values.sorted { isAboutMails($0.name) == isAboutMails($1.name) ? $0.name < $1.name : isAboutMails($1.name) }
        for file in files {
            var here = known[file.name] ?? CopiedFile(size: 0, sha256: sha256Hex(Data()))
            while here.size < file.size {
                try Task.checkCancellation()
                let piece: Data
                do { piece = try await client.journal(file.name, from: here.size, sha: here.sha256) }
                catch AdminClient.Failure.refused(status: 404, _, _) { throw Diverged() }
                catch AdminClient.Failure.refused(status: 409, _, _) { throw Diverged() }
                guard !piece.isEmpty else { throw Diverged() }  // it became shorter since the manifest
                try await writer.appendCopied(piece, to: file.name, at: here.size)
                guard let now = try await writer.copiedFiles()[file.name] else { throw Diverged() }
                here = now
            }
            // Also for a file with nothing new. Beyond that size the server has written meanwhile; then
            // the next piece proves the beginning.
            guard here.size > file.size || here.sha256 == file.sha256 else { throw Diverged() }
        }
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

            // An item stays if its file turned out damaged. Then it is loaded anew, but only once:
            // a disk that does not keep what it is given must not hold the run for ever.
            pass.offered = Dictionary(items.map { ($0.key, (pass.offered[$0.key] ?? 0) + 1) }) { $1 }
            var missing = Set(items.filter { pass.offered[$0.key]! > 2 }.flatMap(\.shas))
            let shas = Set(items.flatMap(\.shas)).subtracting(missing)
            let known = try await writer.knownFiles(among: Array(shas))
            let blobs = writer.layout.blobs
            let ready = shas.filter { known.identified.contains($0) && blobs.contains($0) }
            if !shas.isSubset(of: known.indexed) {
                done += ready.subtracting(known.indexed).count
                pass.show(done, of: total, progress)
            }

            var identities: [String: String] = [:]
            // In the order of the items: newest first here, too.
            var asked = ready
            let open = items.flatMap(\.shas).filter { shas.contains($0) && asked.insert($0).inserted }
            try await ask(for: open) { sha, answer in
                switch answer {
                case .missing: missing.insert(sha)
                case .mail(let identity, let loaded):
                    identities[sha] = identity
                    if loaded { pass.loaded += 1 }
                    guard !known.indexed.contains(sha) else { return }
                    done += 1
                    pass.show(done, of: total, progress)
                }
            }
            try await writer.applyCopied(items, identities: identities, missing: missing)
        }
    }

    /// A few at a time. After an error nothing new is asked for, but what is under way may arrive:
    /// it would have to be loaded again otherwise.
    private func ask(for shas: [String], _ take: (String, Answer) -> Void) async throws {
        try await withThrowingTaskGroup(of: (String, Answer).self) { group in
            var waiting = shas.makeIterator(), failure: (any Error)?
            for sha in (0..<Self.atOnce).compactMap({ _ in waiting.next() }) { group.addTask { (sha, try await ask(for: sha)) } }
            while let result = await group.nextResult() {
                switch result {
                case .failure(let error): failure = failure ?? error
                case .success(let (sha, answer)):
                    take(sha, answer)
                    if failure == nil, let next = waiting.next() { group.addTask { (next, try await ask(for: next)) } }
                }
            }
            if let failure { throw failure }
        }
    }

    private func ask(for sha: String) async throws -> Answer {
        do {
            if let identity = try await identityOfFileHere(sha) { return .mail(identity: identity, loaded: false) }
            for _ in 0..<2 {  // damaged on the way, perhaps; twice, and it is damaged on the server
                if let identity = try await load(sha) { return .mail(identity: identity, loaded: true) }
            }
            return .missing
        } catch AdminClient.Failure.refused(status: 404, _, _) { return .missing }
    }

    /// The mail is here, but which message it is got lost with the index. nil: to be loaded.
    private func identityOfFileHere(_ sha: String) async throws -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: writer.layout.blobs.url(for: sha).path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value, size > 0 else { return nil }
        do {
            let answer = try await client.blob(sha, from: size)
            return answer.size == size ? answer.identity : nil
        } catch AdminClient.Failure.refused(status: 400, _, _) { return nil }  // smaller there
    }

    /// nil: what came is not this mail.
    private func load(_ sha: String) async throws -> String? {
        var mail = Data()
        while true {
            try Task.checkCancellation()
            let piece: (data: Data, size: Int64, identity: String)
            do { piece = try await client.blob(sha, from: Int64(mail.count)) }
            catch AdminClient.Failure.refused(status: 400, _, _) { return nil }  // became shorter
            mail.append(piece.data)
            if mail.count >= piece.size || piece.data.isEmpty { return try writer.storeCopied(mail, as: sha) ? piece.identity : nil }
        }
    }
}
