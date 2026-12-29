import Foundation
@testable import MailKeeperKit

/// What an index says about its archive, without row numbers: a copy must say the same as the
/// server's own index. The same file is in MailKeeperKitTests and MailKeeperServerTests (test targets
/// share no code).
///
/// Left out on purpose, because they already depend on the order in which mails are taken in (an
/// ordinary rebuild differs from the live index there, too): `first_seen`, and which file is the
/// primary one of a mail that exists in several versions. `last_seen` is not journalled when
/// nothing changed.
func facts(_ writer: ArchiveWriter) throws -> [String: [String]] {
    let db = try Database(path: writer.layout.indexURL.path)
    func rows(_ sql: String, _ columns: Int32) throws -> [String] {
        try db.query(sql) { r in (0..<columns).map { r.text($0) ?? "-" }.joined(separator: " | ") }.sorted()
    }
    return [
        "accounts": try rows("SELECT id, kind, display_name FROM accounts", 3),
        "messages": try rows("SELECT identity, trashed FROM messages", 2),
        "files": try rows("SELECT m.identity, b.sha256 FROM message_blobs b JOIN messages m ON m.id = b.message_id", 2),
        "locations": try rows("""
            SELECT m.identity, l.account_id, l.mailbox, l.uid_validity, l.uid, l.provider_id, l.internal_date, l.on_server, l.flags,
                   l.labels, l.sha256
            FROM locations l JOIN messages m ON m.id = l.message_id
            """, 11),
        "decisions": try rows("""
            SELECT m.identity, c.category, c.verdict FROM classifications c JOIN messages m ON m.id = c.message_id
            WHERE c.source = 'user' OR c.verdict IS NOT NULL
            """, 3),
        "placements": try rows("SELECT m.identity, p.account_id, p.mailbox, p.time FROM placements p JOIN messages m ON m.id = p.message_id", 4),
        // the content's JSON is written without a fixed order of its keys
        "memory": try db.query("SELECT id, kind, scope, subject, provenance, active, created, updated, content FROM memory_items") { r in
            let content = try JSONSerialization.jsonObject(with: Data((r.text(8) ?? "{}").utf8))
            let sorted = try JSONSerialization.data(withJSONObject: content, options: [.sortedKeys])
            return ((0..<8).map { r.text($0) ?? "-" } + [String(decoding: sorted, as: UTF8.self)]).joined(separator: " | ")
        }.sorted(),
        "tombstones": try rows("SELECT key, purged, who FROM tombstones", 3)
            + rows("SELECT account_id, mailbox, uid_validity, uid FROM tombstone_locations", 4),
        "roles": try rows("SELECT account_id, mailbox, roles FROM mailbox_roles", 3),
    ]
}
