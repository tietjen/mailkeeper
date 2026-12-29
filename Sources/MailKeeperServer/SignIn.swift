import Foundation
import MailKeeperHTTP

/// Who is asking, for the listeners behind the sign-in proxy: the web view of a mail and the
/// device pages. Two steps, because the web view answers a wrong method between them.
public struct SignIn: Sendable {
    /// `reason` is for the log, `title` and `message` for the page.
    public struct Failure: Error, Sendable, Equatable {
        public var status: Int
        public var reason: String
        public var title: String
        public var message: String
    }

    /// Lower case, without a port.
    public let host: String
    public let userHeader: String
    let users: [String: String]
    let gate: ProxyGate

    /// `users`: login → person (`mcp.users`).
    public init(host: String, userHeader: String, users: [String: String], proxySecret: String) throws {
        gate = try ProxyGate(secret: proxySecret)
        self.host = host.lowercased()
        self.userHeader = userHeader.lowercased()
        self.users = users
    }

    /// DNS rebinding and stray traffic: only the public name (the proxy passes the Host on).
    public func checkHost(_ request: HTTPRequest) throws(Failure) {
        guard let name = request.header("host")?.lowercased(), Self.stripPort(name) == host else {
            throw Failure(status: 421, reason: "bad_host", title: "Falscher Host", message: "Diese Adresse wird hier nicht bedient.")
        }
    }

    public func person(_ request: HTTPRequest) throws(Failure) -> (user: String, person: String) {
        // the proxy, not a neighbour on the pod's loopback: before any header is believed
        guard gate.authorized(request.header("authorization")) else {
            throw Failure(status: 401, reason: "proxy_secret", title: "Nicht angemeldet", message: "Die Anmeldung fehlt.")
        }
        // The proxy always sets the header; without it (or with a name we do not know) nobody is let in.
        guard let user = request.header(userHeader), user.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            throw Failure(status: 401, reason: "missing_user", title: "Nicht angemeldet", message: "Die Anmeldung fehlt.")
        }
        guard let person = users[user] else {
            throw Failure(status: 403, reason: "unknown_user", title: "Kein Archiv", message: "Für dein Konto gibt es hier kein Mail-Archiv.")
        }
        return (user, person)
    }

    static func stripPort(_ host: String) -> String {
        if host.hasPrefix("[") { return host }
        guard let colon = host.lastIndex(of: ":") else { return host }
        return String(host[..<colon])
    }
}
