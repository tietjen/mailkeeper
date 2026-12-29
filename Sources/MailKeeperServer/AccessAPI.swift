import Foundation
import MailKeeperHTTP
import MailKeeperKit

/// Where people's own devices read their archive: on loopback, behind the Ziti sidecar.
///
///     POST   /v1/devices                      a device asks: {"name": …, "tokenDigest": …} → its code
///     GET    /v1/me                           whose device this is; 202 while nobody approved it
///     DELETE /v1/me                           the device revokes itself
///     GET    /v1/archive                      what the archive holds (`ArchiveManifest`)
///     GET    /v1/journal/{account}/{file}?from=N&sha=…   whole lines from N on; sha: of the first N bytes
///     GET    /v1/blobs/{sha256}?from=N        a mail, or a piece of a big one
///     POST   /v1/fetch                        fetch this person's accounts now
///
/// The page where a person approves a device is not here but on a listener of its own (`DevicePages`):
/// this one is reached over the overlay with whatever `Host` and headers the caller likes. All but the
/// first call need a device's token. It is looked up on every request, so a revoked device is
/// out at once, and it opens exactly one person's archive: nothing here takes a person as an
/// argument, and what is not in that archive is answered as if it did not exist.
public struct AccessAPI: Sendable {
    /// The largest body there is: a device's name and a digest.
    public static let maxBody = 16 << 10

    struct Pairing: Codable, Sendable, Equatable {
        var code: String
        /// The page where the person confirms the code.
        var url: String
        var expires: Date
        var protocolVersion: Int
    }

    struct Me: Codable, Sendable, Equatable {
        var person: String
        /// The device's id, as the admin's list and the log name it.
        var device: String
        var protocolVersion: Int
    }

    private struct Ask: Decodable {
        var name: String
        var tokenDigest: String
    }

    /// What the log may name: never a mail, its digest, an account or a path.
    private struct Entry {
        var action = "unknown"
        var device: String?
        var loaded = ""
        var reason = ""
    }

    let allowedHosts: Set<String>
    /// Where people approve a device: the name of the sign-in proxy's site.
    let pageHost: String
    let devices: DeviceStore
    let trigger: RunTrigger
    let statusURL: URL
    let feeds: [String: ArchiveFeed]
    let loaded = LoadedMails()
    let strangers = ProbeGate(), pairings = ProbeGate(), fullPool = ProbeGate()
    let log: @Sendable (String) -> Void

    public init(config: ServerConfig, devices: DeviceStore, trigger: RunTrigger,
                log: @escaping @Sendable (String) -> Void) throws {
        guard let settings = config.access else { throw ConfigError("access: the section is missing") }
        guard let web = config.mcp?.web else { throw ConfigError("access: needs mcp.web") }
        allowedHosts = Set(settings.allowedHosts.map { $0.lowercased() })
        self.devices = devices
        pageHost = web.host.lowercased()
        self.trigger = trigger
        statusURL = URL(fileURLWithPath: config.statusFile)
        feeds = Dictionary(uniqueKeysWithValues: config.people.map { ($0.id, ArchiveFeed(archive: URL(fileURLWithPath: $0.archive))) })
        self.log = log
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        var entry = Entry(), response: HTTPResponse
        do {
            guard allowedHosts.contains(request.header("host")?.lowercased() ?? "") else { throw AdminError(421, "wrong_host", "Host is not one of this API's names") }
            guard request.header("origin") == nil else { throw AdminError(403, "forbidden", "not for web pages") }
            response = try await route(request, &entry)
        } catch let error as AdminError {
            entry.reason = " " + error.code
            response = AdminAPI.refusal(error)
        } catch ArchiveFeed.Refusal.lineTooLong {
            entry.reason = " a journal line is longer than \(ArchiveFeed.maxAnswer >> 20) MiB"
            response = Self.unavailable
        } catch {
            // The archive or the list of devices, not the caller: 401 would mean "revoked", 404 "deleted".
            let code = (error as? SQLiteError).map { " \($0.code)" } ?? (error as? ArchiveFeed.Refusal).map { " \($0)" } ?? ""
            entry.reason = " \(type(of: error))\(code)"  // no message: it could quote a path
            response = Self.unavailable
        }
        response.headers.append(("X-Content-Type-Options", "nosniff"))
        if await isWorthALine(entry, request.method, response.status) {
            log("access: \(entry.action)" + (entry.device.map { " device=\($0)" } ?? "") + entry.loaded + " → \(response.status)" + entry.reason)
        }
        return response
    }

