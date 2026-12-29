import Foundation
import Testing
@testable import MailKeeperKit

@Suite("Kopie: nur lesen")
struct ArchiveCopyMarkerTests {
    let marker = CopyMarker(server: "http://mail.example.ziti:8731", person: "jan", created: Date(timeIntervalSince1970: 1_800_000_000))

    @Test func aCopyRefusesEveryDecisionAndEveryMail() async throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        let w = try ArchiveWriter(layout: layout)
        #expect(w.isCopy)
        let mail = sampleMessage(id: "<1@x>", subject: "s")
        await #expect(throws: ArchiveError.self) { _ = try await w.ingest(mail, at: LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 1)) }
        await #expect(throws: ArchiveError.self) { try await w.register(AccountInfo(id: "a", kind: "imap", name: "a")) }
        await #expect(throws: ArchiveError.self) { try await w.saveNote(kind: .preference, text: "x") }
        await #expect(throws: ArchiveError.self) { try await w.forgetMemory(["x"]) }
        await #expect(throws: ArchiveError.self) { try await w.saveRule(name: "r", query: "sender:a@x.de", action: .moveToJunk) }
        await #expect(throws: ArchiveError.self) { _ = try await w.rebuildIndex() }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: layout.journalURL.path).isEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: layout.blobsURL.path).isEmpty)  // no orphan mail either
    }

    @Test func anUnreadableMarkerIsAnErrorNotAnOrdinaryArchive() throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        try Data("{".utf8).write(to: layout.root.appending(path: "copy.json"))
        #expect(throws: ArchiveError.self) { try layout.copyMarker() }
        #expect(throws: ArchiveError.self) { _ = try ArchiveWriter(layout: layout) }
    }

    @Test func anArchiveWithMailNeverBecomesACopy() async throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "a"), create: true)
        try await fill(layout)  // its writer is gone: refused for the journal, not for the lock
        #expect { try ArchiveLayout.createCopy(at: layout.root, marker: marker) } throws: { if case ArchiveError.invalid = $0 { true } else { false } }
        #expect(try layout.copyMarker() == nil)
    }

    /// A writer that is open took the archive for an ordinary one and would go on journalling.
    @Test func anArchiveInUseDoesNotBecomeACopy() async throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "a"), create: true)
        let w = try ArchiveWriter(layout: layout)
        #expect { try ArchiveLayout.createCopy(at: layout.root, marker: marker) } throws: { if case ArchiveError.locked = $0 { true } else { false } }
        #expect(try layout.copyMarker() == nil)
        try await w.register(AccountInfo(id: "a", kind: "imap", name: "a"))
    }

    @Test func whatIsWrittenIsReadBack() throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        #expect(try layout.copyMarker() == marker)
        // Only the marker itself: a crash while it is written must not leave a half copy.json.
        #expect(try FileManager.default.contentsOfDirectory(atPath: layout.tmpURL.path).isEmpty)
    }

    @Test func createdAgainForTheSamePersonItIsTheSameCopy() throws {
        let root = tempDir().appending(path: "c")
        let layout = try ArchiveLayout.createCopy(at: root, marker: marker)
        try Data("{".utf8).write(to: layout.tmpURL.appending(path: "copy.json"))  // what a crash leaves
        var again = marker
        again.created += 60
        _ = try ArchiveLayout.createCopy(at: root, marker: again)
        #expect(try layout.copyMarker() == again)
        for other in [CopyMarker(server: marker.server, person: "katja", created: marker.created),
                      CopyMarker(server: "http://other.example.ziti:8731", person: "jan", created: marker.created)] {
            #expect { try ArchiveLayout.createCopy(at: root, marker: other) } throws: { if case ArchiveError.invalid = $0 { true } else { false } }
        }
        #expect(try layout.copyMarker() == again)
    }

    @Test func detachedItIsAnOrdinaryArchiveAgain() async throws {
        let layout = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        try layout.detachCopy()
        try await ArchiveWriter(layout: layout).register(AccountInfo(id: "a", kind: "imap", name: "a"))
        #expect(try layout.copyMarker() == nil)
    }

    /// An empty copy lets many calls return before they reach the journal; one with mail does not.
    /// None of them may change the index or a file before it is refused.
    @Test func aCopyWithMailStaysAsItIs() async throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "m"), create: true)
        try await fill(layout)
        // createCopy refuses an archive with mail: the marker as it writes it
        let written = try ArchiveLayout.createCopy(at: tempDir().appending(path: "c"), marker: marker)
        try FileManager.default.copyItem(at: written.root.appending(path: "copy.json"), to: layout.root.appending(path: "copy.json"))
        #expect(try layout.copyMarker() == marker)
        let w = try ArchiveWriter(layout: layout)
        let db = try Database(path: layout.indexURL.path)
        let ids = try db.query("SELECT identity FROM messages ORDER BY subject") { $0.text(0) ?? "" }
        let note = try #require(try db.queryOne("SELECT id FROM memory_items") { $0.text(0) } ?? nil)
        let before = try snapshot(layout, db)

        func refused(_ what: String, _ body: () async throws -> Void) async {
            do { try await body(); Issue.record("\(what) was accepted") } catch ArchiveError.copyIsReadOnly {} catch { Issue.record("\(what): \(error)") }
        }
        await refused("register") { try await w.register(AccountInfo(id: "b", kind: "imap", name: "b")) }
        await refused("updateFlags") { _ = try await w.updateFlags(account: "a", mailbox: "INBOX", uidValidity: 1, [RemoteFlags(uid: 3, flags: ["\\Seen"])]) }
        await refused("markGone") { _ = try await w.markGone(account: "a", mailbox: "INBOX", uidValidity: 1, uids: [3]) }
        await refused("markPresent") { _ = try await w.markPresent(account: "a", mailbox: "INBOX", uidValidity: 1, uids: [2]) }
        await refused("trash") { _ = try await w.trash([ids[1]]) }
        await refused("untrash") { _ = try await w.untrash([ids[0]]) }
        await refused("purge") { _ = try await w.purge([ids[0]]) }
        await refused("purgeExpired") { _ = try await w.purgeExpired(days: 0, now: Date().addingTimeInterval(60)) }
        await refused("setUserClassification") { try await w.setUserClassification(identity: ids[2], category: .spam) }
        await refused("confirmNotSpam") { try await w.confirmNotSpam(identity: ids[2]) }
        await refused("forgetMemory") { try await w.forgetMemory([note]) }
        await refused("saveRelation") { try await w.saveRelation(name: "n", domains: ["example.org"], since: nil, until: nil) }
        await refused("rejectRelation") { try await w.rejectRelation(name: "n", domains: ["example.org"]) }
        await refused("rejectRule") { try await w.rejectRule(name: "r", query: "sender:a@example.org", action: .moveToJunk) }
        await refused("place") { _ = try await w.place(identities: [ids[2]], mailbox: "Ablage") }
        #expect(try snapshot(layout, db) == before)
    }

    /// Three mails: one in the trash, one gone from the server, one on it; plus a note.
    private func fill(_ layout: ArchiveLayout) async throws {
        let w = try ArchiveWriter(layout: layout)
        for uid in 1...3 {
            _ = try await w.ingest(sampleMessage(id: "<\(uid)@x>", subject: "s\(uid)"),
                                   at: LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: UInt32(uid)))
        }
        _ = try await w.markGone(account: "a", mailbox: "INBOX", uidValidity: 1, uids: [1, 2])
        let db = try Database(path: layout.indexURL.path)
        let oldest = try #require(try db.queryOne("SELECT identity FROM messages WHERE subject = 's1'") { $0.text(0) } ?? nil)
        #expect(try await w.trash([oldest]) == 1)
        try await w.saveNote(kind: .preference, text: "x")
    }

    /// Every file but the index, and the index rows a decision would change.
    private func snapshot(_ layout: ArchiveLayout, _ db: Database) throws -> [String] {
        let fm = FileManager.default
        var out = try [layout.journalURL, layout.blobsURL].flatMap { dir in
            try fm.subpathsOfDirectory(atPath: dir.path).sorted().map { name in
                "\(name) \((try? Data(contentsOf: dir.appending(path: name))).map(sha256Hex) ?? "dir")"
            }
        }
        for sql in ["SELECT id || kind FROM accounts", "SELECT identity || coalesce(trashed, '') FROM messages",
                    "SELECT id || on_server || flags || last_seen FROM locations",
                    "SELECT message_id || coalesce(category, '') || coalesce(verdict, '') FROM classifications",
                    "SELECT id || active || updated FROM memory_items", "SELECT message_id || mailbox FROM placements",
                    "SELECT key FROM tombstones"] {
            out += try db.query(sql + " ORDER BY 1") { $0.text(0) ?? "" }
        }
        return out
    }
}

