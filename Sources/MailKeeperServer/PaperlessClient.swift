import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking  // URLSession on Linux
#endif

/// What went wrong talking to Paperless. Never carries the token; server texts are cut short.
public enum PaperlessError: Error, CustomStringConvertible, Equatable {
    /// 401/403: the token is wrong or lacks a permission — the whole pass stops.
    case refused(status: Int, path: String)
    /// Another status: a 4xx says something about this request, a 5xx about the server.
    case http(status: Int, path: String, detail: String)
    case transport(String)
    case unexpected(String)
    /// A tag, storage path, user or field of the configuration that Paperless does not have (or
    /// does not show the upload user).
    case unknown(String)

    public var description: String {
        switch self {
        case .refused(let status, let path): return "Paperless lehnt ab (HTTP \(status)) bei \(path) — Token oder Rechte des Upload-Benutzers"
        case .http(let status, let path, let detail): return "Paperless HTTP \(status) bei \(path): \(detail)"
        case .transport(let text): return "Paperless nicht erreichbar: \(text)"
        case .unexpected(let text): return "Paperless-Antwort unerwartet: \(text)"
        case .unknown(let what): return "in Paperless nicht gefunden: \(what)"
        }
    }

    /// The request was wrong for this one file; the next file may well go through.
    var concernsThisFile: Bool {
        if case .http(let status, _, _) = self { return (400..<500).contains(status) }
        return false
    }
}

/// What a consume task came to.
public enum PaperlessTaskResult: Sendable, Equatable {
    case waiting
    case created(document: Int)
    case duplicate(document: Int)
    case failed(String)
}

