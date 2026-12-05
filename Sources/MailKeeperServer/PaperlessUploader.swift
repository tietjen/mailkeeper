import Foundation
import MailKeeperKit

/// Hands what the ledger decided `upload` to Paperless (ADR-0019), one file at a time, and writes
/// down each step in the upload record: handed over (task), then what Paperless made of it, then
/// that the document went to its owner. Runs right after the decisions, under the archive's lock,
/// and reads the archive only.
///
/// Paperless is the judge of duplicates: it refuses bytes it already has and names its document.
/// So a step lost to a kill costs nothing — the next pass hands the file over again and learns
/// the document from the refusal.
struct PaperlessUploader {
    let settings: PaperlessExport
    let upload: PaperlessUpload
    let person: PaperlessPerson
    let personID: String
    let client: PaperlessClient
    var pollInterval: Duration = .seconds(2)

    static func mailLink(host: String, identity: String) -> String { PaperlessLink.mail(host: host, identity: identity) }

    /// Ids for the names of the configuration, looked up once per pass.
    struct Names {
        var tags: [Int]
        var storagePath: Int?
        var owner: Int
        var field: Int?
    }

    func resolve() async throws -> Names {
        var tags: [Int] = []
        for name in person.tags { tags.append(try await client.tag(named: name)) }
        let path = try await person.storagePath.asyncMap { try await client.storagePath(named: $0) }
        let owner = try await client.user(named: person.owner)
        let field = try await upload.sourceMailField.asyncMap { try await client.urlField(named: $0) }
        return Names(tags: tags, storagePath: path, owner: owner, field: field)
    }

    /// One pass. Throws when Paperless cannot be reached or refuses the token — nothing more
    /// happens then, the next run carries on where this one stopped.
    func run(layout: ArchiveLayout, pending: [PendingUpload], messages: [String: AttachmentMessage],
             now: @escaping () -> Date = Date.init) async throws -> UploadCounts {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: settings.ledgerDirectory), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let store = try UploadStore(url: UploadStore.url(directory: settings.ledgerDirectory, person: personID))
        let queue = pending.filter { store.latest[$0.attachment.sha256] == nil && messages[$0.identity] != nil }
        let open = store.latest.values.filter { $0.state == .submitted || ($0.state == .created && $0.owned != true) }
        guard !queue.isEmpty || !open.isEmpty else { return counts(store, queued: 0) }

        let names = try await resolve()
        // Earlier passes first: tasks Paperless finished since, documents not yet handed over.
        for record in open.sorted(by: { $0.at < $1.at }) {
            if record.state == .submitted, let task = record.task {
                try await settle(record, result: try await client.task(task), store: store, names: names, now: now)
            } else if record.state == .created, let document = record.document {
                try await handOver(record, document: document, store: store, names: names, now: now)
            }
        }

