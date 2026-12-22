import XCTest
import GRDB
@testable import Sonata

/// An interval schedule ("every 6h") keeps its grid. The next fire steps from the
/// fire that was due, never from the moment a run ended.
///
/// 12/22: Scout's Sonata was off across the 02:02Z slot. Its four interval jobs ran
/// on wake at 13:34Z, and each one's next run re-anchored to 13:34Z + interval, so
/// the permits leads were scored about 16h late. Cron jobs were unaffected. Before
/// the fix, requeue() and loadJobs() both computed `now + interval`, so a late run
/// moved the whole schedule and even on-time runs crept later by their run length.
final class SchedulerIntervalGridTests: XCTestCase {

    private let sixHours: TimeInterval = 6 * 3600

    private func utc(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    // MARK: - CronParser.nextFire(for:due:now:)

    /// The task's own case: due 02:02, ran at 13:34, every 6h → 14:02, not 19:34.
    func testLateRunStaysOnGrid() {
        let next = CronParser.nextFire(for: .interval(sixHours),
                                       due: utc("2026-12-22T02:02:00Z"),
                                       now: utc("2026-12-22T13:34:00Z"))
        XCTAssertEqual(next, utc("2026-12-22T14:02:00Z"))
    }

    /// Scout's other three jobs, through the same outage.
    func testLateRunStaysOnGridForEachMovedJob() {
        let due = utc("2026-12-22T02:02:00Z")
        let woke = utc("2026-12-22T13:34:00Z")
        XCTAssertEqual(CronParser.nextFire(for: .interval(24 * 3600), due: due, now: woke),
                       utc("2026-12-23T02:02:00Z"))
        XCTAssertEqual(CronParser.nextFire(for: .interval(12 * 3600), due: due, now: woke),
                       utc("2026-12-22T14:02:00Z"))
    }

    /// An on-time run that takes 3 minutes does not push the next slot 3 minutes later.
    func testRunLengthDoesNotCreep() {
        let next = CronParser.nextFire(for: .interval(sixHours),
                                       due: utc("2026-12-22T02:02:00Z"),
                                       now: utc("2026-12-22T02:05:00Z"))
        XCTAssertEqual(next, utc("2026-12-22T08:02:00Z"))
    }

    /// A run that ends exactly on a grid point moves to the one after: the result is
    /// strictly after now, like every other schedule kind.
    func testEndingOnAGridPointTakesTheNextOne() {
        let next = CronParser.nextFire(for: .interval(sixHours),
                                       due: utc("2026-12-22T02:02:00Z"),
                                       now: utc("2026-12-22T08:02:00Z"))
        XCTAssertEqual(next, utc("2026-12-22T14:02:00Z"))
    }

    /// Many missed slots are skipped in one step: one future fire, no burst.
    func testManyMissedSlotsYieldOneFutureFire() {
        let now = utc("2026-12-22T13:34:00Z")
        let next = CronParser.nextFire(for: .interval(30 * 60),
                                       due: utc("2026-12-15T00:02:00Z"),
                                       now: now)
        XCTAssertEqual(next, utc("2026-12-22T14:02:00Z"))
        XCTAssertGreaterThan(next, now)
    }

    /// A manual trigger ahead of its slot keeps that slot.
    func testFutureDueIsKept() {
        let due = utc("2026-12-23T02:02:00Z")
        XCTAssertEqual(CronParser.nextFire(for: .interval(sixHours), due: due,
                                           now: utc("2026-12-22T17:30:00Z")), due)
    }

    /// Clock-anchored schedules are unchanged: the next match after now.
    func testCronIsTheNextMatchAfterNow() throws {
        let schedule = try XCTUnwrap(CronParser.parse("2 2 * * *"))
        let now = utc("2026-12-22T13:34:00Z")
        let next = CronParser.nextFire(for: schedule, due: utc("2026-12-22T02:02:00Z"), now: now)
        XCTAssertEqual(next, CronParser.nextFire(for: schedule, after: now))
        XCTAssertEqual(next, utc("2026-12-23T02:02:00Z"))
    }

    /// A non-positive interval ("every 0h") has no grid to step; it keeps the old answer.
    func testNonPositiveIntervalFallsBack() {
        let now = utc("2026-12-22T13:34:00Z")
        XCTAssertEqual(CronParser.nextFire(for: .interval(0), due: utc("2026-12-22T02:02:00Z"), now: now),
                       CronParser.nextFire(for: .interval(0), after: now))
    }

    // MARK: - SchedulerActor paths

    private func insertJob(_ pool: DatabasePool, name: String, schedule: String, nextRunAt: Date) async throws -> String {
        let id = UUID().uuidString.lowercased()
        try await pool.write { db in
            try db.execute(
                sql: """
                INSERT INTO scheduledJobs (id, name, schedule, command, enabled, nextRunAt, createdAt)
                VALUES (?, ?, ?, 'true', 1, ?, ?)
                """,
                arguments: [id, name, schedule, nextRunAt.timeIntervalSince1970 * 1000,
                            Date().timeIntervalSince1970 * 1000])
        }
        return id
    }

    private func queuedFire(_ scheduler: SchedulerActor, id: String) async -> Date? {
        await scheduler.status().first { $0.id == id }?.nextFire
    }

    /// Startup with an overdue interval job: it is re-gridded from its stored
    /// nextRunAt, not set to now + interval. Due 5.5h ago, every 6h → 30 min from now.
    func testLoadReGridsAnOverdueIntervalJob() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }

        let due = Date().addingTimeInterval(-5.5 * 3600)
        let id = try await insertJob(pool, name: "grid-load", schedule: "every 6h", nextRunAt: due)

        let scheduler = SchedulerActor(dbPool: pool)
        await scheduler.start()
        let queued = await queuedFire(scheduler, id: id)
        await scheduler.shutdown()

        let next = try XCTUnwrap(queued, "job was not queued")
        XCTAssertEqual(next.timeIntervalSince1970, due.addingTimeInterval(sixHours).timeIntervalSince1970, accuracy: 0.01)

        let stored = try await pool.read { db in
            try Double.fetchOne(db, sql: "SELECT nextRunAt FROM scheduledJobs WHERE id = ?", arguments: [id])
        }
        XCTAssertEqual(try XCTUnwrap(stored) / 1000, next.timeIntervalSince1970, accuracy: 0.01)
    }

    /// A manual trigger ahead of the slot, through triggerNow and requeue: after
    /// the run, the job is still due at its stored slot, not at run end + 6h.
    func testTriggeredRunKeepsItsSlot() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }

        let slot = Date().addingTimeInterval(2 * 3600)
        let id = try await insertJob(pool, name: "grid-trigger", schedule: "every 6h", nextRunAt: slot)

        let scheduler = SchedulerActor(dbPool: pool)
        await scheduler.start()
        await scheduler.triggerNow(jobId: id)

        // The run is detached; wait for its requeue to put the job back in the queue.
        var requeued: Date? = nil
        let deadline = Date().addingTimeInterval(10)
        while requeued == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            requeued = await queuedFire(scheduler, id: id)
        }
        await scheduler.shutdown()

        let next = try XCTUnwrap(requeued, "triggered job never requeued")
        XCTAssertEqual(next.timeIntervalSince1970, slot.timeIntervalSince1970, accuracy: 0.01)
    }
}
