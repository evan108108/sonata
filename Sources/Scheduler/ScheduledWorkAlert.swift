import Foundation
import GRDB
import Logging

// MARK: - Sleep ledger

/// Records when this Mac was asleep, as seen from inside the process.
///
/// `ProcessInfo.systemUptime` stops while the Mac sleeps and wall-clock time
/// does not, so when wall time moves on much further than uptime between two
/// observations, the gap is time spent asleep. Dark wakes (a few seconds every
/// ~15 minutes with the lid closed) show up as short awake stretches between
/// long sleeps. Held in memory only: after a restart the ledger is empty, and
/// callers must treat "no sleep recorded" as unknown, not as "awake".
///
/// 12/21: Evan's Mac slept on battery with the lid closed from 21:07Z to
/// 13:32Z. Scout's restart one-shot fired at 02:05:52Z in a 2-second dark
/// wake, and the dispatcher dropped it at 04:12:02Z as "126m undispatched",
/// although the Mac had been awake for under a minute of those 126.
struct SleepLedger: Sendable {
    struct Interval: Sendable, Equatable {
        let startMs: Int64
        let endMs: Int64
    }

    /// Smallest wall-minus-uptime gap counted as sleep. The dispatcher polls
    /// every 10s, so a busy-but-awake process never drifts near this.
    static let minGapMs: Int64 = 60_000
    /// Intervals older than this are forgotten.
    static let keepMs: Int64 = 3 * 86_400_000

    private(set) var intervals: [Interval] = []
    private var last: (wallMs: Int64, uptimeMs: Int64)?

    /// Records one observation of wall-clock time and uptime, both in ms.
    mutating func observe(wallMs: Int64, uptimeMs: Int64) {
        if let last {
            let gap = (wallMs - last.wallMs) - (uptimeMs - last.uptimeMs)
            if gap >= Self.minGapMs {
                intervals.append(Interval(startMs: wallMs - gap, endMs: wallMs))
            }
        }
        last = (wallMs, uptimeMs)
        intervals.removeAll { $0.endMs < wallMs - Self.keepMs }
    }

    /// Total recorded sleep that overlaps [fromMs, toMs].
    func sleptMs(fromMs: Int64, toMs: Int64) -> Int64 {
        intervals.reduce(0) { sum, iv in
            let lo = max(iv.startMs, fromMs), hi = min(iv.endMs, toMs)
            return sum + max(0, hi - lo)
        }
    }

    /// True once the ledger has seen two observations, so it can tell sleep from "unknown".
    var isObserving: Bool { last != nil }
}

// MARK: - One-time scheduled jobs that ran late or were dropped

/// What the owner is told about a one-time scheduled job that ran late or was dropped.
struct LateScheduledJob: Sendable, Equatable {
    let taskId: String
    let title: String
    /// When the job was due: the calendar event's scheduledAt, or its creation
    /// time if it was created already overdue.
    let dueAtMs: Int64
    /// When it was handed to a worker, or dropped.
    let atMs: Int64
    /// Sleep the ledger recorded between `dueAtMs` and `atMs`; nil if unknown.
    let sleptMs: Int64?
}

enum ScheduledWorkAlert {
    /// A one-time job handed to a worker this long after it was due gets an email.
    static let lateThresholdMs: Int64 = 30 * 60 * 1000

    /// Whether a calendar `recurrence` value makes the event a one-time job.
    /// Mirrors `SchedulerActor.requeue`: anything CronParser can't parse is a one-shot.
    static func isOneShot(recurrence: String?) -> Bool {
        guard let rec = recurrence?.trimmingCharacters(in: .whitespacesAndNewlines), !rec.isEmpty else { return true }
        return CronParser.parse(rec) == nil
    }

    static func humanDuration(ms: Int64) -> String {
        let minutes = max(0, ms / 60_000)
        if minutes < 90 { return "\(minutes) minute\(minutes == 1 ? "" : "s")" }
        let hours = Double(minutes) / 60
        return String(format: "%.1f hours", hours)
    }

