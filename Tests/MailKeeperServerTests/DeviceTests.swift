import Foundation
import Testing
import MailKeeperHTTP
@testable import MailKeeperKit
@testable import MailKeeperServer

private let adminToken = String(repeating: "t0ken", count: 8)
private let deviceToken = "device-token-of-jans-mac-0123456789"
private let digest = sha256Hex(Data(deviceToken.utf8))

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { time } }
    func pass(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private struct Bench {
    let root: URL
    let clock = Clock()

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mailkeeper-devices-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appending(path: "mounted"), withIntermediateDirectories: true)
    }

    var file: URL { root.appending(path: "devices/devices.json") }

    func store() throws -> DeviceStore { try DeviceStore(file: file) { [clock] in clock.now } }

    /// Requests and approves; the token's digest is all the store ever sees.
    @discardableResult
    func pair(_ store: DeviceStore, token: String = deviceToken, person: String = "jan") async throws -> Device {
        let request = try await store.request(name: "Mac", tokenDigest: sha256Hex(Data(token.utf8)))
        return try await store.approve(code: request.code, person: person)
    }

    var accessJSON: String {
        #"{"listen": "127.0.0.1:8110", "pagesListen": "127.0.0.1:8111", "allowedHosts": ["access.example.ziti:8729"], "devicesFile": "\#(root.path)/devices/devices.json"}"#
    }

    func json(access: String? = nil, web: Bool = true) -> String {
        let webJSON = web ? #", "web": {"listen": "127.0.0.1:8090", "host": "mail.example.org", "proxySecretFile": "/run/a/proxy"}"# : ""
        return """
        {"intervalSeconds": 900, "secretsDirectory": "\(root.path)/mounted", "statusFile": "\(root.path)/status.json",
         "paperless": {"mode": "dryRun", "ledgerDirectory": "\(root.path)/ledger", "timeZone": "UTC", "extensions": ["pdf"], "minBytes": 0},
         "admin": {"listen": "127.0.0.1:8100", "allowedHosts": ["admin.example.ziti:8728"], "tokenFile": "/run/a/token",
                   "keyFile": "/run/a/key", "stateDirectory": "\(root.path)/admin"},
         "mcp": {"listen": "127.0.0.1:8000", "health": "0.0.0.0:8080", "allowedHosts": ["mcp.example.ziti:8727"], "audience": "mail",
                 "jwksURL": "https://broker.example.org/jwks.json", "users": {"jan": "jan"}, "directTokenFile": "/run/a/direct",
                 "directPerson": "jan", "timeZone": "UTC"\(webJSON)},
         "access": \(access ?? accessJSON),
         "people": [{"id": "jan", "archive": "\(root.path)/jan", "accounts": [],
                     "paperless": {"owner": "admin", "tags": ["jan"]}},
                    {"id": "katja", "archive": "\(root.path)/katja", "accounts": []}]}
        """
    }

    func config(_ text: String? = nil) throws -> ServerConfig {
        let c = try JSONDecoder().decode(ServerConfig.self, from: Data((text ?? json()).utf8))
        try c.validate()
        return c
    }

    func api(_ devices: DeviceStore?) throws -> AdminAPI {
        let c = try config()
        let state = try AdminState(base: c, settings: c.admin!, secrets: ServerSecrets(mounted: root.appending(path: "mounted")))
        return try AdminAPI(state: state, trigger: RunTrigger(), settings: c.admin!, token: adminToken, statusFile: c.statusFile,
                            devices: devices) { _ in }
    }
}

private func call(_ api: AdminAPI, _ method: String, _ path: String, _ body: String = "") async -> (status: Int, text: String) {
    let r = await api.handle(HTTPRequest(method: method, path: path,
                                         headers: ["host": "admin.example.ziti:8728", "authorization": "Bearer \(adminToken)"],
                                         body: Data(body.utf8)))
    return (r.status, String(decoding: r.body, as: UTF8.self))
}

