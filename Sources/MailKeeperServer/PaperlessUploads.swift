import Foundation

/// What Paperless did with each attachment handed to it (ADR-0019) — the record ADR-0016 asked
/// for beside the ledger of decisions. One JSON line per step in `<person>-uploads.jsonl`; for a
/// file (by SHA-256) the last line counts. Not tied to the settings' fingerprint: a document in
/// Paperless stays there when a rule changes.
public struct UploadRecord: Codable, Sendable, Equatable {
    public static let version = 1

    public enum State: String, Codable, Sendable {
        /// Handed over; Paperless' task is still to be looked at.
        case submitted
        /// Paperless made a document of it.
        case created
        /// Paperless already had these bytes and names its document — not ours, left alone.
        case duplicate
        /// Paperless refused it or the task failed. Not tried again; the text says why.
        case failed
    }

    public var v = UploadRecord.version
    public var sha256: String
    /// The message the file came from (archive identity).
    public var identity: String
    /// As uploaded, sanitised.
    public var filename: String
    public var at: Date
    public var state: State
    public var task: String?
    /// Paperless' document id — ours (`created`) or the one it already had (`duplicate`).
    public var document: Int?
    /// For `created`: the document has been handed to the person's owner. Until then it belongs
    /// to the upload user, so only that user and superusers see it (fail-closed).
    public var owned: Bool?
    public var error: String?
    /// For an upload Paperless refused: status, path and a digest of the server's text — the
    /// series key (the text itself stays out of it, it may quote file names).
    public var refusal: String?

    public init(sha256: String, identity: String, filename: String, at: Date, state: State, task: String? = nil,
                document: Int? = nil, owned: Bool? = nil, error: String? = nil) {
        self.sha256 = sha256
        self.identity = identity
        self.filename = filename
        self.at = at
        self.state = state
        self.task = task
        self.document = document
        self.owned = owned
        self.error = error
    }
}

/// Counts for the log and the status file.
public struct UploadCounts: Codable, Sendable, Equatable {
    /// New documents in Paperless.
    public var created = 0
    /// Paperless already had the file.
    public var duplicate = 0
    public var failed = 0
    /// Handed over, Paperless not done yet.
    public var waiting = 0
    /// Created, not yet handed to the owner.
    public var unowned = 0
    /// Decided `upload`, not handed over yet (the per-pass limit).
    public var queued = 0
    /// Of those, the stored copy was missing, damaged or unreadable this pass.
    public var unavailable = 0
}

/// One person's upload record: read once per pass, appended to like the ledger (0600, O_APPEND,
/// never through a symbolic link, a torn last line cut off).
final class UploadStore {
    let url: URL
    private(set) var latest: [String: UploadRecord] = [:]
    /// Refusals at the end of the record, all for the same reason (`refusalKind`), with nothing
    /// that went through after them — a series that may span passes (review round 2, S8).
    /// Counted by mail: one mail with three files Paperless cannot take (HEIC photos, say) is
    /// about those files, not about the request.
    private(set) var trailingRefusals: (kind: String, mails: Set<String>) = ("", [])

    /// The reason a refused upload is written down under (status and path, no server text).
    static func refusalKind(_ record: UploadRecord) -> String? {
        guard record.state == .failed, record.task == nil, let kind = record.refusal else { return nil }
        return kind
    }

    private func track(_ record: UploadRecord) {
        if let kind = Self.refusalKind(record) {
            trailingRefusals = trailingRefusals.kind == kind ? (kind, trailingRefusals.mails.union([record.identity])) : (kind, [record.identity])
        } else if record.state != .failed {
            trailingRefusals = ("", [])
        }
    }

    static func url(directory: String, person: String) -> URL {
        URL(fileURLWithPath: directory).appending(path: "\(person)-uploads.jsonl")
    }

    init(url: URL) throws {
        self.url = url
        for record in try Self.read(url) {
            latest[record.sha256] = record
            track(record)
        }
    }

    /// The records in order. Missing file: none. A torn last line (a kill mid-write) is cut off
    /// when `repair` is set (the writer), skipped otherwise (a reader); any other bad line stops.
    static func read(_ url: URL, repair: Bool = true) throws -> [UploadRecord] {
        guard let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else { return [] }
        guard type == .typeRegular else { throw LedgerError(description: "\(url.lastPathComponent): keine gewöhnliche Datei") }
        var data = try Data(contentsOf: url)
        if let last = data.last, last != UInt8(ascii: "\n") {
            let keep = (data.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 }) ?? data.startIndex
            if repair, truncate(url.path, off_t(keep - data.startIndex)) != 0 {
                throw LedgerError(description: "\(url.lastPathComponent): unvollständige letzte Zeile nicht abschneidbar")
            }
            data = data[data.startIndex..<keep]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try data.split(separator: UInt8(ascii: "\n")).enumerated().map { n, line in
            guard let record = try? decoder.decode(UploadRecord.self, from: Data(line)), record.v == UploadRecord.version else {
                throw LedgerError(description: "\(url.lastPathComponent): Zeile \(n + 1) unlesbar oder andere Version")
            }
            return record
        }
    }

    /// One line, flushed to disk before the next step — what Paperless was asked is never lost.
    func append(_ record: UploadRecord) throws {
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw LedgerError(description: "\(url.lastPathComponent): öffnen: \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var line = try Ledger.encoder.encode(record)
        line.append(UInt8(ascii: "\n"))
        try handle.write(contentsOf: line)
        try handle.synchronize()
        try handle.close()
        latest[record.sha256] = record
        track(record)
    }
}

/// For readers outside the daemon (the web view): which Paperless document holds a file.
/// Reads the record again only when the file changed.
public final class PaperlessDocuments: @unchecked Sendable {
    private let directory: String
    private let lock = NSLock()
    private var cache: [String: (modified: Date, size: Int, documents: [String: Int])] = [:]

    public init(directory: String) {
        self.directory = directory
    }

    /// The document id for a file of this person, if Paperless holds it (ours or one it had).
    public func document(person: String, sha256: String) -> Int? {
        documents(person: person)[sha256]
    }

    func documents(person: String) -> [String: Int] {
        let url = UploadStore.url(directory: directory, person: person)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date, let size = (attributes[.size] as? NSNumber)?.intValue else {
            return [:]
        }
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[person], hit.modified == modified, hit.size == size { return hit.documents }
        // Read-only: never cut the writer's file. A bad record means no links, not an error page.
        var documents: [String: Int] = [:]
        for record in (try? UploadStore.read(url, repair: false)) ?? [] {
            switch record.state {
            // a document that was gone at the handover is not linked
            case .created: documents[record.sha256] = record.error == nil ? record.document : nil
            case .duplicate:
                // in Paperless' trash: no link that leads nowhere
                if let id = record.document, record.error == nil { documents[record.sha256] = id } else { documents[record.sha256] = nil }
            case .failed, .submitted: documents[record.sha256] = nil
            }
        }
        cache[person] = (modified, size, documents)
        return documents
    }
}
