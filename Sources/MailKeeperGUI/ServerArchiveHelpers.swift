import Foundation
import MailKeeperKit
import MailKeeperServer

/// Where a copy lies, what its folder is called, and how it is deleted.
extension ServerArchiveModel {
    /// Beside a given archive, so that a test never comes near the real folder.
    nonisolated static func folder(environment: [String: String], isAvailable: Bool) -> URL {
        if isAvailable, let given = environment["MAILKEEPER_ARCHIVE"], !given.isEmpty {
            return URL(fileURLWithPath: (given as NSString).expandingTildeInPath).deletingLastPathComponent().appending(path: "ServerArchives")
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "MailKeeper/ServerArchives")
    }

    /// The same folder can come as /private/var/… (from a bookmark) and as /var/….
    nonisolated static func place(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    nonisolated static func port(_ address: URL) -> Int { address.port ?? (address.scheme == "https" ? 443 : 80) }

    /// `jan@access.example.ziti_8729`, whatever a server may call a person.
    nonisolated static func folderName(person: String, server: URL) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        func safe(_ text: String) -> String {
            // No name begins with a dot, or it would be hidden, or lead out of the folder.
            let parts = text.map { allowed.contains($0) ? $0 : "_" }, dots = parts.prefix { $0 == "." }.count
            return String(repeating: "_", count: dots) + String(parts.dropFirst(dots))
        }
        let host = (server.host() ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return "\(safe(person))@\(safe(host))_\(port(server))"
    }

    /// A new folder, or the copy of the same archive that is there already. Anything else stays as it is.
    nonisolated static func prepare(_ url: URL, marker: CopyMarker) throws {
        do {
            if let layout = try? ArchiveLayout.openExisting(at: url), let old = try layout.copyMarker(),
               old.server == marker.server, old.person == marker.person { return }
            _ = try ArchiveLayout.createCopy(at: url, marker: marker)
        } catch where FileManager.default.fileExists(atPath: url.path) {
            throw Problem(String(localized: "Unter „\(DisplayPath.tilde(url.path))“ liegt schon etwas anderes. Benenne den Ordner um und verbinde dich dann noch einmal."))
        }
    }

    /// A copy directly in the folder for copies, not a link to somewhere else.
    nonisolated static func mayDelete(_ root: URL, in folder: URL) -> Bool {
        let root = root.standardizedFileURL
        guard place(root.deletingLastPathComponent()) == place(folder),
              let kind = try? FileManager.default.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType, kind == .typeDirectory,
              let layout = try? ArchiveLayout.openExisting(at: root) else { return false }
        return (try? layout.copyMarker()) != nil
    }

    /// Out of the way first: half a copy must not be found under the name of a whole one.
    nonisolated static func delete(_ root: URL, in folder: URL) async throws {
        guard mayDelete(root, in: folder) else { return }
        try await Task.detached {
            let gone = folder.appending(path: deletedPrefix + UUID().uuidString)
            try FileManager.default.moveItem(at: root, to: gone)
            try FileManager.default.removeItem(at: gone)
        }.value
    }

    nonisolated static let deletedPrefix = ".deleted-"

    /// What a deletion left behind that the app did not live to finish: mails the person believes gone.
    nonisolated static func sweep(_ folder: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(deletedPrefix) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }
}

/// The status line of a copy: never an old state as if it were the current one.
struct CopyStanding {
    static func line(accounts: [ArchiveManifest.Account], lastPass: Date?, missing: Int, progress: ArchiveSync.Progress?, unreachable: Bool,
                     now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        if let progress {
            let number = IntegerFormatStyle<Int>.number.locale(locale)
            return String(localized: "Lädt \(progress.loaded.formatted(number)) von \(progress.total.formatted(number)) Mails")
        }
        let stand = stand(accounts, lastPass).map { text($0, now: now, calendar: calendar, locale: locale) }
        // Mails the server cannot deliver, however fresh the rest is.
        let holes = missing > 1 ? [String(localized: "\(missing.formatted(IntegerFormatStyle<Int>.number.locale(locale))) Mails fehlen")]
            : missing == 1 ? [String(localized: "1 Mail fehlt")] : []
        if unreachable {
            let begin = stand.map { String(localized: "Server nicht erreichbar, Stand \($0)") } ?? String(localized: "Server nicht erreichbar")
            return ([begin] + holes).joined(separator: " · ")
        }
        guard lastPass != nil else { return String(localized: "Noch kein Abgleich mit dem Server") }
        var parts = [stand.map { String(localized: "Stand \($0)") } ?? String(localized: "Noch kein Abruf auf dem Server")] + holes
        guard stand != nil else { return parts.joined(separator: " · ") }
        let failing = accounts.filter(\.failing).count, never = accounts.filter { !$0.failing && $0.lastSuccess == nil }.count
        if failing == 1 { parts.append(String(localized: "1 Konto wird nicht abgerufen")) }
        if failing > 1 { parts.append(String(localized: "\(failing) Konten werden nicht abgerufen")) }
        if never == 1 { parts.append(String(localized: "1 Konto noch nie abgerufen")) }
        if never > 1 { parts.append(String(localized: "\(never) Konten noch nie abgerufen")) }
        return parts.joined(separator: " · ")
    }

    /// The older of the last pass and the oldest fetch among the accounts that work.
    private static func stand(_ accounts: [ArchiveManifest.Account], _ lastPass: Date?) -> Date? {
        guard let lastPass else { return nil }
        let working = accounts.filter { !$0.failing }.compactMap(\.lastSuccess).min()
        return (working ?? accounts.compactMap(\.lastSuccess).min()).map { min($0, lastPass) }
    }

    private static func text(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: calendar.isDate(date, inSameDayAs: now) ? .omitted : .numeric, time: .shortened, locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }
}

/// Lets one through, then none until the pause is over.
struct Throttle: Sendable {
    let pause: Duration
    private var next: ContinuousClock.Instant?

    init(every pause: Duration) { self.pause = pause }

    mutating func lets(_ now: ContinuousClock.Instant) -> Bool {
        if let next, now < next { return false }
        next = now + pause
        return true
    }
}
