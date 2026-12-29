#if canImport(Glibc)
// Before Foundation: Glibc's `stdout` is a mutable global that Swift 6 refuses otherwise.
@preconcurrency import Glibc
#endif
import Foundation
import MailKeeperHTTP
import MailKeeperKit
import MailKeeperServer

// mailkeeperd — fetches the configured mailboxes into one archive per person, over and over
// (mailkeeper-server). It only reads from mail servers. SIGTERM ends it at once: every write to
// an archive is complete or absent (ADR-0001), the same as Ctrl-C for `mkctl sync`.

setvbuf(stdout, nil, _IOLBF, 0)
// PID 1 in a container ignores SIGTERM without a handler, and Kubernetes would wait for SIGKILL.
_ = signal(SIGTERM) { _ in _exit(0) }
_ = signal(SIGINT) { _ in _exit(0) }

let usage = """
usage: mailkeeperd [--config <file>] [--once | --check-config | --secret-names]

  --config <file>   the configuration (default /etc/mailkeeper/config.json)
  --once            one run over all accounts, then exit (1 if any account or export failed)
  --check-config    read and check the configuration, then exit
  --secret-names    the secret file name each account reads its password from

"""

var args = Array(CommandLine.arguments.dropFirst())
var configPath = "/etc/mailkeeper/config.json"
if let i = args.firstIndex(of: "--config") {
    guard i + 1 < args.count else { FileHandle.standardError.write(Data(usage.utf8)); exit(2) }
    configPath = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
let modes: Set<String> = ["--once", "--check-config", "--secret-names"]
guard args.allSatisfy(modes.contains), args.count <= 1 else {
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}

let config: ServerConfig
do {
    config = try ServerConfig.load(from: URL(fileURLWithPath: configPath))
} catch {
    FileHandle.standardError.write(Data("mailkeeperd: \(configPath): \(error)\n".utf8))
    exit(2)
}

/// Serves on loopback until the process ends, and ends it when it cannot. Returns once the port is ours.
func serve(_ name: String, on address: (host: String, port: Int), maxBody: Int, idleSeconds: Int64, maxConnections: Int,
           _ handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) async {
    let (ready, bound) = AsyncStream.makeStream(of: Void.self)
    Task {
        do {
            try await HTTPServer.run(host: address.host, port: address.port, maxBody: maxBody, idle: .seconds(idleSeconds), maxConnections: maxConnections,
                                     bound: { print("\(name): lauscht auf \(address.host):\($0)"); bound.yield() }, handler: handler)
        } catch { FileHandle.standardError.write(Data("mailkeeperd: \(name): \(error)\n".utf8)) }
        _exit(2)  // as on SIGTERM: a write to an archive is complete or absent
    }
    for await _ in ready { break }
}

let accountCount = config.people.reduce(0) { $0 + $1.accounts.count }
let exportNote = config.paperless.map { p in
    ", Paperless \(p.mode.rawValue) für " + config.people.filter { $0.paperless != nil }.map(\.id).joined(separator: ", ")
        + (p.upload.map { u in " ab \(p.since ?? "?") nach \(u.baseURL?.host ?? "?")" + (u.sourceMailField.map { ", Feld \"\($0)\"" } ?? "") } ?? "")
} ?? ""

switch args.first {
case "--check-config":
    print("Konfiguration in Ordnung: \(config.people.count) Personen, \(accountCount) Konten\(exportNote)")
case "--secret-names":
    for person in config.people {
        for spec in person.accounts {
            let account = try spec.accountConfig()
            print("\(person.id)/\(spec.id): \(FileSecretBackend.fileName(for: CredentialStore.key(for: account)))")
        }
    }
default:
    let once = args.first == "--once"
    print("mailkeeperd: \(config.people.count) Personen, \(accountCount) Konten\(exportNote)"
          + (once ? ", ein Lauf" : ", alle \(config.intervalSeconds) s"))
    let trigger = RunTrigger()
    var admin: AdminState?
    var devices: DeviceStore?
    if let settings = config.access {
        do { devices = try DeviceStore(file: URL(fileURLWithPath: settings.devicesFile)) } catch {
            FileHandle.standardError.write(Data("mailkeeperd: access: \(error)\n".utf8))
            exit(2)
        }
    }
    if let settings = config.admin {
        // Anything wrong here ends the process: fetching with half a setup would hide it.
        do {
            let sealed = SealedSecretBackend(directory: URL(fileURLWithPath: settings.stateDirectory).appending(path: "secrets"),
                                             key: try SealedSecretBackend.loadKey(from: settings.keyFile))
            let secrets = ServerSecrets(mounted: URL(fileURLWithPath: config.secretsDirectory), sealed: sealed)
            let state = try AdminState(base: config, settings: settings, secrets: secrets) { print($0) }
            admin = state
            if !once, let address = MCPSettings.hostPort(settings.listen) {
                let token = FileManager.default.contents(atPath: settings.tokenFile).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let api = try AdminAPI(state: state, trigger: trigger, settings: settings,
                                       token: token.trimmingCharacters(in: .whitespacesAndNewlines), statusFile: config.statusFile,
                                       devices: devices) { print($0) }
                await serve("admin", on: address, maxBody: 256 << 10, idleSeconds: 120, maxConnections: 16) { await api.handle($0) }
            }
        } catch {
            FileHandle.standardError.write(Data("mailkeeperd: admin: \(error)\n".utf8))
            exit(2)
        }
    }
    // Like `admin`: a start that fails ends the process.
    if !once, let settings = config.access {
        guard let devices, let mcp = config.mcp, let web = mcp.web, let zone = TimeZone(identifier: mcp.timeZone),
              let address = MCPSettings.hostPort(settings.listen), let pagesAddress = MCPSettings.hostPort(settings.pagesListen) else {
            FileHandle.standardError.write(Data("mailkeeperd: access: needs listen, pagesListen, mcp.web and mcp.timeZone\n".utf8))
            exit(2)
        }
        do {
            let secret = FileManager.default.contents(atPath: web.proxySecretFile).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let pages = try DevicePages(store: devices, web: web, users: mcp.users, proxySecret: secret.trimmingCharacters(in: .whitespacesAndNewlines),
                                        timeZone: zone) { print($0) }
            let api = try AccessAPI(config: config, devices: devices, trigger: trigger) { print($0) }
            // Small answers for people who click: as the web view of a mail has it.
            await serve("devices", on: pagesAddress, maxBody: DevicePages.maxForm, idleSeconds: 60, maxConnections: 8) { await pages.handle($0) }
            // idle: nothing is read while an answer goes out, so this is also the time answers have on a slow
            // line. A copy asks for four pieces of 8 MiB at once: 270 s at 1 Mbit/s. Cut off there, it
            // would ask for the same four again, and never get any further.
            await serve("access", on: address, maxBody: AccessAPI.maxBody, idleSeconds: 900, maxConnections: 32) { await api.handle($0) }
        } catch {
            FileHandle.standardError.write(Data("mailkeeperd: access: \(error)\n".utf8))
            exit(2)
        }
    }
    var schedule = RunSchedule(interval: .seconds(config.intervalSeconds)), requested: Set<String>? = []
    while true {
        let only: Set<String>?
        switch schedule.next(now: .now, requested: requested) {
        case .wait(let time):
            await trigger.pause(time)
            requested = await trigger.takeRequest()
            continue
        case .all: only = nil
        case .only(let people): only = people
        }
        requested = []  // whoever asks during the run is asked about after the pause
        var clean = false
        do {
            // Read anew each run: what the app changed counts from the next one on.
            let current = try await admin?.effective() ?? config
            clean = await Daemon(config: current, secrets: admin?.secrets) { print($0) }.runOnce(only: only)
        } catch { print("mailkeeperd: Konfiguration: \(error)") }
        if once { exit(clean ? 0 : 1) }  // a smoke test or a job sees whether every account got through
    }
}
