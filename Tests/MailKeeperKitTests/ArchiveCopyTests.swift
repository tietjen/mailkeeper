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
        let root = tempDir().appending(path: "a")
        let w = try ArchiveWriter(layout: try ArchiveLayout.open(at: root, create: true))
        _ = try await w.ingest(sampleMessage(id: "<1@x>", subject: "s"), at: LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 1))
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.createCopy(at: root, marker: marker) }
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
        try JSONEncoder().encode(marker).write(to: layout.root.appending(path: "copy.json"))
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
