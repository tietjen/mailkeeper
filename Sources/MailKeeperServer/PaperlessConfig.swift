import Foundation
import MailKeeperKit

/// Which attachments go to Paperless, and where the dry run writes down what it would hand over
/// (ADR-0016). Generic: names of tags, owners and storage paths come from the deployment.
public struct PaperlessExport: Decodable, Sendable, Equatable {
    public enum Mode: String, Sendable, Equatable {
        /// Decide and write it down, upload nothing (mailkeeper-server Phase 2).
        case dryRun
        /// Decide, write it down, and hand what is decided `upload` to Paperless (Phase 4, ADR-0019).
        case upload
    }

    public static let defaultMaxMessageBytes = 64 << 20

    public var mode: Mode
    /// One ledger per person and setting (`<person>-<fingerprint>.jsonl`): every message with
    /// attachments, every attachment with its SHA-256, the decision and its reason.
    public var ledgerDirectory: String
    /// Only messages this query (ADR-0008) matches, e.g. `-is:junk`. Absent: all. Field terms
    /// only — see `ruleProblem`. Not `is:list` for documents: receipts carry unsubscribe links too.
    public var rule: String?
    /// Only messages that arrived on or after this day (YYYY-MM-DD in `timeZone`). Absent: the
    /// whole archive.
    public var since: String?
    /// IANA name ("Europe/Berlin"): which day a mail belongs to, for `since` and the documents'
    /// date — explicit, not the container's TZ, which may change between runs.
    public var timeZone: String
    /// File name extensions to hand over, lower case without dot ("pdf", "docx").
    public var extensions: [String]
    /// Smaller attachments stay out — logos and icons in signatures.
    public var minBytes: Int
    /// The same for images (`imageExtensions`), if they need another threshold: small invoices
    /// and CSV files are real documents, small pictures are mostly signature logos. Absent:
    /// `minBytes` for everything.
    public var minImageBytes: Int?
    /// Larger messages are not read (noted in the ledger): parsing holds a message two or three
    /// times in memory, and one that kills the process would be tried again every run.
    public var maxMessageBytes: Int
    /// Where and how to upload — required with `mode` upload, refused without it (ADR-0019).
    public var upload: PaperlessUpload?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case mode, ledgerDirectory, rule, since, timeZone, extensions, minBytes, minImageBytes, maxMessageBytes, upload
    }

    public init(mode: Mode = .dryRun, ledgerDirectory: String, rule: String? = nil, since: String? = nil,
                timeZone: String = "UTC", extensions: [String], minBytes: Int, minImageBytes: Int? = nil,
                maxMessageBytes: Int = defaultMaxMessageBytes, upload: PaperlessUpload? = nil) {
        self.mode = mode
        self.ledgerDirectory = ledgerDirectory
        self.rule = rule
        self.since = since
        self.timeZone = timeZone
        self.extensions = extensions
        self.minBytes = minBytes
        self.minImageBytes = minImageBytes
        self.maxMessageBytes = maxMessageBytes
        self.upload = upload
    }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "paperless")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode(String.self, forKey: .mode)
        // A typo must not look like a mode.
        guard let mode = Mode(rawValue: raw) else { throw ConfigError("paperless: mode must be \"dryRun\" or \"upload\"") }
        self.init(mode: mode,
                  ledgerDirectory: try c.decode(String.self, forKey: .ledgerDirectory),
                  rule: try c.decodeIfPresent(String.self, forKey: .rule),
                  since: try c.decodeIfPresent(String.self, forKey: .since),
                  timeZone: try c.decode(String.self, forKey: .timeZone),
                  extensions: try c.decode([String].self, forKey: .extensions),
                  minBytes: try c.decode(Int.self, forKey: .minBytes),
                  minImageBytes: try c.decodeIfPresent(Int.self, forKey: .minImageBytes),
                  maxMessageBytes: try c.decodeIfPresent(Int.self, forKey: .maxMessageBytes) ?? Self.defaultMaxMessageBytes,
                  upload: try c.decodeIfPresent(PaperlessUpload.self, forKey: .upload))
    }

    /// Extensions `minImageBytes` applies to — by name, like the list itself, so a ledger can be
    /// recomputed from file names alone. SVG never gets here: it is refused as a web page. Picture
    /// formats not in here (emf, jxl …) take `minBytes`. The ones a setting lists go into its
    /// fingerprint, so changing this set starts a new ledger where it changes decisions.
    public static let imageExtensions: Set<String> = ["avif", "bmp", "gif", "heic", "heif", "ico", "jfif", "jpe", "jpeg", "jpg",
                                                      "png", "tif", "tiff", "webp"]

    /// The threshold for an attachment with this extension (lower case, without dot).
    public func minimumBytes(forExtension ext: String) -> Int {
        Self.imageExtensions.contains(ext) ? (minImageBytes ?? minBytes) : minBytes
    }

    /// Gregorian in `timeZone` — never the locale's calendar (a Buddhist one would read 2026 as 1483).
    public func calendar() throws -> Calendar {
        guard let zone = TimeZone(identifier: timeZone) else { throw ConfigError("paperless: unknown timeZone \"\(timeZone)\"") }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// The first day as a date (midnight in `timeZone`), if any.
    public func sinceDate() throws -> Date? {
        guard let since else { return nil }
        let calendar = try calendar()
        let parts = since.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              let date = calendar.date(from: DateComponents(year: y, month: m, day: d)),
              calendar.dateComponents([.year, .month, .day], from: date) == DateComponents(year: y, month: m, day: d)
        else { throw ConfigError("paperless: since must be a day like 2026-11-01") }
        return date
    }

    /// What decides a person's documents, as 12 hex digits: the ledger's file name carries it,
    /// so a changed rule, list, threshold or person model starts a new ledger and decides every
    /// message again — the old one stays as it was, a record of the old setting.
    public func fingerprint(for person: PaperlessPerson) -> String {
        struct Canonical: Encodable {
            // 2: the content check (ADR-0019) — it decides differently, so a new ledger
            var v = 2
            var rule: String?, since: String?, timeZone: String, extensions: [String], minBytes: Int, maxMessageBytes: Int
            // nil is left out of the JSON, so settings without an image threshold keep their ledger
            var minImageBytes: Int?, imageExtensions: [String]?
            var owner: String, tags: [String], storagePath: String?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // An image threshold that decides nothing differently — equal to minBytes, or no picture
        // listed — counts as absent: the same decisions, the same ledger.
        let images = extensions.filter(Self.imageExtensions.contains).sorted()
        let imageThreshold = minImageBytes == minBytes || images.isEmpty ? nil : minImageBytes
        let canonical = Canonical(rule: rule?.trimmingCharacters(in: .whitespacesAndNewlines), since: since, timeZone: timeZone,
                                  extensions: extensions.sorted(), minBytes: minBytes, maxMessageBytes: maxMessageBytes,
                                  minImageBytes: imageThreshold, imageExtensions: imageThreshold == nil ? nil : images,
                                  owner: person.owner, tags: person.tags, storagePath: person.storagePath)
        return String(sha256Hex((try? encoder.encode(canonical)) ?? Data()).prefix(12))
    }

    /// The search field is lenient — an unknown `field:` is a word, punctuation alone is nothing —
    /// which for a rule would mean a typo widens it: `-iss:junk` excludes the mails containing
    /// "iss junk" instead of the spam folder, `-` matches everything. A rule therefore takes only
    /// field terms, and only those the server can answer (no classification, no PDF text); dates go
    /// into `since`, which knows the time zone.
    static func ruleProblem(_ rule: String) -> String? {
        let text = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "empty — leave rule out to take every message" }
        if text.range(of: #"(^|\s)-(\s|$)"#, options: .regularExpression) != nil {
            return "a lone \"-\" (write -is:list, without a space)"
        }
        let query: Query
        do { query = try QueryParser.parse(text) } catch { return "\(error)" }
        guard let root = query.root else { return "no condition in it" }
        return problem(in: root)
    }

    private static func problem(in node: QueryNode) -> String? {
        switch node {
        case .and(let nodes), .or(let nodes): return nodes.lazy.compactMap(problem(in:)).first
        case .not(let inner): return problem(in: inner)
        case .predicate(let p):
            switch p {
            case .text(.any, let words, _):
                return "\"\(words)\" is plain text — a rule takes fields only (from:, subject:, is:, folder: …); is the field name misspelt?"
            case .text(.pdf, _, _): return "pdf: needs the PDF text, which the server does not extract"
            case .category, .isPhishing, .isSuspicious, .isFalsePositive:
                return "category, phishing and suspicion come from classification, which the server does not run"
            case .dateFrom, .dateBefore:
                // Would run in the container's zone and calendar, relative ones at decision time.
                return "dates belong in since, not in the rule"
            default: return nil
            }
        }
    }

    func validate() throws {
        guard ledgerDirectory.hasPrefix("/") else { throw ConfigError("paperless: ledgerDirectory must be an absolute path") }
        if let rule, let problem = Self.ruleProblem(rule) { throw ConfigError("paperless: rule: \(problem)") }
        _ = try calendar()
        _ = try sinceDate()
        guard !extensions.isEmpty else { throw ConfigError("paperless: extensions is empty — nothing would be handed over") }
        var seen = Set<String>()
        for ext in extensions {
            guard !ext.isEmpty, ext.count <= 16, ext.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) }) else {
                throw ConfigError("paperless: extension \"\(ext)\" — lower case letters and digits, without dot")
            }
            guard seen.insert(ext).inserted else { throw ConfigError("paperless: extension \"\(ext)\" appears twice") }
            // Programs, macro documents, web pages and link files never go anywhere by rule.
            guard !AttachmentSafety.isRisky(filename: "x." + ext, mimeType: "application/octet-stream") else {
                throw ConfigError("paperless: extension \"\(ext)\" is a program, macro document, web page or link file")
            }
        }
        guard minBytes >= 0 else { throw ConfigError("paperless: minBytes must not be negative") }
        if let minImageBytes, minImageBytes < 0 { throw ConfigError("paperless: minImageBytes must not be negative") }
        guard maxMessageBytes >= 1 << 20 else { throw ConfigError("paperless: maxMessageBytes must be at least 1 MiB") }
        switch (mode, upload) {
        case (.upload, nil): throw ConfigError("paperless: mode upload needs the upload section")
        case (.dryRun, .some): throw ConfigError("paperless: upload section with mode dryRun — set mode upload or leave the section out")
        case (.upload, let upload?):
            try upload.validate()
            // Uploading from the whole history at once is not what anyone means by switching on.
            guard since != nil else { throw ConfigError("paperless: mode upload needs since (the first day to hand over)") }
        default: break
        }
    }
}

