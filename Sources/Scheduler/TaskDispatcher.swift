import Foundation
import GRDB
import Logging

/// Polls for actionable tasks and dispatches them to bridge-attached workers.
///
/// Dispatch: push the task to an idle worker via the channel (SonataChannelServer).
/// Workers running Claude Code with `--dangerously-load-development-channels server:sonata-channel`
/// pick it up through the MCP channel protocol. If channel dispatch fails (no idle worker
/// claimed the event in time), the task stays `pending` and the next poll cycle retries
/// once a worker frees up. Bridge-only: no headless `claude -p` fallback.
actor TaskDispatcher {
    private let dbPool: DatabasePool
    private let logger: Logger
    private let channelServer: SonataChannelServer
    private var isRunning = false
    private var activeTasks: Set<String> = []  // task IDs currently being executed
    /// Sleep seen from inside the process; see `SleepLedger`.
    private var sleepLedger = SleepLedger()
    private let ownerMailer: OwnerAlertMailer

    /// Extra pending tasks read past the idle-worker count each poll. A task
    /// that excludes the only idle workers (`DispatchExclusion`) fails to
    /// dispatch and stays pending; without look-ahead it would hold its slot
    /// every tick and starve the tasks queued behind it.
    private static let dispatchLookahead = 8

    /// The only `assignedTo` values this dispatcher serves, as a SQL predicate
    /// over a `tasks` row aliased `t`. There is no per-worker or named-pool
    /// routing: `dispatchToChannel` picks its own idle worker, so any other
    /// value (a worker's sessionLabel, a webhook `workerPool`) is never polled
    /// and the task stays pending forever. Shared with HealthMonitor's
    /// dispatchStall and orphanedAssignee checks so the alarms can't drift
    /// from what poll() actually selects.
    static let routableAssigneeSQL = "(t.assignedTo = 'scheduler' OR t.assignedTo IS NULL OR t.assignedTo = '')"

    /// The non-NULL `assignedTo` values `routableAssigneeSQL` admits. Kept
    /// next to it so the write-time coerce below can't drift from poll().
    static let routableAssigneeValues: Set<String> = ["scheduler", ""]

    /// The value poll() can serve, for an `assignedTo` a caller asked for.
    ///
    /// Unset, '' and 'scheduler' pass through. Anything else (a label such as
    /// "scoutleader", a sessionLabel, a workerId, a webhook `workerPool`)
    /// would park the task pending forever, so it becomes 'scheduler' and the
    /// caller gets a warning naming what it sent. A workerId is coerced too:
    /// nothing routes a task to a named worker. Workers kept filing tasks
    /// with assignedTo='scoutleader' (2 on 12/21-22, 4 on 12/14-15), each
    /// caught only by the orphanedAssignee alarm 6h later.
    static func routableAssignee(_ requested: String?) -> (value: String?, warning: String?) {
        guard let requested, !routableAssigneeValues.contains(requested) else {
            return (requested, nil)
        }
        return ("scheduler", "assignedTo '\(requested)' is not routable: the dispatcher serves only 'scheduler', '' or unset, and picks its own idle worker (there is no per-worker or named-pool routing). It was set to 'scheduler'. Leave assignedTo out next time.")
    }

    init(dbPool: DatabasePool, emailProvider: EmailProvider = AgentMailProvider()) {
        self.dbPool = dbPool
        self.ownerMailer = OwnerAlertMailer(dbPool: dbPool, emailProvider: emailProvider)
        self.channelServer = SonataChannelServer(dbPool: dbPool)
        var logger = Logger(label: "sonata.dispatcher")
        logger.logLevel = .info
        self.logger = logger
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        logger.info("TaskDispatcher started (polling every 10s, dynamic concurrency)")
        Task {
            await recoverOrphans()
            await pollLoop()
        }
    }

    func stop() {
        isRunning = false
    }

    private func pollLoop() async {
        while isRunning {
            do {
                try await poll()
            } catch {
                logger.error("Dispatcher poll error: \(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 10_000_000_000) // 10 seconds
        }
    }

    /// How long a scheduled (cron) task stays dispatchable after it was created.
    ///
    /// A cron run is only meaningful near its scheduled moment: its prompt carries a
    /// work manifest snapshotted at fire time, so executing it hours later re-runs
    /// stale work — and can clobber a peer's fresh output. Recurring jobs are
    /// self-healing (the next firing does the work with a current manifest), so
    /// dropping a late run is strictly better than running it against a moved world.
    private static let scheduledTaskMaxStalenessMs: Int64 = 2 * 60 * 60 * 1000  // 2 hours

    /// The same window for a ONE-TIME calendar job. A one-shot has no next firing to
    /// do the work: the scheduler disables it once it fires, so dropping its task
    /// loses the work for good. It runs late instead (with an email saying so; see
    /// `ScheduledWorkAlert.lateMessage`), and is dropped only after a full day,
    /// with an email saying it was dropped.
    ///
    /// 12/21: Scout's weekly restart (calendar 1e36af0a) fired in a 2-second dark
    /// wake while Evan's Mac slept with the lid closed. The 2-hour window dropped
    /// it, silently, in the next dark wake, and Scout stayed off for 11.5 hours.
    static let oneShotTaskMaxStalenessMs: Int64 = 24 * 60 * 60 * 1000  // 24 hours

    /// How long a session-created task can sit `pending` before it's auto-cancelled.
    ///
    /// Sona sessions (source='sonata') and pool workers (source='sonata-worker')
    /// routinely call TaskCreate to track in-flight work, then get compacted /
    /// restarted before firing the matching TaskUpdate → completed. The row then
    /// sits `pending` forever, indistinguishable in the Tasks UI from real work.
    /// Two weeks of silence is a strong "the session that owned this is gone"
    /// signal — cancel with an audit note rather than leave visual noise.
    /// Scheduler-source tasks have their own (much tighter) window above; this
    /// only sweeps the human/agent-created backlog.
    private static let sessionTaskMaxStalenessMs: Int64 = 14 * 24 * 60 * 60 * 1000  // 14 days

    /// Retire scheduled tasks that sat undispatched past their useful life.
    ///
    /// The backend can be up with zero attached workers — `poll()` then returns early
    /// on every cycle and pending tasks accumulate silently. Coalescing in
    /// DefaultClaudeRunner keeps only the newest run per job, and this keeps even that
    /// one from executing long after the fact.
    private func expireStaleScheduledTasks() async {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let dropped = await expireStaleScheduledTasks(nowMs: now)
        guard !dropped.isEmpty else { return }
        let msg = ScheduledWorkAlert.droppedMessage(dropped, windowMs: Self.oneShotTaskMaxStalenessMs)
        await ownerMailer.send(subject: msg.subject, text: msg.text, logger: logger)
    }

    /// Cancels scheduled tasks past their window and returns the ONE-TIME jobs among
    /// them, which the caller reports. A recurring run past 2h is dropped quietly, as
    /// before: its next firing does the work (17 such drops in the 30 days to 12/21).
    func expireStaleScheduledTasks(nowMs now: Int64) async -> [LateScheduledJob] {
        let cutoff = now - Self.scheduledTaskMaxStalenessMs
        let ledger = sleepLedger
        do {
            return try await dbPool.write { [logger] db -> [LateScheduledJob] in
                let stale = try Row.fetchAll(db, sql: """
                    SELECT t.id AS id, t.title AS title, t.createdAt AS createdAt,
                           c.id AS calendarId, c.recurrence AS recurrence,
                           c.scheduledAt AS dueAt, c.createdAt AS calendarCreatedAt
                    FROM tasks t
                    LEFT JOIN calendarEvents c ON c.id = t.sourceRef
                    WHERE t.status = 'pending' AND t.source = 'scheduler' AND t.createdAt < ?
                """, arguments: [cutoff])

                var dropped: [LateScheduledJob] = []
                for row in stale {
                    let taskId = row["id"] as! String
                    let title = row["title"] as? String ?? taskId
                    let createdAt = row["createdAt"] as? Int64 ?? now
                    let isOneShot = (row["calendarId"] as String?) != nil
                        && ScheduledWorkAlert.isOneShot(recurrence: row["recurrence"] as String?)
                    if isOneShot && createdAt >= now - Self.oneShotTaskMaxStalenessMs { continue }
                    let ageMin = (now - createdAt) / 60_000
                    try db.execute(sql: """
                        UPDATE tasks SET status = 'cancelled', lastError = ?, updatedAt = ?
                        WHERE id = ?
                    """, arguments: ["expired: undispatched for \(ageMin)m, past the scheduled-task staleness window", now, taskId])
                    logger.warning("Expired stale scheduled task \"\(title.prefix(60))\" (\(taskId)) — \(ageMin)m old, never dispatched\(isOneShot ? " (one-time job; owner emailed)" : "")")
                    if isOneShot {
                        let due = Self.dueAt(scheduledAt: row["dueAt"], calendarCreatedAt: row["calendarCreatedAt"], fallback: createdAt)
                        dropped.append(LateScheduledJob(
                            taskId: taskId, title: title, dueAtMs: due, atMs: now,
                            sleptMs: ledger.isObserving ? ledger.sleptMs(fromMs: due, toMs: now) : nil))
                    }
                }
                if !stale.isEmpty {
                    logger.warning("Expired \(stale.count) stale scheduled task(s) — a cron run that missed its window is dropped, not run late")
                }
                return dropped
            }
        } catch {
            logger.error("Stale scheduled-task expiry failed: \(error.localizedDescription)")
            return []
        }
    }

    /// When a one-time calendar job was due: its scheduledAt, or its creation time when
    /// it was created already overdue (that one is only as late as the creation).
    static func dueAt(scheduledAt: Int64?, calendarCreatedAt: Int64?, fallback: Int64) -> Int64 {
        guard let scheduledAt else { return fallback }
        return max(scheduledAt, calendarCreatedAt ?? scheduledAt)
    }

    /// The one-time calendar jobs among `taskIds` that were handed to a worker more
    /// than `ScheduledWorkAlert.lateThresholdMs` after they were due. Measured from
    /// the calendar time, not the task's creation, because a Mac that sleeps through
    /// the due time also fires the job late, and then dispatches it at once.
    func lateOneShotJobs(taskIds: [String], dispatchedAtMs: Int64) async -> [LateScheduledJob] {
        guard !taskIds.isEmpty else { return [] }
        let ledger = sleepLedger
        let rows: [Row] = (try? await dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT t.id AS id, t.title AS title, t.createdAt AS createdAt, c.recurrence AS recurrence,
                       c.scheduledAt AS dueAt, c.createdAt AS calendarCreatedAt
                FROM tasks t JOIN calendarEvents c ON c.id = t.sourceRef
                WHERE t.source = 'scheduler' AND t.id IN (\(taskIds.map { _ in "?" }.joined(separator: ",")))
            """, arguments: StatementArguments(taskIds))
        }) ?? []
        return rows.compactMap { row in
            guard ScheduledWorkAlert.isOneShot(recurrence: row["recurrence"] as String?),
                  let createdAt = row["createdAt"] as Int64?
            else { return nil }
            let due = Self.dueAt(scheduledAt: row["dueAt"], calendarCreatedAt: row["calendarCreatedAt"], fallback: createdAt)
            guard dispatchedAtMs - due > ScheduledWorkAlert.lateThresholdMs else { return nil }
            let id = row["id"] as String
            return LateScheduledJob(
                taskId: id, title: row["title"] as String? ?? id, dueAtMs: due, atMs: dispatchedAtMs,
                sleptMs: ledger.isObserving ? ledger.sleptMs(fromMs: due, toMs: dispatchedAtMs) : nil)
        }
    }

    /// Feeds the sleep ledger; exposed so tests can replay a sleep.
    func observeClock(wallMs: Int64, uptimeMs: Int64) {
        sleepLedger.observe(wallMs: wallMs, uptimeMs: uptimeMs)
    }

    /// Auto-cancel session-created pending tasks that have been untouched past
    /// `sessionTaskMaxStalenessMs`. Runs before the workers-idle check so it
    /// still fires when the pool is quiet — that's exactly when abandoned rows
    /// pile up.
    private func expireStaleSessionTasks() async {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let cutoff = now - Self.sessionTaskMaxStalenessMs
        do {
            try await dbPool.write { [logger] db in
                let stale = try Row.fetchAll(db, sql: """
                    SELECT id, title, updatedAt FROM tasks
                    WHERE status = 'pending'
                      AND source IN ('sonata', 'sonata-worker')
                      AND updatedAt < ?
                """, arguments: [cutoff])

                for row in stale {
                    let taskId = row["id"] as! String
                    let title = row["title"] as? String ?? taskId
                    let ageDays = ((now - (row["updatedAt"] as? Int64 ?? now)) / 86_400_000)
                    try db.execute(sql: """
                        UPDATE tasks SET status = 'cancelled', lastError = ?, updatedAt = ?
                        WHERE id = ?
                    """, arguments: [
                        "auto-stale: pending untouched for \(ageDays)d — no session claimed it",
                        now, taskId
                    ])
                    logger.info("Auto-cancelled abandoned session task \"\(title.prefix(60))\" (\(taskId)) — \(ageDays)d untouched")
                }
                if !stale.isEmpty {
                    logger.info("Auto-cancelled \(stale.count) abandoned session task(s) — pending rows whose creating session never came back")
                }
            }
        } catch {
            logger.error("Stale session-task expiry failed: \(error.localizedDescription)")
        }
    }

    private func poll() async throws {
        observeClock(wallMs: Int64(Date().timeIntervalSince1970 * 1000),
                     uptimeMs: Int64(ProcessInfo.processInfo.systemUptime * 1000))

        // Drop cron runs that missed their window BEFORE looking for workers — this
        // must run even when no worker is idle, since that is exactly the condition
        // that lets the backlog build.
        await expireStaleScheduledTasks()
        await expireStaleSessionTasks()

        // Dynamic concurrency: match available idle workers. Counts pool slots
        // only (`poolSlotSQLPredicate`) — a non-pool session holding a
        // `workers` row, such as a sidecar, would otherwise inflate the count
        // and let the dispatcher release one more task than the pool can take.
        // Same "free" test as the claim (no currentEventId): an idle row still
        // holding an event can't be claimed, so it is not an open slot.
        let idleWorkerCount: Int = (try? await dbPool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM workers
                WHERE status = 'idle' AND lastHeartbeat >= ?
                  AND (currentEventId IS NULL OR currentEventId = '')
                  AND \(poolSlotSQLPredicate)
            """, arguments: [Int64(Date().timeIntervalSince1970 * 1000) - 30_000]) ?? 0
        }) ?? 0

        guard idleWorkerCount > 0 else { return }
        let slotsAvailable = idleWorkerCount  // one task per idle worker

        // Find actionable tasks: pending, assigned to scheduler, not blocked,
        // and leaf-only (parent/container tasks with subtasks are skipped —
        // they have no prompt and would waste worker turns).
        let tasks = try await dbPool.read { db -> [DispatcherTaskRow] in
            try DispatcherTaskRow.fetchAll(db, sql: """
                SELECT * FROM tasks t
                WHERE t.status = 'pending'
                AND \(Self.routableAssigneeSQL)
                AND (t.blockedBy IS NULL OR t.blockedBy = '[]' OR t.blockedBy = '')
                AND NOT EXISTS (SELECT 1 FROM tasks c WHERE c.parentTask = t.id)
                ORDER BY
                    CASE t.priority
                        WHEN 'critical' THEN 0
                        WHEN 'high' THEN 1
                        WHEN 'normal' THEN 2
                        WHEN 'low' THEN 3
                        WHEN 'backlog' THEN 4
                    END,
                    t.createdAt ASC
                LIMIT ?
            """, arguments: [slotsAvailable + Self.dispatchLookahead])
        }

        // One cycle id per poll tick, shared by every task dispatched in this
        // pass. See dispatchToChannel: same tick → same cycle → the idempotency
        // UNIQUE index still catches a genuine double-dispatch; next tick → new
        // cycle → a task that came back to `pending` is retried 10s later
        // instead of being locked out until midnight.
        let dispatchCycle = String(Int64(Date().timeIntervalSince1970 * 1000))

        // Stop once every idle slot is filled: the look-ahead rows exist only
        // to stand in for tasks that could not take any idle worker.
        var dispatched = 0
        var dispatchedIds: [String] = []
        for task in tasks {
            guard dispatched < slotsAvailable else { break }
            guard !activeTasks.contains(task.id) else { continue }
            if await dispatch(task, dispatchCycle: dispatchCycle) {
                dispatched += 1
                dispatchedIds.append(task.id)
            }
        }

        // A one-time job that ran late gets one email, sent after the handoff so
        // the work itself is never held up by the mail.
        let late = await lateOneShotJobs(taskIds: dispatchedIds,
                                         dispatchedAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        if !late.isEmpty {
            let msg = ScheduledWorkAlert.lateMessage(late)
            await ownerMailer.send(subject: msg.subject, text: msg.text, logger: logger)
        }
    }

    private func dispatch(_ task: DispatcherTaskRow, dispatchCycle: String) async -> Bool {
        let taskId = task.id
        let title = task.title
        let prompt = task.prompt ?? task.title

        logger.info("Dispatching: \"\(title)\" (\(taskId))")

        // Strategy 1: Try channel dispatch to an idle TUI worker
        if let eventId = await channelServer.dispatchToChannel(
            taskId: taskId,
            title: title,
            prompt: prompt,
            priority: priorityToInt(task.priority),
            dispatchCycle: dispatchCycle,
            excludeSessionIds: DispatchExclusion.ids(fromTaskMetadata: task.metadata)
        ) {
            // Dispatch succeeded — NOW mark active
            activeTasks.insert(taskId)
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            try? await dbPool.write { db in
                try db.execute(
                    sql: "UPDATE tasks SET status = 'active', startedAt = ?, updatedAt = ? WHERE id = ?",
                    arguments: [now, now, taskId]
                )
            }
            // Fan-out to task watchers: pending → active. Status was pending
            // when the dispatcher picked it, so we can avoid a re-read.
            await fireTaskWatcherDMs(
                taskId: taskId, oldStatus: "pending", newStatus: "active", dbPool: dbPool
            )

            logger.info("Task \"\(title)\" dispatched via channel (event: \(eventId))")

            // Track for concurrency only — completion handled by /api/worker/events/complete
            Task.detached { [weak self] in
                guard let self = self else { return }
                let startTime = Date()
                let timeoutInterval: TimeInterval = 86400 // 24h safety timeout
                while true {
                    try? await Task.sleep(nanoseconds: 10_000_000_000) // 10s
                    let status: String? = try? await self.dbPool.read { db in
                        try String.fetchOne(db, sql: "SELECT status FROM tasks WHERE id = ?", arguments: [taskId])
                    }
                    if status == "completed" || status == "failed" || status == "cancelled" || status == "pending" {
                        await self.removeActiveTask(taskId)
                        break
                    }
                    // Safety: 24h timeout — just remove from active set, don't change task status
                    if Date().timeIntervalSince(startTime) > timeoutInterval {
                        await self.removeActiveTask(taskId)
                        break
                    }
                }
            }
            return true
        }

        // Channel dispatch failed (no idle worker claimed the event in time).
        // Leave the task `pending` — the next poll cycle will retry once a
        // worker frees up. Bridge-only model: no `claude -p` fallback.
        logger.info("Channel dispatch missed for \"\(title)\" — leaving pending for next poll cycle")
        return false
    }

    private func priorityToInt(_ priority: String) -> Int {
        switch priority {
        case "critical": return 10
        case "high": return 8
        case "normal": return 5
        case "low": return 3
        case "backlog": return 1
        default: return 5
        }
    }

    private func removeActiveTask(_ taskId: String) {
        activeTasks.remove(taskId)
    }

    /// On startup, find tasks stuck in 'active' with no assigned worker event.
    /// These are orphans from prior crashes. Reset to 'pending' if active > 5 min.
    private func recoverOrphans() async {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let fiveMinAgo = now - 300_000
        do {
            try await dbPool.write { [logger] db in
                let orphans = try Row.fetchAll(db, sql: """
                    SELECT t.id, t.title, t.startedAt FROM tasks t
                    WHERE t.status = 'active'
                    AND (t.startedAt IS NULL OR t.startedAt < ?)
                    AND NOT EXISTS (
                        SELECT 1 FROM workerEvents e
                        WHERE json_extract(e.payload, '$.task_id') = t.id
                        AND e.status = 'assigned'
                    )
                """, arguments: [fiveMinAgo])

                for row in orphans {
                    let taskId = row["id"] as! String
                    let title = row["title"] as? String ?? taskId
                    try db.execute(sql: """
                        UPDATE tasks SET status = 'pending', startedAt = NULL, updatedAt = ?
                        WHERE id = ?
                    """, arguments: [now, taskId])
                    logger.info("Recovered orphaned task: \"\(title)\" (\(taskId))")
                }
                if !orphans.isEmpty {
                    logger.info("Recovered \(orphans.count) orphaned active task(s)")
                }
            }
        } catch {
            logger.error("Orphan recovery failed: \(error.localizedDescription)")
        }
    }

}

// Simple row type for reading tasks
private struct DispatcherTaskRow: FetchableRecord, Codable {
    let id: String
    let title: String
    let prompt: String?
    let model: String?
    let maxTurns: Int?
    let workingDir: String?
    let priority: String
    let blockedBy: String?
    let metadata: String?

    static let databaseTableName = "tasks"
}
