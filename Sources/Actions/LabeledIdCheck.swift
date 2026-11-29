import Foundation
import GRDB

/// UNRESOLVED-ID GUARD for memory writes.
///
/// A memory that names "task 6bd1f5d4" where no such task exists was usually
/// written before its create call returned: the writer typed an id instead of
/// copying it from a tool output (d8ac934e on 11/14, replaced with the real
/// task 847b4a53; the 11/28 pre-create task id in 534c0b15). Each was caught
/// after the act, by a reader. This check names them at write time.
///
/// Advisory only. The write has already happened when this runs, and a
/// lookup failure yields no warning rather than an error.
///
/// Scope, deliberately narrow: only a lowercase 8–32 hex token directly after
/// one of `labels` is checked. Shas, message ids and other systems' uuids are
/// not labeled this way, and a hex token followed by `-` (a hyphenated uuid
/// such as a thread id) is skipped.
///
/// "trigger" was measured OUT before shipping (2026-11-29, read-only scan of
/// 689 non-hook memories from the previous 14 days). 335 labeled ids were
/// found, and 22 failed to resolve. 16 of the 22 were "trigger <id>" naming
/// calendar rows that were deleted after they fired or were resolved
/// ("Deleted hold trigger b96baece"), because calendar_delete removes the
/// row. A write-time check would flag every such mention. 2 more were worker
/// event ids labeled "task" ("task event 48816e06"), which is why workerEvents
/// is in `tables`. The remaining 4 in the narrowed set are ids from Scout's
/// own Sonata ("Scout task db5c2f9b"), which this machine cannot resolve.
enum LabeledIdCheck {
    /// Order matters: "mem_task" before "task", so the longer label wins.
    static let labels = ["mem_task", "task", "memory", "learning", "decision"]

    /// Tables whose `id` a labeled token may name. All hold lowercase hex ids
    /// (tasks also hold some hyphenated uuids, whose first 8 chars still match
    /// by prefix).
    static let tables = ["tasks", "memories", "calendarEvents", "workerEvents"]

    struct Mention: Equatable {
        let label: String
        let id: String
    }

    private static let regex: NSRegularExpression = {
        let alternation = labels.joined(separator: "|")
        // Labels match case-insensitively ("Task 847b4a53" at a sentence
        // start); the hex token's case is checked separately below.
        let pattern = "\\b(\(alternation))\\s+([0-9a-fA-F]{8,32})(?![0-9A-Za-z_-])"
        // The pattern is a constant built from fixed labels; it cannot fail to compile.
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Labeled ids in `texts`, first mention of each id only.
    static func mentions(in texts: [String?]) -> [Mention] {
        var seen = Set<String>()
        var found: [Mention] = []
        for case let text? in texts {
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let token = ns.substring(with: match.range(at: 2))
                // Only lowercase hex ids are ours; mixed or upper case is some
                // other system's identifier.
                guard token == token.lowercased(), !seen.contains(token) else { continue }
                seen.insert(token)
                let label = ns.substring(with: match.range(at: 1)).lowercased()
                found.append(Mention(label: label, id: token))
            }
        }
        return found
    }

    /// True when `id` is a prefix of (or equal to) some row id in `tables`.
    /// A range scan rather than LIKE, so the primary-key index is used:
    /// every lowercase hex id that starts with `id` sorts in [id, id + "g").
    static func resolves(_ db: Database, _ id: String) throws -> Bool {
        let upper = id + "g"
        for table in tables {
            let hit = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id >= ? AND id < ?)",
                arguments: [id, upper]
            ) ?? false
            if hit { return true }
        }
        return false
    }

    static func warning(for mention: Mention) -> String {
        "id \(mention.id) named as \(mention.label) does not resolve: written before its create call returned?"
    }

    /// One warning per labeled id in `texts` that names no row.
    static func warnings(_ db: Database, texts: [String?]) throws -> [String] {
        var out: [String] = []
        for mention in mentions(in: texts) where try !resolves(db, mention.id) {
            out.append(warning(for: mention))
        }
        return out
    }

    /// Fail-soft wrapper for the write handlers: a read error yields no warnings.
    static func warnings(_ pool: DatabasePool, texts: [String?]) async -> [String] {
        let mentioned = mentions(in: texts)
        guard !mentioned.isEmpty else { return [] }
        return (try? await pool.read { db in try warnings(db, texts: texts) }) ?? []
    }
}
