import Foundation
import GRDB
import Logging

/// Reap orphaned worker claude processes.
///
/// A "ghost" is a running `claude ... --mcp-config .../mcp-cfg/worker-<id>.json`
/// process whose `<id>` has NO corresponding row in the `workers` table.
/// Two known root causes:
///   1. Sonata restart while workers were alive — the fresh Sonata has no
///      in-memory reference to the prior claude processes, and they were
///      never SIGTERM'd because Sonata's shutdown path doesn't reap them.
///   2. UI Remove race with worker auto-restart — `removeWorker` captures
///      `worker.coordinator?.terminalView?.process?.shellPid` once at the
///      top of the method; if the coordinator recently auto-restarted the
///      underlying claude (processTerminated → view.startProcess), the
///      captured shellPid may be the OLD dead pid, so SIGTERM lands on
///      nothing, the liveness check `kill(deadPid, 0)` returns -1, and the
///      SIGKILL branch is skipped. Meanwhile the CURRENT claude keeps
///      running, still holding its MCP SSE stream and burning tokens.
///
/// Detection uses `pgrep -l -f mcp-cfg/worker-*.json` — the mcp-config path
/// is unique per workerId and invariant across auto-restarts, so it always
/// finds the current pid regardless of Sonata's in-memory state. The
/// `minAgeSeconds` guard avoids racing freshly-spawned workers that haven't
/// completed their initial `worker_register` handshake yet.
enum GhostWorkerReaper {

    /// Minimum process age before a matching pid without a DB row is
    /// considered a ghost. Spawn → register handshake typically completes
    /// in a few seconds; 30s is generous.
    static let minAgeSeconds: TimeInterval = 30

    /// Wait between SIGTERM and the survival check that triggers SIGKILL.
    /// Short — the goal here isn't a graceful shutdown (the process is
    /// unowned and idle to Sonata by definition), it's to give the OS
    /// time to reap after the signal lands.
    static let sigtermGrace: TimeInterval = 3.0

    struct DetectedProcess: Sendable {
        let pid: pid_t
        let workerId: String
        let ageSeconds: TimeInterval
        /// Process state character from `ps -o stat`. `Z` = zombie
        /// (terminated but not waitpid'd), `S`/`R`/`I` = alive. Zombies
        /// are FILTERED OUT of the enumeration returned to callers —
        /// they can't receive signals (already dead) and would cause
        /// the reaper to log SIGTERM every tick without progress.
        let stat: Character
    }

    /// pgrep arguments. macOS pgrep prints the full argv only with `-l` AND
    /// `-f`. Before 2026-12-11 this used `-a -f`: Linux's "print argv", but
    /// on macOS `-a` means "include ancestors", so pgrep printed bare pids,
    /// every line failed the pid+argv parse, and every caller saw "no live
    /// worker process" from 39d892c (07-08) on. The reaper never reaped and
    /// the pool displaced live workers (386 "[pool] displaced offline worker"
    /// lines, 0 "[pool] kept"); a displaced session kept its SSE stream and
    /// took event bb71d66b while the pool counted it gone.
    static let pgrepArgs = ["-l", "-f", "mcp-cfg/worker-.*\\.json"]

    /// One worker process line from `pgrep -l -f`.
    struct ListedProcess: Equatable, Sendable {
        let pid: pid_t
        let workerId: String
    }

    /// Parse `pgrep -l -f` output. Returns nil when the output can't be
    /// read as "pid argv" lines: an unknown, never "no live workers". A line
    /// whose argv has no `mcp-cfg/worker-<digits>` fragment is skipped.
    static func parseWorkerProcessList(_ output: String) -> [ListedProcess]? {
        var result: [ListedProcess] = []
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
            let cmd = parts[1]
            guard let match = cmd.range(of: #"mcp-cfg/worker-\d+"#, options: .regularExpression) else { continue }
            let workerId = String(cmd[match].dropFirst("mcp-cfg/".count))
            result.append(ListedProcess(pid: pid, workerId: workerId))
        }
        return result
    }

    /// Enumerate every claude worker process on the host (both registered
    /// and unregistered; the caller cross-references against the DB).
    /// Zombies are excluded.
    ///
    /// Returns nil when liveness is UNKNOWN: pgrep could not run, exited
    /// with an error (status >= 2), or printed lines that don't parse. Every
    /// caller uses this set to decide that a process is dead (kill it, delete
    /// its row, displace its slot), so an unknown must stop that decision,
    /// not read as "nothing is alive". Status 1 is pgrep's "no match": a real
    /// empty list.
    ///
    /// Zombie accumulation is a separate concern (Sonata's child-process
    /// lifecycle isn't waitpid'ing on termination — TODO). `async` because
    /// every `ps`/`pgrep` here runs off the cooperative pool (SCT-4).
    static func enumerateWorkerProcesses() async -> [DetectedProcess]? {
        guard let outcome = await OffPoolProcess.run("/usr/bin/pgrep", pgrepArgs) else { return nil }
        if outcome.status == 1 { return [] }
        guard outcome.status == 0,
              let listed = parseWorkerProcessList(outcome.text) else { return nil }

        var result: [DetectedProcess] = []
        for p in listed {
            let stat = await processStat(pid: p.pid)
            // Skip zombies — signals are no-ops against a terminated process.
            if stat == "Z" { continue }
            let age = await processAge(pid: p.pid)
            result.append(DetectedProcess(pid: p.pid, workerId: p.workerId, ageSeconds: age, stat: stat))
        }
        return result
    }