private func isApproved(_ standing: DeviceStore.Standing) -> Device? {
    if case .approved(let device) = standing { return device }
    return nil
}

private func isPending(_ standing: DeviceStore.Standing) -> Bool { if case .pending = standing { return true }; return false }
private func isUnknown(_ standing: DeviceStore.Standing) -> Bool { if case .unknown = standing { return true }; return false }

@Suite("mailkeeperd: Geräte")
struct DeviceTests {
    @Test func approvedOnceForThePersonWhoSignedIn() async throws {
        let bench = try Bench(), store = try bench.store()
        let request = try await store.request(name: "Jans Mac", tokenDigest: digest)
        #expect(request.code.range(of: "^[BCDFGHJKLMNPQRSTVWXZ]{4}-[BCDFGHJKLMNPQRSTVWXZ]{4}$", options: .regularExpression) != nil)
        #expect(request.expires == bench.clock.now.addingTimeInterval(300))
        #expect(isPending(try await store.standing(token: deviceToken)))
        #expect(await store.pending(code: request.code)?.name == "Jans Mac")
        // hyphen and case do not matter
        let typed = request.code.replacingOccurrences(of: "-", with: "").lowercased()
        let device = try await store.approve(code: typed, person: "jan")
        #expect(device.person == "jan" && device.name == "Jans Mac" && device.tokenDigest == digest)
        #expect(isApproved(try await store.standing(token: deviceToken))?.person == "jan")
        #expect(await store.pending(code: request.code) == nil)
        await #expect(throws: DeviceError.unknownCode) { try await store.approve(code: request.code, person: "katja") }
        // an approved token does not ask again, so it cannot end up with a second person
        await #expect(throws: DeviceError.alreadyPaired) { try await store.request(name: "x", tokenDigest: digest.uppercased()) }
        #expect(await store.devices(person: nil).count == 1)
    }

    @Test func onlyTheCodesOwnRequestIsApproved() async throws {
        let bench = try Bench(), store = try bench.store()
        let first = try await store.request(name: "one", tokenDigest: digest)
        let other = try await store.request(name: "two", tokenDigest: sha256Hex(Data("other".utf8)))
        try await _ = store.approve(code: other.code, person: "jan")
        #expect(isPending(try await store.standing(token: deviceToken)))
        #expect(isApproved(try await store.standing(token: "other"))?.name == "two")
        // asked again, only the newest code of a token counts
        let again = try await store.request(name: "one", tokenDigest: digest)
        await #expect(throws: DeviceError.unknownCode) { try await store.approve(code: first.code, person: "jan") }
        await store.deny(code: again.code)
        #expect(isUnknown(try await store.standing(token: deviceToken)))
        await #expect(throws: DeviceError.unknownCode) { try await store.approve(code: again.code, person: "jan") }
    }

    @Test func anExpiredCodeApprovesNothing() async throws {
        let bench = try Bench(), store = try bench.store()
        let request = try await store.request(name: "Mac", tokenDigest: digest)
        bench.clock.pass(301)
        #expect(await store.pending(code: request.code) == nil)
        await #expect(throws: DeviceError.unknownCode) { try await store.approve(code: request.code, person: "jan") }
        #expect(isUnknown(try await store.standing(token: deviceToken)))
        #expect(await store.devices(person: nil).isEmpty)
    }

    @Test func theEleventhRequestIsRefused() async throws {
        let bench = try Bench(), store = try bench.store()
        for i in 0..<10 { _ = try await store.request(name: "Mac", tokenDigest: sha256Hex(Data("\(i)".utf8))) }
        await #expect(throws: DeviceError.tooManyRequests) { try await store.request(name: "Mac", tokenDigest: digest) }
        // one of the ten asking again takes its own place, not an eleventh
        let again = try await store.request(name: "Mac again", tokenDigest: sha256Hex(Data("3".utf8)))
        #expect(await store.pending(code: again.code)?.name == "Mac again")
        await #expect(throws: DeviceError.tooManyRequests) { try await store.request(name: "Mac", tokenDigest: digest) }
        bench.clock.pass(301)
        _ = try await store.request(name: "Mac", tokenDigest: digest)
    }