        var correspondents: [String: Int] = [:]
        var done = 0
        for item in queue {
            guard done < upload.maxPerPass, let message = messages[item.identity] else { break }
            done += 1
            let a = item.attachment
            var record = UploadRecord(sha256: a.sha256, identity: item.identity, filename: a.filename, at: now(), state: .failed)
            guard let file = try extract(item, message: message, layout: layout) else {
                record.error = "Anhang in der Mail nicht wiedergefunden"
                try store.append(record)
                continue
            }
            let doc = a.paperless ?? PaperlessDocument(title: a.filename, created: "", owner: person.owner, tags: person.tags)
            var correspondent: Int?
            if let name = doc.correspondent {
                if let known = correspondents[name] { correspondent = known } else {
                    correspondent = try await client.correspondent(named: name)
                    correspondents[name] = correspondent
                }
            }
            var fields: [Int: String] = [:]
            if let field = names.field, let host = upload.sourceMailHost { fields[field] = Self.mailLink(host: host, identity: item.identity) }
            let request = PaperlessClient.Upload(data: file, filename: a.filename, mime: a.mime, title: String(doc.title.prefix(128)),
                                                 created: doc.created, tags: names.tags, storagePath: names.storagePath,
                                                 correspondent: correspondent, fields: fields)
            let task: String
            do {
                task = try await client.upload(request)
            } catch let error as PaperlessError where error.concernsThisFile {
                record.error = error.description
                try store.append(record)
                continue
            }
            record.state = .submitted
            record.task = task
            try store.append(record)
            let result = try await wait(for: task)
            try await settle(record, result: result, store: store, names: names, now: now)
            // Paperless' queue is backed up: the rest waits for the next pass.
            if result == .waiting { break }
        }
        return counts(store, queued: pending.filter { store.latest[$0.attachment.sha256] == nil && messages[$0.identity] != nil }.count)
    }

    /// Polls the task until it is done or `taskWaitSeconds` have passed.
    func wait(for task: String) async throws -> PaperlessTaskResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(upload.taskWaitSeconds))
        while true {
            let result = try await client.task(task)
            if result != .waiting || ContinuousClock.now >= deadline { return result }
            try await Task.sleep(for: pollInterval)
        }
    }

    private func settle(_ submitted: UploadRecord, result: PaperlessTaskResult, store: UploadStore, names: Names,
                        now: () -> Date) async throws {
        var record = submitted
        record.at = now()
        switch result {
        case .waiting: return
        case .created(let document):
            record.state = .created
            record.document = document
            record.owned = false
            try store.append(record)
            try await handOver(record, document: document, store: store, names: names, now: now)
        case .duplicate(let document):
            record.state = .duplicate
            record.document = document
            try store.append(record)
        case .failed(let text):
            record.state = .failed
            record.error = text
            try store.append(record)
        }
    }

    /// The document goes to the person's owner. If that fails it stays with the upload user —
    /// visible only to it and to superusers — and the next pass tries again.
    private func handOver(_ created: UploadRecord, document: Int, store: UploadStore, names: Names, now: () -> Date) async throws {
        var record = created
        record.at = now()
        do {
            try await client.setOwner(document: document, owner: names.owner)
        } catch let error as PaperlessError where error.concernsThisFile {
            // This document only (deleted meanwhile, say): noted once, tried again next pass.
            guard created.error != error.description else { return }
            record.error = error.description
            try store.append(record)
            return
        }
        record.owned = true
        record.error = nil
        try store.append(record)
    }

    /// The attachment's bytes from the stored message, matched by checksum — nil if the message
    /// no longer has a part with these bytes.
    func extract(_ item: PendingUpload, message: AttachmentMessage, layout: ArchiveLayout) throws -> Data? {
        guard layout.blobs.contains(message.primaryBlob) else { return nil }
        let raw = try layout.blobs.read(message.primaryBlob)
        guard sha256Hex(raw) == message.primaryBlob else { return nil }
        let parsed = MIMEParser.parse(raw)
        for info in parsed.attachments {
            if let data = parsed.data(of: info), sha256Hex(data) == item.attachment.sha256 { return data }
        }
        return nil
    }

    private func counts(_ store: UploadStore, queued: Int) -> UploadCounts {
        var c = UploadCounts()
        c.queued = queued
        for record in store.latest.values {
            switch record.state {
            case .created:
                c.created += 1
                if record.owned != true { c.unowned += 1 }
            case .duplicate: c.duplicate += 1
            case .failed: c.failed += 1
            case .submitted: c.waiting += 1
            }
        }
        return c
    }
}

/// The link the source-mail field gets: the web view of the mail (ADR-0018), the archive identity
/// in base64url without padding — the form `MailWebView.path(for:)` writes and reads (a test in
/// the connector's suite holds the two together).
public enum PaperlessLink {
    public static func mail(host: String, identity: String) -> String {
        let b64 = Data(identity.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "https://\(host)/m/\(b64)"
    }
}

extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}