/// How one person's attachments land in Paperless — the person model (owner, tags, storage path).
public struct PaperlessPerson: Decodable, Sendable, Equatable {
    public var owner: String
    public var tags: [String]
    public var storagePath: String?

    enum CodingKeys: String, CodingKey, CaseIterable { case owner, tags, storagePath }

    public init(owner: String, tags: [String], storagePath: String? = nil) {
        self.owner = owner
        self.tags = tags
        self.storagePath = storagePath
    }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "person paperless")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(owner: try c.decode(String.self, forKey: .owner), tags: try c.decode([String].self, forKey: .tags),
                  storagePath: try c.decodeIfPresent(String.self, forKey: .storagePath))
    }

    func validate(person: String) throws {
        func usable(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespaces).isEmpty && !s.contains(where: \.isNewline) }
        guard usable(owner) else { throw ConfigError("\(person): paperless owner is empty") }
        guard !tags.isEmpty, tags.allSatisfy(usable) else { throw ConfigError("\(person): paperless tags must be non-empty names") }
        guard Set(tags).count == tags.count else { throw ConfigError("\(person): a paperless tag appears twice") }
        if let storagePath, !usable(storagePath) { throw ConfigError("\(person): paperless storagePath is empty") }
    }
}

/// Where the attachments go (ADR-0019). Generic: the deployment names the server, the token and
/// the field; the person model (`PaperlessPerson`) names tags, owner and storage path.
public struct PaperlessUpload: Decodable, Sendable, Equatable {
    public static let defaultMaxPerPass = 50
    public static let defaultTaskWaitSeconds = 300

