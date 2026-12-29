import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import MailKeeperKit

/// `GET /v1/archive`: what a copy of a person's archive has to hold. Also what the app decodes.
public struct ArchiveManifest: Codable, Sendable, Equatable {
    public static let currentProtocol = 1

    /// A journal file up to its last complete line.
    public struct File: Codable, Sendable, Equatable {
        /// `<account>/<yyyy-mm>.jsonl`
        public var name: String
        public var size: Int64
        public var sha256: String
    }

    public struct Account: Codable, Sendable, Equatable {
        public var id: String
        public var running: Bool
        /// The last fetch had an error. Its text stays here: it may quote a mail server.
        public var failing: Bool
        public var lastSuccess: Date?
    }

    public var protocolVersion: Int
    public var person: String
    public var files: [File]
    /// All of them, those in the archive's trash as well: a copy holds them too.
    public var messages: Int
    public var bytes: Int64
    /// account → mailbox → roles
    public var roles: [String: [String: [String]]]
    public var accounts: [Account]
}

/// One person's archive, read for their devices while `mailkeeperd` writes it. Only ever a
/// piece of a file is in memory. The index is asked on this actor (a reader is confined to one
/// thread); pieces of files are read outside of it, several at a time.
actor ArchiveFeed {
    enum Refusal: Error, Equatable {
        /// Not in this archive — whatever the reason, the answer is the same.
        case unknown
        /// The caller's beginning of a journal file is not the one here.
        case diverged
        /// An offset no copy would ask for.
        case offset
        /// A journal line longer than any answer may be.
        case lineTooLong
        /// A file became shorter while it was read.
        case changed
    }

    struct Contents: Sendable {
        var files: [ArchiveManifest.File]
        var messages: Int
        var bytes: Int64
        var roles: [String: [String: [String]]]
    }

    static let maxPiece: Int64 = 4 << 20
    /// No answer is longer: a piece of a mail, or a journal line that does not fit into `maxPiece`.
    static let maxAnswer: Int64 = 8 << 20

    private let root: URL
    private var reader: ArchiveReader?
    private var hashes: [String: (stamp: OpenFile.Stamp, file: ArchiveManifest.File)] = [:]

    init(archive root: URL) { self.root = root }

    func contents() throws -> Contents {
        try read { reader in
            var fresh: [String: (stamp: OpenFile.Stamp, file: ArchiveManifest.File)] = [:]
            var files: [ArchiveManifest.File] = []
            for name in try Self.journalFiles(reader.layout) {
                guard let open = try OpenFile(reader.layout.journalURL.appending(path: name)) else { throw Refusal.changed }
                let file: ArchiveManifest.File
                if let known = hashes[name], known.stamp == open.stamp {
                    file = known.file
                } else {
                    let size = try open.wholeLines()
                    file = .init(name: name, size: size, sha256: try open.sha256(first: size))
                }
                // Appended to meanwhile: right for this answer, but nothing to remember.
                if try open.now() == open.stamp { fresh[name] = (open.stamp, file) }
                if file.size > 0 { files.append(file) }
            }
            hashes = fresh
            let stats = try reader.stats()
            return Contents(files: files, messages: stats.messages + stats.trashed, bytes: stats.blobBytes, roles: try reader.mailboxRoles())
        }
    }

    /// Whole lines from `offset` on; empty at the end. `sha`: of everything before, as the caller has it.
    nonisolated func journal(account: String, file: String, from offset: Int64, sha: String) async throws -> Data {
        let layout = try await layout()
        // Compared with what is there, never made into a path.
        guard let name = try Self.journalFiles(layout).first(where: { $0 == "\(account)/\(file)" }),
              let open = try OpenFile(layout.journalURL.appending(path: name)) else { throw Refusal.unknown }
        let end = try open.wholeLines()
        guard offset <= end, try open.sha256(first: offset) == sha else { throw Refusal.diverged }
        guard try offset == 0 || open.read(at: offset - 1, count: 1).last == UInt8(ascii: "\n") else { throw Refusal.offset }
        guard offset < end else { return Data() }
        var piece = try open.read(at: offset, count: min(end - offset, Self.maxPiece))
        if let last = piece.lastIndex(of: UInt8(ascii: "\n")) {
            piece.removeSubrange((last + 1)...)
            return piece
        }
        // A long line (an identity can have a million characters) comes alone: the journal only
        // grows, so refused once it would stop every copy for good.
        let known = Int64(piece.count)
        let more = try open.read(at: offset + known, count: min(end - offset, Self.maxAnswer) - known)
        guard let first = more.firstIndex(of: UInt8(ascii: "\n")) else { throw Refusal.lineTooLong }
        piece.append(more[...first])
        return piece
    }

    /// A piece of a mail, its size and which message it is — as the index says, not worked out
    /// from the mail: two mails can share a Message-ID.
    nonisolated func blob(_ sha: String, from offset: Int64) async throws -> (data: Data, size: Int64, identity: String) {
        guard let (url, identity) = try await locate(sha), let open = try OpenFile(url) else { throw Refusal.unknown }
        guard offset <= open.stamp.size else { throw Refusal.offset }
        return (try open.read(at: offset, count: min(open.stamp.size - offset, Self.maxAnswer)), open.stamp.size, identity)
    }

    // MARK: Helpers

    private func layout() throws -> ArchiveLayout { try read(\.layout) }

    private func locate(_ sha: String) throws -> (url: URL, identity: String)? {
        try read { reader in
            guard BlobStore.isValidSHA(sha), let identity = try reader.identity(ofBlob: sha) else { return nil }
            return (reader.layout.blobs.url(for: sha), identity)
        }
    }

    private func read<T>(_ body: (ArchiveReader) throws -> T) throws -> T {
        do {
            let reader = try reader ?? ArchiveReader(layout: ArchiveLayout.openExisting(at: root), readOnly: true)
            self.reader = reader
            return try body(reader)
        } catch {
            reader = nil  // a broken connection is not kept
            throw error
        }
    }

    /// A folder that cannot be read is an error: left out, its files would look deleted, and a
    /// copy would start over.
    private static func journalFiles(_ layout: ArchiveLayout) throws -> [String] {
        let fm = FileManager.default
        return try fm.contentsOfDirectory(atPath: layout.journalURL.path).flatMap { folder -> [String] in
            let path = layout.journalURL.appending(path: folder).path
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return [] }
            return try fm.contentsOfDirectory(atPath: path).map { "\(folder)/\($0)" }.filter(ArchiveWriter.isJournalFile)
        }.sorted()
    }
}

