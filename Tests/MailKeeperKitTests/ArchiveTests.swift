import Foundation
import Testing
@testable import MailKeeperKit

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "mk-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func sampleMessage(id: String, subject: String, body: String = "Hallo", from: String = "a@example.test",
                   extraHeaders: String = "") -> Data {
    eml("""
    From: \(from)
    To: inbox@example.test
    Subject: \(subject)
    Date: Thu, 14 Mar 2019 10:00:00 +0100
    Message-ID: \(id)
    \(extraHeaders)Content-Type: text/plain; charset=utf-8

    \(body)
    """)
}

func posixMode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int) ?? -1
}

@Suite("Archive core")
struct ArchiveCoreTests {
    @Test func blobStoreDedupesVerifiesAndIsPrivate() throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "a"), create: true)
        let data = sampleMessage(id: "<1@x>", subject: "s")
        let first = try layout.blobs.put(data)
        let second = try layout.blobs.put(data)
        #expect(first.isNew && !second.isNew && first.sha256 == second.sha256)
        #expect(try layout.blobs.verify(first.sha256))
        #expect(posixMode(layout.blobs.url(for: first.sha256)) == 0o600)
        #expect(posixMode(layout.root) == 0o700)
        // a corrupted blob is detected
        try Data("tampered".utf8).write(to: layout.blobs.url(for: first.sha256))
        #expect(try layout.blobs.verify(first.sha256) == false)
    }

    /// ADR-0021: one folder level, so a synced folder holds hardly more items than mails.
    @Test func newArchivesStoreMailsInAtMost256Folders() throws {
        let root = tempDir().appending(path: "flat")
        let layout = try ArchiveLayout.open(at: root, create: true)
        #expect(layout.format == 2)
        let sha = try layout.blobs.put(sampleMessage(id: "<f@x>", subject: "flat")).sha256
        let path = root.appending(path: "blobs/\(sha.prefix(2))/\(sha).eml").path
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: layout.tmpURL.path).isEmpty)
        #expect(try ArchiveLayout.openExisting(at: root).blobs.verify(sha))
    }

    /// An archive from before ADR-0021 keeps its layout and its marker, whoever opens it.
    @Test func archivesOfFormat1KeepWorkingUnchanged() async throws {
        let root = tempDir().appending(path: "old"), fm = FileManager.default
        let old = sampleMessage(id: "<old@x>", subject: "old"), sha = sha256Hex(old)
        let folder = root.appending(path: "blobs/\(sha.prefix(2))/\(sha.dropFirst(2).prefix(2))")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try old.write(to: folder.appending(path: "\(sha).eml"))
        let marker = Data(#"{"app":"MailKeeper","created":1,"format":1}"#.utf8)
        try marker.write(to: root.appending(path: "archive.json"))

        let layout = try ArchiveLayout.open(at: root, create: true)
        #expect(layout.format == 1)
        #expect(try ArchiveLayout.openExisting(at: root).blobs.read(sha) == old)
        #expect(try layout.blobs.put(old).isNew == false)  // found, not stored a second time

        let writer = try ArchiveWriter(layout: layout)
        let new = sampleMessage(id: "<new@x>", subject: "new"), newSHA = sha256Hex(new)
        _ = try await writer.ingest([(old, LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 1)),
                                     (new, LocationInfo(account: "a", mailbox: "INBOX", uidValidity: 1, uid: 2))])
        #expect(fm.fileExists(atPath: root.appending(path: "blobs/\(newSHA.prefix(2))/\(newSHA.dropFirst(2).prefix(2))/\(newSHA).eml").path))
        let report = try await writer.rebuildIndex()
        #expect(report.locations == 2 && report.missingBlobs.isEmpty)
        #expect(try await writer.verifyBlobs().isEmpty)
        // export and purge find the file in its two levels, too
        let reader = try ArchiveReader(layout: ArchiveLayout.openExisting(at: root), readOnly: true)
        let items = try reader.exportItems(MessageFilter())
        let exported = try await ArchiveExporter(blobs: layout.blobs).export(items, format: .eml, to: tempDir())
        #expect(exported.exported == 2 && exported.problems.isEmpty)
        _ = try await writer.markGone(account: "a", mailbox: "INBOX", uidValidity: 1, uids: [1])
        let identity = try ArchiveTrashTests.identity(reader, "old")
        #expect(try await writer.trash([identity]) == 1)
        #expect(try await writer.purge([identity]).blobs == 1)
        #expect(!fm.fileExists(atPath: folder.appending(path: "\(sha).eml").path))
        #expect(try Data(contentsOf: root.appending(path: "archive.json")) == marker)
    }

    /// A marker that contradicts the folders (a sync conflict between two Macs) is refused:
    /// otherwise every mail would count as missing and a rebuild would swap in an empty index.
    @Test(arguments: [1, 2]) func refusesAMarkerThatContradictsTheFolders(format: Int) throws {
        let root = tempDir().appending(path: "mixed"), sha = sha256Hex(Data("x".utf8))
        let folder = root.appending(path: format == 1 ? "blobs/\(sha.prefix(2))" : "blobs/\(sha.prefix(2))/\(sha.dropFirst(2).prefix(2))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: "\(sha).eml"))
        try Data("{\"app\":\"MailKeeper\",\"created\":1,\"format\":\(format)}".utf8).write(to: root.appending(path: "archive.json"))
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.open(at: root, create: true) }
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.openExisting(at: root) }
    }

    /// What a purge, the Finder and a sync conflict leave behind says nothing about the format.
    @Test(arguments: [1, 2]) func leftoversDoNotMakeAnArchiveUnreadable(format: Int) throws {
        let root = tempDir().appending(path: "left"), blobs = root.appending(path: "blobs"), fm = FileManager.default
        for folder in ["00", "ab 2"] + (format == 1 ? ["01/02"] : []) {
            try fm.createDirectory(at: blobs.appending(path: folder), withIntermediateDirectories: true)
        }
        for file in [".DS_Store", "00/.DS_Store", "00/\(sha256Hex(Data())) 2.eml"] { try Data().write(to: blobs.appending(path: file)) }
        try Data("{\"app\":\"MailKeeper\",\"created\":1,\"format\":\(format)}".utf8).write(to: root.appending(path: "archive.json"))
        #expect(try ArchiveLayout.open(at: root, create: false).format == format)
        #expect(try ArchiveLayout.openExisting(at: root).format == format)
    }

    @Test func refusesANewerFormat() throws {
        let root = tempDir().appending(path: "newer")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"app":"MailKeeper","created":1,"format":3}"#.utf8).write(to: root.appending(path: "archive.json"))
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.open(at: root, create: true) }
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.openExisting(at: root) }
    }

    @Test func refusesForeignFolderAndIsLockedForASecondWriter() throws {
        let dir = tempDir()
        try Data("x".utf8).write(to: dir.appending(path: "foreign.txt"))
        #expect(throws: ArchiveError.self) { _ = try ArchiveLayout.open(at: dir, create: true) }
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "b"), create: true)
        let lock = try ArchiveLock(layout)
        #expect(throws: ArchiveError.self) { _ = try ArchiveLock(layout) }
        _ = lock
    }

    @Test func journalRoundTripSkipsTornLine() throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "c"), create: true)
        let j = Journal(root: layout.journalURL)
        let loc = LocationInfo(account: "acc", mailbox: "INBOX", uidValidity: 7, uid: 42, flags: ["\\Seen"], labels: ["L"])
        try j.append(.account("acc", kind: "imap", name: "Acc", time: 1_700_000_000))
        try j.append(.seen(loc, sha256: "abc", time: 1_700_000_100))
        try j.sync()
        let file = layout.journalURL.appending(path: "acc/2023-11.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"k\":\"seen\",\"t\":".utf8))  // torn write
        try handle.close()
        var events: [JournalEvent] = []
        try Journal(root: layout.journalURL).replay { events.append($0) }
        #expect(events.map(\.kind) == [.account, .seen])
        #expect(events[1].uid == 42 && events[1].flags == ["\\Seen"] && events[1].labels == ["L"])
        #expect(posixMode(file) == 0o600)
    }
}