@Suite("Kopie: Journal anwenden")
struct ArchiveCopyApplyTests {
    @Test(arguments: [1, 3, 1_000]) func theCopyHoldsWhatTheServerHolds(chunk: Int) async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: chunk)
        #expect(try facts(copy) == facts(origin))
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 0))
        #expect(try journalBytes(copy) == journalBytes(origin))
    }

    @Test func appliedStepByStepEqualsBuiltAnew() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 3)
        let before = try facts(copy)
        try await copy.resetCopy(settingJournalAsideAs: nil)
        #expect(try facts(copy)["messages"] == [])
        try await drain(copy)  // the mails are already here
        #expect(try facts(copy) == before)
    }

    /// The example of a purged mail goes with it, as in a rebuild: whether the decision came
    /// before the mail was loaded, after it, or the mail was never loaded at all.
    @Test(arguments: [true, false]) func aPurgedMailLeavesNoExample(loaded: Bool) async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let early = try identity("Im Papierkorb", in: origin), late = try identity("Abgelegt", in: origin)
        try await origin.setUserClassification(identity: early, category: .invoice)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        while loaded, try await load(from: origin, to: copy, limit: 5) > 0 {}
        try await origin.setUserClassification(identity: late, category: .invoice)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        let examples = "SELECT id FROM memory_items WHERE id IN ('ex:\(early)', 'ex:\(late)')"
        #expect(try query(copy, examples).count == (loaded ? 2 : 0))
        #expect(try await origin.trash([late]) == 1)
        #expect(try await origin.purge([early, late]).messages == 2)
        try await copyAll(from: origin, to: copy, chunk: 1)
        #expect(try query(copy, examples).isEmpty)
        let before = try facts(copy)
        try await copy.resetCopy(settingJournalAsideAs: nil)
        try await drain(copy)
        #expect(try facts(copy) == before)
    }

    /// The index is only a projection (ADR-0001): without it the journal here is read again. The
    /// identities were in it, too, so the items come back and the server is asked once more.
    @Test(arguments: [false, true]) func aLostIndexCostsNoJournal(resetByHand: Bool) async throws {
        let origin = try await origin()
        var copy: ArchiveWriter? = try await emptyCopy()
        try await copyAll(from: origin, to: copy!, chunk: 1_000)
        let layout = copy!.layout, before = try facts(copy!), journal = try journalBytes(copy!), mails = try files(layout.blobsURL)
        let known = try await copy!.copiedFiles()
        copy = nil  // gives the lock back
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: layout.indexURL.path + suffix) }

        let again = try ArchiveWriter(layout: layout)
        if resetByHand { try await again.resetCopy(settingJournalAsideAs: nil) } else { try await again.prepareCopy() }
        #expect(try journalBytes(again) == journal)
        #expect(try files(layout.blobsURL) == mails)
        #expect(try await again.copiedFiles() == known)
        let items = try await again.nextCopyItems(limit: 1_000)
        #expect(items.count > 10)
        await #expect(throws: ArchiveError.self) { try await again.applyCopied(items, identities: [:], missing: []) }
        #expect(try await again.copyCounts() == (waiting: items.count, missing: 0))
        try await copyAll(from: origin, to: again, chunk: 5)  // the roles come with each sync
        #expect(try facts(again) == before)
        #expect(try journalBytes(again) == journal)
    }

    /// The first copy is complete; from then on only what changed arrives.
    @Test func laterChangesArriveToo() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let placed = try identity("Abgelegt", in: origin), noSpam = try identity("Kein Spam", in: origin)
        _ = try await origin.ingest(sampleMessage(id: "<mail-new@example.org>", subject: "Neu"), at: at("privat", "INBOX", uid: 90, day: 90))
        _ = try await origin.updateFlags(account: "privat", mailbox: "INBOX", uidValidity: 1, [RemoteFlags(uid: 6, flags: ["\\Answered"])])
        _ = try await origin.markGone(account: "privat", mailbox: "INBOX", uidValidity: 1, uids: [11])
        #expect(try await origin.markPresent(account: "privat", mailbox: "INBOX", uidValidity: 1, uids: [7]) == 1)
        #expect(try await origin.trash([placed]) == 1)
        #expect(try await origin.purge([placed]).blobs == 1)
        try await origin.setUserClassification(identity: noSpam, category: .invoice)
        try await copyAll(from: origin, to: copy, chunk: 2)
        #expect(try facts(copy) == facts(origin))
        #expect(try journalBytes(copy) == journalBytes(origin))
    }

    @Test func theNewestMailComesFirst() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        let all = try await copy.nextCopyItems(limit: 1_000)
        #expect(try await copy.nextCopyItems(limit: 1) == [all[0]])
        #expect(all.first?.shas == [try sha("Vergessen", in: origin)])
        let days = try all.map { item in
            try item.shas.first.flatMap { sha in
                try query(origin, "SELECT max(internal_date) FROM locations WHERE sha256 = '\(sha)'").first.flatMap(Double.init)
            } ?? 0
        }
        #expect(days == days.sorted(by: >))
    }

    @Test func aTrashedMailNeverShowsUpWhileLoading() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let trashed = try identity("Im Papierkorb", in: origin)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        var seenWhileOthersWait = false
        while try await load(from: origin, to: copy, limit: 1) > 0 {
            let state = try query(copy, "SELECT trashed IS NOT NULL FROM messages WHERE identity = '\(trashed)'")
            if state.isEmpty { continue }
            #expect(state == ["1"])
            if try await copy.copyCounts().waiting > 0 { seenWhileOthersWait = true }
        }
        #expect(seenWhileOthersWait)
    }

    @Test func aForgottenExampleStaysForgottenWhileLoading() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        #expect(try await load(from: origin, to: copy, limit: 1) == 1)  // the newest: "Vergessen"
        #expect(try await copy.copyCounts().waiting > 0)
        #expect(try query(copy, "SELECT active FROM memory_items WHERE kind = 'example'") == ["0"])
    }

    /// The journal files need not arrive by month: once everything is loaded, the time decides.
    @Test func decisionsCountInTheOrderTheyWereMade() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let mail = try identity("Vergessen", in: origin)  // the newest: loaded first
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        _ = try await load(from: origin, to: copy, limit: 1)
        for (month, event) in [("2023-12", JournalEvent.trash(.untrashed, identity: mail, time: 1_703_000_000)),
                               ("2023-11", JournalEvent.trash(.trashed, identity: mail, time: 1_700_000_000))] {
            try await copy.appendCopied(try JSONEncoder().encode(event) + Data([0x0A]), to: "_archive/\(month).jsonl", at: 0)
        }
        while try await load(from: origin, to: copy, limit: 5) > 0 {}
        #expect(try query(copy, "SELECT trashed IS NULL FROM messages WHERE identity = '\(mail)'") == ["1"])
    }

    @Test func twoMailsWithOneMessageIDStayApart() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let second = try identity("Zwilling zwei", in: origin)
        #expect(try second.hasPrefix(identity("Zwilling eins", in: origin) + "|"))  // the server tells them apart by their order
        _ = try await origin.trash([second])
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        #expect(try query(copy, "SELECT subject FROM messages WHERE trashed IS NOT NULL ORDER BY subject") == ["Im Papierkorb", "Zwilling zwei"])
        #expect(try facts(copy) == facts(origin))
    }

    @Test func aMailPurgedBeforeItWasLoadedIsSkipped() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let victim = try identity("Im Papierkorb", in: origin), gone = try sha("Im Papierkorb", in: origin)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        #expect(try await copy.nextCopyItems(limit: 1_000).contains { $0.shas.contains(gone) })
        #expect(try await origin.purge([victim]).messages == 1)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)  // now the server deletes it
        #expect(try await !copy.nextCopyItems(limit: 1_000).contains { $0.shas.contains(gone) })
        while try await load(from: origin, to: copy, limit: 5) > 0 {}
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 0))
        #expect(try facts(copy) == facts(origin))
    }

    @Test func aPurgeRemovesTheFileHereToo() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let victim = try identity("Im Papierkorb", in: origin), gone = try sha("Im Papierkorb", in: origin)
        let waiting = try sha("Abgelegt", in: origin), alsoWaiting = try identity("Abgelegt", in: origin)
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        #expect(copy.layout.blobs.contains(gone))
        _ = try await origin.purge([victim])
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        #expect(!copy.layout.blobs.contains(gone))
        #expect(copy.layout.blobs.contains(waiting))
        // a crash between index and file
        try Data("rest".utf8).write(to: copy.layout.blobs.url(for: gone))
        try await copy.prepareCopy()
        #expect(!copy.layout.blobs.contains(gone) && copy.layout.blobs.contains(waiting))
        // loaded, but its item still waits
        try await copy.resetCopy(settingJournalAsideAs: nil)
        _ = try await origin.trash([alsoWaiting])
        _ = try await origin.purge([alsoWaiting])
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        #expect(!copy.layout.blobs.contains(waiting))
    }

    @Test func aMissingMailWaitsAndComesWithTheNextTry() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let lost = try sha("Abgelegt", in: origin)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        while try await load(from: origin, to: copy, limit: 4, undelivered: [lost]) > 0 {}
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 1))
        #expect(try query(copy, "SELECT 1 FROM messages WHERE subject = 'Abgelegt'").isEmpty)
        #expect(try await copy.nextCopyItems(limit: 1_000).isEmpty)
        // news about the same mail do not bring it back either
        #expect(try await origin.markPresent(account: "privat", mailbox: "INBOX", uidValidity: 1, uids: [10]) == 1)
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        try await copy.retryMissing()
        #expect(try await copy.copyCounts() == (waiting: 1, missing: 0))
        while try await load(from: origin, to: copy, limit: 4) > 0 {}
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 0))
        #expect(try facts(copy) == facts(origin))
    }

    @Test func aCrashBetweenFileAndIndexIsMadeGood() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let name = try #require(try journalBytes(copy).keys.first { $0.hasPrefix("privat/") })
        let known = try #require(try await copy.copiedFiles()[name])
        let file = copy.layout.journalURL.appending(path: name)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"k\":\"seen\"".utf8))
        try handle.close()
        // a file nobody knows is what a crash in its first piece leaves
        try Data("{".utf8).write(to: copy.layout.journalURL.appending(path: "privat/2001-01.jsonl"))
        try await copy.prepareCopy()
        #expect(try await copy.copiedFiles()[name] == known)
        #expect(try journalBytes(copy) == journalBytes(origin))
        _ = try await origin.ingest(sampleMessage(id: "<mail-new@example.org>", subject: "Neu"), at: at("privat", "INBOX", uid: 90, day: 90))
        let all = try Data(contentsOf: origin.layout.journalURL.appending(path: name))
        try await copy.appendCopied(all.dropFirst(Int(known.size)), to: name, at: known.size)
        #expect(try await copy.copiedFiles()[name] == CopiedFile(size: Int64(all.count), sha256: sha256Hex(all)))
        while try await load(from: origin, to: copy, limit: 5) > 0 {}
        #expect(try facts(copy) == facts(origin))
    }

    /// Nothing is known yet: what is whole is taken, the torn end goes.
    @Test func aCrashInTheVeryFirstPieceIsMadeGood() async throws {
        let copy = try await emptyCopy(), name = "a/2026-12.jsonl", url = copy.layout.journalURL.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (line + line.prefix(9)).write(to: url)
        try await copy.prepareCopy()
        #expect(try await copy.copiedFiles() == [name: CopiedFile(size: Int64(line.count), sha256: sha256Hex(line))])
        try await copy.appendCopied(line, to: name, at: Int64(line.count))
        #expect(try journalBytes(copy) == [name: line + line])
    }

    /// The other way round: the index knows more than the files have (a crash while the journal is
    /// set aside, a folder partly restored). Only the journal can say what is true.
    @Test func aJournalShorterThanKnownIsReadAnew() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let name = try #require(try journalBytes(copy).keys.first { $0.hasPrefix("privat/") })
        let file = copy.layout.journalURL.appending(path: name)
        let full = try Data(contentsOf: file)
        try full.dropLast(200).write(to: file)  // in the middle of a line
        try await copy.prepareCopy()
        let kept = try #require(try await copy.copiedFiles()[name])
        #expect(kept.size < full.count && kept.sha256 == sha256Hex(full.prefix(Int(kept.size))))
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        #expect(try facts(copy) == facts(origin))
        #expect(try journalBytes(copy) == journalBytes(origin))
    }

    /// What a crash leaves after the old journal was set aside and before the index was emptied.
    @Test func aCrashWhileTheJournalIsSetAsideLosesNothing() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let journal = try journalBytes(copy), aside = copy.layout.root.appending(path: "journal-20261229")
        try FileManager.default.moveItem(at: copy.layout.journalURL, to: aside)
        try await copy.prepareCopy()
        #expect(try files(aside) == journal)
        #expect(try await copy.copiedFiles().isEmpty)
        #expect(try facts(copy)["messages"] == [])
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        #expect(try facts(copy) == facts(origin))
    }

    @Test(arguments: ["../x/2026-12.jsonl", "a/b/2026-12.jsonl", "a/x.jsonl", ".a/2026-12.jsonl", "a/2026-13.jsonl"])
    func aFileNameFromTheServerIsNoPath(name: String) async throws {
        let copy = try await emptyCopy()
        let outside = copy.layout.root.deletingLastPathComponent()
        let before = try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()
        await #expect(throws: ArchiveError.self) { try await copy.appendCopied(line, to: name, at: 0) }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted() == before)
        #expect(try await copy.copiedFiles().isEmpty)
    }

    @Test func halfALineIsRefused() async throws {
        let copy = try await emptyCopy()
        await #expect(throws: ArchiveError.self) { try await copy.appendCopied(line.dropLast(), to: "a/2026-12.jsonl", at: 0) }
        await #expect(throws: ArchiveError.self) { try await copy.appendCopied(line, to: "a/2026-12.jsonl", at: 5) }  // nor a gap
        #expect(try journalBytes(copy).isEmpty)
        #expect(try await copy.copiedFiles().isEmpty)
        try await copy.appendCopied(line, to: "a/2026-12.jsonl", at: 0)
        await #expect(throws: ArchiveError.self) { try await copy.appendCopied(line, to: "a/2026-12.jsonl", at: 0) }  // nor twice
        #expect(try journalBytes(copy) == ["a/2026-12.jsonl": line])
    }

    @Test func aDamagedMailIsLoadedAgain() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let before = try facts(copy)
        let damaged = try sha("In beiden Konten", in: origin), whole = try sha("Abgelegt", in: origin)
        try Data("x".utf8).write(to: copy.layout.blobs.url(for: damaged))
        #expect(try await copy.verifyBlobs() == [damaged])
        try await copy.reloadCopied([damaged, whole])  // a mail that is in order is left alone
        #expect(!copy.layout.blobs.contains(damaged) && copy.layout.blobs.contains(whole))
        #expect(try await copy.nextCopyItems(limit: 10).map(\.shas) == [[damaged]])
        #expect(try facts(copy) == before)
        #expect(try await load(from: origin, to: copy, limit: 10) == 1)
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 0))
        #expect(try facts(copy) == before)
        #expect(try await copy.verifyBlobs().isEmpty)
    }

    /// A disk that does not answer, or a file nobody may read, says nothing about the mail: only one that
    /// was read to its end, and is another, is damaged.
    @Test(.enabled(if: getuid() != 0, "root reads a file without permissions"))
    func aMailThatCannotBeReadIsLeftAlone() async throws {
        let origin = try await origin(), copy = try await emptyCopy(), fm = FileManager.default
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let unread = try sha("In beiden Konten", in: origin), gone = try sha("Abgelegt", in: origin)
        let file = copy.layout.blobs.url(for: unread)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        try fm.removeItem(at: copy.layout.blobs.url(for: gone))
        let check = try await copy.checkBlobs()
        #expect(check.damaged == [gone] && check.unreadable == [unread])
        #expect(try await copy.verifyBlobs() == [gone, unread].sorted())  // `mkctl verify` names both
        try await copy.reloadCopied([gone, unread])
        #expect(try await copy.nextCopyItems(limit: 10).map(\.shas) == [[gone]])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try copy.layout.blobs.verify(unread))
    }

    /// Damaged is better than nothing: it goes when the server has sent the mail, or it was purged.
    @Test func aDamagedMailIsKeptUntilAGoodOneIsHere() async throws {
        let origin = try await origin(), copy = try await emptyCopy(), blobs = copy.layout.blobs
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let one = try sha("In beiden Konten", in: origin), other = try sha("Im Papierkorb", in: origin)
        for sha in [one, other] { try Data("fast \(sha)".utf8).write(to: blobs.url(for: sha)) }
        try await copy.reloadCopied([one, other])
        #expect(!blobs.contains(one) && !blobs.contains(other))
        // the server cannot deliver either of them
        while try await load(from: origin, to: copy, limit: 5, undelivered: [one, other]) > 0 {}
        for sha in [one, other] { #expect(try Data(contentsOf: blobs.damagedURL(for: sha)) == Data("fast \(sha)".utf8)) }
        // now it can deliver one, and the other was deleted for good
        _ = try await origin.purge([identity("Im Papierkorb", in: origin)])
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        try await copy.retryMissing()
        while try await load(from: origin, to: copy, limit: 5) > 0 {}
        #expect(try blobs.verify(one) && !blobs.contains(other))
        for sha in [one, other] { #expect(!FileManager.default.fileExists(atPath: blobs.damagedURL(for: sha).path)) }
        #expect(try facts(copy) == facts(origin))
    }

    /// Damaged after it was loaded, before it was applied: its text must not get into the index,
    /// and its presence must not keep it from being loaded again.
    @Test func aMailDamagedWhileItWaitsIsNotApplied() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let damaged = try sha("Abgelegt", in: origin)
        try Data("x".utf8).write(to: copy.layout.blobs.url(for: damaged))
        try await copy.resetCopy(settingJournalAsideAs: nil)
        let items = try await copy.nextCopyItems(limit: 1_000)
        try await copy.applyCopied(items, identities: [:], missing: [])
        #expect(!copy.layout.blobs.contains(damaged))
        #expect(try await copy.nextCopyItems(limit: 1_000).map(\.shas) == [[damaged]])
        while try await load(from: origin, to: copy, limit: 5) > 0 {}
        #expect(try facts(copy) == facts(origin))
    }

    @Test func resetKeepsTheOldJournalAndTheMails() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        let journal = try journalBytes(copy), mails = try files(copy.layout.blobsURL)
        let reader = try ArchiveReader(layout: copy.layout)
        #expect(try reader.accounts().count == 2)
        await #expect(throws: ArchiveError.self) { try await copy.resetCopy(settingJournalAsideAs: "../journal-x") }
        await #expect(throws: ArchiveError.self) { try await copy.resetCopy(settingJournalAsideAs: "blobs") }
        try await copy.resetCopy(settingJournalAsideAs: "journal-20261229")
        #expect(try files(copy.layout.root.appending(path: "journal-20261229")) == journal)
        #expect(try files(copy.layout.blobsURL) == mails)
        #expect(try journalBytes(copy).isEmpty)
        #expect(try await copy.copiedFiles().isEmpty)
        #expect(try await copy.copyCounts() == (waiting: 0, missing: 0))
        #expect(try reader.accounts().isEmpty)  // opened before the reset, still valid
        await #expect(throws: ArchiveError.self) { try await copy.resetCopy(settingJournalAsideAs: "journal-20261229") }
        try await copyAll(from: origin, to: copy, chunk: 1_000)
        #expect(try facts(copy) == facts(origin))
    }

    /// Guessed, it could join two different mails.
    @Test func withoutAnIdentityNothingIsApplied() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        let items = try await copy.nextCopyItems(limit: 1_000), before = try facts(copy)
        var identities: [String: String] = [:]
        for sha in Set(items.flatMap(\.shas)) {
            try copy.layout.blobs.put(try origin.layout.blobs.read(sha))
            identities[sha] = try serverIdentity(sha, origin)
        }
        identities[try sha("Abgelegt", in: origin)] = nil
        await #expect(throws: ArchiveError.self) { try await copy.applyCopied(items, identities: identities, missing: []) }
        #expect(try facts(copy) == before)
        #expect(try await copy.copyCounts().waiting == items.count)
    }

    /// Between asking and applying, the location got other bytes: they are asked for next time.
    @Test func whatArrivedMeanwhileIsNotSkipped() async throws {
        let origin = try await origin(), copy = try await emptyCopy()
        let file = LocationInfo(account: "import", mailbox: "Alt", providerID: "f1")
        _ = try await origin.ingest(sampleMessage(id: "<mail-f1@example.org>", subject: "Fassung eins"), at: file)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        let items = try await copy.nextCopyItems(limit: 1_000)
        _ = try await origin.ingest(sampleMessage(id: "<mail-f2@example.org>", subject: "Fassung zwei"), at: file)
        try await copyJournal(from: origin, to: copy, chunk: 1_000)
        try await deliver(items, from: origin, to: copy)
        let both = [try sha("Fassung eins", in: origin), try sha("Fassung zwei", in: origin)]
        #expect(try await copy.nextCopyItems(limit: 1_000).map(\.shas) == [both])
        while try await load(from: origin, to: copy, limit: 5) > 0 {}
        #expect(try facts(copy) == facts(origin))
    }

    @Test func anOrdinaryArchiveTakesNothingFromAServer() async throws {
        let w = try await origin()
        let journal = try journalBytes(w), before = try facts(w)
        func refused(_ what: String, _ body: () async throws -> Void) async {
            do { try await body(); Issue.record("\(what) was accepted") } catch ArchiveError.invalid {} catch { Issue.record("\(what): \(error)") }
        }
        await refused("prepareCopy") { try await w.prepareCopy() }
        await refused("copiedFiles") { _ = try await w.copiedFiles() }
        await refused("appendCopied") { try await w.appendCopied(line, to: "a/2026-12.jsonl", at: 0) }
        await refused("nextCopyItems") { _ = try await w.nextCopyItems(limit: 1) }
        await refused("applyCopied") { try await w.applyCopied([], identities: [:], missing: []) }
        await refused("copyCounts") { _ = try await w.copyCounts() }
        await refused("retryMissing") { try await w.retryMissing() }
        await refused("setMailboxRoles") { try await w.setMailboxRoles([:]) }
        await refused("resetCopy") { try await w.resetCopy(settingJournalAsideAs: nil) }
        await refused("reloadCopied") { try await w.reloadCopied([]) }
        #expect(try facts(w) == before && journalBytes(w) == journal)
        #expect(try query(w, "SELECT name FROM sqlite_master WHERE name LIKE 'copy_%'").isEmpty)
    }

    // MARK: The server's archive

    private let line = Data(#"{"a":"a","ak":"imap","an":"a","k":"account","t":1}"#.utf8) + Data([0x0A])

    private func at(_ account: String, _ mailbox: String, uid: UInt32, day: Double, flags: [String] = []) -> LocationInfo {
        LocationInfo(account: account, mailbox: mailbox, uidValidity: 1, uid: uid,
                     internalDate: Date(timeIntervalSince1970: 1_700_000_000 + day * 86_400), flags: flags)
    }

    /// Twelve mails in two accounts, with everything that can happen to one.
    private func origin() async throws -> ArchiveWriter {
        let w = try ArchiveWriter(layout: try ArchiveLayout.open(at: tempDir().appending(path: "origin"), create: true))
        try await w.register(AccountInfo(id: "privat", kind: "imap", name: "Privat"))
        try await w.register(AccountInfo(id: "arbeit", kind: "imap", name: "Arbeit"))
        func mail(_ id: String, _ subject: String) -> Data { sampleMessage(id: "<mail-\(id)@example.org>", subject: subject, from: "\(id)@example.org") }
        func add(_ data: Data, _ places: LocationInfo...) async throws {
            for place in places { _ = try await w.ingest(data, at: place) }
        }
        try await add(mail("1", "In beiden Konten"), at("privat", "INBOX", uid: 1, day: 1), at("arbeit", "INBOX", uid: 1, day: 2))
        try await add(mail("twin", "Zwilling eins"), LocationInfo(account: "privat", mailbox: "Alt", providerID: "p1", internalDate: Date(timeIntervalSince1970: 1_700_000_000)))
        try await add(mail("twin", "Zwilling zwei"), LocationInfo(account: "privat", mailbox: "Alt", providerID: "p2", internalDate: Date(timeIntervalSince1970: 1_700_500_000)))
        try await add(mail("4", "In zwei Ordnern"), at("privat", "INBOX", uid: 4, day: 4), at("privat", "Rechnungen", uid: 4, day: 4))
        try await add(mail("5", "Gelesen"), at("arbeit", "INBOX", uid: 5, day: 5))
        try await add(mail("6", "Im Papierkorb"), at("privat", "INBOX", uid: 5, day: 6))
        try await add(mail("7", "Zurückgeholt"), at("privat", "INBOX", uid: 7, day: 7))
        try await add(mail("8", "Gelöscht"), at("privat", "INBOX", uid: 8, day: 8))
        try await add(mail("9", "Eingeordnet"), at("privat", "INBOX", uid: 6, day: 9, flags: ["\\Seen"]))
        try await add(mail("10", "Abgelegt"), at("privat", "INBOX", uid: 10, day: 10))
        try await add(mail("11", "Kein Spam"), at("arbeit", "Junk", uid: 11, day: 11))
        try await add(mail("12", "Vergessen"), at("privat", "INBOX", uid: 11, day: 12))

        _ = try await w.markGone(account: "privat", mailbox: "Rechnungen", uidValidity: 1, uids: [4])
        _ = try await w.updateFlags(account: "arbeit", mailbox: "INBOX", uidValidity: 1, [RemoteFlags(uid: 5, flags: ["\\Seen", "\\Flagged"])])
        _ = try await w.markGone(account: "privat", mailbox: "INBOX", uidValidity: 1, uids: [5, 7, 8, 10])
        let deleted = try identity("Gelöscht", in: w), back = try identity("Zurückgeholt", in: w)
        #expect(try await w.trash([try identity("Im Papierkorb", in: w), back, deleted]) == 3)
        #expect(try await w.untrash([back]) == 1)
        #expect(try await w.purge([deleted]).messages == 1)
        try await w.setUserClassification(identity: try identity("Eingeordnet", in: w), category: .newsletter)
        try await w.confirmNotSpam(identity: try identity("Kein Spam", in: w))
        #expect(try await w.place(identities: [try identity("Abgelegt", in: w)], mailbox: "Steuer 2026") == 1)
        try await w.saveNote(kind: .preference, text: "Steuerberater ist wichtig")
        let forgotten = try identity("Vergessen", in: w)
        try await w.setUserClassification(identity: forgotten, category: .spam)
        try await w.forgetMemory(["ex:" + forgotten])
        try await w.setMailboxRoles(account: "arbeit", [RemoteMailbox(name: "Junk", specialUse: [.junk])])
        return w
    }

    /// A month that comes after the next one of its account, in whatever pieces, is remembered until the
    /// journal was read anew.
    @Test func aMonthThatComesLateIsRemembered() async throws {
        let copy = try await emptyCopy()
        for file in ["_archive/2026-02.jsonl", "a/2026-01.jsonl", "a/2026-02.jsonl", "ab/2026-01.jsonl"] { try await copy.appendCopied(line, to: file, at: 0) }
        try await copy.appendCopied(line, to: "a/2026-02.jsonl", at: Int64(line.count))
        try await copy.appendCopied(line, to: "_archive/2026-03.jsonl", at: 0)
        #expect(try await !copy.journalArrivedLate())
        for (file, offset) in [("a/2026-01.jsonl", Int64(line.count)), ("_archive/2026-01.jsonl", 0)] {
            try await copy.appendCopied(line, to: file, at: offset)
            #expect(try await copy.journalArrivedLate())
            try await copy.prepareCopy()
            #expect(try await copy.journalArrivedLate())
            let files = try await copy.copiedFiles()
            try await copy.resetCopy(settingJournalAsideAs: nil)
            #expect(try await !copy.journalArrivedLate())
            #expect(try await copy.copiedFiles() == files)
        }
    }

    // MARK: What the sync will do

    private func emptyCopy() async throws -> ArchiveWriter {
        let marker = CopyMarker(server: "http://mail.example.ziti:8731", person: "jan", created: Date(timeIntervalSince1970: 1_800_000_000))
        let copy = try ArchiveWriter(layout: try ArchiveLayout.createCopy(at: tempDir().appending(path: "copy"), marker: marker))
        try await copy.prepareCopy()
        return copy
    }

    private func copyAll(from origin: ArchiveWriter, to copy: ArchiveWriter, chunk: Int) async throws {
        try await copyJournal(from: origin, to: copy, chunk: chunk)
        while try await load(from: origin, to: copy, limit: chunk) > 0 {}
    }

    /// What the copy does not have yet, `chunk` lines at a time; the archive-wide events first.
    private func copyJournal(from origin: ArchiveWriter, to copy: ArchiveWriter, chunk: Int) async throws {
        let known = try await copy.copiedFiles()
        for (name, data) in try journalBytes(origin).sorted(by: { ($0.key.hasPrefix("_") ? 0 : 1, $0.key) < ($1.key.hasPrefix("_") ? 0 : 1, $1.key) }) {
            var offset = known[name]?.size ?? 0
            let lines = data.dropFirst(Int(offset)).split(separator: 0x0A).map { Data($0) + Data([0x0A]) }
            for start in stride(from: 0, to: lines.count, by: chunk) {
                let piece = Data(lines[start..<min(start + chunk, lines.count)].joined())
                try await copy.appendCopied(piece, to: name, at: offset)
                offset += Int64(piece.count)
            }
        }
        let roles = try query(origin, "SELECT account_id || '|' || mailbox || '|' || roles FROM mailbox_roles").map { $0.components(separatedBy: "|") }
        try await copy.setMailboxRoles(Dictionary(grouping: roles, by: { $0[0] }).mapValues { boxes in
            Dictionary(uniqueKeysWithValues: boxes.map { ($0[1], $0[2].split(separator: " ").map(String.init)) })
        })
    }

    /// One step of the queue; returns how many items it was.
    private func load(from origin: ArchiveWriter, to copy: ArchiveWriter, limit: Int, undelivered: Set<String> = []) async throws -> Int {
        let items = try await copy.nextCopyItems(limit: limit)
        try await deliver(items, from: origin, to: copy, undelivered: undelivered)
        return items.count
    }

    private func deliver(_ items: [CopyItem], from origin: ArchiveWriter, to copy: ArchiveWriter, undelivered: Set<String> = []) async throws {
        var identities: [String: String] = [:], missing: Set<String> = []
        for sha in Set(items.flatMap(\.shas)) {
            guard !undelivered.contains(sha), let identity = try serverIdentity(sha, origin), let data = try? origin.layout.blobs.read(sha) else {
                missing.insert(sha)
                continue
            }
            #expect(try copy.storeCopied(data, as: sha))
            identities[sha] = identity
        }
        try await copy.applyCopied(items, identities: identities, missing: missing)
    }

    /// Without a server: everything needed is in the copy.
    private func drain(_ copy: ArchiveWriter) async throws {
        while case let items = try await copy.nextCopyItems(limit: 5), !items.isEmpty {
            try await copy.applyCopied(items, identities: [:], missing: [])
        }
    }

    // MARK: Looking inside

    private func query(_ w: ArchiveWriter, _ sql: String) throws -> [String] {
        try Database(path: w.layout.indexURL.path, readOnly: true).query(sql) { $0.text(0) ?? "" }
    }

    private func identity(_ subject: String, in w: ArchiveWriter) throws -> String {
        try #require(try query(w, "SELECT identity FROM messages WHERE subject = '\(subject)'").first)
    }

    private func sha(_ subject: String, in w: ArchiveWriter) throws -> String {
        try #require(try query(w, "SELECT primary_blob FROM messages WHERE subject = '\(subject)'").first)
    }

    private func serverIdentity(_ sha: String, _ w: ArchiveWriter) throws -> String? {
        try query(w, "SELECT m.identity FROM message_blobs b JOIN messages m ON m.id = b.message_id WHERE b.sha256 = '\(sha)'").first
    }

    private func journalBytes(_ w: ArchiveWriter) throws -> [String: Data] { try files(w.layout.journalURL) }

    private func files(_ dir: URL) throws -> [String: Data] {
        var out: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: dir.path) {
            var isDirectory: ObjCBool = false
            let url = dir.appending(path: name)
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue { out[name] = try Data(contentsOf: url) }
        }
        return out
    }
}