/// The few calls the upload needs (Paperless REST API, version 10). No cookies, no cache, no
/// redirects — a redirect would carry the token elsewhere — bounded time and answer size.
public struct PaperlessClient: Sendable {
    let base: URL
    let token: String
    let session: URLSession
    static let maxAnswer = 4 << 20

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        // The completion-handler form: swift-corelibs-foundation knows only this one (ADR-0014).
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// `protocolClasses` only for tests.
    public init(base: URL, token: String, timeout: TimeInterval = 120, protocolClasses: [AnyClass]? = nil) {
        self.base = base
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func invalidate() { session.finishTasksAndInvalidate() }

    // MARK: names → ids

    /// A tag's id by its exact name.
    public func tag(named name: String) async throws -> Int { try await id(in: "tags", field: "name", value: name, what: "Tag") }
    public func storagePath(named name: String) async throws -> Int {
        try await id(in: "storage_paths", field: "name", value: name, what: "Ablagepfad")
    }
    public func user(named name: String) async throws -> Int { try await id(in: "users", field: "username", value: name, what: "Benutzer") }

    /// A custom field's id; it must be of type URL.
    public func urlField(named name: String) async throws -> Int {
        let hit = try await one(in: "custom_fields", field: "name", value: name, what: "Feld")
        guard let id = hit["id"] as? Int else { throw PaperlessError.unexpected("custom_fields ohne id") }
        guard (hit["data_type"] as? String) == "url" else { throw PaperlessError.unknown("Feld \"\(name)\" ist nicht vom Typ URL") }
        return id
    }

    /// The correspondent with exactly this name, created (without owner, like the ones the mail
    /// rules make) if there is none.
    public func correspondent(named name: String) async throws -> Int {
        if let hit = try await find(in: "correspondents", field: "name", value: name) {
            guard let id = hit["id"] as? Int else { throw PaperlessError.unexpected("correspondents ohne id") }
            return id
        }
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "matching_algorithm": 0, "owner": NSNull()])
        let answer = try await send("POST", "/api/correspondents/", body: body, type: "application/json")
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any], let id = object["id"] as? Int else {
            throw PaperlessError.unexpected("Korrespondent angelegt, aber ohne id")
        }
        return id
    }

    // MARK: documents

    public struct Upload: Sendable {
        public var data: Data
        public var filename: String
        public var mime: String
        public var title: String
        /// YYYY-MM-DD.
        public var created: String
        public var tags: [Int]
        public var storagePath: Int?
        public var correspondent: Int?
        /// Custom field id → value.
        public var fields: [Int: String]
    }

    /// Hands a file to Paperless' consumer; the answer is the task id.
    public func upload(_ u: Upload) async throws -> String {
        let boundary = "mailkeeper-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("title", u.title)
        field("created", u.created)
        for tag in u.tags { field("tags", String(tag)) }
        if let path = u.storagePath { field("storage_path", String(path)) }
        if let correspondent = u.correspondent { field("correspondent", String(correspondent)) }
        if !u.fields.isEmpty {
            let object = Dictionary(uniqueKeysWithValues: u.fields.map { (String($0.key), $0.value) })
            let json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            field("custom_fields", String(decoding: json, as: UTF8.self))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"document\"; filename=\"\(Self.quoted(u.filename))\"\r\nContent-Type: \(Self.token(u.mime))\r\n\r\n".utf8))
        body.append(u.data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let answer = try await send("POST", "/api/documents/post_document/", body: body, type: "multipart/form-data; boundary=\(boundary)")
        guard let task = try? JSONSerialization.jsonObject(with: answer, options: [.fragmentsAllowed]) as? String,
              task.range(of: #"^[A-Za-z0-9-]{8,64}$"#, options: .regularExpression) != nil else {
            throw PaperlessError.unexpected("post_document ohne Task-ID")
        }
        return task
    }

    /// The state of a consume task this user started.
    public func task(_ id: String) async throws -> PaperlessTaskResult {
        let answer = try await send("GET", "/api/tasks/", query: [URLQueryItem(name: "task_id", value: id)])
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else {
            throw PaperlessError.unexpected("tasks ohne results")
        }
        // Not yet registered: Paperless writes the task when the worker picks it up.
        guard let task = results.first(where: { ($0["task_id"] as? String) == id }) else { return .waiting }
        let status = (task["status"] as? String ?? "").lowercased()
        let data = task["result_data"] as? [String: Any] ?? [:]
        if let duplicate = data["duplicate_of"] as? Int { return .duplicate(document: duplicate) }
        switch status {
        case "success":
            if let document = data["document_id"] as? Int { return .created(document: document) }
            if let reason = data["reason"] as? String { return .failed("beendet ohne Dokument: " + Self.short(reason)) }
            return .failed("beendet ohne Dokument")
        case "failure", "revoked":
            return .failed(Self.short(data["error_message"] as? String ?? data["reason"] as? String ?? status))
        default:
            return .waiting
        }
    }

    /// Hands a document to its owner. The upload user owns it until then; afterwards it no longer
    /// sees it.
    public func setOwner(document: Int, owner: Int) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["owner": owner])
        _ = try await send("PATCH", "/api/documents/\(document)/", body: body, type: "application/json")
    }

    // MARK: plumbing

    private func id(in collection: String, field: String, value: String, what: String) async throws -> Int {
        let hit = try await one(in: collection, field: field, value: value, what: what)
        guard let id = hit["id"] as? Int else { throw PaperlessError.unexpected("\(collection) ohne id") }
        return id
    }

    private func one(in collection: String, field: String, value: String, what: String) async throws -> [String: Any] {
        guard let hit = try await find(in: collection, field: field, value: value) else {
            throw PaperlessError.unknown("\(what) \"\(value)\"")
        }
        return hit
    }

    /// The object whose `field` is exactly `value`. `__iexact` finds it regardless of case;
    /// then the exact spelling wins, and two with the same spelling (names are unique per owner)
    /// are an error rather than a guess.
    private func find(in collection: String, field: String, value: String) async throws -> [String: Any]? {
        let answer = try await send("GET", "/api/\(collection)/", query: [URLQueryItem(name: "\(field)__iexact", value: value),
                                                                        URLQueryItem(name: "page_size", value: "25")])
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else {
            throw PaperlessError.unexpected("\(collection) ohne results")
        }
        let exact = results.filter { ($0[field] as? String) == value }
        if exact.count > 1 { throw PaperlessError.unknown("\(collection): \"\(value)\" mehrdeutig (\(exact.count) Treffer)") }
        if let hit = exact.first { return hit }
        let folded = results.filter { ($0[field] as? String)?.lowercased() == value.lowercased() }
        if folded.count > 1 { throw PaperlessError.unknown("\(collection): \"\(value)\" mehrdeutig (\(folded.count) Treffer)") }
        return folded.first
    }

    func send(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil, type: String? = nil) async throws -> Data {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw PaperlessError.unexpected("URL für \(path)") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; version=10", forHTTPHeaderField: "Accept")
        request.setValue("mailkeeperd", forHTTPHeaderField: "User-Agent")
        if let type { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PaperlessError.transport(Self.short("\((error as? URLError)?.code.rawValue ?? 0) \(error.localizedDescription)"))
        }
        guard let http = response as? HTTPURLResponse else { throw PaperlessError.unexpected("keine HTTP-Antwort") }
        guard data.count <= Self.maxAnswer else { throw PaperlessError.unexpected("Antwort zu groß (\(data.count) Bytes)") }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw PaperlessError.refused(status: http.statusCode, path: path)
        default: throw PaperlessError.http(status: http.statusCode, path: path, detail: Self.short(String(decoding: data.prefix(400), as: UTF8.self)))
        }
    }

    /// One line, no control characters, at most 200 characters — server texts go into logs.
    static func short(_ text: String) -> String {
        let line = String(text.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : Character($0) })
        return String(line.prefix(200))
    }

    /// For a quoted multipart parameter: no quote, backslash or line break.
    static func quoted(_ name: String) -> String {
        String(name.unicodeScalars.filter { !["\"", "\\"].contains($0) && $0.properties.generalCategory != .control }.map(Character.init))
    }

    /// A MIME type as a header value, or octet-stream if it is anything else.
    static func token(_ mime: String) -> String {
        mime.range(of: #"^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+$"#, options: .regularExpression) != nil
            ? mime : "application/octet-stream"
    }
}
