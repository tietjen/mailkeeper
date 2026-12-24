import Foundation
import MailKeeperKit

/// What other export rules would change, before they are saved (ADR-0020): both decide the same
/// archive, nothing is written. Numbers only — which documents, the ledger says afterwards.
public struct ExportPreview: Codable, Sendable, Equatable {
    public struct Person: Codable, Sendable, Equatable {
        public var id: String
        /// Documents the next runs would hand over that the rules now in force would not, without
        /// those Paperless was given before.
        public var added = 0
        /// Documents that went by the rules now in force and would no longer. What Paperless has, it keeps.
        public var dropped = 0
        /// Messages not looked at: no usable copy, or too large to read beside a running fetch.
        public var unread = 0
        /// The archive or the upload record could not be read; the numbers say nothing.
        public var failed = false
    }

    public var people: [Person] = []
    /// False when the time ran out: the numbers then cover only the oldest part.
    public var complete = true

    static let budget: Duration = .seconds(20)
    /// Below the ledger's own limit: this runs while the daemon may be reading a large mail too.
    static let maxMessageBytes = 16 << 20

    init(now: ServerConfig, then: ServerConfig, budget: Duration = budget, log: (String) -> Void = { _ in }) {
        guard let old = now.paperless, let new = then.paperless else { return }
        let deadline = ContinuousClock.now.advanced(by: budget)
        for person in now.people {
            guard let mapping = person.paperless else { continue }
            var result = Person(id: person.id)
            // One person's damaged archive must not keep everybody's rules from being changed.
            do { try count(&result, person: person, mapping: mapping, old: old, new: new, deadline: deadline) } catch {
                log("admin: Vorschau für \(person.id): \(Daemon.clean(error))")
                result = Person(id: person.id, failed: true)
            }
            people.append(result)
        }
    }

    private mutating func count(_ result: inout Person, person: ServerConfig.Person, mapping: PaperlessPerson,
                                old: PaperlessExport, new: PaperlessExport, deadline: ContinuousClock.Instant) throws {
        let root = URL(fileURLWithPath: person.archive)
        // nothing fetched yet
        guard FileManager.default.fileExists(atPath: root.appending(path: "archive.json").path) else { return }
        let layout = try ArchiveLayout.openExisting(at: root)
        guard FileManager.default.fileExists(atPath: layout.indexURL.path) else { return }
        let reader = try ArchiveReader(layout: layout, readOnly: true), date = Date()
        let given = Set(try UploadStore.read(UploadStore.url(directory: old.ledgerDirectory, person: person.id), repair: false).map(\.sha256))
        let before = try AttachmentDecider(settings: old, person: mapping), after = try AttachmentDecider(settings: new, person: mapping)
        let matching = Set(try reader.attachmentMessages(rule: new.rule, since: try new.sinceDate(), now: date).filter(\.matchesRule).map(\.identity))
        var went = Set<String>(), goes = Set<String>()
        for message in try reader.attachmentMessages(rule: old.rule, since: try old.sinceDate(), now: date) {
            guard ContinuousClock.now < deadline else {
                complete = false
                break
            }
            guard message.size <= old.maxMessageBytes else { continue }  // no rule hands these over
            guard message.size <= Self.maxMessageBytes, layout.blobs.contains(message.primaryBlob),
                  let raw = try? layout.blobs.read(message.primaryBlob),
                  let opened = AttachmentDecider.Opened(raw, blob: message.primaryBlob) else {
                result.unread += 1
                continue
            }
            var other = message
            other.matchesRule = matching.contains(message.identity)
            _ = before.decide(message, opened: opened, uploaded: &went, now: date)
            _ = after.decide(other, opened: opened, uploaded: &goes, now: date)
        }
        result.added = goes.subtracting(went).subtracting(given).count
        result.dropped = went.subtracting(goes).count
    }
}
