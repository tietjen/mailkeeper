import Foundation
import MailKeeperKit

/// A device a person approved to read their archive. Only the digest of its token is kept.
public struct Device: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var person: String
    public var created: Date
    /// Written at most once an hour.
    public var lastUsed: Date?
    public var tokenDigest: String

    /// What lists show: everything but the digest.
    public struct Info: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var person: String
        public var created: Date
        public var lastUsed: Date?
    }

    var info: Info { Info(id: id, name: name, person: person, created: created, lastUsed: lastUsed) }
}

public enum DeviceError: Error, Equatable {
    case invalidName, invalidDigest, alreadyPaired, tooManyRequests, tooManyDevices, unknownCode
}

/// Who may read whose mail. A device asks with the digest of a token only it knows and gets a
/// short code; the person who signs in and confirms that code makes it theirs. Approved devices
/// are a file (0600), open requests live only in memory. A file that cannot be read or written is
/// an error, never an empty list.
public actor DeviceStore {
    public enum Standing: Sendable, Equatable { case approved(Device), pending, unknown }

    static let codeAlphabet = "BCDFGHJKLMNPQRSTVWXZ"  // no vowels: no words; no digits to mistake
    static let codeLife: TimeInterval = 300
    static let maxPending = 10
    static let maxDevices = 20

    private struct Request {
        var name: String
        var tokenDigest: String
        var expires: Date
    }

    private struct File: Codable {
        static let version = 1
        var v = File.version
        var devices: [Device]
    }

    private let file: URL
    private let now: @Sendable () -> Date
    private var approved: [Device] = []
    private var requests: [String: Request] = [:]

    public init(file: URL, now: @escaping @Sendable () -> Date = Date.init) throws {
        self.file = file
        self.now = now
        var found = stat()
        // Only "there is no such file" starts empty; lstat, so a dangling link is not that.
        if lstat(file.path, &found) != 0, errno == ENOENT {
            try createPrivateDirectory(file.deletingLastPathComponent())
            try Self.write([], to: file)  // a path that cannot be written shows at the start
            return
        }
        let stored = try? ServerStatus.decoder.decode(File.self, from: Data(contentsOf: file))
        guard let stored, stored.v == File.version else {
            throw ConfigError("\(file.path) is unreadable — restore it from the backup")
        }
        approved = stored.devices
    }

    public func request(name: String, tokenDigest: String) throws -> (code: String, expires: Date) {
        dropExpired()
        let digest = tokenDigest.lowercased()
        guard digest.utf8.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw DeviceError.invalidDigest }
        let line = DisplayText.safe(name).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // scalars too: one "character" can carry any number of combining marks
        let short = String(String.UnicodeScalarView(line.prefix(60).unicodeScalars.prefix(240)))
            .trimmingCharacters(in: .whitespaces)
        guard short.unicodeScalars.contains(where: Self.isVisible) else { throw DeviceError.invalidName }
        guard !approved.contains(where: { $0.tokenDigest == digest }) else { throw DeviceError.alreadyPaired }
        // One open request per token: two could be approved by two people.
        requests = requests.filter { $0.value.tokenDigest != digest }
        guard requests.count < Self.maxPending else { throw DeviceError.tooManyRequests }
        var code: String
        repeat { code = String((0..<8).map { _ in Self.codeAlphabet.randomElement()! }) } while requests[code] != nil
        let expires = second(now()).addingTimeInterval(Self.codeLife)
        requests[code] = Request(name: short, tokenDigest: digest, expires: expires)
        return (Self.shown(code), expires)
    }

    public func pending(code: String) -> (name: String, expires: Date)? {
        dropExpired()
        return requests[Self.typed(code)].map { ($0.name, $0.expires) }
    }

    /// Makes the device of exactly this code `person`'s. Nothing changes if it cannot be saved.
    public func approve(code: String, person: String) throws -> Device {
        dropExpired()
        let key = Self.typed(code)
        guard let request = requests[key] else { throw DeviceError.unknownCode }
        guard approved.filter({ $0.person == person }).count < Self.maxDevices else { throw DeviceError.tooManyDevices }
        let device = Device(id: UUID().uuidString.lowercased(), name: request.name, person: person, created: second(now()),
                            tokenDigest: request.tokenDigest)
        try save(approved + [device])
        requests[key] = nil
        return device
    }

    public func deny(code: String) {
        dropExpired()
        requests[Self.typed(code)] = nil
    }

    public func standing(token: String) throws -> Standing {
        dropExpired()
        let digest = sha256Hex(Data(token.utf8))
        if let i = approved.firstIndex(where: { Self.same($0.tokenDigest, digest) }) {
            let time = second(now())
            if approved[i].lastUsed.map({ time.timeIntervalSince($0) >= 3600 }) ?? true {
                var next = approved
                next[i].lastUsed = time
                try save(next)
            }
            return .approved(approved[i])
        }
        return requests.values.contains { Self.same($0.tokenDigest, digest) } ? .pending : .unknown
    }

    /// `person` nil: all of them (the admin's view).
    public func devices(person: String?) -> [Device] {
        dropExpired()
        return approved.filter { person == nil || $0.person == person }
    }

    /// `person` nil: whoever's it is. False: no such device of theirs.
    public func revoke(id: String, person: String?) throws -> Bool {
        dropExpired()
        let next = approved.filter { !($0.id == id && (person == nil || $0.person == person)) }
        guard next.count < approved.count else { return false }
        try save(next)
        return true
    }

    // MARK: Helpers

    private func save(_ next: [Device]) throws {
        try Self.write(next, to: file)
        approved = next
    }

    private static func write(_ devices: [Device], to file: URL) throws {
        try replaceDurably(try ServerStatus.encoder.encode(File(devices: devices)), at: file)
    }

    private func dropExpired() {
        let time = now()
        requests = requests.filter { $0.value.expires > time }
    }

    /// Whole seconds, as the file keeps them: a restart changes nothing.
    private func second(_ date: Date) -> Date { Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) }

    /// Leaves something to see on its own: no joiner, filler or lone accent.
    private static func isVisible(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .format, .control, .nonspacingMark, .enclosingMark, .spacingMark, .spaceSeparator, .lineSeparator, .paragraphSeparator: false
        default: !c.properties.isDefaultIgnorableCodePoint
        }
    }

    /// As typed by a person: hyphen, spaces and case do not matter.
    static func typed(_ code: String) -> String { code.uppercased().filter { $0 != "-" && !$0.isWhitespace } }

    static func shown(_ key: String) -> String { "\(key.prefix(4))-\(key.suffix(4))" }

    /// In constant time, like the admin's token.
    private static func same(_ a: String, _ b: String) -> Bool {
        guard a.utf8.count == b.utf8.count else { return false }
        return zip(a.utf8, b.utf8).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
