import Foundation
import MailKeeperKit

/// The admin API (ADR-0020): how MailKeeper.app sets the server up. The deployment keeps what
/// names machines, paths and people; accounts and export rules move into `stateDirectory`.
public struct AdminSettings: Decodable, Sendable, Equatable {
    /// Loopback only (`127.0.0.1:8100`): the Ziti sidecar is the way in, its dial policy the
    /// first gate, the token the second (every container of the pod shares loopback).
    public var listen: String
    /// `Host` headers accepted (DNS rebinding), e.g. `admin.example.ziti:8728`.
    public var allowedHosts: [String]
    /// The bearer token (one line, at least 32 characters).
    public var tokenFile: String
    /// The key passwords are encrypted with (32 bytes, base64).
    public var keyFile: String
    /// `managed.json` and the encrypted passwords. Part of the backup, unlike the key.
    public var stateDirectory: String

    enum CodingKeys: String, CodingKey, CaseIterable { case listen, allowedHosts, tokenFile, keyFile, stateDirectory }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "admin")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listen = try c.decode(String.self, forKey: .listen)
        allowedHosts = try c.decode([String].self, forKey: .allowedHosts)
        tokenFile = try c.decode(String.self, forKey: .tokenFile)
        keyFile = try c.decode(String.self, forKey: .keyFile)
        stateDirectory = try c.decode(String.self, forKey: .stateDirectory)
    }

    func validate(config: ServerConfig) throws {
        guard let address = MCPSettings.hostPort(listen), ["127.0.0.1", "::1"].contains(address.host) else {
            throw ConfigError("admin: listen must be loopback with a port (127.0.0.1:8100) — the Ziti sidecar is the only way in")
        }
        let others = [config.mcp?.listen, config.mcp?.health, config.mcp?.web?.listen].compactMap { $0.flatMap(MCPSettings.hostPort)?.port }
        guard !others.contains(address.port) else { throw ConfigError("admin: listen needs a port of its own") }
        guard !allowedHosts.isEmpty, allowedHosts.allSatisfy({ MCPSettings.hostPort($0) != nil && !$0.contains(where: \.isWhitespace) }) else {
            throw ConfigError("admin: allowedHosts must list host:port names, e.g. admin.example.ziti:8728")
        }
        for (what, path) in files where !path.hasPrefix("/") { throw ConfigError("\(what) must be an absolute path") }
        guard !ServerConfig.components(stateDirectory).isEmpty else { throw ConfigError("admin: stateDirectory cannot be the root folder") }
        // One token for reading mail and for changing the server would make the two rights one.
        let used = (config.mcp?.files.map(\.1) ?? []) + [config.paperless?.upload?.tokenFile].compactMap { $0 }
        guard tokenFile != keyFile, !used.contains(tokenFile), !used.contains(keyFile) else {
            throw ConfigError("admin: tokenFile and keyFile must be files of their own")
        }
        // Two owners in one folder: the sweep of one could meet the files of the other.
        for (what, path) in [("secretsDirectory", config.secretsDirectory)] + (config.paperless.map { [("paperless.ledgerDirectory", $0.ledgerDirectory)] } ?? [])
            + config.people.map({ ("the archive of \($0.id)", $0.archive) }) {
            let a = ServerConfig.components(stateDirectory), b = ServerConfig.components(path)
            guard a != b, !ServerConfig.isInside(a, b), !ServerConfig.isInside(b, a) else {
                throw ConfigError("admin: stateDirectory and \(what) must not lie inside each other")
            }
        }
        // The key beside what it protects would travel with every backup.
        let state = ServerConfig.components(stateDirectory)
        for (what, path) in [("tokenFile", tokenFile), ("keyFile", keyFile)] where ServerConfig.isInside(ServerConfig.components(path), state) {
            throw ConfigError("admin: \(what) must not lie inside stateDirectory")
        }
    }

    var files: [(String, String)] {
        [("admin.tokenFile", tokenFile), ("admin.keyFile", keyFile), ("admin.stateDirectory", stateDirectory)]
    }
}
