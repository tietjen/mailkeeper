import Foundation

/// Where people's own devices read their archive. A second interface beside the admin API, with
/// tokens of its own: setting up is not reading (ADR-0020). The page where people approve a device has
/// a listener of its own. Its sign-in, host name and proxy secret come from `mcp.web`, the people behind the logins from `mcp.users` — a
/// second place for them would drift apart.
public struct AccessSettings: Decodable, Sendable, Equatable {
    /// The device API. Loopback only (`127.0.0.1:8110`): the Ziti sidecar is the way in.
    public var listen: String
    /// The approval page. Loopback only (`127.0.0.1:8111`): the sign-in proxy is the way in, and nothing
    /// else. The overlay forwards the port of `listen` as it is, and whoever calls writes the `Host` header:
    /// a page there could be reached without the proxy, and its secret would be all that is left.
    public var pagesListen: String
    /// `Host` headers of the device API (DNS rebinding), e.g. `access.example.ziti:8729`.
    public var allowedHosts: [String]
    /// The approved devices, digests of their tokens only. Belongs in the backup.
    public var devicesFile: String

    enum CodingKeys: String, CodingKey, CaseIterable { case listen, pagesListen, allowedHosts, devicesFile }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "access")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listen = try c.decode(String.self, forKey: .listen)
        pagesListen = try c.decode(String.self, forKey: .pagesListen)
        allowedHosts = try c.decode([String].self, forKey: .allowedHosts)
        devicesFile = try c.decode(String.self, forKey: .devicesFile)
    }

    func validate(config: ServerConfig) throws {
        guard let web = config.mcp?.web else {
            throw ConfigError("access: needs mcp.web — a person approves their device by signing in there")
        }
        var taken = [config.mcp?.listen, config.mcp?.health, web.listen, config.admin?.listen]
            .compactMap { $0.flatMap(MCPSettings.hostPort)?.port }
        for (key, value, example) in [("listen", listen, "127.0.0.1:8110"), ("pagesListen", pagesListen, "127.0.0.1:8111")] {
            guard let address = MCPSettings.hostPort(value), ["127.0.0.1", "::1"].contains(address.host) else {
                throw ConfigError("access: \(key) must be loopback with a port (\(example))")
            }
            guard !taken.contains(address.port) else { throw ConfigError("access: \(key) needs a port of its own") }
            taken.append(address.port)
        }
        let names = allowedHosts.compactMap { $0.contains(where: \.isWhitespace) ? nil : MCPSettings.hostPort($0)?.host }
        guard !allowedHosts.isEmpty, names.count == allowedHosts.count else {
            throw ConfigError("access: allowedHosts must list host:port names, e.g. access.example.ziti:8729")
        }
        // One name for both would send people's browsers to the device API.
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
        let others = [config.statusFile] + (config.mcp?.files.map(\.1) ?? [])
            + (config.admin.map { [$0.tokenFile, $0.keyFile, $0.stateDirectory + "/managed.json"] } ?? [])
            + [config.paperless?.upload?.tokenFile].compactMap { $0 }
        guard !others.contains(where: { ServerConfig.components($0) == file }) else {
            throw ConfigError("access.devicesFile must be a file of its own")
        }
    }

    var files: [(String, String)] { [("access.devicesFile", devicesFile)] }
}