@Suite("Index")
struct IndexTests {
    @Test func ingestDedupesByLocationBlobAndMessageID() async throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "i"), create: true)
        let writer = try ArchiveWriter(layout: layout)
        try await writer.register(AccountInfo(id: "acc", kind: "imap", name: "Acc"))
        let original = sampleMessage(id: "<m1@example.test>", subject: "Grüße aus Hamburg", body: "Rechnung von Müller")
        let inbox = LocationInfo(account: "acc", mailbox: "INBOX", uidValidity: 1, uid: 10)

        #expect(try await writer.ingest(original, at: inbox) == .newMessage(1))
        #expect(try await writer.ingest(original, at: inbox) == .unchanged(1))
        // same bytes in another folder
        #expect(try await writer.ingest(original, at: LocationInfo(account: "acc", mailbox: "Archive", uidValidity: 1, uid: 3)) == .newLocation(1))
        // rewritten copy (Proton-style) with the same Message-ID → same message, second blob
        var rewritten = Data("X-Pm-Internal-Id: zzz\r\n".utf8)
        rewritten.append(original)
        #expect(try await writer.ingest(rewritten, at: LocationInfo(account: "acc", mailbox: "Proton", providerID: "p1")) == .newLocation(1))
        #expect(try await writer.ingest(sampleMessage(id: "<m2@example.test>", subject: "Anderes"), at: LocationInfo(account: "acc", mailbox: "INBOX", uidValidity: 1, uid: 11)) == .newMessage(2))

        let reader = try ArchiveReader(layout: layout)
        let stats = try reader.stats()
        #expect(stats.messages == 2 && stats.blobs == 3 && stats.locations == 4)
        let acc = try reader.accounts()
        #expect(acc.first?.messageCount == 2)
        #expect(acc.first?.mailboxes.map(\.name) == ["Archive", "INBOX", "Proton"])
        #expect(try reader.detail(1)?.locations.count == 3)
    }

    @Test func searchFoldsGermanSpellings() async throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "s"), create: true)
        let writer = try ArchiveWriter(layout: layout)
        try await writer.register(AccountInfo(id: "acc", kind: "imap", name: "Acc"))
        _ = try await writer.ingest([
            (sampleMessage(id: "<a@x>", subject: "Grüße aus Hamburg", body: "Rechnung von Müller"), LocationInfo(account: "acc", mailbox: "INBOX", providerID: "1")),
            (sampleMessage(id: "<b@x>", subject: "Termin", body: "Herr Mueller kommt", from: "\"Straßenbau GmbH\" <info@example.test>"), LocationInfo(account: "acc", mailbox: "INBOX", providerID: "2")),
            (sampleMessage(id: "<c@x>", subject: "Newsletter", body: "nichts"), LocationInfo(account: "acc", mailbox: "Spam", providerID: "3")),
        ])
        let reader = try ArchiveReader(layout: layout)
        let ids = { (q: String) in try reader.messageIDs(MessageFilter(text: q)).sorted() }
        #expect(try ids("GRÜSSE") == [1])
        #expect(try ids("grusse") == [1])
        #expect(try ids("müller") == [1, 2])
        #expect(try ids("mueller") == [1, 2])
        #expect(try ids("strassenbau") == [2])
        #expect(try ids("Rech") == [1])  // prefix while typing
        #expect(try ids("mueller rechnung") == [1])  // variant group followed by another term
        #expect(try ids("rechnung mueller") == [1])
        #expect(try ids("Termin  Müller ") == [2])
        #expect(try ids("\"\" * NEAR") == [])  // FTS syntax characters are inert
        #expect(throws: QueryError.self) { try ids("( )") }  // parentheses are query syntax (ADR-0008)
        #expect(try reader.messageIDs(MessageFilter(account: "acc", mailbox: "Spam")) == [3])
        #expect(try reader.summaries([3, 1]).map(\.id) == [3, 1])
    }

    @Test func rebuildReproducesTheIndex() async throws {
        let layout = try ArchiveLayout.open(at: tempDir().appending(path: "r"), create: true)
        let writer = try ArchiveWriter(layout: layout)
        try await writer.register(AccountInfo(id: "acc", kind: "imap", name: "Acc"))
        for n in 1...25 {
            _ = try await writer.ingest(sampleMessage(id: "<r\(n)@x>", subject: "Nachricht \(n)"),
                                        at: LocationInfo(account: "acc", mailbox: n % 2 == 0 ? "A" : "B", uidValidity: 9, uid: UInt32(n), flags: ["\\Seen"]))
        }
        let before = try ArchiveReader(layout: layout).stats()
        let replayed = try await writer.rebuildIndex()
        let after = try ArchiveReader(layout: layout).stats()
        #expect(replayed.locations == 25 && replayed.missingBlobs.isEmpty)
        #expect(before == after)
        #expect(try await writer.verifyBlobs().isEmpty)
    }
}