    private static func utc(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    private static func sleepLine(_ job: LateScheduledJob) -> String {
        guard let slept = job.sleptMs else {
            return "Sonata can't tell whether this Mac was asleep in that time (it restarted since)."
        }
        if slept >= SleepLedger.minGapMs {
            return "This Mac was asleep for about \(humanDuration(ms: slept)) of that time. Nothing scheduled here runs while it sleeps."
        }
        return "This Mac was awake the whole time, so the delay was something else: no free worker, or the dispatcher."
    }

    /// Email for one-time jobs that were handed to a worker late.
    static func lateMessage(_ jobs: [LateScheduledJob]) -> (subject: String, text: String) {
        let worst = jobs.map { $0.atMs - $0.dueAtMs }.max() ?? 0
        let subject = jobs.count == 1
            ? "A scheduled one-time job ran \(humanDuration(ms: worst)) late"
            : "\(jobs.count) scheduled one-time jobs ran late (up to \(humanDuration(ms: worst)))"
        var lines = [
            jobs.count == 1
                ? "A one-time job from the Sonata calendar started \(humanDuration(ms: worst)) after it was due. It is running now."
                : "\(jobs.count) one-time jobs from the Sonata calendar started late. They are running now.",
            "",
        ]
        for job in jobs {
            lines.append("- \(job.title)")
            lines.append("  Due: \(utc(job.dueAtMs)). Started: \(utc(job.atMs)). Id: \(job.taskId).")
            lines.append("  \(sleepLine(job))")
        }
        lines.append("")
        lines.append("Nothing needed from you unless the delay itself mattered.")
        return (subject, lines.joined(separator: "\n"))
    }

    /// Email for one-time jobs that were dropped without running.
    static func droppedMessage(_ jobs: [LateScheduledJob], windowMs: Int64) -> (subject: String, text: String) {
        droppedMessage(jobs, lead: "No worker picked \(jobs.count == 1 ? "this job" : "these jobs") up within \(humanDuration(ms: windowMs)), so Sonata cancelled \(jobs.count == 1 ? "it" : "them"). \(jobs.count == 1 ? "It has" : "They have") not run and won't run unless someone starts \(jobs.count == 1 ? "it" : "them") again.")
    }

    static func droppedMessage(_ jobs: [LateScheduledJob], lead: String) -> (subject: String, text: String) {
        let subject = jobs.count == 1
            ? "A scheduled one-time job was dropped without running"
            : "\(jobs.count) scheduled one-time jobs were dropped without running"
        var lines = [lead, ""]
        for job in jobs {
            lines.append("- \(job.title)")
            lines.append("  Due: \(utc(job.dueAtMs)). Dropped: \(utc(job.atMs)). Id: \(job.taskId).")
            lines.append("  \(sleepLine(job))")
        }
        return (subject, lines.joined(separator: "\n"))
    }
}

// MARK: - Owner mailer

/// Sends one plain email to the owner (core block `owner_email`) from the first
/// enabled inbox, the same addresses HealthMonitor alerts use. Never throws:
/// a failed send is logged, and the caller carries on.
struct OwnerAlertMailer: Sendable {
    let dbPool: DatabasePool
    var emailProvider: EmailProvider = AgentMailProvider()

    @discardableResult
    func send(subject: String, text: String, logger: Logger) async -> Bool {
        let addresses: (from: String, to: String)?
        do {
            addresses = try await dbPool.read { db in
                guard let from = try String.fetchOne(db, sql: """
                    SELECT address FROM emailInboxes WHERE enabled = 1 ORDER BY createdAt ASC LIMIT 1
                """) else { return nil }
                let owner = try String.fetchOne(db, sql: "SELECT content FROM coreBlocks WHERE key = 'owner_email' AND active = 1")
                return (from, owner ?? from)
            }
        } catch {
            logger.error("Owner alert not sent (address lookup failed: \(error.localizedDescription)): \(subject)")
            return false
        }
        guard let addresses else {
            logger.warning("Owner alert not sent (no email inbox configured): \(subject)")
            return false
        }
        do {
            try await emailProvider.send(inbox: addresses.from, to: [addresses.to], subject: subject, text: text)
            logger.info("Owner alert sent: \(subject)")
            return true
        } catch {
            logger.error("Owner alert send failed: \(error.localizedDescription): \(subject)")
            return false
        }
    }
}
