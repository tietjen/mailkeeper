import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MailKeeperKit

/// The other end of `AdminAPI`: how MailKeeper.app talks to a server. The token goes to the
/// address the user typed and nowhere else — redirects are not followed, nothing is cached.
public struct AdminClient: Sendable {
    public enum Failure: Error, Equatable {
        /// No answer: wrong address, server or tunnel down.
        case unreachable(String)
        /// Something answered, but not this API — or one of another version.
        case notTheAPI
        /// The API said no: its code (`AdminError`) and sentence.
        case refused(status: Int, code: String, message: String)
    }

    /// `http://host:port`, nothing behind it.
    public var base: URL { line.base }
    private let line: ServerLine

    public init?(address: URL, token: String) {
        guard let line = ServerLine(address: address, token: token, idle: 60) else { return nil }  // a folder list or a preview takes a while
        self.line = line
    }

    /// The address without anything that is not host and port; nil if there is something else in it.
    public static func base(_ address: URL) -> URL? {
        guard let c = URLComponents(url: address, resolvingAgainstBaseURL: true), let scheme = c.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, c.path.isEmpty || c.path == "/" else { return nil }
        var clean = c
        clean.scheme = scheme
        clean.path = ""
        return clean.url
    }

    public func close() { line.close() }

    // MARK: Calls

    public func state() async throws -> AdminSnapshot { try await call("GET", "/v1/state") }

    public func put(_ account: ServerConfig.AccountSpec, person: String, revision: String) async throws -> AdminSnapshot {
        try await call("PUT", Self.path(person, account.id), body: account, revision: revision)
    }

    public func remove(_ id: String, person: String, revision: String) async throws -> AdminSnapshot {
        try await call("DELETE", Self.path(person, id), revision: revision)
    }

    public func setPassword(_ password: String, account id: String, person: String, revision: String) async throws -> AdminSnapshot {
        try await call("PUT", Self.path(person, id, "password"), body: ["password": password], revision: revision)
    }

    /// The fingerprint of the server's certificate, for an account not saved yet.
    public func certificate(for draft: ServerConfig.AccountSpec, person: String) async throws -> String {
        struct Answer: Decodable { var fingerprint: String }
        let answer: Answer = try await call("POST", Self.path(person, draft.id, "certificate"), body: DraftBody(settings: draft, password: nil))
        return answer.fingerprint
    }

    /// Signs in with these settings and lists the folders. `password` nil: the one the server has.
    public func folders(for draft: ServerConfig.AccountSpec, password: String?, person: String) async throws -> [AdminAPI.Folder] {
        struct Answer: Decodable { var folders: [AdminAPI.Folder] }
        let answer: Answer = try await call("POST", Self.path(person, draft.id, "folders"), body: DraftBody(settings: draft, password: password))
        return answer.folders
    }

    public func put(_ rules: ExportRules, revision: String) async throws -> AdminSnapshot {
        try await call("PUT", "/v1/export", body: rules, revision: revision)
    }

    public func preview(_ rules: ExportRules) async throws -> ExportPreview { try await call("POST", "/v1/export/preview", body: rules) }

    public func fetchNow() async throws {
        struct Answer: Decodable { var requested: Bool }
        let _: Answer = try await call("POST", "/v1/run")
    }

    /// The devices that may read an archive. Approving one is not the admin's to do.
    public func devices() async throws -> [Device.Info] {
        let answer: DeviceList = try await call("GET", "/v1/devices")
        return answer.devices
    }

    @discardableResult
    public func revokeDevice(_ id: String) async throws -> [Device.Info] {
        guard AccountConfig.isValidID(id) else { throw AccountError.invalidID(id) }
        let answer: DeviceList = try await call("DELETE", "/v1/devices/\(id)")
        return answer.devices
    }

    // MARK: Transport

    /// Person and account ids are `a–z 0–9 - _`; anything else must not become part of a path.
    private static func path(_ person: String, _ id: String, _ action: String? = nil) throws -> String {
        guard AccountConfig.isValidID(person), AccountConfig.isValidID(id) else { throw AccountError.invalidID(id) }
        return "/v1/people/\(person)/accounts/\(id)" + (action.map { "/" + $0 } ?? "")
    }

    private func call<Answer: Decodable>(_ method: String, _ path: String, revision: String? = nil) async throws -> Answer {
        try await send(method, path, data: nil, revision: revision)
    }

    private func call<Answer: Decodable>(_ method: String, _ path: String, body: some Encodable, revision: String? = nil) async throws -> Answer {
        try await send(method, path, data: try JSONEncoder().encode(body), revision: revision)
    }

    private func send<Answer: Decodable>(_ method: String, _ path: String, data: Data?, revision: String?) async throws -> Answer {
        let (answer, _) = try await line.send(method, path, data: data, headers: revision.map { ["If-Match": $0] } ?? [:])
        do { return try ServerStatus.decoder.decode(Answer.self, from: answer) } catch { throw Failure.notTheAPI }
    }
}

