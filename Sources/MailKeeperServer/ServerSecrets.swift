import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MailKeeperKit

/// Passwords set through the admin API (ADR-0020), one encrypted file per mailbox: AES-256-GCM
/// under a key that is mounted, not stored beside them — a copy of the volume or its backup
/// alone gives nothing away. The secret's own name is authenticated with it, so a file moved to
/// another mailbox' place does not open. A file that does not open throws; it never reads as
/// "no password".
public struct SealedSecretBackend: SecretBackend {
    static let magic = Data("MKS1".utf8)

    public let directory: URL
    /// The raw bytes: swift-crypto's `SymmetricKey` is not Sendable on Linux.
    private let key: Data

    public init(directory: URL, key: Data) {
        self.directory = directory
        self.key = key
    }

    /// The key file: 32 random bytes as base64 (`openssl rand -base64 32`), one line.
    public static func loadKey(from path: String) throws -> Data {
        guard let text = FileManager.default.contents(atPath: path).flatMap({ String(data: $0, encoding: .utf8) }),
              let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)), raw.count == 32 else {
            throw ConfigError("admin.keyFile must hold 32 bytes as base64")
        }
        guard Set(raw).count > 1 else { throw ConfigError("admin.keyFile holds no random key") }
        return raw
    }

    func url(for key: String) -> URL { directory.appending(path: sha256Hex(Data(key.utf8)) + ".sealed") }

    private static func context(_ key: String) -> Data { Data("mailkeeper-secret:1:\(key)".utf8) }

    public func write(_ secret: Data, key name: String, label: String, description: String) throws {
        let box = try AES.GCM.seal(secret, using: SymmetricKey(data: key), authenticating: Self.context(name))
        guard let combined = box.combined else { throw ConfigError("sealing a secret failed") }
        try createPrivateDirectory(directory)
        try replaceDurably(Self.magic + combined, at: url(for: name))
    }

    public func read(key name: String) throws -> Data? {
        let url = url(for: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard data.starts(with: Self.magic), let box = try? AES.GCM.SealedBox(combined: data.dropFirst(Self.magic.count)),
              let secret = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Self.context(name)) else {
            throw ConfigError("a stored password does not open — damaged, or admin.keyFile is not the key it was stored with")
        }
        return secret
    }

    public func exists(key name: String) throws -> Bool { FileManager.default.fileExists(atPath: url(for: name).path) }

    /// Files of mailboxes no account names (a crash between a change and its clean-up) and
    /// half-written ones. An old password must not come back with a mailbox added again.
    func sweep(keeping keys: Set<String>) {
        let keep = Set(keys.map { url(for: $0).lastPathComponent })
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".part") || (name.hasSuffix(".sealed") && !keep.contains(name)) {
            unlink(directory.appending(path: name).path)
        }
    }

    public func delete(key name: String) throws {
        let url = url(for: name)
        guard unlink(url.path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        fsyncDirectory(directory)
    }
}

/// Where the server finds a mailbox' password: one set through the admin API wins, the mounted
/// secret of the deployment is behind it. Without the admin API there is only the latter.
public struct ServerSecrets: SecretBackend {
    public enum Source: String, Codable, Sendable { case none, mounted, stored
        /// Stored, but it does not open: damaged, or the key was replaced. Setting it again helps.
        case unreadable
    }

    public let mounted: FileSecretBackend
    public let sealed: SealedSecretBackend?

    public init(mounted: URL, sealed: SealedSecretBackend? = nil) {
        self.mounted = FileSecretBackend(directory: mounted)
        self.sealed = sealed
    }

    public func write(_ secret: Data, key: String, label: String, description: String) throws {
        guard let sealed else { throw AccountError.readOnlySecretStore }
        try sealed.write(secret, key: key, label: label, description: description)
    }

    public func read(key: String) throws -> Data? {
        if let own = try sealed?.read(key: key) { return own }
        return hasMounted ? try mounted.read(key: key) : nil
    }

    /// Without the admin API a missing folder is a mistake of the deployment (it throws). With
    /// it, the deployment may well mount no passwords any more.
    private var hasMounted: Bool { sealed == nil || FileManager.default.fileExists(atPath: mounted.directory.path) }

    public func exists(key: String) throws -> Bool { try source(key: key) != .none }

    /// Only the stored one: the mounted secret belongs to the deployment.
    public func delete(key: String) throws {
        guard let sealed else { throw AccountError.readOnlySecretStore }
        try sealed.delete(key: key)
    }

    public func source(key: String) throws -> Source {
        if let sealed, try sealed.exists(key: key) { return (try? sealed.read(key: key)) == nil ? .unreadable : .stored }
        return try hasMounted && mounted.exists(key: key) ? .mounted : .none
    }

    /// When the password in use last changed (through the symbolic links of a mounted Kubernetes
    /// secret) — a new one ends a login backoff.
    public func modified(key: String) -> Date? {
        let url = (try? sealed?.exists(key: key)) == true
            ? sealed!.url(for: key) : mounted.directory.appending(path: FileSecretBackend.fileName(for: key))
        return (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.modificationDate] as? Date
    }
}

/// Complete or not at all: a new file (0600, fsync), then renamed over the old one. The name
/// (`.….part`) is one the archive's backup already leaves out.
func replaceDurably(_ data: Data, at url: URL) throws {
    let directory = url.deletingLastPathComponent()
    let staging = directory.appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString).part")
    do {
        try writeDurably(data, to: staging)
        guard rename(staging.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    } catch {
        unlink(staging.path)
        throw error
    }
    fsyncDirectory(directory)
}

func createPrivateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}
