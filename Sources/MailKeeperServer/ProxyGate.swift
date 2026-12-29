import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Proof that a request comes from the sign-in proxy, which sends a secret as the Basic password.
/// The listeners behind it are on loopback, which every container of the pod shares: without this
/// any of them could pass as anyone by setting the user header. Ask before believing any header.
public struct ProxyGate: Sendable {
    private let secretDigest: [UInt8]

    /// `secret`: at least 32 characters, without spaces or colons.
    public init(secret: String) throws {
        guard secret.count >= 32, !secret.contains(where: { $0.isWhitespace || $0 == ":" }) else {
            throw ConfigError("the proxy secret must be at least 32 characters, without spaces or colons")
        }
        secretDigest = Array(SHA256.hash(data: Data(secret.utf8)))
    }

    /// From its file (`mcp.web.proxySecretFile`). The error names the file, never what is in it.
    public static func secret(from file: String) throws -> String {
        guard let data = FileManager.default.contents(atPath: file) else { throw ConfigError("mcp.web: proxySecretFile (\(file)) cannot be read") }
        guard let text = String(data: data, encoding: .utf8) else { throw ConfigError("mcp.web: proxySecretFile (\(file)) is not text") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `Basic base64(<user>:<secret>)`; only the secret counts (the user part is the proxy's).
    /// Compared in constant time.
    public func authorized(_ authorization: String?) -> Bool {
        guard let authorization, authorization.count < 4_096 else { return false }
        let parts = authorization.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "basic",
              let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
              let colon = decoded.lastIndex(of: UInt8(ascii: ":")) else { return false }  // the secret has none
        let got = Array(SHA256.hash(data: decoded[decoded.index(after: colon)...]))
        var diff: UInt8 = 0
        for (a, b) in zip(got, secretDigest) { diff |= a ^ b }
        return diff == 0
    }
}