private struct DeviceList: Decodable { var devices: [Device.Info] }

/// The way to a server, for its two APIs (`AdminClient`, `ArchiveClient`): the token goes to one
/// address and nowhere else, and no answer gets longer than the longest one there is.
struct ServerLine: Sendable {
    /// 8 MiB is the server's own limit for a piece; the rest is for JSON.
    static let maxAnswer = Int(ArchiveFeed.maxAnswer) + 1 << 20

    let base: URL
    private let token: String
    private let session: URLSession
    private let answers = Answers()

    /// `idle`: seconds without a single byte after which the other end counts as gone. An answer
    /// that keeps coming may take longer.
    init?(address: URL, token: String, idle: TimeInterval) {
        guard let base = AdminClient.base(address), !token.isEmpty, token.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }
        self.base = base
        self.token = token
        session = URLSession(configuration: Self.settings(scheme: base.scheme, idle: idle), delegate: answers, delegateQueue: nil)
    }

    static func settings(scheme: String?, idle: TimeInterval) -> URLSessionConfiguration {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.httpShouldSetCookies = false
        // Over http (….ziti, this Mac) a system proxy would read the token, the passwords and the mails.
        if scheme == "http" { settings.connectionProxyDictionary = [:] }
        settings.timeoutIntervalForRequest = idle
        return settings
    }

    /// A session keeps its delegate until it is told to stop. No call after this one: Foundation
    /// ends the process then.
    func close() { session.finishTasksAndInvalidate() }

    /// The answer to a call that went well; everything else is an `AdminClient.Failure`.
    /// `signed`: with the token.
    func send(_ method: String, _ path: String, data: Data? = nil, headers: [String: String] = [:],
              signed: Bool = true) async throws -> (data: Data, response: HTTPURLResponse) {
        guard let url = URL(string: base.absoluteString + path) else { throw AdminClient.Failure.notTheAPI }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = data
        if signed { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if data != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let answer: Data, response: URLResponse?
        do { (answer, response) = try await answers.answer(to: session.dataTask(with: request)) } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw AdminClient.Failure.unreachable(error.localizedDescription)
        }
        guard let response = response as? HTTPURLResponse else { throw AdminClient.Failure.notTheAPI }
        guard (200..<300).contains(response.statusCode) else {
            guard let refusal = try? JSONDecoder().decode(Refusal.self, from: answer) else { throw AdminClient.Failure.notTheAPI }
            throw AdminClient.Failure.refused(status: response.statusCode, code: refusal.error.code, message: refusal.error.message)
        }
        return (answer, response)
    }
}

/// The delegate of a `ServerLine`'s session. `URLSession.data(for:)` would take in an answer of any
/// length before one could look at it.
final class Answers: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Open {
        var data = Data()
        var isTooLong = false
        var done: CheckedContinuation<(Data, URLResponse?), any Error>?
        /// It ended before `done` was there.
        var early: Result<(Data, URLResponse?), any Error>?
    }

    private let lock = NSLock()
    private var open: [Int: Open] = [:]

    /// `beforeWaiting`: for tests.
    func answer(to task: URLSessionDataTask, beforeWaiting: () -> Void = {}) async throws -> (Data, URLResponse?) {
        let id = task.taskIdentifier
        // Before anything can end the task: if the caller was cancelled already, `onCancel` comes first,
        // and the task may have ended before anybody waits for it.
        lock.withLock { open[id] = Open() }
        return try await withTaskCancellationHandler {
            beforeWaiting()
            return try await withCheckedThrowingContinuation { done in
                let early = lock.withLock {
                    let early = open[id]?.early
                    if early == nil { open[id]?.done = done } else { open[id] = nil }
                    return early
                }
                if let early { done.resume(with: early) } else { task.resume() }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isTooLong = lock.withLock {
            let id = dataTask.taskIdentifier
            guard let so = open[id]?.data.count, so + data.count <= ServerLine.maxAnswer else {
                open[id]?.isTooLong = true
                return true
            }
            open[id]?.data.append(data)
            return false
        }
        if isTooLong { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let id = task.taskIdentifier
        let (done, result) = lock.withLock { () -> (CheckedContinuation<(Data, URLResponse?), any Error>?, Result<(Data, URLResponse?), any Error>) in
            let ended = open[id]
            let result: Result<(Data, URLResponse?), any Error> = if ended?.isTooLong == true { .failure(AdminClient.Failure.notTheAPI) }
                else if let error { .failure(error) } else { .success((ended?.data ?? Data(), task.response)) }
            if ended?.done == nil { open[id]?.early = result } else { open[id] = nil }
            return (ended?.done, result)
        }
        done?.resume(with: result)
    }

    /// As in `PaperlessClient.NoRedirects`.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct Refusal: Decodable {
    struct Body: Decodable { var code: String, message: String }
    var error: Body
}
