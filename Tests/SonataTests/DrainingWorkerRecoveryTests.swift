import XCTest
import GRDB
@testable import Sonata

/// 12/16 pool starvation. Two HealthMonitor gaps:
///
/// 1. reclaimStrandedEvents freed the session that never saw its push to
///    'idle', so the dispatcher handed the event straight back to it
///    (e9e1c6fa and 9199f340 bounced between two deaf sessions every 5 min).
///    It now leaves a pool worker 'draining', excludes it from the event and
///    asks the cycler for a respawn.
/// 2. A worker drained with a live heartbeat and no event was never cycled:
///    five such slots sat ~20h. cycleLongDrainingWorkers cycles them after
///    `drainingCycleThreshold`, timed by the v47 `drainingSince` triggers.
///
/// The cycler is a spy; no test reaches WorkerManager.
final class DrainingWorkerRecoveryTests: XCTestCase {

    actor CyclerSpy {
        private(set) var calls: [[String]] = []
        func record(_ ids: [String]) { calls.append(ids) }
        var all: [String] { calls.flatMap { $0 } }
    }

    private func makePool() throws -> DatabasePool {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return pool
    }

    private func monitor(_ pool: DatabasePool, _ spy: CyclerSpy) -> HealthMonitor {
        HealthMonitor(dbPool: pool, cycleStuckWorkers: { ids in await spy.record(ids) })
    }

