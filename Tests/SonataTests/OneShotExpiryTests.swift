import XCTest
import GRDB
@testable import Sonata

/// One-time calendar jobs must not vanish when the Mac sleeps.
///
/// 12/21: Scout's restart one-shot (calendar 1e36af0a) fired at 02:05:52Z in a
/// 2-second dark wake on a lid-closed Mac. At 04:12:02Z, in the next long-enough
/// dark wake, the dispatcher cancelled it as "126m undispatched" under the 2-hour
/// window meant for recurring cron runs. Nobody was told; Scout stayed off until
/// 13:33Z. These tests replay that night with a recurring-job control beside it.
final class OneShotExpiryTests: XCTestCase {

    private static let min: Int64 = 60_000
    private static let hour: Int64 = 3_600_000

    private actor SentBox {
        private(set) var subjects: [String] = []
        private(set) var bodies: [String] = []
        func add(_ s: String, _ b: String) { subjects.append(s); bodies.append(b) }
    }

    private struct RecordingProvider: EmailProvider {
        let box: SentBox
        var isConfigured: Bool { true }
        func listThreads(inbox: String) async throws -> [EmailThreadSummary] { [] }
        func fetchMessage(inbox: String, messageId: String) async throws -> EmailMessage { throw EmailError.apiFailed("x", 404) }
        func fetchThreadMessages(inbox: String, threadId: String) async throws -> [EmailMessage] { [] }
        func latestMessageSender(inbox: String, threadId: String) async throws -> String? { nil }
        func send(inbox: String, to: [String], subject: String, text: String) async throws { await box.add(subject, text) }
        func reply(inbox: String, messageId: String, text: String) async throws {}
    }

    private func makePool() throws -> DatabasePool {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return pool
    }