    private static var unavailable: HTTPResponse {
        AdminAPI.refusal(AdminError(503, "unavailable", "the server cannot read this right now — see its log"))
    }

    /// Whoever has no token must not fill the log. That the pool of open requests is full is counted
    /// apart: the requests that filled it must not hide it.
    /// Mails that are not there are counted (`LoadedMails`), there can be thousands.
    private func isWorthALine(_ entry: Entry, _ method: String, _ status: Int) async -> Bool {
        guard entry.device != nil else {
            if entry.action == "pair" { return await (status == 429 ? fullPool : pairings).mayLogStranger() }
            return status >= 400 ? await strangers.mayLogStranger() : false
        }
        return method != "GET" || entry.action == "archive" || (status >= 400 && !(entry.action == "blobs" && status == 404))
    }

    private func route(_ request: HTTPRequest, _ entry: inout Entry) async throws -> HTTPResponse {
        let target = request.path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let path = (target.first ?? "").split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        if request.method == "POST", path == ["v1", "devices"] {
            entry.action = "pair"
            return try await pair(request.body)
        }
        let call = path.count > 1 && path[0] == "v1" ? path[1] : ""
        if ["me", "archive", "journal", "blobs", "fetch"].contains(call) { entry.action = call }  // nothing else gets into the log

        let device: Device
        switch try await devices.standing(token: Self.token(request)) {
        case .approved(let found): device = found
        case .pending where request.method == "GET" && path == ["v1", "me"]: return try AdminAPI.json(202, ["pending": true])
        case .pending, .unknown: throw Self.unauthorized
        }
        entry.device = device.id

        switch (request.method, path.count, call) {
        case ("GET", 2, "me"):
            return try AdminAPI.json(200, Me(person: device.person, device: device.id, protocolVersion: ArchiveManifest.currentProtocol))
        case ("DELETE", 2, "me"):
            _ = try await devices.revoke(id: device.id, person: device.person)
            return .empty(204)
        case ("GET", 2, "archive"):
            let manifest = try await manifest(device.person)
            let since = await loaded.take(device.id)
            entry.loaded = " mails=\(since.mails) bytes=\(since.bytes) missing=\(since.missing)"
            return try AdminAPI.json(200, manifest)
        case ("GET", 4, "journal"):
            return try await journal(path[2], path[3], query: target.dropFirst().first, person: device.person)
        case ("GET", 3, "blobs"):
            return try await blob(path[2], query: target.dropFirst().first, device: device)
        case ("POST", 2, "fetch"):
            _ = try feed(device.person)
            await trigger.request(person: device.person)
            return try AdminAPI.json(202, ["requested": true])
        default:
            throw Self.unknown
        }
    }

    // MARK: Devices

    private static let unauthorized = AdminError(401, "unauthorized", "the token of an approved device is required")
    private static let unknown = AdminError(404, "not_found", "there is no such thing here")

    private static func token(_ request: HTTPRequest) throws -> String {
        let parts = (request.header("authorization") ?? "").split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { throw unauthorized }
        return String(parts[1])
    }

    private func pair(_ body: Data) async throws -> HTTPResponse {
        let ask = try AdminAPI.decode(Ask.self, body)
        do {
            let (code, expires) = try await devices.request(name: ask.name, tokenDigest: ask.tokenDigest)
            return try AdminAPI.json(201, Pairing(code: code, url: "https://\(pageHost)/geraete?code=\(code)", expires: expires,
                                                  protocolVersion: ArchiveManifest.currentProtocol))
        } catch DeviceError.invalidName { throw AdminError(422, "invalid", "a device needs a name that can be read") }
        catch DeviceError.invalidDigest { throw AdminError(422, "invalid", "tokenDigest must be the SHA-256 of the token, 64 hex digits") }
        catch DeviceError.alreadyPaired { throw AdminError(409, "already_paired", "this token is already approved") }
        catch DeviceError.tooManyRequests { throw AdminError(429, "too_many_requests", "too many devices are waiting to be approved — try again in five minutes") }
    }

