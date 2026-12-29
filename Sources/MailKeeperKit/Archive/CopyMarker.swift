import Foundation

/// `copy.json`: the archive is a copy of one person's archive on a server. Only what the server
/// sends goes in; nothing is decided here, or the two would drift apart.
public struct CopyMarker: Codable, Sendable, Equatable {
    public var server: String
    public var person: String
    public var created: Date

    public init(server: String, person: String, created: Date) {
        self.server = server
        self.person = person
        self.created = created
    }
}

extension ArchiveLayout {
    private var copyMarkerURL: URL { root.appending(path: "copy.json") }

    /// nil: an ordinary archive. A marker that cannot be read is an error, never nil — a damaged
    /// copy must not turn writable.
    public func copyMarker() throws -> CopyMarker? {
        var st = stat()
        if lstat(copyMarkerURL.path, &st) != 0, errno == ENOENT { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = try? readFile(copyMarkerURL.path, limit: 1 << 16),
              let marker = try? decoder.decode(CopyMarker.self, from: data) else {
            throw ArchiveError.invalid(String(localized: "Die Datei copy.json ist nicht lesbar (\(copyMarkerURL.path)). MailKeeper öffnet das Archiv nicht, damit eine Kopie nicht geändert wird."))
        }
        return marker
    }

    /// A new copy, in a new or empty folder. An archive without journal files is accepted too:
    /// that is what a crash between writing `archive.json` and `copy.json` leaves.
    public static func createCopy(at root: URL, marker: CopyMarker) throws -> ArchiveLayout {
        let layout = try open(at: root, create: true)
        guard try !FileManager.default.subpathsOfDirectory(atPath: layout.journalURL.path).contains(where: { $0.hasSuffix(".jsonl") }) else {
            throw ArchiveError.invalid(String(localized: "Dieser Ordner enthält schon ein Archiv (\(root.path)). Eine Kopie braucht einen leeren Ordner."))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeDurably(try encoder.encode(marker), to: layout.copyMarkerURL)
        fsyncDirectory(root)
        return layout
    }

    /// Cuts the tie to the server: from the next opening on, an ordinary archive.
    public func detachCopy() throws {
        guard unlink(copyMarkerURL.path) == 0 || errno == ENOENT else {
            throw ArchiveError.io("unlink: \(String(cString: strerror(errno)))", path: copyMarkerURL.path)
        }
        fsyncDirectory(root)
    }
}
