import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Who is asking, and whose archive they read (ADR-0017 §3).
public struct Principal: Sendable, Equatable {
    public enum Path: String, Sendable { case broker, direct }
    public var path: Path
    /// The LLDAP user (broker), the configured direct person, or a client's name.
    public var user: String
    /// The person whose archive is read — always the asker's own (a client's configured person).
    public var person: String
    public var runID: String?
    /// The tools this caller may use; nil = all (people). Set for clients (ADR-0017 Nachtrag 2026-11-29).
    public var tools: Set<String>?

    public init(path: Path, user: String, person: String, runID: String?, tools: Set<String>? = nil) {
        self.path = path
        self.user = user
        self.person = person
        self.runID = runID
        self.tools = tools
    }
}

/// A machine on the direct path: own token, one person, a tool allowlist.
public struct DirectClient: Sendable {
    public var name: String
    public var token: String
    public var person: String
    public var tools: Set<String>

    public init(name: String, token: String, person: String, tools: Set<String>) {
        self.name = name
        self.token = token
        self.person = person
        self.tools = tools
    }
}

/// Identity per path, fail-closed: an assertion wins; else a direct token; else nobody.
public struct IdentityResolver: Sendable {
    struct Entry: Sendable {
        let digest: [UInt8]
        let principal: Principal
    }

    let verifier: AssertionVerifier
    let users: [String: String]
    let direct: [Entry]

    public static let minimumTokenLength = 32

    public init(verifier: AssertionVerifier, users: [String: String], directToken: String, directPerson: String,
                clients: [DirectClient] = []) throws {
        var entries = [Entry]()
        var seen = Set<[UInt8]>()
        let tokens = [(directToken, Principal(path: .direct, user: directPerson, person: directPerson, runID: nil))]
            + clients.map { ($0.token, Principal(path: .direct, user: $0.name, person: $0.person, runID: nil, tools: $0.tools)) }
        for (token, principal) in tokens {
            // an empty secret is a master key: compare("", "") is true (klartext lesson)
            guard token.count >= Self.minimumTokenLength, !token.contains(where: \.isWhitespace) else {
                throw Refusal("misconfigured", "direct token of \(principal.user) shorter than \(Self.minimumTokenLength) characters or with whitespace")
            }
            let digest = Array(SHA256.hash(data: Data(token.utf8)))
            // the same token twice would make the first entry win silently — with the wider rights
            guard seen.insert(digest).inserted else {
                throw Refusal("misconfigured", "direct token of \(principal.user) is the same as another one")
            }
            if let tools = principal.tools, tools.isEmpty {
                throw Refusal("misconfigured", "client \(principal.user) may use no tool")
            }
            entries.append(Entry(digest: digest, principal: principal))
        }
        self.verifier = verifier
        self.users = users
        direct = entries
    }

    /// `assertion`: `params._meta.kastelain.assertion`; `authorization`: the HTTP header.
    public func resolve(assertion: JSONValue?, authorization: String?) async throws -> Principal {
        if let assertion, !assertion.isNull {
            let claims = try await verifier.verify(assertion)
            guard let person = users[claims.user] else {
                throw Refusal("unknown_user", "this user has no mail archive here")
            }
            return Principal(path: .broker, user: claims.user, person: person, runID: claims.runID)
        }
        if let authorization {
            let parts = authorization.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "bearer", !parts[1].isEmpty else {
                throw Refusal("unauthorized", "Authorization must be a bearer token")
            }
            let got = Array(SHA256.hash(data: Data(parts[1].utf8)))
            // every entry is compared, each without an early exit — the time does not tell which one matched
            var match: Principal?
            for entry in direct {
                var diff: UInt8 = 0
                for (a, b) in zip(got, entry.digest) { diff |= a ^ b }
                if diff == 0 { match = entry.principal }
            }
            guard let match else { throw Refusal("unauthorized", "bearer token not accepted") }
            return match
        }
        throw Refusal("missing_assertion", "this call identifies nobody: no broker assertion and no bearer token")
    }
}