    private func seedCalendar(_ pool: DatabasePool, id: String, recurrence: String?, scheduledAt: Int64, createdAt: Int64) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO calendarEvents (id, title, prompt, scheduledAt, recurrence, taskType, runCount, enabled, createdAt, updatedAt)
                VALUES (?, ?, 'p', ?, ?, 'spawn-claude', 0, 1, ?, ?)
            """, arguments: [id, "cal \(id)", scheduledAt, recurrence, createdAt, createdAt])
        }
    }

    private func seedTask(_ pool: DatabasePool, id: String, sourceRef: String, createdAt: Int64, status: String = "pending") async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO tasks (id, title, prompt, status, priority, assignedTo, source, sourceRef, createdAt, updatedAt)
                VALUES (?, ?, 'p', ?, 'high', 'scheduler', 'scheduler', ?, ?, ?)
            """, arguments: [id, "task \(id)", status, sourceRef, createdAt, createdAt])
        }
    }

    private func status(_ pool: DatabasePool, _ id: String) async throws -> String? {
        try await pool.read { db in try String.fetchOne(db, sql: "SELECT status FROM tasks WHERE id = ?", arguments: [id]) }
    }

    private func seedInbox(_ pool: DatabasePool) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO emailInboxes (address, role, enabled, autoReply, provider, createdAt, updatedAt)
                VALUES ('sona@example.test', 'sona', 1, 1, 'agentmail', 1, 1)
            """)
        }
    }

    // MARK: - Sleep ledger

    func testSleepLedgerCountsOnlyTheGapBetweenWallAndUptime() {
        var ledger = SleepLedger()
        let t0: Int64 = 1_797_818_000_000
        ledger.observe(wallMs: t0, uptimeMs: 1_000)
        ledger.observe(wallMs: t0 + 10_000, uptimeMs: 11_000)            // awake tick
        XCTAssertTrue(ledger.intervals.isEmpty)
        ledger.observe(wallMs: t0 + 10_000 + 2 * Self.hour, uptimeMs: 13_000)  // slept ~2h, 2s awake
        XCTAssertEqual(ledger.intervals.count, 1)
        let slept = ledger.sleptMs(fromMs: t0, toMs: t0 + 3 * Self.hour)
        XCTAssertEqual(slept, 2 * Self.hour - 2_000)
        // A window that misses the sleep counts none of it.
        XCTAssertEqual(ledger.sleptMs(fromMs: t0 + 3 * Self.hour, toMs: t0 + 4 * Self.hour), 0)
    }

    func testSleepLedgerIgnoresShortJitter() {
        var ledger = SleepLedger()
        ledger.observe(wallMs: 0, uptimeMs: 0)
        ledger.observe(wallMs: 40_000, uptimeMs: 10_000)  // 30s drift, under minGap
        XCTAssertTrue(ledger.intervals.isEmpty)
    }

    func testOneShotClassificationMatchesScheduler() {
        XCTAssertTrue(ScheduledWorkAlert.isOneShot(recurrence: nil))
        XCTAssertTrue(ScheduledWorkAlert.isOneShot(recurrence: "  "))
        XCTAssertFalse(ScheduledWorkAlert.isOneShot(recurrence: "0 2 * * 5"))
        XCTAssertFalse(ScheduledWorkAlert.isOneShot(recurrence: "72h"))
    }

    // MARK: - Dispatcher expiry (the 12/21 replay)

    func testOneShotSurvivesTheCronWindowWhileRecurringRunIsDropped() async throws {
        let pool = try makePool()
        let now: Int64 = 1_797_826_322_000   // 12/21 04:12:02Z
        let fired = now - 126 * Self.min     // 02:05:52Z
        try await seedCalendar(pool, id: "oneshot", recurrence: nil, scheduledAt: now - 131 * Self.min, createdAt: now - 12 * Self.hour)
        try await seedCalendar(pool, id: "cron", recurrence: "0 2 * * *", scheduledAt: now + 22 * Self.hour, createdAt: now - 30 * 24 * Self.hour)
        try await seedTask(pool, id: "scout-restart", sourceRef: "oneshot", createdAt: fired)
        try await seedTask(pool, id: "cron-run", sourceRef: "cron", createdAt: fired)          // control

        let dispatcher = TaskDispatcher(dbPool: pool)
        let dropped = await dispatcher.expireStaleScheduledTasks(nowMs: now)

        let restart = try await status(pool, "scout-restart")
        let cronRun = try await status(pool, "cron-run")
        XCTAssertEqual(restart, "pending", "a one-time job must outlive the 2h cron window")
        XCTAssertEqual(cronRun, "cancelled", "control: the recurring run is still dropped, so the sweep did run")
        XCTAssertTrue(dropped.isEmpty, "a dropped recurring run is not reported; its next firing covers it")
    }

    func testOneShotPastADayIsDroppedAndReported() async throws {
        let pool = try makePool()
        let now: Int64 = 1_797_900_000_000
        try await seedCalendar(pool, id: "oneshot", recurrence: nil, scheduledAt: now - 25 * Self.hour, createdAt: now - 30 * Self.hour)
        try await seedTask(pool, id: "old", sourceRef: "oneshot", createdAt: now - 25 * Self.hour)
        try await seedTask(pool, id: "young", sourceRef: "oneshot", createdAt: now - 23 * Self.hour)

        let dispatcher = TaskDispatcher(dbPool: pool)
        await dispatcher.observeClock(wallMs: now - 26 * Self.hour, uptimeMs: 0)
        await dispatcher.observeClock(wallMs: now, uptimeMs: 60_000)   // asleep all but a minute
        let dropped = await dispatcher.expireStaleScheduledTasks(nowMs: now)

        let old = try await status(pool, "old")
        let young = try await status(pool, "young")
        XCTAssertEqual(old, "cancelled")
        XCTAssertEqual(young, "pending")
        XCTAssertEqual(dropped.map(\.taskId), ["old"])
        XCTAssertEqual(dropped.first?.dueAtMs, now - 25 * Self.hour)
        XCTAssertGreaterThan(dropped.first?.sleptMs ?? 0, 24 * Self.hour)

        let msg = ScheduledWorkAlert.droppedMessage(dropped, windowMs: TaskDispatcher.oneShotTaskMaxStalenessMs)
        XCTAssertTrue(msg.subject.contains("dropped without running"))
        XCTAssertTrue(msg.text.contains("asleep"))
    }

    // MARK: - Late dispatch

    func testLateOneShotIsReportedAndOnTimeOrRecurringIsNot() async throws {
        let pool = try makePool()
        let wake: Int64 = 1_797_860_000_000   // 12/21 ~13:33Z
        let due = wake - 11 * Self.hour - 32 * Self.min
        try await seedCalendar(pool, id: "late", recurrence: nil, scheduledAt: due, createdAt: due - 12 * Self.hour)
        try await seedCalendar(pool, id: "ontime", recurrence: nil, scheduledAt: wake - 5 * Self.min, createdAt: wake - Self.hour)
        try await seedCalendar(pool, id: "cron", recurrence: "0 2 * * *", scheduledAt: due, createdAt: due - 30 * 24 * Self.hour)
        // Created overdue: only as late as its creation, which was 2 minutes ago.
        try await seedCalendar(pool, id: "fresh", recurrence: nil, scheduledAt: due, createdAt: wake - 2 * Self.min)
        try await seedTask(pool, id: "t-late", sourceRef: "late", createdAt: due + 4 * Self.min, status: "active")
        try await seedTask(pool, id: "t-ontime", sourceRef: "ontime", createdAt: wake - 5 * Self.min, status: "active")
        try await seedTask(pool, id: "t-cron", sourceRef: "cron", createdAt: due + 4 * Self.min, status: "active")
        try await seedTask(pool, id: "t-fresh", sourceRef: "fresh", createdAt: wake - 2 * Self.min, status: "active")

        let dispatcher = TaskDispatcher(dbPool: pool)
        await dispatcher.observeClock(wallMs: due - Self.min, uptimeMs: 0)
        await dispatcher.observeClock(wallMs: wake, uptimeMs: 2 * Self.min)
        let late = await dispatcher.lateOneShotJobs(taskIds: ["t-late", "t-ontime", "t-cron", "t-fresh"], dispatchedAtMs: wake)

        XCTAssertEqual(late.map(\.taskId), ["t-late"])
        let msg = ScheduledWorkAlert.lateMessage(late)
        XCTAssertTrue(msg.subject.hasPrefix("A scheduled one-time job ran 11.5 hours late"), msg.subject)
        XCTAssertTrue(msg.text.contains("This Mac was asleep for about 11.5 hours"), msg.text)
    }

    func testLateMessageSaysUnknownWhenTheLedgerHasNoHistory() {
        let job = LateScheduledJob(taskId: "t", title: "x", dueAtMs: 0, atMs: 2 * Self.hour, sleptMs: nil)
        XCTAssertTrue(ScheduledWorkAlert.lateMessage([job]).text.contains("can't tell whether this Mac was asleep"))
    }

    // MARK: - Scheduler load

    func testLoadRetiresOnlyOneShotsPastADayAndEmailsOnce() async throws {
        let pool = try makePool()
        try await seedInbox(pool)
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        try await seedCalendar(pool, id: "ancient", recurrence: nil, scheduledAt: nowMs - 26 * Self.hour, createdAt: nowMs - 40 * Self.hour)
        try await seedCalendar(pool, id: "overdue2h", recurrence: nil, scheduledAt: nowMs - 2 * Self.hour, createdAt: nowMs - 40 * Self.hour)
        try await seedCalendar(pool, id: "cron", recurrence: "0 2 * * *", scheduledAt: nowMs - 26 * Self.hour, createdAt: nowMs - 40 * Self.hour)

        let box = SentBox()
        let scheduler = SchedulerActor(dbPool: pool)
        let retired = await scheduler.retireOverdueOneShots(now: now, emailProvider: RecordingProvider(box: box))
        let again = await scheduler.retireOverdueOneShots(now: now, emailProvider: RecordingProvider(box: box))

        XCTAssertEqual(retired, ["ancient"])
        XCTAssertEqual(again, [], "a retired event is disabled, so the next load doesn't report it again")
        let enabled = try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM calendarEvents WHERE enabled = 1 ORDER BY id")
        }
        XCTAssertEqual(enabled, ["cron", "overdue2h"])
        let subjects = await box.subjects
        XCTAssertEqual(subjects, ["A scheduled one-time job was dropped without running"])
    }
}
