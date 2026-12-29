import Foundation

/// How far a journal file of the server is here: its first `size` bytes, with this hash.
public struct CopiedFile: Codable, Sendable, Equatable {
    public var size: Int64
    public var sha256: String

    public init(size: Int64, sha256: String) {
        self.size = size
        self.sha256 = sha256
    }
}

/// One place of a mail (or a damaged file) that waits for its mail files.
public struct CopyItem: Sendable, Equatable {
    public var key: String
    /// The files to load first; empty if the news need none (the mail is gone from there).
    public var shas: [String]

    public init(key: String, shas: [String]) {
        self.key = key
        self.shas = shas
    }
}

// MARK: - The copy of a server's archive (copy.json): the only way anything gets in

/// The journal arrives byte by byte as the server has it, the mails later, newest first. Until
/// its mails are here, a place waits in a queue in the index; a decision takes effect at once
/// and again when the mail it is about comes in. Without guessing and without a second writer
/// this gives the index that a rebuild on the server would give.
extension ArchiveWriter {
    /// Not part of the schema: an ordinary archive has none of these.
    private static let copyTables = """
        CREATE TABLE IF NOT EXISTS copy_files(name TEXT PRIMARY KEY, size INTEGER NOT NULL, sha256 TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS copy_queue(
            id INTEGER PRIMARY KEY,
            key TEXT NOT NULL,
            file TEXT NOT NULL,
            pos INTEGER NOT NULL,
            sha256 TEXT,
            date REAL,               -- of the whole item, on each of its rows: its latest internalDate
            missing INTEGER NOT NULL DEFAULT 0,  -- likewise: the server could not deliver a file
            event TEXT               -- NULL: only the file is wanted, the index is right already
        );
        CREATE INDEX IF NOT EXISTS copy_queue_key ON copy_queue(key, file, pos);
        CREATE INDEX IF NOT EXISTS copy_queue_sha ON copy_queue(sha256) WHERE sha256 IS NOT NULL;
        CREATE INDEX IF NOT EXISTS copy_queue_next ON copy_queue(missing, date DESC, key);
        CREATE TABLE IF NOT EXISTS copy_decisions(
            file TEXT NOT NULL, pos INTEGER NOT NULL, identity TEXT NOT NULL, time REAL NOT NULL, event TEXT NOT NULL,
            replayed INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(file, pos)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS copy_decisions_identity ON copy_decisions(identity, time);
        CREATE TABLE IF NOT EXISTS copy_identities(sha256 TEXT PRIMARY KEY, identity TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS copy_aside(name TEXT PRIMARY KEY) WITHOUT ROWID;  -- journals set aside, until the person was told
        CREATE TABLE IF NOT EXISTS copy_late(file TEXT PRIMARY KEY) WITHOUT ROWID;  -- came after a later month
        """

    private func requireCopy() throws {
        guard isCopy else { throw ArchiveError.invalid(String(localized: "Dieses Archiv ist keine Kopie eines Server-Archivs.")) }
        try db.execute(Self.copyTables)
    }

    /// `what`: for the log and the developer, not translated.
    private static func mismatch(_ what: String) -> ArchiveError {
        .invalid(String(localized: "Die Daten vom Server passen nicht zur Kopie (\(what))."))
    }

    // MARK: Journal

    /// Before each sync: puts right what a crash left behind.
    public func prepareCopy() throws {
        try requireCopy()
        if try cutToKnown() { try requeueJournal() }
        // Deleted for good, but the crash came before the file went.
        let purged = try db.query("SELECT substr(key, 5) FROM tombstones WHERE key LIKE 'sha:%'") { $0.text(0) ?? "" }
        try removeUnreferencedBlobs(Set(purged.filter { BlobStore.isValidSHA($0) && blobs.hasAnything(of: $0) }))
    }

