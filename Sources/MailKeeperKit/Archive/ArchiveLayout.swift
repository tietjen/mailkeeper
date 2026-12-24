#if canImport(DiskArbitration)
import DiskArbitration
#endif
import Foundation

/// The on-disk archive (ADR-0001):
///
///     <root>/archive.json      format marker
///     <root>/blobs/aa/<sha256>.eml      format 2 (ADR-0021); format 1: blobs/aa/bb/<sha256>.eml
///     <root>/journal/<account>/<yyyy-mm>.jsonl
///     <root>/index.sqlite      rebuildable projection
///     <root>/tmp/              staging for atomic writes
///     <root>/.lock             held by the one writing process
public struct ArchiveLayout: Sendable {
    /// What new archives get. Older ones keep the format they were created with.
    public static let formatVersion = 2

    public let root: URL
    /// The archive's own format, from its marker.
    public let format: Int
    public var blobsURL: URL { root.appending(path: "blobs", directoryHint: .isDirectory) }
    public var journalURL: URL { root.appending(path: "journal", directoryHint: .isDirectory) }
    public var tmpURL: URL { root.appending(path: "tmp", directoryHint: .isDirectory) }
    public var indexURL: URL { root.appending(path: "index.sqlite") }
    var lockURL: URL { root.appending(path: ".lock") }

    public var blobs: BlobStore { BlobStore(root: blobsURL, tmp: tmpURL, nested: format < 2) }

    private struct Marker: Codable {
        var format: Int
        var created: Double
        var app: String
    }

    private static func markerURL(_ root: URL) -> URL { root.appending(path: "archive.json") }

    private static func existing(marker: Data, root: URL) throws -> ArchiveLayout {
        guard let marker = try? JSONDecoder().decode(Marker.self, from: marker) else {
            throw ArchiveError.notAnArchive(path: root.path)
        }
        guard marker.format <= formatVersion else { throw ArchiveError.unsupportedFormat(marker.format) }
        let layout = ArchiveLayout(root: root, format: marker.format)
        guard layout.blobs.matchesDisk() else { throw ArchiveError.layoutMismatch(path: root.path) }
        return layout
    }

    /// An existing archive, opened without touching it: reads the marker and checks the format,
    /// creates no folder and changes no mode (a reader beside the writer, ADR-0017; `open`
    /// tightens and creates what it owns, which a read-only reader must not).
    public static func openExisting(at root: URL) throws -> ArchiveLayout {
        guard let data = try? Data(contentsOf: markerURL(root)) else { throw ArchiveError.notAnArchive(path: root.path) }
        return try existing(marker: data, root: root)
    }

    /// Opens an archive, creating it when `create` is set and the folder holds no archive yet.
    public static func open(at root: URL, create: Bool) throws -> ArchiveLayout {
        let layout: ArchiveLayout
        let fm = FileManager.default
        if let data = try? Data(contentsOf: markerURL(root)) {
            layout = try existing(marker: data, root: root)
        } else {
            guard create else { throw ArchiveError.notAnArchive(path: root.path) }
            // Refuse to turn an unrelated, non-empty folder into an archive.
            let existing = (try? fm.contentsOfDirectory(atPath: root.path))?.filter { !$0.hasPrefix(".") } ?? []
            guard existing.isEmpty else { throw ArchiveError.notAnArchive(path: root.path) }
            try makePrivateDirectory(root)
            let marker = Marker(format: formatVersion, created: Date().timeIntervalSince1970, app: "MailKeeper")
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try writeDurably(try enc.encode(marker), to: markerURL(root))
            fsyncDirectory(root)  // the marker says where the mails are: durable before the first one
            layout = ArchiveLayout(root: root, format: formatVersion)
        }
        for dir in [layout.root, layout.blobsURL, layout.journalURL, layout.tmpURL] {
            try makePrivateDirectory(dir)
            // createDirectory does not apply attributes to an existing folder (e.g. one chosen in
            // the open panel); tighten what we own, ignore file systems without permissions.
            if let owner = (try? fm.attributesOfItem(atPath: dir.path))?[.ownerAccountID] as? NSNumber,
               owner.uint32Value == getuid() {
                chmod(dir.path, 0o700)
            }
        }
        return layout
    }

    /// Drops leftovers of interrupted blob writes. Only the lock holder may call this: another
    /// process' staging files would be destroyed mid-write.
    func removeTemporaryFiles() {
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(at: tmpURL, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: item)
        }
    }

    /// Whether the archive's volume is encrypted (FileVault/APFS encryption). nil = unknown.
    /// DiskArbitration knows FileVault on Apple-silicon internal storage, where
    /// `volumeIsEncryptedKey` says false; it only answers for the mount point, hence statfs.
    /// On Linux unknown (nil): encryption at rest is the volume's business there (Longhorn, LUKS).
    public var volumeIsEncrypted: Bool? {
        #if canImport(DiskArbitration)
        var st = statfs()
        if statfs(root.path, &st) == 0 {
            let mountPoint = withUnsafeBytes(of: st.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if let session = DASessionCreate(kCFAllocatorDefault),
               let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: mountPoint) as CFURL),
               let description = DADiskCopyDescription(disk) as? [String: Any],
               let encrypted = description[kDADiskDescriptionMediaEncryptedKey as String] as? Bool {
                return encrypted
            }
        }
        // Without DiskArbitration only a "yes" is trustworthy (see above).
        return (try? root.resourceValues(forKeys: [.volumeIsEncryptedKey]))?.volumeIsEncrypted == true ? true : nil
        #else
        return nil
        #endif
    }
}

/// Exclusive advisory lock (flock) on `<root>/.lock` for the writing process. Released when the
/// object is deallocated or the process exits.
public final class ArchiveLock: Sendable {
    private let fd: Int32

    public init(_ layout: ArchiveLayout) throws {
        let fd = open(layout.lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArchiveError.io("lock open", path: layout.lockURL.path) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ArchiveError.locked(path: layout.root.path)
        }
        self.fd = fd
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
