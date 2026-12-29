import Foundation

/// Where people's own devices read their archive. A second interface beside the admin API, with
/// tokens of its own: setting up is not reading (ADR-0020). Sign-in, host name and proxy secret
/// of the approval page come from `mcp.web`, the people behind the logins from `mcp.users` — a
/// second place for them would drift apart.
public struct AccessSettings: Decodable, Sendable, Equatable {
    /// Loopback only (`127.0.0.1:8110`): the Ziti sidecar and the sign-in proxy are the ways in.
    public var listen: String
    /// `Host` headers of the device API (DNS rebinding), e.g. `access.example.ziti:8729`.
    public var allowedHosts: [String]
    /// The approved devices, digests of their tokens only. Belongs in the backup.
    public var devicesFile: String

    enum CodingKeys: String, CodingKey, CaseIterable { case listen, allowedHosts, devicesFile }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "access")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listen = try c.decode(String.self, forKey: .listen)
        allowedHosts = try c.decode([String].self, forKey: .allowedHosts)
        devicesFile = try c.decode(String.self, forKey: .devicesFile)
    }

    func validate(config: ServerConfig) throws {
        guard let web = config.mcp?.web else {
            throw ConfigError("access: needs mcp.web — a person approves their device by signing in there")
        }
        guard let address = MCPSettings.hostPort(listen), ["127.0.0.1", "::1"].contains(address.host) else {
            throw ConfigError("access: listen must be loopback with a port (127.0.0.1:8110)")
        }
        let others = [config.mcp?.listen, config.mcp?.health, web.listen, config.admin?.listen]
            .compactMap { $0.flatMap(MCPSettings.hostPort)?.port }
        guard !others.contains(address.port) else { throw ConfigError("access: listen needs a port of its own") }
        let names = allowedHosts.compactMap { $0.contains(where: \.isWhitespace) ? nil : MCPSettings.hostPort($0)?.host }
        guard !allowedHosts.isEmpty, names.count == allowedHosts.count else {
            throw ConfigError("access: allowedHosts must list host:port names, e.g. access.example.ziti:8729")
        }
        // The listener tells the approval page and the device API apart by this name alone.
        let page = web.host.lowercased()
        guard !names.contains(where: { $0.lowercased() == page || $0.lowercased() == page + "." }) else {
            throw ConfigError("access: allowedHosts must not contain mcp.web.host (\(web.host))")
        }
        guard devicesFile.hasPrefix("/") else { throw ConfigError("access.devicesFile must be an absolute path") }
        let file = ServerConfig.components(devicesFile)
        // The admin API sweeps its secrets folder, and would take the list for a leftover.
        if let admin = config.admin {
            let secrets = ServerConfig.components(admin.stateDirectory) + ["secrets"]
            guard file != secrets, !ServerConfig.isInside(file, secrets) else {
                throw ConfigError("access.devicesFile must not lie in admin.stateDirectory/secrets")
            }
        }
        // One owner per folder, as for admin.stateDirectory.
        for (what, path) in [("secretsDirectory", config.secretsDirectory)]
            + (config.paperless.map { [("paperless.ledgerDirectory", $0.ledgerDirectory)] } ?? []) {
            let folder = ServerConfig.components(path)
            guard file != folder, !ServerConfig.isInside(file, folder) else {
                throw ConfigError("access.devicesFile must not lie in \(what)")
            }
        }
        // Writing the list must not destroy a token, a key or another state.
        let taken = [config.statusFile] + (config.mcp?.files.map(\.1) ?? [])
            + (config.admin.map { [$0.tokenFile, $0.keyFile, $0.stateDirectory + "/managed.json"] } ?? [])
            + [config.paperless?.upload?.tokenFile].compactMap { $0 }
        guard !taken.contains(where: { ServerConfig.components($0) == file }) else {
            throw ConfigError("access.devicesFile must be a file of its own")
        }
    }

    var files: [(String, String)] { [("access.devicesFile", devicesFile)] }
}
