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

    /// A task Paperless does not finish (or no longer knows — a discarded task list, a lost
    /// queue) is handed over again after this long; Paperless names the document if it has it.
    static let staleSubmission: TimeInterval = 24 * 3600
    /// Three files in a row refused with the same status on the same call are no longer about the
    /// files (review S3); the series counts across passes.
    static let systematicRefusals = 3
    /// A pass ends after this long, whatever is left: the archive's lock is held meanwhile.
    var passBudget: Duration = .seconds(1800)

    /// One pass. Throws when Paperless cannot be reached or refuses the token — nothing more
    /// happens then, the next run carries on where this one stopped.
    func run(layout: ArchiveLayout, pending: [PendingUpload], messages: [String: AttachmentMessage],
             now: @escaping () -> Date = Date.init) async throws -> UploadCounts {
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: settings.ledgerDirectory), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let store = try UploadStore(url: UploadStore.url(directory: settings.ledgerDirectory, person: personID))
        let deadline = ContinuousClock.now.advanced(by: passBudget)
        func queue() -> [PendingUpload] {
            pending.filter { item in
                guard messages[item.identity] != nil else { return false }
                guard let record = store.latest[item.attachment.sha256] else { return true }
                return record.state == .submitted && now().timeIntervalSince(record.at) > Self.staleSubmission
            }
        }
        let open = store.latest.values.filter { $0.state == .submitted || ($0.state == .created && $0.owned != true) }
        guard !queue().isEmpty || !open.isEmpty else { return counts(store, queued: 0) }

        let names = try await resolve()
        // Earlier passes first: tasks Paperless finished since, documents not yet handed over.
        for record in open.sorted(by: { $0.at < $1.at }) {
            if record.state == .submitted, let task = record.task {
                let result = try await client.task(task)
                // Still not done after a day and the mail no longer listed: nothing to hand over again.
                // Asked first — Paperless may have made the document meanwhile (review round 3, S10).
                if result == .waiting, messages[record.identity] == nil, now().timeIntervalSince(record.at) > Self.staleSubmission {
                    var gone = record
                    gone.state = .failed
                    gone.at = now()
                    gone.error = "Paperless hat den Auftrag nicht beendet, die Mail ist nicht mehr da"
                    try store.append(gone)
                    continue
                }
                try await settle(record, result: result, store: store, names: names, now: now)
            } else if record.state == .created, let document = record.document {
                try await handOver(record, document: document, store: store, names: names, now: now)
            }
        }

        var correspondents: [String: Int?] = [:]
        var done = 0, unavailable = 0
        // Refusals are held back until the series breaks: three in a row for the same reason —
        // this pass or across passes — stop before a third file is marked (review round 2, S8).
        var held: [UploadRecord] = []
        func flush() throws {
            for record in held { try store.append(record) }
            held.removeAll()
        }
        for item in queue() {
            guard done < upload.maxPerPass, ContinuousClock.now < deadline, let message = messages[item.identity] else { break }
            let a = item.attachment
            var record = UploadRecord(sha256: a.sha256, identity: item.identity, filename: a.filename, at: now(), state: .failed)
            let file: Data
            switch extract(item, message: message, layout: layout) {
            case .found(let data): file = data
            case .later:  // the copy is missing, damaged or unreadable now: next pass (review S5)
                unavailable += 1
                continue
            case .gone:
                record.error = "Anhang in der Mail nicht wiedergefunden"
                try store.append(record)
                continue
            }
            done += 1
            let doc = a.paperless ?? PaperlessDocument(title: a.filename, created: "", owner: person.owner, tags: person.tags)
            var correspondent: Int?
            if let name = Self.correspondentName(doc.correspondent) {
                if let known = correspondents[name] { correspondent = known } else {
                    // One sender's odd address must not stop the export: without correspondent then (review B2).
                    do { correspondent = try await client.correspondent(named: name) } catch let error as PaperlessError
                        where error.concernsThisFile || { if case .unknown = error { return true } else { return false } }() {
                        correspondent = nil
                    }
                    correspondents[name] = correspondent
                }
            }
            var fields: [Int: String] = [:]
            if let field = names.field, let host = upload.sourceMailHost { fields[field] = Self.mailLink(host: host, identity: item.identity) }
            let request = PaperlessClient.Upload(data: file, filename: a.filename, mime: a.mime, title: Self.title(doc.title),
                                                 created: doc.created, tags: names.tags, storagePath: names.storagePath,
                                                 correspondent: correspondent, fields: fields)
            let task: String
            do {
                task = try await client.upload(request)
                try flush()
            } catch let error as PaperlessError where error.concernsThisFile {
                let kind = Self.refusalKind(error)
                if held.first.map({ $0.refusal != kind }) ?? false { try flush() }
                // Counted by mail: held ones are not in the record yet, so nothing is counted twice.
                var mails = store.trailingRefusals.kind == kind ? store.trailingRefusals.mails : []
                mails.formUnion(held.map(\.identity))
                mails.insert(item.identity)
                if mails.count >= Self.systematicRefusals {
                    held.removeAll()  // nothing marked: the request, not the files, is wrong
                    throw PaperlessError.unexpected("Dateien aus \(mails.count) Mails in Folge gleich abgelehnt (\(error.description)) — "
                        + "Anfrage, Rechte oder Paperless prüfen; liegt es doch an diesen Dateien: ihre Endung aus paperless.extensions nehmen (ADR-0019)")
                }
                // A resubmission refused leaves the earlier submission standing (its task may still finish).
                if store.latest[a.sha256]?.state == .submitted { continue }
                record.error = error.recordText
                record.refusal = kind
                held.append(record)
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
        try flush()
        var result = counts(store, queued: queue().count)
        result.unavailable = unavailable
        return result
    }

    /// The series key of a refusal: status and path, plus a digest of Paperless' text — the same
    /// refusal, without the text (it may quote file names) going anywhere.
    static func refusalKind(_ error: PaperlessError) -> String {
        if case .http(_, _, let detail) = error { return error.description + " #" + String(sha256Hex(Data(detail.utf8)).prefix(8)) }
        return error.description
    }

    /// The sender's address as a correspondent's name: trimmed, at most 128 characters as Django
    /// counts them (code points), none if empty or longer.
    static func correspondentName(_ raw: String?) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              name.unicodeScalars.count <= 128, !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return nil
        }
        return name
    }

    /// The title, NFC, at most 128 code points (Django's max_length), not graphemes (review nit).
    static func title(_ raw: String) -> String {
        let nfc = raw.precomposedStringWithCanonicalMapping
        guard nfc.unicodeScalars.count > 128 else { return nfc }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: nfc.unicodeScalars.prefix(128))
        return String(view)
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
        case .duplicate(let document, let inTrash):
            // Ours from an earlier try whose answer got lost? Then it still belongs to the upload
            // user and must go to the owner (review B1). Ours = the upload user sees it and it
            // carries this mail's link; anything else is a document Paperless already had.
            if !inTrash, let link = names.field.flatMap({ f in upload.sourceMailHost.map { (f, Self.mailLink(host: $0, identity: record.identity)) } }),
               let seen = try await client.document(document), seen.urls[link.0] == link.1 {
                record.state = .created
                record.document = document
                record.owned = seen.owner == names.owner
                try store.append(record)
                if seen.owner != names.owner { try await handOver(record, document: document, store: store, names: names, now: now) }
                return
            }
            record.state = .duplicate
            record.document = document
            if inTrash { record.error = "Paperless hat die Datei im Papierkorb" }
            try store.append(record)
        case .failed(let text):
            record.state = .failed
            record.error = text
            try store.append(record)
        }
    }

    /// The document goes to the person's owner. If that fails it stays with the upload user —
    /// visible only to it and to superusers — and the next pass tries again. Gone or out of reach
    /// (deleted; or handed over before and the answer lost) is final (review S2).
    private func handOver(_ created: UploadRecord, document: Int, store: UploadStore, names: Names, now: () -> Date) async throws {
        var record = created
        record.at = now()
        do {
            try await client.setOwner(document: document, owner: names.owner)
            record.error = nil
        } catch let error as PaperlessError where error.concernsThisDocument {
            record.error = "Übergabe: Dokument nicht mehr erreichbar (\(error.description))"
        } catch let error as PaperlessError where error.concernsThisFile {
            // This document only: noted once, tried again next pass.
            guard created.error != error.description else { return }
            record.error = error.description
            try store.append(record)
            return
        }
        record.owned = true
        try store.append(record)
    }

    enum Extracted {
        case found(Data)
        /// Not now: the copy is missing, damaged or unreadable — maybe back next pass.
        case later
        /// The copy is intact but has no part with these bytes.
        case gone
    }

    /// The attachment's bytes from the stored message, matched by checksum.
    func extract(_ item: PendingUpload, message: AttachmentMessage, layout: ArchiveLayout) -> Extracted {
        guard layout.blobs.contains(message.primaryBlob), let raw = try? layout.blobs.read(message.primaryBlob),
              sha256Hex(raw) == message.primaryBlob else { return .later }
        let parsed = MIMEParser.parse(raw)
        for info in parsed.attachments {
            if let data = parsed.data(of: info), sha256Hex(data) == item.attachment.sha256 { return .found(data) }
        }
        return .gone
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
    /// Paperless keeps a URL field in 200 characters (varchar(200)).
    public static let maxURL = 200

    /// `https://<host>/m/<base64url>`, or — when that would not fit Paperless' field (a long
    /// Message-ID, ~3 % of mails) — `https://<host>/i/<key>`, which the web view resolves in the
    /// reader's own archive (`MailWebView`, `shortKey`).
    public static func mail(host: String, identity: String) -> String {
        let b64 = Data(identity.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let long = "https://\(host)/m/\(b64)"
        return long.utf8.count <= maxURL ? long : "https://\(host)/i/\(shortKey(identity))"
    }

    /// The first 32 hex digits (128 bits) of the identity's SHA-256.
    public static func shortKey(_ identity: String) -> String { String(sha256Hex(Data(identity.utf8)).prefix(32)) }
}

extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}