    /// By `<account>/<yyyy-mm>.jsonl`.
    public func copiedFiles() throws -> [String: CopiedFile] {
        try requireCopy()
        let rows = try db.query("SELECT name, size, sha256 FROM copy_files") { ($0.text(0) ?? "", CopiedFile(size: $0.int(1), sha256: $0.text(2) ?? "")) }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    /// The next piece of a journal file, whole lines only. The file first (durable), then the
    /// index in one transaction: a crash in between leaves a longer file, which `prepareCopy` cuts.
    public func appendCopied(_ data: Data, to file: String, at offset: Int64) throws {
        try requireCopy()
        guard Self.isJournalFile(file) else { throw Self.mismatch("journal file name") }
        let url = layout.journalURL.appending(path: file)
        let known = try db.queryOne("SELECT size FROM copy_files WHERE name = ?", [.text(file)]) { $0.int(0) } ?? 0
        guard offset == known, Self.fileSize(url) ?? 0 == known else { throw Self.mismatch("journal offset") }
        guard let last = data.last else { return }
        guard last == 0x0A else { throw Self.mismatch("incomplete journal line") }

        if known == 0 { try makePrivateDirectory(url.deletingLastPathComponent()) }
        do {
            try Self.append(data, to: url)
            if known == 0 {
                fsyncDirectory(url.deletingLastPathComponent())
                fsyncDirectory(layout.journalURL)
            }
            let sha = try sha256OfFile(url.path)
            let purged = try db.transaction {
                let purged = try enqueue(data, of: file, at: offset)
                try markIfLate(file)
                try setCopied(file, CopiedFile(size: offset + Int64(data.count), sha256: sha))
                return purged
            }
            try removeUnreferencedBlobs(purged)
        } catch {
            // Nothing but the known size counts; without this only the next `prepareCopy` could go on.
            if let now = try? db.queryOne("SELECT size FROM copy_files WHERE name = ?", [.text(file)], { $0.int(0) }) ?? 0 {
                try? Self.cut(url, to: now)
            }
            throw error
        }
    }

    /// A later month of the same account is here already: its events, which take back older ones, went
    /// in first. Only the journal read anew in its order puts that right. Never set by that itself.
    private func markIfLate(_ file: String) throws {
        let folder = file.prefix { $0 != "/" }
        // Not LIKE: "_" stands for any character there. "0" comes right after "/".
        guard try db.queryOne("SELECT 1 FROM copy_files WHERE name > ? AND name < ? LIMIT 1", [.text(file), .text(folder + "0")], { _ in true }) != nil else { return }
        try db.run("INSERT OR IGNORE INTO copy_late(file) VALUES (?)", [.text(file)])
    }

    /// Something of the journal came after a later month. Once the journal is complete,
    /// `resetCopy(settingJournalAsideAs: nil)` is due, which also forgets this.
    public func journalArrivedLate() throws -> Bool {
        try requireCopy()
        return try db.queryOne("SELECT 1 FROM copy_late LIMIT 1", []) { _ in true } != nil
    }

    private func setCopied(_ file: String, _ state: CopiedFile) throws {
        try db.run("INSERT OR REPLACE INTO copy_files(name, size, sha256) VALUES (?, ?, ?)", [.text(file), .int(state.size), .text(state.sha256)])
    }

    /// Journal lines into queue and index. Returns the files deleted for good: they go after the commit.
    private func enqueue(_ data: Data, of file: String, at offset: Int64) throws -> Set<String> {
        let decoder = JSONDecoder()
        var purged: Set<String> = []
        for line in data.split(separator: 0x0A) {
            // Skipped like in a rebuild; the bytes stay, for a version that knows the event.
            guard let event = try? decoder.decode(JournalEvent.self, from: Data(line)) else { continue }
            let pos = offset + Int64(line.startIndex - data.startIndex)
            switch event.kind {
            case .account:
                try upsertAccount(AccountInfo(id: event.account, kind: event.accountKind ?? "unknown", name: event.accountName ?? event.account),
                                  time: event.time)
            case .seen:
                guard let sha = event.sha256, BlobStore.isValidSHA(sha), event.mailbox != nil, try !isTombstoned("sha:" + sha) else { continue }
                try queue(event, line: line, file: file, pos: pos)
            case .gone:
                try queue(event, line: line, file: file, pos: pos)
            case .purged:
                guard let identity = event.identity, try applyDecision(event) else { continue }
                // Its example, too: a rebuild has none (the mail is not there any more), and a copy
                // must not depend on whether the mail had been loaded.
                try db.run("DELETE FROM memory_items WHERE id = ?", [.text("ex:" + identity)])
                for sha in event.shas ?? [] {
                    // What is left of an item (another file at the same place, "gone") no longer waits for this one.
                    try db.run("UPDATE copy_queue SET missing = 0 WHERE key IN (SELECT key FROM copy_queue WHERE sha256 = ?)", [.text(sha)])
                    try db.run("DELETE FROM copy_queue WHERE sha256 = ?", [.text(sha)])
                    purged.insert(sha)
                }
            case .trashed, .untrashed, .classified, .placed, .memory:
                // Kept, too: the mail may come later. "Forget this example" is about a mail as well.
                let about = event.identity ?? event.memory.map { $0.id.hasPrefix("ex:") ? String($0.id.dropFirst(3)) : $0.id }
                guard let about, try applyDecision(event) else { continue }
                try db.run("INSERT INTO copy_decisions(file, pos, identity, time, event) VALUES (?, ?, ?, ?, ?)",
                           [.text(file), .int(pos), .text(about), .double(event.time), .text(String(decoding: line, as: UTF8.self))])
            }
        }
        return purged
    }

    private func queue(_ event: JournalEvent, line: Data, file: String, pos: Int64) throws {
        // What `existingLocation` finds a place by. Without a UID or provider id each event is its own.
        let place = if let uid = event.uid { "u\(event.uidValidity.map(String.init) ?? "")/\(uid)" }
            else if let pid = event.providerID { "p" + pid } else { "#\(file)/\(pos)" }
        let key = [event.account, event.mailbox ?? "", place].joined(separator: "\u{1F}")
        let (date, missing) = try db.queryOne("SELECT max(date), max(missing) FROM copy_queue WHERE key = ?", [.text(key)]) {
            ($0.optionalDouble(0), $0.bool(1))
        } ?? (nil, false)
        let latest = [date, event.internalDate].compactMap { $0 }.max()
        if latest != date { try db.run("UPDATE copy_queue SET date = ? WHERE key = ?", [.optional(latest), .text(key)]) }
        try db.run("INSERT INTO copy_queue(key, file, pos, sha256, date, missing, event) VALUES (?, ?, ?, ?, ?, ?, ?)",
                   [.text(key), .text(file), .int(pos), .optional(event.kind == .seen ? event.sha256 : nil), .optional(latest), .bool(missing),
                    .text(String(decoding: line, as: UTF8.self))])
    }

    // MARK: Mails

    /// The next places to load mails for, newest mail first.
    public func nextCopyItems(limit: Int) throws -> [CopyItem] {
        try requireCopy()
        return try db.query("SELECT DISTINCT date, key FROM copy_queue WHERE missing = 0 ORDER BY date DESC, key LIMIT ?", [.int(Int64(limit))]) {
            $0.text(1) ?? ""
        }.map { CopyItem(key: $0, shas: try queuedFiles($0)) }
    }

    /// The files an item waits for, in the order of the journal.
    private func queuedFiles(_ key: String) throws -> [String] {
        var seen: Set<String> = []
        return try db.query("SELECT sha256 FROM copy_queue WHERE key = ? AND sha256 IS NOT NULL ORDER BY file, pos", [.text(key)]) { $0.text(0) ?? "" }
            .filter { seen.insert($0).inserted }
    }

    /// What needs no question to the server: files whose message is known, and files in the index.
    public func knownFiles(among shas: [String]) throws -> (identified: Set<String>, indexed: Set<String>) {
        try requireCopy()
        let among = { [db] (table: String) in
            Set(try shas.filter { try db.queryOne("SELECT 1 FROM \(table) WHERE sha256 = ? LIMIT 1", [.text($0)]) { _ in true } != nil })
        }
        return (try among("copy_identities"), try among("message_blobs"))
    }

    /// Stores a mail as the server sent it. False: these are not the bytes its name stands for.
    /// Outside the actor, several at a time: most of it is waiting for the disk.
    public nonisolated func storeCopied(_ data: Data, as sha: String) throws -> Bool {
        guard isCopy else { throw ArchiveError.invalid(String(localized: "Dieses Archiv ist keine Kopie eines Server-Archivs.")) }
        guard sha256Hex(data) == sha else { return false }
        // `put` keeps what is there, and that may be the damaged file this one is to replace.
        if blobs.contains(sha), blobs.condition(of: sha) != .whole { blobs.setDamagedAside(sha) }
        try blobs.put(data)
        unlink(blobs.damagedURL(for: sha).path)
        return true
    }

    /// Takes in items whose files are in the blob store. `identities`: which message a file is, as
    /// the server says. A file the server said nothing about, now or before, stops the whole
    /// batch: guessed, two different mails could become one. `missing`: files the server could not
    /// deliver; their items wait for `retryMissing`.
    public func applyCopied(_ items: [CopyItem], identities: [String: String], missing: Set<String>) throws {
        try requireCopy()
        let decoder = JSONDecoder()
        try db.transaction {
            for item in items {
                let shas = try queuedFiles(item.key)
                // The journal went on since `nextCopyItems`: asked for again, with the new file.
                guard Set(shas).isSubset(of: item.shas) else { continue }
                guard missing.isDisjoint(with: shas) else {
                    try db.run("UPDATE copy_queue SET missing = 1 WHERE key = ?", [.text(item.key)])
                    continue
                }
                guard let mails = try copiedMails(shas, identities: identities) else { continue }
                let events = try db.query("SELECT sha256, event FROM copy_queue WHERE key = ? ORDER BY file, pos", [.text(item.key)]) {
                    ($0.text(0), $0.text(1))
                }
                for (sha, line) in events {
                    guard let line else {  // `reloadCopied`
                        try db.run("UPDATE blobs SET verified = ? WHERE sha256 = ?", [.double(Date().timeIntervalSince1970), .optional(sha)])
                        continue
                    }
                    let event = try decoder.decode(JournalEvent.self, from: Data(line.utf8))
                    guard let sha, let mail = mails[sha], let place = event.location else {
                        try markGoneRow(event)
                        continue
                    }
                    let result = try ingestOne(mail.data, at: place, mode: .copied(sha256: sha, identity: mail.identity), time: event.time)
                    if case .newMessage = result { try applyDecisions(about: mail.identity) }
                }
                try db.run("DELETE FROM copy_queue WHERE key = ?", [.text(item.key)])
            }
            try replayDecisionsOnce()
        }
    }

    /// nil: a file is damaged. It is set aside, to be loaded again.
    private func copiedMails(_ shas: [String], identities: [String: String]) throws -> [String: (data: Data, identity: String)]? {
        var mails: [String: (data: Data, identity: String)] = [:]
        for sha in shas {
            let stored = try db.queryOne("SELECT identity FROM copy_identities WHERE sha256 = ?", [.text(sha)]) { $0.text(0) } ?? nil
            guard let identity = identities[sha] ?? stored, !identity.isEmpty else { throw Self.mismatch("unknown identity") }
            let data = try blobs.read(sha)
            guard sha256Hex(data) == sha else {
                blobs.setDamagedAside(sha)
                return nil
            }
            if identity != stored { try db.run("INSERT OR REPLACE INTO copy_identities(sha256, identity) VALUES (?, ?)", [.text(sha), .text(identity)]) }
            mails[sha] = (data, identity)
        }
        return mails
    }

    /// The decisions that came before their mail.
    private func applyDecisions(about identity: String) throws {
        try applyDecisions(db.query("SELECT event FROM copy_decisions WHERE identity = ? ORDER BY time, file, pos", [.text(identity)]) { $0.text(0) ?? "" })
    }

    private func applyDecisions(_ lines: [String]) throws {
        let decoder = JSONDecoder()
        for line in lines { _ = try applyDecision(decoder.decode(JournalEvent.self, from: Data(line.utf8))) }
    }

    /// Everything loaded for the first time: all decisions once more by time, as in `rebuildIndex`,
    /// whatever the order in which the journal files arrived.
    private func replayDecisionsOnce() throws {
        guard try db.queryOne("SELECT 1 FROM copy_queue WHERE missing = 0 LIMIT 1", [], { _ in true }) == nil,
              try db.queryOne("SELECT 1 FROM copy_decisions WHERE replayed = 1 LIMIT 1", [], { _ in true }) == nil else { return }
        try applyDecisions(db.query("SELECT event FROM copy_decisions ORDER BY time, file, pos") { $0.text(0) ?? "" })
        try db.run("UPDATE copy_decisions SET replayed = 1")
    }

    /// Items to load, and items the server could not deliver a file for.
    public func copyCounts() throws -> (waiting: Int, missing: Int) {
        try requireCopy()
        let count = { [db] (missing: Bool) in
            Int(try db.queryOne("SELECT count(DISTINCT key) FROM copy_queue WHERE missing = ?", [.bool(missing)]) { $0.int(0) } ?? 0)
        }
        return (try count(false), try count(true))
    }

    /// Mails the server could not deliver: each once, however many places wait for it, and without those
    /// that are here and only share an item with one.
    public func missingMails() throws -> Int {
        try requireCopy()
        return try db.query("""
            SELECT DISTINCT q.sha256, EXISTS (SELECT 1 FROM message_blobs b WHERE b.sha256 = q.sha256) FROM copy_queue q
            WHERE q.missing = 1 AND q.sha256 IS NOT NULL
            """) { (sha: $0.text(0) ?? "", isIndexed: $0.bool(1)) }.filter { !$0.isIndexed || !blobs.contains($0.sha) }.count
    }

    /// Mail files in the index, and those that wait to get there: one mail can wait at several places,
    /// and news about a mail that is here (a flag) wait for none.
    public func copyFileCounts() throws -> (here: Int, waiting: Int) {
        try requireCopy()
        let here = try db.queryOne("SELECT count(DISTINCT sha256) FROM message_blobs") { $0.int(0) } ?? 0
        let waiting = try db.queryOne("""
            SELECT count(DISTINCT sha256) FROM copy_queue
            WHERE sha256 IS NOT NULL AND missing = 0 AND sha256 NOT IN (SELECT sha256 FROM message_blobs)
            """) { $0.int(0) } ?? 0
        return (Int(here), Int(waiting))
    }

    /// Behind all others: with mails the server cannot read always in front, a run would end at them
    /// before it gets to the rest. Until there is news about their place or the journal is read anew.
    public func postpone(_ items: [CopyItem]) throws {
        try requireCopy()
        try db.transaction {
            for item in items { try db.run("UPDATE copy_queue SET date = NULL WHERE key = ?", [.text(item.key)]) }
        }
    }

    public func retryMissing() throws {
        try requireCopy()
        try db.run("UPDATE copy_queue SET missing = 0 WHERE missing = 1")
    }

    /// The server's list of mailbox roles: account → mailbox → roles. Not in the journal.
    public func setMailboxRoles(_ roles: [String: [String: [String]]]) throws {
        try requireCopy()
        try db.transaction {
            try db.run("DELETE FROM mailbox_roles")
            for (account, boxes) in roles {
                for (mailbox, names) in boxes where !names.isEmpty { try insertRoles(names, account: account, mailbox: mailbox) }
            }
        }
    }

    // MARK: Starting over

    static let asidePrefix = "journal-"

    /// Empties the index; mails and their identities stay. With a name the journal is kept in that
    /// folder and the server's is loaded from its beginning (it is not the one this copy knew).
    /// Without, the journal here is read anew.
    public func resetCopy(settingJournalAsideAs name: String?) throws {
        try requireCopy()
        guard let name else {
            _ = try cutToKnown()
            return try requeueJournal()
        }
        let aside = layout.root.appending(path: name)
        guard name.hasPrefix(Self.asidePrefix), Journal.safeComponent(name) == name, !FileManager.default.fileExists(atPath: aside.path) else {
            throw ArchiveError.io("journal folder name", path: aside.path)
        }
        try db.run("INSERT OR IGNORE INTO copy_aside(name) VALUES (?)", [.text(name)])  // before: a crash must not hide it
        // The folder first: after a crash in between, `prepareCopy` finds files that are too short
        // and starts over. The other way round it would cut the journal that is to be kept.
        guard rename(layout.journalURL.path, aside.path) == 0 else {
            throw ArchiveError.io("rename: \(String(cString: strerror(errno)))", path: layout.journalURL.path)
        }
        try makePrivateDirectory(layout.journalURL)
        fsyncDirectory(layout.root)
        try db.transaction { try emptyIndex() }
    }

    /// The folders of the journals set aside since `forgetSetAside`, the oldest first.
    public func journalsSetAside() throws -> [String] {
        try requireCopy()
        return try Self.journalsSetAside(db, layout)
    }

    fileprivate static func journalsSetAside(_ db: Database, _ layout: ArchiveLayout) throws -> [String] {
        try db.query("SELECT name FROM copy_aside ORDER BY name") { $0.text(0) ?? "" }
            .filter { FileManager.default.fileExists(atPath: layout.root.appending(path: $0).path) }
    }

    /// How many mails are here only because of these journals: the server's, once it is here
    /// completely, neither has them nor says they were deleted. Asked for all that lie here
    /// (`ArchiveLayout.keptJournals`), it is the total, whoever was told what before.
    public func mailsOnly(in asides: [String]) throws -> Int {
        try requireCopy()
        let decoder = JSONDecoder()
        var old: Set<String> = []
        for folder in asides.map({ layout.root.appending(path: $0) }) {
            // Throws for a folder that cannot be read: that is not one without mails.
            for file in try FileManager.default.subpathsOfDirectory(atPath: folder.path) where Self.isJournalFile(file) {
                for line in try readFile(folder.appending(path: file).path).split(separator: 0x0A) {
                    guard let event = try? decoder.decode(JournalEvent.self, from: Data(line)), event.kind == .seen, let sha = event.sha256,
                          BlobStore.isValidSHA(sha) else { continue }
                    old.insert(sha)
                }
            }
        }
        return try old.filter { sha in
            // Never loaded, or deleted for good back then: not here either.
            guard blobs.hasAnything(of: sha), try !isTombstoned("sha:" + sha) else { return false }
            return try db.queryOne("SELECT 1 FROM copy_queue WHERE sha256 = ?1 UNION ALL SELECT 1 FROM message_blobs WHERE sha256 = ?1 LIMIT 1",
                                   [.text(sha)]) { _ in true } == nil
        }.count
    }

    /// The number of mails that are only here is noted. The folders stay.
    public func forgetSetAside() throws {
        try requireCopy()
        try db.run("DELETE FROM copy_aside")
    }

    /// Mails whose files are damaged or gone (`checkBlobs`): sets the files aside and queues them to be
    /// loaded again. One that is in order or cannot be read is left alone. The index stays as it is, it
    /// was made from the undamaged mail.
    public func reloadCopied(_ shas: [String]) throws {
        try requireCopy()
        let damaged = Set(shas).filter { BlobStore.isValidSHA($0) && [.damaged, .gone].contains(blobs.condition(of: $0)) }
        try db.transaction {
            for sha in damaged where try db.queryOne("SELECT 1 FROM blobs WHERE sha256 = ?", [.text(sha)], { _ in true }) != nil {
                let key = "file\u{1F}" + sha
                try db.run("DELETE FROM copy_queue WHERE key = ?", [.text(key)])
                try db.run("""
                    INSERT INTO copy_queue(key, file, pos, sha256, date)
                    SELECT ?, '', 0, ?, max(l.internal_date) FROM message_blobs b JOIN locations l ON l.message_id = b.message_id WHERE b.sha256 = ?
                    """, [.text(key), .text(sha), .text(sha)])
            }
        }
        for sha in damaged { blobs.setDamagedAside(sha) }
    }

    /// The index anew from the journal files that are here, as far as their lines are whole.
    private func requeueJournal() throws {
        let purged = try db.transaction {
            try emptyIndex()
            var purged: Set<String> = []
            for file in journalFiles() {
                let url = layout.journalURL.appending(path: file)
                let data = try readFile(url.path)
                let whole = data.lastIndex(of: 0x0A).map { data.prefix(through: $0) } ?? Data()
                if whole.count < data.count { try Self.cut(url, to: Int64(whole.count)) }
                guard !whole.isEmpty else { continue }
                purged.formUnion(try enqueue(whole, of: file, at: 0))
                try setCopied(file, CopiedFile(size: Int64(whole.count), sha256: sha256Hex(whole)))
            }
            return purged
        }
        try removeUnreferencedBlobs(purged)
    }

    /// Every table but what the journal does not hold: identities, mailbox roles, journals set aside. In
    /// the same file, so readers stay open.
    private func emptyIndex() throws {
        try db.execute("PRAGMA defer_foreign_keys=ON")  // until the commit
        let tables = try db.query("SELECT name, sql LIKE 'CREATE VIRTUAL%' FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY rowid DESC") {
            (name: $0.text(0) ?? "", isSearch: $0.bool(1))
        }
        let search = tables.filter(\.isSearch).map(\.name)
        for name in search { try db.execute("INSERT INTO \(name)(\(name)) VALUES('delete-all')") }
        for (name, isSearch) in tables where !isSearch && !search.contains(where: { name.hasPrefix($0 + "_") })
            && !["copy_identities", "copy_aside", "mailbox_roles"].contains(name) {
            try db.execute("DELETE FROM \(name)")
        }
    }

    // MARK: Files

    /// Cuts journal files to what the index knows. True: the index has to be made anew from them,
    /// because one is shorter than that or the index was lost and knows none. Then nothing is cut:
    /// losing the index must not cost the journal (ADR-0001).
    private func cutToKnown() throws -> Bool {
        let known = try copiedFiles(), files = journalFiles()
        guard !known.isEmpty else { return !files.isEmpty }
        for file in files {
            let url = layout.journalURL.appending(path: file)
            guard let size = known[file]?.size else {
                unlink(url.path)
                continue
            }
            if let now = Self.fileSize(url), now > size { try Self.cut(url, to: size) }
        }
        return known.contains { Self.fileSize(layout.journalURL.appending(path: $0.key)) ?? 0 < $0.value.size }
    }

    private func journalFiles() -> [String] { Self.journalFiles(in: layout.journalURL) }

    private static func journalFiles(in folder: URL) -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).filter(isJournalFile).sorted()
    }

    /// `<folder>/<yyyy-mm>.jsonl` as `Journal` writes it. The name comes from the server and
    /// becomes a path: nothing else passes. The server offers only what passes here.
    public static func isJournalFile(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[0].hasPrefix("."), Journal.safeComponent(parts[0]) == parts[0] else { return false }
        let month = Array(parts[1].utf8)
        guard month.count == 13, parts[1].hasSuffix(".jsonl"), month[4] == UInt8(ascii: "-"),
              (month[0..<4] + month[5..<7]).allSatisfy({ (0x30...0x39).contains($0) }) else { return false }
        return (1...12).contains(Int(month[5] - 0x30) * 10 + Int(month[6] - 0x30))
    }

    private static func fileSize(_ url: URL) -> Int64? {
        var st = stat()
        return stat(url.path, &st) == 0 ? Int64(st.st_size) : nil
    }

    private static func append(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArchiveError.io("journal open", path: url.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch { throw ArchiveError.io("journal write", path: url.path) }
    }

    private static func cut(_ url: URL, to size: Int64) throws {
        guard truncate(url.path, off_t(size)) == 0 else { throw ArchiveError.io("journal truncate", path: url.path) }
    }
}

extension ArchiveLayout {
    /// The folders of all journals this copy ever set aside, the oldest first.
    public func keptJournals() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(ArchiveWriter.asidePrefix) }.sorted()
    }

    /// Whether a copy has set its journal aside and the server's is not here completely yet: some of its
    /// mails may be nowhere else. Needs no writer. True if the index does not say.
    public func hasJournalSetAside() -> Bool {
        do {
            let db = try Database(path: indexURL.path, readOnly: true)
            // Before the first sync there is no such table, and nothing to lose.
            guard try db.queryOne("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'copy_aside'", [], { $0.int(0) }) != nil else { return false }
            return try !ArchiveWriter.journalsSetAside(db, self).isEmpty
        } catch { return true }
    }
}
