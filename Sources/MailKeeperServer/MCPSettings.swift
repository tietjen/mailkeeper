import Foundation
import MailKeeperKit

/// mailkeeper-mcp (ADR-0017): the archive as an MCP connector. Lives in the server configuration
/// so people and archives are named once; `mailkeeperd` validates it and ignores it.
public struct MCPSettings: Decodable, Sendable, Equatable {
    /// The MCP listener — loopback only (`127.0.0.1:8000`): reachable through the Ziti sidecar,
    /// never through a cluster address, which would bypass the dial policy.
    public var listen: String
    /// `GET /healthz` for the kubelet, which cannot reach loopback (`0.0.0.0:8080`).
    public var health: String
    /// `Host` headers accepted (DNS rebinding), e.g. `mcp.mail.ziti:8727`.
    public var allowedHosts: [String]
    /// The register id the broker's assertion must name.
    public var audience: String
    /// The broker's keys (`…/.well-known/jwks.json`).
    public var jwksURL: String
    /// LLDAP user (the assertion's `user`) → person id. A user missing here is refused.
    public var users: [String: String]
    /// The direct path's bearer token (one line), and whom it acts as.
    public var directTokenFile: String
    public var directPerson: String
    /// Further direct tokens for machines (ADR-0017 Nachtrag 2026-11-29), e.g. the invoice
    /// reconciliation: each acts as one person and may call only the tools it lists.
    public var clients: [Client]
    /// Which day a mail belongs to for `date_from`/`date_to` (IANA name). The process must run in
    /// it (TZ), since the search language counts days in the process' zone.
    public var timeZone: String
    /// `summarize_correspondence`: LiteLLM only. Absent: the tool refuses with `ai_unavailable`.
    public var ai: AI?
    /// The web view of a mail (ADR-0018). Absent: no web listener, `deep_link` stays `mid:`.
    public var web: Web?

    /// The web view: a third listener on loopback, behind an oauth2-proxy sidecar (Keycloak).
    public struct Web: Decodable, Sendable, Equatable {
        /// Loopback only (`127.0.0.1:8090`): the proxy in the same pod is the only way in, and
        /// only through it is the user header trustworthy.
        public var listen: String
        /// The public name, without a port (`mail.dev.paranoidsecurity.de`): the `Host` the
        /// view accepts and the host of the links it hands out.
        public var host: String
        /// The header the proxy puts the LLDAP name in.
        public var userHeader: String
        /// The secret the proxy sends as Basic password: loopback is shared by every container of
        /// the pod, the header alone would let any of them pass as anyone.
        public var proxySecretFile: String
        /// Paperless' address for people (`https://paperless.dev.paranoidsecurity.de`): an
        /// attachment Paperless holds gets a link to its document (ADR-0019). Needs the paperless
        /// section, whose upload record says which document holds which file.
        public var paperlessURL: String?

        enum CodingKeys: String, CodingKey, CaseIterable { case listen, host, userHeader, proxySecretFile, paperlessURL }

        public init(listen: String = "127.0.0.1:8090", host: String, userHeader: String = "X-Forwarded-Preferred-Username",
                    proxySecretFile: String, paperlessURL: String? = nil) {
            self.listen = listen
            self.host = host
            self.userHeader = userHeader
            self.proxySecretFile = proxySecretFile
            self.paperlessURL = paperlessURL
        }

        /// `paperlessURL` without a trailing slash, if it is https://host[:port] and nothing else.
        public var paperlessBase: String? {
            guard let raw = paperlessURL, let u = URLComponents(string: raw), u.scheme?.lowercased() == "https",
                  let host = u.host, !host.isEmpty, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil,
                  u.path.isEmpty || u.path == "/" else { return nil }
            return "https://\(host.lowercased())" + (u.port.map { ":\($0)" } ?? "")
        }

        public init(from decoder: Decoder) throws {
            try requireKnownKeys(decoder, CodingKeys.self, in: "mcp.web")
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(listen: try c.decodeIfPresent(String.self, forKey: .listen) ?? "127.0.0.1:8090",
                      host: try c.decode(String.self, forKey: .host),
                      userHeader: try c.decodeIfPresent(String.self, forKey: .userHeader) ?? "X-Forwarded-Preferred-Username",
                      proxySecretFile: try c.decode(String.self, forKey: .proxySecretFile),
                      paperlessURL: try c.decodeIfPresent(String.self, forKey: .paperlessURL))
        }
    }

    public struct AI: Decodable, Sendable, Equatable {
        /// OpenAI-compatible base URL, e.g. `http://litellm.litellm:4000/v1`.
        public var url: String
        public var model: String
        public var keyFile: String?
        public var timeoutSeconds: Int

        enum CodingKeys: String, CodingKey, CaseIterable { case url, model, keyFile, timeoutSeconds }

        public init(url: String, model: String, keyFile: String? = nil, timeoutSeconds: Int = 180) {
            self.url = url
            self.model = model
            self.keyFile = keyFile
            self.timeoutSeconds = timeoutSeconds
        }