    @Test func aPersonHasAtMostTwentyDevices() async throws {
        let bench = try Bench(), store = try bench.store()
        for i in 0..<20 { try await bench.pair(store, token: "\(i)") }
        await #expect(throws: DeviceError.tooManyDevices) { try await bench.pair(store) }
        #expect(await store.devices(person: "jan").count == 20)
        #expect(isPending(try await store.standing(token: deviceToken)))
        try await bench.pair(store, token: "katja's", person: "katja")
    }

    @Test func aNameIsOneShortLineAndADigestIsADigest() async throws {
        let bench = try Bench(), store = try bench.store()
        let request = try await store.request(name: " Mac\nof\u{202E} jan\t" + String(repeating: "x", count: 100), tokenDigest: digest)
        let name = try #require(await store.pending(code: request.code)?.name)
        #expect(name.hasPrefix("Mac of jan x") && name.count == 60)
        await #expect(throws: DeviceError.invalidName) { try await store.request(name: " \n\u{202E}", tokenDigest: digest) }
        // nothing to see in the question "may … read your mail?"
        for blank in ["\u{200D}", "\u{2060}", " \u{200B}\u{FEFF} ", "\u{FE0F}", "\u{0301}", "\u{E0041}"] {
            await #expect(throws: DeviceError.invalidName, "\(blank.unicodeScalars.map(\.value))") {
                try await store.request(name: blank, tokenDigest: digest)
            }
        }
        for seen in ["7", "👩\u{200D}💻", "मैक", "#"] { _ = try await store.request(name: seen, tokenDigest: digest) }
        for bad in ["", "abc", deviceToken, String(repeating: "g", count: 64), digest + "0"] {
            await #expect(throws: DeviceError.invalidDigest) { try await store.request(name: "Mac", tokenDigest: bad) }
        }
    }

    @Test func theFileHoldsNoToken() async throws {
        let bench = try Bench(), store = try bench.store()
        try await bench.pair(store)
        let text = try String(contentsOf: bench.file, encoding: .utf8)
        #expect(!text.contains(deviceToken) && text.contains(digest))
        let mode = try FileManager.default.attributesOfItem(atPath: bench.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func theLastUseIsWrittenAtMostHourly() async throws {
        let bench = try Bench(), store = try bench.store()
        try await bench.pair(store)
        let start = bench.clock.now
        #expect(await store.devices(person: nil)[0].lastUsed == nil)
        _ = try await store.standing(token: deviceToken)
        bench.clock.pass(3599)
        _ = try await store.standing(token: deviceToken)
        #expect(try await bench.store().devices(person: nil)[0].lastUsed == start)
        bench.clock.pass(1)
        _ = try await store.standing(token: deviceToken)
        #expect(try await bench.store().devices(person: nil)[0].lastUsed == start.addingTimeInterval(3600))
    }

    @Test func aRevokedDeviceIsUnknownAtOnceAndAfterARestart() async throws {
        let bench = try Bench(), store = try bench.store()
        let device = try await bench.pair(store)
        #expect(isApproved(try await bench.store().standing(token: deviceToken)) != nil)
        #expect(try await store.revoke(id: device.id, person: "jan"))
        #expect(isUnknown(try await store.standing(token: deviceToken)))
        #expect(isUnknown(try await bench.store().standing(token: deviceToken)))
        #expect(try await !store.revoke(id: device.id, person: nil))
    }

    @Test func nobodyRevokesAnotherPersonsDevice() async throws {
        let bench = try Bench(), store = try bench.store()
        let device = try await bench.pair(store)
        #expect(try await !store.revoke(id: device.id, person: "katja"))
        #expect(await store.devices(person: "katja").isEmpty)
        #expect(await store.devices(person: "jan") == [device])
        #expect(isApproved(try await store.standing(token: deviceToken)) != nil)
    }

    @Test func anUnreadableFileIsAnError() async throws {
        let bench = try Bench()
        _ = try bench.store()
        for broken in ["", "{", #"{"v": 2, "devices": []}"#, #"{"v": 1}"#] {
            try Data(broken.utf8).write(to: bench.file)
            #expect(throws: (any Error).self, "\(broken)") { try bench.store() }
            #expect(try String(contentsOf: bench.file, encoding: .utf8) == broken)  // left for a look
        }
        try FileManager.default.removeItem(at: bench.file)
        try FileManager.default.createDirectory(at: bench.file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try bench.store() }
    }

    @Test func aFailedWriteChangesNothing() async throws {
        let bench = try Bench(), store = try bench.store()
        let device = try await bench.pair(store)
        let request = try await store.request(name: "new", tokenDigest: sha256Hex(Data("new".utf8)))
        // a file where the folder was: nothing can be written there, not even by root
        let folder = bench.file.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        await #expect(throws: (any Error).self) { try await store.approve(code: request.code, person: "jan") }
        #expect(isPending(try await store.standing(token: "new")))
        await #expect(throws: (any Error).self) { try await store.revoke(id: device.id, person: nil) }
        #expect(await store.devices(person: nil).map(\.id) == [device.id])
        #expect(throws: (any Error).self) { try bench.store() }
    }

    // MARK: The admin's view

    @Test func theAdminTokenListsAndRevokesButCannotApprove() async throws {
        let bench = try Bench(), store = try bench.store(), api = try bench.api(store)
        let device = try await bench.pair(store)
        let request = try await store.request(name: "waiting", tokenDigest: sha256Hex(Data("new".utf8)))
        let list = await call(api, "GET", "/v1/devices")
        #expect(list.status == 200 && list.text.contains(device.id) && list.text.contains("jan"))
        #expect(!list.text.contains(device.tokenDigest) && !list.text.contains("tokenDigest") && !list.text.contains("waiting"))
        for (method, path) in [("POST", "/v1/devices"), ("PUT", "/v1/devices"), ("POST", "/v1/devices/\(device.id)"),
                               ("PUT", "/v1/devices/\(device.id)"), ("PATCH", "/v1/devices/\(device.id)"),
                               ("GET", "/v1/devices/\(device.id)"), ("DELETE", "/v1/devices"),
                               ("POST", "/v1/devices/approve"), ("POST", "/v1/devices/\(request.code)/approve")] {
            #expect(await call(api, method, path, #"{"code": "\#(request.code)", "person": "jan"}"#).status == 404, "\(method) \(path)")
        }
        #expect(isPending(try await store.standing(token: "new")))
        #expect(await call(api, "DELETE", "/v1/devices/nothing").status == 404)
        #expect(await call(api, "DELETE", "/v1/devices/\(device.id)").status == 200)
        #expect(isUnknown(try await store.standing(token: deviceToken)))
    }

    @Test func withoutAccessThereAreNoDevices() async throws {
        let api = try Bench().api(nil)
        #expect(await call(api, "GET", "/v1/devices").status == 404)
        #expect(await call(api, "DELETE", "/v1/devices/x").status == 404)
    }

    @Test func theClientListsAndRevokes() async throws {
        let bench = try Bench(), store = try bench.store()
        let device = try await bench.pair(store)
        let api = try bench.api(store)
        let (ready, bound) = AsyncStream.makeStream(of: Int.self)
        let server = Task {
            try await HTTPServer.run(host: "127.0.0.1", port: 0, maxBody: 1 << 16, idle: .seconds(30), maxConnections: 4,
                                     bound: { bound.yield($0) }) { request in
                var request = request
                request.headers["host"] = "admin.example.ziti:8728"  // the sidecar's name; here the port is ours
                return await api.handle(request)
            }
        }
        defer { server.cancel() }
        var port = 0
        for await p in ready { port = p; break }
        let client = try #require(AdminClient(address: URL(string: "http://127.0.0.1:\(port)")!, token: adminToken))
        defer { client.close() }
        let listed = try await client.devices()
        #expect(listed.map(\.id) == [device.id] && listed[0].person == "jan" && listed[0].created == device.created)
        await #expect(throws: (any Error).self) { try await client.revokeDevice("../state") }
        #expect(try await client.revokeDevice(device.id).isEmpty)
        #expect(await store.devices(person: nil).isEmpty)
    }

    // MARK: Configuration

    @Test func theAccessSectionIsReadAndOptional() throws {
        let bench = try Bench()
        let access = try #require(try bench.config().access)
        #expect(access.listen == "127.0.0.1:8110" && access.pagesListen == "127.0.0.1:8111" && access.allowedHosts == ["access.example.ziti:8729"])
        let without = bench.json().replacingOccurrences(of: #""access": \#(bench.accessJSON),"#, with: "")
        #expect(try bench.config(without).access == nil)
    }

    @Test func theAccessSettingsAreRefusedWhenTheyWouldOpenAHole() throws {
        let bench = try Bench()
        let good = bench.accessJSON, file = "\(bench.root.path)/devices/devices.json"
        #expect(throws: ConfigError.self) { try bench.config(bench.json(web: false)) }
        for (what, with) in [("127.0.0.1:8110", "0.0.0.0:8110"), ("127.0.0.1:8110", "127.0.0.1"),
                             ("8110", "8100"), ("8110", "8090"), ("8110", "8000"), ("8110", "8080"),
                             ("127.0.0.1:8111", "0.0.0.0:8111"), ("127.0.0.1:8111", "127.0.0.1"), ("127.0.0.1:8111", "mail.example.org:8111"),
                             ("8111", "8110"), ("8111", "8100"), ("8111", "8090"), ("8111", "8000"), ("8111", "8080"),
                             ("pagesListen", "pageslisten"),
                             (#"["access.example.ziti:8729"]"#, "[]"), ("access.example.ziti:8729", "access.example.ziti"),
                             ("access.example.ziti:8729", "Mail.Example.org:443"), ("access.example.ziti:8729", "mail.example.org.:443"),
                             (file, "devices.json"), (file, "\(bench.root.path)/jan/devices.json"),
                             (file, "\(bench.root.path)/admin/secrets/devices.json"), (file, "\(bench.root.path)/admin/managed.json"),
                             (file, "\(bench.root.path)/mounted/devices.json"), (file, "\(bench.root.path)/mounted"),
                             (file, "\(bench.root.path)/ledger/devices.json"), (file, "\(bench.root.path)/ledger/jan/devices.json"),
                             (file, "\(bench.root.path)/status.json"), (file, "/run/a/token"), (file, "/run/a/proxy"),
                             (#""listen""#, #""port""#), (#""devicesFile""#, #""devicesfile""#)] {
            #expect(throws: ConfigError.self, "\(what) → \(with)") {
                try bench.config(bench.json(access: good.replacingOccurrences(of: what, with: with)))
            }
        }
        #expect(throws: DecodingError.self) {  // as for every other key that is missing
            try bench.config(bench.json(access: good.replacingOccurrences(of: #""pagesListen": "127.0.0.1:8111", "#, with: "")))
        }
        #expect(throws: ConfigError("access: pagesListen needs a port of its own")) {
            try bench.config(bench.json(access: good.replacingOccurrences(of: "8111", with: "8110")))
        }
        // beside the other state is where it belongs: the backup takes it along
        _ = try bench.config(bench.json(access: good.replacingOccurrences(of: file, with: "\(bench.root.path)/admin/devices.json")))
    }
}