    /// Read the first character of the process state via `ps -o stat`. Common
    /// values: `S` sleeping, `R` running, `I` idle, `Z` zombie/defunct,
    /// `T` stopped. Returns `?` when ps fails.
    static func processStat(pid: pid_t) async -> Character {
        guard let output = await shell(
            exec: "/bin/ps",
            args: ["-o", "stat=", "-p", "\(pid)"]
        ) else { return "?" }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first ?? "?"
    }

    /// Seconds since process start, via `ps -o etime`.
    /// etime format: `MM:SS`, `HH:MM:SS`, or `DD-HH:MM:SS`.
    static func processAge(pid: pid_t) async -> TimeInterval {
        guard let output = await shell(
            exec: "/bin/ps",
            args: ["-o", "etime=", "-p", "\(pid)"]
        ) else { return 0 }
        return parseEtime(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Public for tests. `ps -o etime` may return the width-padded form
    /// with leading spaces; caller must trim.
    static func parseEtime(_ s: String) -> TimeInterval {
        var days = 0
        var rest = s
        if let dashIdx = s.firstIndex(of: "-") {
            days = Int(s[..<dashIdx]) ?? 0
            rest = String(s[s.index(after: dashIdx)...])
        }
        let parts = rest.split(separator: ":").compactMap { Int($0) }
        let seconds: Int
        switch parts.count {
        case 2: seconds = parts[0] * 60 + parts[1]
        case 3: seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return 0
        }
        return TimeInterval(days * 86400 + seconds)
    }

    /// Off-pool so the once-a-minute sweep never blocks a cooperative thread —
    /// see `OffPoolProcess` for why that matters.
    private static func shell(exec: String, args: [String]) async -> String? {
        await OffPoolProcess.run(exec, args)?.text
    }

    /// Reap orphaned processes. Returns the count killed.
    /// `source` is a short tag ("boot", "monitor") included in every log
    /// line so we can distinguish which invocation caught which ghost.
    @discardableResult
    static func reap(dbPool: DatabasePool, logger: Logger, source: String) async -> Int {
        guard let detected = await enumerateWorkerProcesses() else {
            logger.warning("GhostWorkerReaper[\(source)]: process liveness unknown (pgrep failed or unparseable); skipping this pass")
            return 0
        }
        guard !detected.isEmpty else { return 0 }

        let live: Set<String>
        do {
            live = try Set(await dbPool.read { db in
                try String.fetchAll(db, sql: "SELECT workerId FROM workers")
            })
        } catch {
            logger.warning("GhostWorkerReaper[\(source)]: DB query failed: \(error.localizedDescription)")
            return 0
        }

        let ghosts = detected.filter { !live.contains($0.workerId) && $0.ageSeconds > minAgeSeconds }
        let tooYoung = detected.filter { !live.contains($0.workerId) && $0.ageSeconds <= minAgeSeconds }

        if !tooYoung.isEmpty {
            let list = tooYoung.map { "\($0.workerId)(age=\(Int($0.ageSeconds))s)" }.joined(separator: ", ")
            logger.info("GhostWorkerReaper[\(source)]: skipping \(tooYoung.count) too-young unregistered process(es): \(list)")
        }

        guard !ghosts.isEmpty else {
            logger.debug("GhostWorkerReaper[\(source)]: \(detected.count) process(es), 0 ghost(s)")
            return 0
        }

        let ghostSummary = ghosts.map {
            "\($0.workerId)(pid=\($0.pid),age=\(Int($0.ageSeconds))s)"
        }.joined(separator: ", ")
        logger.warning("GhostWorkerReaper[\(source)]: found \(ghosts.count) ghost process(es) — \(ghostSummary)")

        for ghost in ghosts {
            _ = Foundation.kill(ghost.pid, SIGTERM)
            logger.info("GhostWorkerReaper[\(source)]: SIGTERM → \(ghost.workerId) (pid \(ghost.pid))")
        }

        try? await Task.sleep(nanoseconds: UInt64(sigtermGrace * 1_000_000_000))

        var killed = 0
        var survivors: [DetectedProcess] = []
        for ghost in ghosts {
            // Alive check — kill(pid, 0) returns 0 if process still exists.
            if Foundation.kill(ghost.pid, 0) != 0 {
                killed += 1
                continue
            }
            _ = Foundation.kill(ghost.pid, SIGKILL)
            logger.warning("GhostWorkerReaper[\(source)]: SIGKILL → \(ghost.workerId) (pid \(ghost.pid))")
            // Give the kernel a beat to reap.
            for _ in 0..<10 {
                usleep(200_000)
                if Foundation.kill(ghost.pid, 0) != 0 { break }
            }
            if Foundation.kill(ghost.pid, 0) != 0 { killed += 1 } else { survivors.append(ghost) }
        }

        if !survivors.isEmpty {
            let list = survivors.map { "\($0.workerId)(pid=\($0.pid))" }.joined(separator: ", ")
            logger.error("GhostWorkerReaper[\(source)]: SURVIVED SIGKILL: \(list) — manual `kill -9` may be required")
        }
        logger.info("GhostWorkerReaper[\(source)]: reaped \(killed)/\(ghosts.count) ghost(s)")
        return killed
    }
}