        public init(from decoder: Decoder) throws {
            try requireKnownKeys(decoder, CodingKeys.self, in: "mcp.ai")
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(url: try c.decode(String.self, forKey: .url), model: try c.decode(String.self, forKey: .model),
                      keyFile: try c.decodeIfPresent(String.self, forKey: .keyFile),
                      timeoutSeconds: try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 180)
        }
    }

    /// A machine on the direct path: its own token, one person, a tool allowlist.
    public struct Client: Decodable, Sendable, Equatable {
        public var name: String
        public var tokenFile: String
        public var person: String
        public var tools: [String]

        enum CodingKeys: String, CodingKey, CaseIterable { case name, tokenFile, person, tools }

        public init(name: String, tokenFile: String, person: String, tools: [String]) {
            self.name = name
            self.tokenFile = tokenFile
            self.person = person
            self.tools = tools
        }

        public init(from decoder: Decoder) throws {
            try requireKnownKeys(decoder, CodingKeys.self, in: "mcp.clients[]")
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(name: try c.decode(String.self, forKey: .name), tokenFile: try c.decode(String.self, forKey: .tokenFile),
                      person: try c.decode(String.self, forKey: .person), tools: try c.decode([String].self, forKey: .tools))
        }
    }

    /// The tools mailkeeper-mcp offers — a client may only list these (a test pins it to MailTools.all).
    public static let toolNames: Set<String> = ["search", "fetch", "list_persons", "mail_thread", "mail_attachments",
                                                "summarize_correspondence"]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case listen, health, allowedHosts, audience, jwksURL, users, directTokenFile, directPerson, clients, timeZone, ai, web
    }

    public init(listen: String = "127.0.0.1:8000", health: String = "0.0.0.0:8080", allowedHosts: [String], audience: String,
                jwksURL: String, users: [String: String], directTokenFile: String, directPerson: String,
                clients: [Client] = [], timeZone: String, ai: AI? = nil, web: Web? = nil) {
        self.listen = listen
        self.health = health
        self.allowedHosts = allowedHosts
        self.audience = audience
        self.jwksURL = jwksURL
        self.users = users
        self.directTokenFile = directTokenFile
        self.directPerson = directPerson
        self.clients = clients
        self.timeZone = timeZone
        self.ai = ai
        self.web = web
    }

    public init(from decoder: Decoder) throws {
        try requireKnownKeys(decoder, CodingKeys.self, in: "mcp")
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(listen: try c.decode(String.self, forKey: .listen), health: try c.decode(String.self, forKey: .health),
                  allowedHosts: try c.decode([String].self, forKey: .allowedHosts),
                  audience: try c.decode(String.self, forKey: .audience), jwksURL: try c.decode(String.self, forKey: .jwksURL),
                  users: try c.decode([String: String].self, forKey: .users),
                  directTokenFile: try c.decode(String.self, forKey: .directTokenFile),
                  directPerson: try c.decode(String.self, forKey: .directPerson),
                  clients: try c.decodeIfPresent([Client].self, forKey: .clients) ?? [],
                  timeZone: try c.decode(String.self, forKey: .timeZone), ai: try c.decodeIfPresent(AI.self, forKey: .ai),
                  web: try c.decodeIfPresent(Web.self, forKey: .web))
    }

    /// `host:port` or `[v6]:port`.
    public static func hostPort(_ text: String) -> (host: String, port: Int)? {
        let host: Substring, rest: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<close]
            rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
        } else {
            guard let colon = text.lastIndex(of: ":") else { return nil }
            host = text[..<colon]
            rest = text[colon...]
        }
        guard !host.isEmpty, let port = Int(rest.dropFirst()), (1...65535).contains(port) else { return nil }
        return (String(host), port)
    }

    func validate(people: [String]) throws {
        guard let listen = Self.hostPort(listen) else { throw ConfigError("mcp: listen must be host:port") }
        guard ["127.0.0.1", "::1"].contains(listen.host) else {
            throw ConfigError("mcp: listen must be loopback (127.0.0.1 or [::1]) — the Ziti sidecar is the only way in")
        }
        guard let health = Self.hostPort(health) else { throw ConfigError("mcp: health must be host:port") }
        // 0.0.0.0 includes loopback: the same port would collide
        guard health.port != listen.port else { throw ConfigError("mcp: health and listen need different ports") }
        guard !allowedHosts.isEmpty, allowedHosts.allSatisfy({ Self.hostPort($0) != nil && !$0.contains(where: \.isWhitespace) }) else {
            throw ConfigError("mcp: allowedHosts must list host:port names, e.g. mcp.mail.ziti:8727")
        }
        guard audience.range(of: #"^[a-z0-9][a-z0-9._-]{0,63}$"#, options: .regularExpression) != nil else {
            throw ConfigError("mcp: audience must be the register id (lower case)")
        }
        guard let jwks = URL(string: jwksURL), ["http", "https"].contains(jwks.scheme ?? ""), jwks.host() != nil else {
            throw ConfigError("mcp: jwksURL must be an http(s) URL")
        }
        guard !users.isEmpty else { throw ConfigError("mcp: users is empty — nobody could use the broker path") }
        for (user, person) in users {
            guard user.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
                throw ConfigError("mcp: user \"\(user)\" is no LLDAP name")
            }
            guard people.contains(person) else { throw ConfigError("mcp: user \(user) maps to \"\(person)\", who has no archive here") }
        }
        guard people.contains(directPerson) else { throw ConfigError("mcp: directPerson \"\(directPerson)\" has no archive here") }
        guard directTokenFile.hasPrefix("/") else { throw ConfigError("mcp: directTokenFile must be an absolute path") }
        var names = Set<String>(), tokenFiles: Set<String> = [directTokenFile]
        for client in clients {
            guard client.name.range(of: #"^[a-z0-9][a-z0-9-]{0,63}$"#, options: .regularExpression) != nil else {
                throw ConfigError("mcp: client name \"\(client.name)\" must be lower case letters, digits and -")
            }
            // the name stands in the log's user field: it must not pass for a person or an LLDAP user
            guard !people.contains(client.name), users[client.name] == nil else {
                throw ConfigError("mcp: client name \(client.name) is already a person or a broker user")
            }
            guard names.insert(client.name).inserted else { throw ConfigError("mcp: client \(client.name) is listed twice") }
            guard people.contains(client.person) else {
                throw ConfigError("mcp: client \(client.name) acts as \"\(client.person)\", who has no archive here")
            }
            guard client.tokenFile.hasPrefix("/") else { throw ConfigError("mcp: client \(client.name): tokenFile must be an absolute path") }
            // one file for two clients would make them one identity with two names
            guard tokenFiles.insert(client.tokenFile).inserted else {
                throw ConfigError("mcp: client \(client.name): tokenFile is already used by another token")
            }
            guard !client.tools.isEmpty else { throw ConfigError("mcp: client \(client.name) lists no tools") }
            let unknown = Set(client.tools).subtracting(Self.toolNames)
            guard unknown.isEmpty else {
                throw ConfigError("mcp: client \(client.name) lists unknown tools: \(unknown.sorted().joined(separator: ", "))")
            }
        }
        guard TimeZone(identifier: timeZone) != nil else { throw ConfigError("mcp: unknown timeZone \"\(timeZone)\"") }
        if let ai {
            guard let url = URL(string: ai.url), ["http", "https"].contains(url.scheme ?? ""), url.host() != nil else {
                throw ConfigError("mcp.ai: url must be an http(s) URL")
            }
            guard !ai.model.trimmingCharacters(in: .whitespaces).isEmpty else { throw ConfigError("mcp.ai: model is empty") }
            if let keyFile = ai.keyFile, !keyFile.hasPrefix("/") { throw ConfigError("mcp.ai: keyFile must be an absolute path") }
            guard (10...600).contains(ai.timeoutSeconds) else { throw ConfigError("mcp.ai: timeoutSeconds must be 10–600") }
        }
        if let web {
            guard let address = Self.hostPort(web.listen) else { throw ConfigError("mcp.web: listen must be host:port") }
            guard ["127.0.0.1", "::1"].contains(address.host) else {
                throw ConfigError("mcp.web: listen must be loopback — only the proxy in the pod may reach it, else the user header could be forged")
            }
            guard address.port != listen.port, address.port != health.port else {
                throw ConfigError("mcp.web: listen needs a port of its own (not the MCP or health port)")
            }
            guard web.host.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$"#,
                                 options: .regularExpression) != nil else {
                throw ConfigError("mcp.web: host must be a lower-case DNS name without port, e.g. mail.dev.paranoidsecurity.de")
            }
            guard web.userHeader.range(of: #"^[A-Za-z][A-Za-z0-9-]{0,63}$"#, options: .regularExpression) != nil,
                  !["host", "authorization", "cookie"].contains(web.userHeader.lowercased()) else {
                throw ConfigError("mcp.web: userHeader must be a header name such as X-Forwarded-Preferred-Username")
            }
            guard web.proxySecretFile.hasPrefix("/") else { throw ConfigError("mcp.web: proxySecretFile must be an absolute path") }
            if web.paperlessURL != nil, web.paperlessBase == nil {
                throw ConfigError("mcp.web: paperlessURL must be https://host[:port] without path, query or user")
            }
            guard web.proxySecretFile != directTokenFile, !clients.contains(where: { $0.tokenFile == web.proxySecretFile }) else {
                throw ConfigError("mcp.web: proxySecretFile must not be a token file of the MCP path")
            }
        }
    }

    /// Files that must not lie inside an archive.
    var files: [(String, String)] {
        [("mcp.directTokenFile", directTokenFile)] + clients.map { ("mcp.clients.\($0.name).tokenFile", $0.tokenFile) }
            + (ai?.keyFile.map { [("mcp.ai.keyFile", $0)] } ?? [])
            + (web.map { [("mcp.web.proxySecretFile", $0.proxySecretFile)] } ?? [])
    }
}