    private func workerRow(_ pool: DatabasePool, _ id: String) async throws -> (status: String?, event: String?, drainingSince: Int64?) {
        try await pool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT status, currentEventId, drainingSince FROM workers WHERE workerId = ?", arguments: [id])
            return (row?["status"], row?["currentEventId"], row?["drainingSince"])
        }
    }

    // MARK: - Defect 1: reclaimStrandedEvents

    /// A busy worker whose event was assigned 10 min ago and which has made no
    /// model turn since (lastProgressAt before assignedAt).
    private func plantStranded(_ pool: DatabasePool, worker: String, label: String, event: String, payload: String) async throws {
        let now = nowMs()
        let assignedAt = now - 10 * 60_000
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt, currentEventId, lastProgressAt)
                VALUES (?, ?, 'busy', ?, ?, ?, ?)
            """, arguments: [worker, label, now, now - 3_600_000, event, assignedAt - 60_000])
            try db.execute(sql: """
                INSERT INTO workerEvents (id, type, payload, priority, status, assignedTo, createdAt, assignedAt)
                VALUES (?, 'task', ?, 5, 'assigned', ?, ?, ?)
            """, arguments: [event, payload, worker, assignedAt, assignedAt])
        }
    }

    func testStrandedPoolWorkerIsLeftDrainingExcludedAndCycled() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await plantStranded(pool, worker: "worker-deaf", label: "sona-worker-8", event: "E1",
                                payload: #"{"task_id":"T1","exclude_session_ids":["worker-earlier"]}"#)

        await monitor(pool, spy).reclaimStrandedEventsForTesting()

        let w = try await workerRow(pool, "worker-deaf")
        XCTAssertEqual(w.status, "draining", "the deaf session must not go back to idle, where the dispatcher re-picks it")
        XCTAssertNil(w.event)
        XCTAssertNotNil(w.drainingSince, "the v47 trigger stamps drainingSince on the status change")

        let (status, assignedTo, excluded): (String?, String?, String?) = try await pool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT status, assignedTo, json_extract(payload, '$.exclude_session_ids') AS ex FROM workerEvents WHERE id = 'E1'
            """)
            return (row?["status"], row?["assignedTo"], row?["ex"])
        }
        XCTAssertEqual(status, "pending")
        XCTAssertNil(assignedTo)
        XCTAssertEqual(excluded, #"["worker-earlier","worker-deaf"]"#, "the stranded worker is appended, existing entries kept")

        let calls = await spy.calls
        XCTAssertEqual(calls, [["worker-deaf"]])
    }

    /// The exclusion actually keeps the event off the deaf worker at claim time,
    /// even if something sets it idle again before the cycle lands.
    func testReclaimedEventIsNotReClaimedByTheStrandedWorker() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await plantStranded(pool, worker: "worker-deaf", label: "sona-worker-8", event: "E1", payload: #"{"task_id":"T1"}"#)
        await monitor(pool, spy).reclaimStrandedEventsForTesting()

        let now = nowMs()
        try await pool.write { db in
            try db.execute(sql: "UPDATE workers SET status = 'idle' WHERE workerId = 'worker-deaf'")
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt)
                VALUES ('worker-fresh', 'sona-worker-9', 'idle', ?, ?)
            """, arguments: [now, now])
        }
        let claim = workerEventActions.first { $0.name == "worker_event_claim" }!
        _ = try await claim.handler(ActionContext(params: ActionParams(["workerId": "worker-deaf"]), dbPool: pool))
        let afterDeaf: String? = try await pool.read { db in try String.fetchOne(db, sql: "SELECT assignedTo FROM workerEvents WHERE id = 'E1'") }
        XCTAssertNil(afterDeaf, "the stranded worker is excluded from the event it never saw")

        _ = try await claim.handler(ActionContext(params: ActionParams(["workerId": "worker-fresh"]), dbPool: pool))
        let afterFresh: String? = try await pool.read { db in try String.fetchOne(db, sql: "SELECT assignedTo FROM workerEvents WHERE id = 'E1'") }
        XCTAssertEqual(afterFresh, "worker-fresh", "control: a different worker takes it")
    }

    func testStrandedNonPoolWorkerIsIdledNotCycled() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await plantStranded(pool, worker: "worker-coord", label: "scout-coordinator", event: "E1", payload: #"{"task_id":"T1"}"#)
        await monitor(pool, spy).reclaimStrandedEventsForTesting()

        let w = try await workerRow(pool, "worker-coord")
        XCTAssertEqual(w.status, "idle", "a non-pool session is never left draining: nothing would cycle it")
        let calls = await spy.calls
        XCTAssertEqual(calls, [], "a non-pool session is never handed to the cycler")
        let excluded: String? = try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT json_extract(payload, '$.exclude_session_ids') FROM workerEvents WHERE id = 'E1'")
        }
        XCTAssertEqual(excluded, #"["worker-coord"]"#)
    }

    func testNonJSONPayloadIsReEnqueuedUnchanged() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await plantStranded(pool, worker: "worker-deaf", label: "sona-worker-8", event: "E1", payload: "raw prompt, not json")
        await monitor(pool, spy).reclaimStrandedEventsForTesting()
        let (status, payload): (String?, String?) = try await pool.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT status, payload FROM workerEvents WHERE id = 'E1'")
            return (row?["status"], row?["payload"])
        }
        XCTAssertEqual(status, "pending")
        XCTAssertEqual(payload, "raw prompt, not json")
        let calls = await spy.calls
        XCTAssertEqual(calls, [["worker-deaf"]])
    }

    // MARK: - Defect 2: cycleLongDrainingWorkers

    private func addDraining(_ pool: DatabasePool, worker: String, label: String = "sona-worker-3",
                             drainedMinutesAgo: Int64, heartbeat: Int64 = nowMs(), event: String? = nil) async throws {
        let now = nowMs()
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt, currentEventId)
                VALUES (?, ?, 'idle', ?, ?, ?)
            """, arguments: [worker, label, heartbeat, now - 86_400_000, event])
            // The real path: a status change into draining (the trigger stamps
            // now), then backdate the clock to the fixture's age.
            try db.execute(sql: "UPDATE workers SET status = 'draining' WHERE workerId = ?", arguments: [worker])
            try db.execute(sql: "UPDATE workers SET drainingSince = ? WHERE workerId = ?",
                           arguments: [now - drainedMinutesAgo * 60_000, worker])
        }
    }

    func testDrainingPastThresholdIsCycled() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await addDraining(pool, worker: "worker-old", drainedMinutesAgo: 11)
        await monitor(pool, spy).cycleLongDrainingWorkersForTesting()
        let calls = await spy.calls
        XCTAssertEqual(calls, [["worker-old"]])
    }

    func testDrainingBelowThresholdIsNotCycled() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await addDraining(pool, worker: "worker-new", drainedMinutesAgo: 9)
        try await addDraining(pool, worker: "worker-old", drainedMinutesAgo: 11)
        await monitor(pool, spy).cycleLongDrainingWorkersForTesting()
        let all = await spy.all
        XCTAssertEqual(all, ["worker-old"], "9 min is a cycle still in progress; only the 11-min row is due (control)")
    }

    func testDrainingSweepSkipsNonPoolHeldEventsAndStaleHeartbeat() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await addDraining(pool, worker: "worker-coord", label: "scout-coordinator", drainedMinutesAgo: 60)
        try await addDraining(pool, worker: "worker-holding", drainedMinutesAgo: 60, event: "E9")
        try await addDraining(pool, worker: "worker-assigned", drainedMinutesAgo: 60)
        try await addDraining(pool, worker: "worker-stale", drainedMinutesAgo: 60, heartbeat: nowMs() - 10 * 60_000)
        try await addDraining(pool, worker: "worker-old", drainedMinutesAgo: 60)
        let now = nowMs()
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workerEvents (id, type, payload, priority, status, assignedTo, createdAt, assignedAt)
                VALUES ('E8', 'task', '{}', 5, 'assigned', 'worker-assigned', ?, ?)
            """, arguments: [now, now])
        }
        await monitor(pool, spy).cycleLongDrainingWorkersForTesting()
        let all = await spy.all
        XCTAssertEqual(all, ["worker-old"], "only the plain pool row is cycled (control proves the query matches)")
    }

    func testDrainingCycleRequestIsNotRepeatedWithinCooldown() async throws {
        let pool = try makePool()
        let spy = CyclerSpy()
        try await addDraining(pool, worker: "worker-old", drainedMinutesAgo: 30)
        let h = monitor(pool, spy)
        await h.cycleLongDrainingWorkersForTesting()
        await h.cycleLongDrainingWorkersForTesting()
        let calls = await spy.calls
        XCTAssertEqual(calls, [["worker-old"]])
    }

    // MARK: - v47 drainingSince triggers

    func testDrainingSinceFollowsStatusChanges() async throws {
        let pool = try makePool()
        let now = nowMs()
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt)
                VALUES ('w1', 'sona-worker-1', 'idle', ?, ?)
            """, arguments: [now, now])
        }
        var w = try await workerRow(pool, "w1")
        XCTAssertNil(w.drainingSince)

        try await pool.write { db in try db.execute(sql: "UPDATE workers SET status = 'draining' WHERE workerId = 'w1'") }
        w = try await workerRow(pool, "w1")
        let stamped = try XCTUnwrap(w.drainingSince)
        XCTAssertLessThan(abs(stamped - nowMs()), 5_000, "stamped with the current unix ms")

        // Re-asserting draining (what heartbeats do) keeps the original clock.
        try await pool.write { db in
            try db.execute(sql: "UPDATE workers SET drainingSince = 1 WHERE workerId = 'w1'")
            try db.execute(sql: "UPDATE workers SET status = 'draining', lastHeartbeat = ? WHERE workerId = 'w1'", arguments: [nowMs()])
        }
        w = try await workerRow(pool, "w1")
        XCTAssertEqual(w.drainingSince, 1)

        try await pool.write { db in try db.execute(sql: "UPDATE workers SET status = 'idle' WHERE workerId = 'w1'") }
        w = try await workerRow(pool, "w1")
        XCTAssertNil(w.drainingSince, "leaving draining clears the clock")

        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt)
                VALUES ('w2', 'sona-worker-2', 'draining', ?, ?)
            """, arguments: [now, now])
        }
        w = try await workerRow(pool, "w2")
        XCTAssertNotNil(w.drainingSince, "a row inserted as draining is stamped too")
    }

    /// worker_drain, the MCP path the 12/15 dispatcher used, starts the clock.
    func testWorkerDrainActionStartsTheClock() async throws {
        let pool = try makePool()
        let now = nowMs()
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt)
                VALUES ('w1', 'sona-worker-1', 'idle', ?, ?)
            """, arguments: [now, now])
        }
        let drain = workerActions.first { $0.name == "worker_drain" }!
        _ = try await drain.handler(ActionContext(params: ActionParams(["workerId": "w1"]), dbPool: pool))
        let w = try await workerRow(pool, "w1")
        XCTAssertEqual(w.status, "draining")
        XCTAssertNotNil(w.drainingSince)
    }

    // MARK: - DispatchExclusion reads the camelCase spelling too

    func testEventPredicateHonorsCamelCaseExcludeKey() async throws {
        let pool = try makePool()
        let now = nowMs()
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workerEvents (id, type, payload, priority, status, createdAt)
                VALUES ('E1', 'task', '{"task_id":"T1","excludeSessionIds":["worker-6733166453"]}', 5, 'pending', ?)
            """, arguments: [now])
        }
        func eligible(_ worker: String) async throws -> Bool {
            let p = DispatchExclusion.eventPredicate(workerId: worker, sessionId: nil, sessionLabel: nil)
            return try await pool.read { db in
                try Bool.fetchOne(db, sql: "SELECT \(p.sql) FROM workerEvents WHERE id = 'E1'", arguments: p.arguments) ?? false
            }
        }
        let excluded = try await eligible("worker-6733166453")
        XCTAssertFalse(excluded, "the 12/15 enqueue spelling must exclude")
        let other = try await eligible("worker-2222222222")
        XCTAssertTrue(other, "control: an unlisted worker stays eligible")
    }
}