    /// The API's base, e.g. `http://paperless.paperless.svc.cluster.local:8000` — no path, no
    /// query, no user in it.
    public var url: String
    /// The API token of the upload user (one line). That user needs to add documents and
    /// correspondents, to see tags, storage paths, custom fields and users, and to change the
    /// documents it owns — it hands each one to the person's owner right after.
    public var tokenFile: String
    /// A custom field of type URL that gets the link to the mail (`sourceMailHost`). Absent: no field.
    public var sourceMailField: String?
    /// The web view's host (ADR-0018): the field's link is `https://<host>/m/<id>`.
    public var sourceMailHost: String?
    /// Uploads per pass at most; the rest waits for the next run. One upload at a time.
    public var maxPerPass: Int
    /// How long to wait for Paperless to finish one upload before moving on; the task is looked
    /// at again next pass.
    public var taskWaitSeconds: Int

    enum CodingKeys: String, CodingKey, CaseIterable { case url, tokenFile, sourceMailField, sourceMailHost, maxPerPass, taskWaitSeconds }

    public init(url: String, tokenFile: String, sourceMailField: String? = nil, sourceMailHost: String? = nil,
                maxPerPass: Int = defaultMaxPerPass, taskWaitSeconds: Int = defaultTaskWaitSeconds) {
        self.url = url
        self.tokenFile = tokenFile
        self.sourceMailField = sourceMailField
        self.sourceMailHost = sourceMailHost
        self.maxPerPass = maxPerPass
        self.taskWaitSeconds = taskWaitSeconds
    }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "paperless.upload")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(url: try c.decode(String.self, forKey: .url), tokenFile: try c.decode(String.self, forKey: .tokenFile),
                  sourceMailField: try c.decodeIfPresent(String.self, forKey: .sourceMailField),
                  sourceMailHost: try c.decodeIfPresent(String.self, forKey: .sourceMailHost),
                  maxPerPass: try c.decodeIfPresent(Int.self, forKey: .maxPerPass) ?? Self.defaultMaxPerPass,
                  taskWaitSeconds: try c.decodeIfPresent(Int.self, forKey: .taskWaitSeconds) ?? Self.defaultTaskWaitSeconds)
    }

    /// The base URL, checked.
    public var baseURL: URL? {
        guard let u = URLComponents(string: url), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = u.host, !host.isEmpty, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil,
              u.path.isEmpty || u.path == "/" else { return nil }
        var clean = u
        clean.path = ""
        return clean.url
    }

    func validate() throws {
        guard baseURL != nil else {
            throw ConfigError("paperless.upload: url must be http(s)://host[:port] without path, query or user")
        }
        guard tokenFile.hasPrefix("/") else { throw ConfigError("paperless.upload: tokenFile must be an absolute path") }
        switch (sourceMailField, sourceMailHost) {
        case (nil, nil): break
        case (let field?, let host?):
            guard !field.trimmingCharacters(in: .whitespaces).isEmpty, !field.contains(where: \.isNewline) else {
                throw ConfigError("paperless.upload: sourceMailField is empty")
            }
            guard host.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$"#,
                             options: .regularExpression) != nil else {
                throw ConfigError("paperless.upload: sourceMailHost must be a lower-case DNS name without port")
            }
        default: throw ConfigError("paperless.upload: sourceMailField and sourceMailHost go together")
        }
        guard (1...1000).contains(maxPerPass) else { throw ConfigError("paperless.upload: maxPerPass must be 1–1000") }
        guard (10...3600).contains(taskWaitSeconds) else { throw ConfigError("paperless.upload: taskWaitSeconds must be 10–3600") }
    }
}