/// One file, everything about it through one descriptor: replaced meanwhile, it is still the same
/// file. Journal files are appended to while they are read; only what was there at the start counts.
private final class OpenFile {
    struct Stamp: Equatable {
        var inode: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int
    }

    let stamp: Stamp
    private let fd: Int32

    /// Nil: there is no such file.
    init?(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.fd = fd
        do { stamp = try Self.stamp(fd) } catch {
            close(fd)
            throw error
        }
    }

    deinit { close(fd) }

    func now() throws -> Stamp { try Self.stamp(fd) }

    private static func stamp(_ fd: Int32) throws -> Stamp {
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EIO) }
        #if canImport(Darwin)
        let time = st.st_mtimespec
        #else
        let time = st.st_mtim
        #endif
        return Stamp(inode: UInt64(st.st_ino), size: Int64(st.st_size), seconds: Int(time.tv_sec), nanoseconds: Int(time.tv_nsec))
    }

    func read(at offset: Int64, count: Int64) throws -> Data {
        var data = Data(count: Int(count))
        try data.withUnsafeMutableBytes { try fill($0, at: offset) }
        return data
    }

    /// Up to and with the last newline.
    func wholeLines() throws -> Int64 {
        var end = stamp.size
        while end > 0 {
            let start = max(0, end - 64 << 10)
            let chunk = try read(at: start, count: end - start)
            if let last = chunk.lastIndex(of: UInt8(ascii: "\n")) { return start + Int64(last) + 1 }
            end = start
        }
        return 0
    }

    func sha256(first count: Int64) throws -> String {
        var hasher = SHA256(), done: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: Int(min(count, 1 << 20)))
        while done < count {
            let next = Int(min(count - done, Int64(buffer.count)))
            try buffer.withUnsafeMutableBytes { raw in
                let part = UnsafeMutableRawBufferPointer(rebasing: raw[0..<next])
                try fill(part, at: done)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(part))
            }
            done += Int64(next)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < buffer.count {
            let n = pread(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard n > 0 else { throw ArchiveFeed.Refusal.changed }
            done += n
        }
    }
}
