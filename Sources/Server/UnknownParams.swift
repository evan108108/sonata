import Foundation
import HTTPTypes

// Reporting for parameters a caller sent that the action doesn't declare.
//
// The action layer drops (HTTP) or never reads (MCP) a key it doesn't know, so
// a typo'd filter came back as 200 with ordinary rows, as if it had run:
// mem_recent with `afterr`, mem_patch with `append`. Nothing is rejected here;
// the caller is told, and each (action, key) pair is logged once.

struct UnknownParam: Equatable, Sendable {
    let key: String
    /// Nearest declared name, when one is close enough to be worth offering.
    let suggestion: String?
}

enum UnknownParams {
    static let headerName = HTTPField.Name("X-Sonata-Ignored-Params")!

    /// Supplied keys that aren't declared, in a stable order.
    static func find(supplied: some Sequence<String>, declared: [String]) -> [UnknownParam] {
        let known = Set(declared)
        return Set(supplied).subtracting(known).sorted().map {
            UnknownParam(key: $0, suggestion: nearest(to: $0, in: declared))
        }
    }

    /// The declared name `key` was most likely meant to be, or nil. A wrong
    /// suggestion is worse than none, so each rule is narrow: same name in
    /// another case style, a typo, whole words in common (taskId → id), or an
    /// abbreviation (query → q).
    static func nearest(to key: String, in declared: [String]) -> String? {
        let target = normalize(key)
        guard !target.isEmpty else { return nil }
        if let same = declared.first(where: { normalize($0) == target }) { return same }

        let byDistance = declared
            .map { (name: $0, distance: editDistance(target, normalize($0))) }
            .min { $0.distance < $1.distance }
        if let best = byDistance, best.distance <= min(3, target.count / 3) { return best.name }

        let keyWords = Set(words(key))
        if let shared = declared.first(where: {
            let w = Set(words($0))
            return !w.isEmpty && (w.isSubset(of: keyWords) || keyWords.isSubset(of: w))
        }) { return shared }

        return declared.first {
            let name = normalize($0)
            let (short, long) = name.count < target.count ? (name, target) : (target, name)
            return long.hasPrefix(short) && (short.count >= 3 || short == "q")
        }
    }

    /// Note appended to an MCP result, or nil when there's nothing to say.
    /// `forwarded`: the action proxies every argument to a plugin, so Sonata
    /// can't claim the key was ignored, only that the plugin doesn't list it.
    static func note(_ unknown: [UnknownParam], declared: [String], forwarded: Bool) -> String? {
        guard !unknown.isEmpty else { return nil }
        let lines = unknown.prefix(maxReported).map { param -> String in
            let key = sanitize(param.key)
            let hint: String
            if let suggestion = param.suggestion {
                hint = "did you mean '\(suggestion)'?"
            } else if declared.isEmpty {
                hint = "this tool takes no parameters"
            } else {
                hint = "accepted: \(declared.joined(separator: ", "))"
            }
            return forwarded
                ? "unknown parameter '\(key)' was passed to the plugin, which doesn't declare it and may ignore it (\(hint))"
                : "ignored unknown parameter '\(key)' (\(hint))"
        }
        return "[server note] " + lines.joined(separator: "\n[server note] ")
    }

    /// Value for `X-Sonata-Ignored-Params`: `afterr (did you mean after?), foo`.
    static func headerValue(_ unknown: [UnknownParam]) -> String? {
        guard !unknown.isEmpty else { return nil }
        return unknown.prefix(maxReported).map { param in
            let key = sanitize(param.key)
            return param.suggestion.map { "\(key) (did you mean \($0)?)" } ?? key
        }.joined(separator: ", ")
    }

    /// Keys come straight from the caller and end up in a header and a log
    /// line, so anything outside a plain identifier is replaced.
    static func sanitize(_ key: String) -> String {
        let safe = key.prefix(64).map { c -> Character in
            c.isASCII && (c.isLetter || c.isNumber || "_-.".contains(c)) ? c : "?"
        }
        return String(safe)
    }

    private static let maxReported = 20

    private static func normalize(_ name: String) -> String {
        name.lowercased().filter { $0 != "_" && $0 != "-" }
    }

    /// camelCase, snake_case and kebab-case names as lowercase words.
    private static func words(_ name: String) -> [String] {
        var out: [String] = []
        var current = ""
        for c in name {
            if c == "_" || c == "-" {
                if !current.isEmpty { out.append(current) }
                current = ""
            } else if c.isUppercase, let last = current.last, !last.isUppercase {
                out.append(current)
                current = String(c)
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out.map { $0.lowercased() }
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        // Bounded: an absurdly long key can't be a typo of a real name.
        guard a.count <= 64 else { return .max }
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let above = row[j]
                row[j] = min(above + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }
}

/// Remembers which (action, key) pairs were already logged by this process.
final class UnknownParamLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = Set<String>()
    private let write: @Sendable (String) -> Void
    /// Keys are caller-controlled; stop remembering (and logging) past this.
    private static let capacity = 2_000

    init(write: @escaping @Sendable (String) -> Void = { sonataFileLog($0) }) {
        self.write = write
    }

    func record(action: String, surface: String, unknown: [UnknownParam]) {
        for param in unknown {
            let key = UnknownParams.sanitize(param.key)
            lock.lock()
            let isNew = seen.count < Self.capacity && seen.insert("\(action)\u{0}\(key)").inserted
            lock.unlock()
            guard isNew else { continue }
            write("[unknown-param] action=\(action) key=\(key) nearest=\(param.suggestion ?? "none") via=\(surface)")
        }
    }
}
