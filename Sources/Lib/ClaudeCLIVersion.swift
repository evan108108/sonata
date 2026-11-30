import Foundation

/// Which Claude Code CLI version ran a worker session.
///
/// Behavior changes ship in CLI updates with no change to the model id
/// (WebFetch left worker sessions somewhere between 2.1.329 and 2.1.331;
/// the anti-game-clone prompt rule arrived in 2.1.314). Until this existed
/// no Sonata record said which CLI a worker ran, so a change in behavior
/// could not be dated against a version.
///
/// Two readings, kept apart on purpose:
/// - `version(ofBinary:)` asks the binary at SPAWN time. That is the artifact
///   on disk; it goes on the worker row so `worker_list` can show it.
/// - `transcriptVersions(...)` reads the `version` field Claude Code writes on
///   every transcript line. That is the RUNNING process's own report, and it is
///   what the session-transcript memory is tagged with, because a process keeps
///   the binary it was started on even after the nightly updater replaces it.
enum ClaudeCLIVersion {

    // MARK: - Spawn-time reading (binary on disk)

    /// First token of `claude --version` output ("2.1.332 (Claude Code)" →
    /// "2.1.332"), or nil when it doesn't look like a version.
    static func parse(versionOutput: String) -> String? {
        guard let first = versionOutput
            .split(whereSeparator: { $0.isWhitespace })
            .first.map(String.init),
              first.first?.isNumber == true
        else { return nil }
        return first
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    /// Test seam: count of `--version` executions, so the cache is observable.
    nonisolated(unsafe) static var execCount = 0

    /// `<path> --version`, run at most once per (path, mtime). The nightly
    /// updater replaces the binary in place, which moves its mtime, so the
    /// next spawn after an update re-reads. A bare name ("claude") has no
    /// mtime to key on and is resolved by `/usr/bin/env` uncached.
    /// Returns nil on any failure — a missing version must never block a spawn.
    static func version(ofBinary path: String) -> String? {
        var key: String?
        if path.hasPrefix("/") {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date
            else { return nil }
            key = "\(path)|\(mtime.timeIntervalSince1970)"
            cacheLock.lock()
            let hit = cache[key!]
            cacheLock.unlock()
            if let hit { return hit }
        }

        let proc = Process()
        if path.hasPrefix("/") {
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = ["--version"]
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = [path, "--version"]
        }
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        cacheLock.lock(); execCount += 1; cacheLock.unlock()

        // `--version` returns in ~20ms; a hung binary must not hold the
        // caller, so give it 10s and then kill it.
        let deadline = Date().addingTimeInterval(10)
        while proc.isRunning && Date() < deadline { usleep(20_000) }
        if proc.isRunning { proc.terminate(); return nil }

        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8),
              let version = parse(versionOutput: text)
        else { return nil }

        if let key {
            cacheLock.lock(); cache[key] = version; cacheLock.unlock()
        }
        return version
    }

    // MARK: - Run-time reading (the transcript's own report)

    /// Distinct top-level `version` values in a Claude Code transcript, in
    /// order of first appearance. More than one means the session was resumed
    /// under a newer CLI. Only the TOP-LEVEL key counts: a tool result that
    /// quotes a package.json sits inside `message`/`toolUseResult`, not here.
    static func versions(inTranscript jsonl: String) -> [String] {
        var seen: [String] = []
        for line in jsonl.split(separator: "\n", omittingEmptySubsequences: true) {
            // Cheap filter before parsing: every line that carries the field
            // has the literal key; most bookkeeping lines don't.
            guard line.contains("\"version\"") else { continue }
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let v = obj["version"] as? String,
                  v.first?.isNumber == true,
                  !seen.contains(v)
            else { continue }
            seen.append(v)
        }
        return seen
    }

    /// The transcript file for a session id under `projectsRoot`
    /// (`<root>/<project>/<sessionId>.jsonl`). The id must look like a UUID,
    /// so a tag can't steer the read outside the projects tree.
    static func transcriptPath(sessionId: String, projectsRoot: String) -> String? {
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF-")
        guard sessionId.count >= 8,
              sessionId.unicodeScalars.allSatisfy({ allowed.contains($0) })
        else { return nil }
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(atPath: projectsRoot) else { return nil }
        for project in projects {
            let candidate = "\(projectsRoot)/\(project)/\(sessionId).jsonl"
            if fm.fileExists(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func transcriptVersions(sessionId: String, projectsRoot: String) -> [String] {
        guard let path = transcriptPath(sessionId: sessionId, projectsRoot: projectsRoot),
              let text = try? String(contentsOfFile: path, encoding: .utf8)
        else { return [] }
        return versions(inTranscript: text)
    }

    // MARK: - Session-transcript tagging

    /// Tags for a memory being stored. A session-transcript summary
    /// (`session-transcript` + `session:<id>`) without a `cli:` tag gets one
    /// `cli:<version>` per version its transcript recorded. Any other memory,
    /// or one whose transcript can't be found, is returned unchanged.
    static func addingCLITags(to tags: [String], projectsRoot: String) -> [String] {
        guard tags.contains("session-transcript"),
              !tags.contains(where: { $0.hasPrefix("cli:") }),
              let sessionTag = tags.first(where: { $0.hasPrefix("session:") })
        else { return tags }
        let sessionId = String(sessionTag.dropFirst("session:".count))
        let versions = transcriptVersions(sessionId: sessionId, projectsRoot: projectsRoot)
        return tags + versions.map { "cli:\($0)" }
    }
}
