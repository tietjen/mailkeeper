import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MailKeeperKit

/// The other end of `AccessAPI`: a device of one person, reading that person's archive. It speaks
/// HTTP and decides nothing (`ArchiveSync` does). What goes wrong is an `AdminClient.Failure`; a
/// server that speaks another version is an `ArchiveSync.Problem`.
public struct ArchiveClient: Sendable {
    /// What the person confirms: the code, on this page, until then.
    public struct Pairing: Sendable, Equatable {
        public var code: String
        public var url: URL
        public var expires: Date
    }

    public enum Standing: Sendable, Equatable {
        case approved(person: String)
        case pending
        /// Revoked, never asked for, or not approved in time.
        case refused
    }

    private let line: ServerLine
    private let digest: String

    public init?(address: URL, token: String) { self.init(address: address, token: token, idle: 60) }

    /// `idle`: see `ServerLine`. The largest answer has 8 MiB, over a slow line a minute or more.
    init?(address: URL, token: String, idle: TimeInterval) {
        guard let line = ServerLine(address: address, token: token, idle: idle) else { return nil }
        self.line = line
        digest = sha256Hex(Data(token.utf8))
    }

    public func close() { line.close() }

    /// 32 random bytes. The server only ever keeps their digest.
    public static func newToken() -> String {
        base64url(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    // MARK: The device

    /// Asks for approval. Again with the same token: the code before is void.
    public func requestDevice(name: String) async throws -> Pairing {
        // Not signed: the digest says enough about a token nobody approved yet.
        let (data, _) = try await line.send("POST", "/v1/devices", data: JSONEncoder().encode(["name": name, "tokenDigest": digest]), signed: false)
        let answer = try Self.decode(AccessAPI.Pairing.self, data)
        guard let url = URL(string: answer.url) else { throw AdminClient.Failure.notTheAPI }
        return Pairing(code: answer.code, url: url, expires: answer.expires)
    }

    public func standing() async throws -> Standing {
        do {
            let (data, response) = try await line.send("GET", "/v1/me")
            return response.statusCode == 202 ? .pending : .approved(person: try Self.decode(AccessAPI.Me.self, data).person)
        } catch AdminClient.Failure.refused(status: 401, _, _) { return .refused }
    }

    /// The device gives up its access. Already out is out, too.
    public func revokeSelf() async throws {
        do { _ = try await line.send("DELETE", "/v1/me") } catch AdminClient.Failure.refused(status: 401, _, _) {}
    }

    // MARK: The archive

    /// Checked as a whole before anyone judges a copy by it: a name that cannot be one, or a file
    /// listed twice, is no reason to doubt the journal that is here.
    public func manifest() async throws -> ArchiveManifest {
        let manifest = try Self.decode(ArchiveManifest.self, try await line.send("GET", "/v1/archive").data)
        guard manifest.messages >= 0, manifest.bytes >= 0, Set(manifest.files.map(\.name)).count == manifest.files.count,
              manifest.files.allSatisfy({ ArchiveWriter.isJournalFile($0.name) && $0.size >= 0 && BlobStore.isValidSHA($0.sha256) }) else {
            throw AdminClient.Failure.notTheAPI
        }
        return manifest
    }

    /// Whole lines of a journal file (`ArchiveManifest.File.name`) from `from` on; `sha`: of
    /// everything before, as it is here. 409 means that the server's file does not begin that way.
    public func journal(_ file: String, from: Int64, sha: String) async throws -> Data {
        let path = file.split(separator: "/", omittingEmptySubsequences: false).map { part in
            part.addingPercentEncoding(withAllowedCharacters: Self.unreserved) ?? ""
        }.joined(separator: "/")
        return try await line.send("GET", "/v1/journal/\(path)?from=\(from)&sha=\(sha)").data
    }

    /// A mail from `from` on, at most 8 MiB of it; `size`: of the whole mail, `identity`: which
    /// message it is, "" if the server did not say so in a way to be understood. `from` = `size` gives
    /// the last two alone. 404: the server does not have it.
    public func blob(_ sha: String, from: Int64) async throws -> (data: Data, size: Int64, identity: String) {
        let (data, response) = try await line.send("GET", "/v1/blobs/\(sha)?from=\(from)")
        guard let size = response.value(forHTTPHeaderField: "X-Mail-Size").flatMap({ Int64($0) }), size >= 0,
              let identity = response.value(forHTTPHeaderField: "X-Mail-Identity") else { throw AdminClient.Failure.notTheAPI }
        return (data, size, Self.text(base64url: identity) ?? "")
    }

    /// Asks the server to fetch this person's accounts now. It is noted, not done, when this returns.
    public func fetchNow() async throws { _ = try await line.send("POST", "/v1/fetch") }

    // MARK: Helpers

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private struct Version: Decodable { var protocolVersion: Int }

    /// The version first: another one may look different altogether.
    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard let version = try? JSONDecoder().decode(Version.self, from: data).protocolVersion else { throw AdminClient.Failure.notTheAPI }
        guard version >= ArchiveManifest.currentProtocol else { throw ArchiveSync.Problem.serverTooOld }
        guard version <= ArchiveManifest.currentProtocol else { throw ArchiveSync.Problem.appTooOld }
        do { return try ServerStatus.decoder.decode(type, from: data) } catch { throw AdminClient.Failure.notTheAPI }
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func text(base64url value: String) -> String? {
        var plain = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        plain += String(repeating: "=", count: (4 - plain.utf8.count % 4) % 4)
        return Data(base64Encoded: plain).flatMap { String(data: $0, encoding: .utf8) }
    }
}