    // MARK: Archive

    /// 403, not 401: the device is approved, its person just has no archive here any more.
    private func feed(_ person: String) throws -> ArchiveFeed {
        guard let feed = feeds[person] else { throw AdminError(403, "no_archive", "this device's person has no archive on this server") }
        return feed
    }

    private func manifest(_ person: String) async throws -> ArchiveManifest {
        let contents = try await feed(person).contents()
        let prefix = person + "/"
        let accounts = ServerStatus.load(from: statusURL).accounts.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }
        return ArchiveManifest(protocolVersion: ArchiveManifest.currentProtocol, person: person, files: contents.files,
                               messages: contents.messages, bytes: contents.bytes, roles: contents.roles, accounts: accounts.map { key, status in
            .init(id: String(key.dropFirst(prefix.count)), running: status.running == true, failing: status.error != nil, lastSuccess: status.lastSuccess)
        })
    }

    private func journal(_ account: String, _ file: String, query: String?, person: String) async throws -> HTTPResponse {
        let (from, fields) = try Self.offset(query)
        // Only at the very beginning there is nothing to prove.
        let sha = fields["sha"] ?? (from == 0 ? sha256Hex(Data()) : "")
        guard BlobStore.isValidSHA(sha) else { throw AdminError(400, "invalid", "sha must be the SHA-256 of the first from bytes") }
        guard let account = account.removingPercentEncoding, let file = file.removingPercentEncoding else { throw Self.unknown }
        let feed = try feed(person)
        return Self.bytes(try await answering { try await feed.journal(account: account, file: file, from: from, sha: sha) })
    }

    private func blob(_ sha: String, query: String?, device: Device) async throws -> HTTPResponse {
        let (from, _) = try Self.offset(query)
        let feed = try feed(device.person)
        do {
            let (data, size, identity) = try await answering { try await feed.blob(sha, from: from) }
            await loaded.add(device.id, bytes: data.count, complete: from + Int64(data.count) == size)
            return Self.bytes(data, extra: [("X-Mail-Size", String(size)), ("X-Mail-Identity", Self.base64url(identity))])
        } catch let error as AdminError where error.status == 404 {
            await loaded.addMissing(device.id)
            throw error
        }
    }

    private func answering<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch ArchiveFeed.Refusal.unknown { throw Self.unknown }
        catch ArchiveFeed.Refusal.diverged { throw AdminError(409, "diverged", "this file does not begin that way here") }
        catch ArchiveFeed.Refusal.offset { throw AdminError(400, "invalid", "from is not a place to go on from") }
    }

    private static func offset(_ query: String?) throws -> (from: Int64, fields: [String: String]) {
        guard let fields = DevicePages.form(query ?? ""), let from = Int64(fields["from"] ?? "0"), from >= 0 else {
            throw AdminError(400, "invalid", "from must be a number of bytes")
        }
        return (from, fields)
    }

    private static func bytes(_ data: Data, extra: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: 200, headers: [("Content-Type", "application/octet-stream")] + extra, body: data)
    }

    private static func base64url(_ text: String) -> String {
        Data(text.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What each device loaded since its last look at the manifest: one line in the log then,
/// instead of one per mail.
actor LoadedMails {
    struct Tally: Sendable { var mails = 0, bytes = 0, missing = 0 }

    private var tallies: [String: Tally] = [:]

    /// A mail counts with its last piece. No bytes: the device only asked which message it is.
    func add(_ device: String, bytes: Int, complete: Bool) {
        guard bytes > 0 else { return }
        tallies[device, default: Tally()].bytes += bytes
        if complete { tallies[device, default: Tally()].mails += 1 }
    }

    func addMissing(_ device: String) { tallies[device, default: Tally()].missing += 1 }

    func take(_ device: String) -> Tally { tallies.removeValue(forKey: device) ?? Tally() }
}
