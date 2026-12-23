import XCTest
import GRDB
import Logging
@testable import Sonata

/// scout-cloud, 12/23: a 4-slot pool had leftover offline rows for slots 5-7.
/// The 90-minute offline-resurrect pass deletes such rows and respawns their
/// slots. It checked only `userRemovedLabels`, which a restart empties, so cut
/// slots came back and the pool grew past its configured size.
///
/// Runs the real pass against a real DB and a private WorkerManager. The spawn
/// is captured, so no process starts, and `.shared` is never touched.
@MainActor
final class ResurrectAbovePoolSizeTests: XCTestCase {

    private let target = 4
    private let logger = Logger(label: "test.resurrect")

    private func makePool() throws -> DatabasePool {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return pool
    }

    /// An offline row 2h stale: past the pass's 90-minute cutoff.
    private func addStaleRow(_ pool: DatabasePool, id: String, label: String) async throws {
        let heartbeat = nowMs() - 2 * 60 * 60 * 1000
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt, currentEventId)
                VALUES (?, ?, 'offline', ?, ?, NULL)
            """, arguments: [id, label, heartbeat, heartbeat])
        }
    }

    private func remainingLabels(_ pool: DatabasePool) async throws -> [String] {
        try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT sessionLabel FROM workers ORDER BY sessionLabel")
        }
    }

    /// Runs one pass and returns the labels it spawned.
    private func runPass(_ pool: DatabasePool, manager: WorkerManager) async -> [String] {
        let target = self.target
        let spawned = SpawnLog()
        await resurrectAbandonedPoolSlots(
            dbPool: pool,
            logger: logger,
            enumerate: { [] },
            resurrect: { label in
                manager.attemptSlotResurrection(sessionLabel: label, target: target) { spawned.labels.append($0) }
            }
        )
        return spawned.labels
    }

    @MainActor private final class SpawnLog { var labels: [String] = [] }

    /// The regression test, with its control in the same pass: slot 4 is the
    /// last one inside the pool and must come back; 5 and 7 must not. All
    /// three rows go.
    func test_slotsAbovePoolSize_areCleanedUpButNotSpawned() async throws {
        let pool = try makePool()
        try await addStaleRow(pool, id: "w4", label: "sona-worker-4")
        try await addStaleRow(pool, id: "w5", label: "sona-worker-5")
        try await addStaleRow(pool, id: "w7", label: "sona-worker-7")

        let spawned = await runPass(pool, manager: WorkerManager())

        XCTAssertEqual(spawned, ["sona-worker-4"])
        let left = try await remainingLabels(pool)
        XCTAssertEqual(left, [], "rows above the pool size are deleted, not left to be rescanned")
    }

    /// The case the pass was built for (2026-07-15): the user clicked Add to
    /// open slot 5 of a 4-slot pool and its worker died. Nothing else refills
    /// it, so it still comes back.
    func test_slotTheUserAdded_isSpawnedAbovePoolSize() async throws {
        let pool = try makePool()
        let manager = WorkerManager()
        manager.workers = (1...target).map { Worker(label: "sona-worker-\($0)") }
        XCTAssertEqual(manager.claimNextAddedSlot(), "sona-worker-5")
        try await addStaleRow(pool, id: "w5", label: "sona-worker-5")
        try await addStaleRow(pool, id: "w6", label: "sona-worker-6")

        let spawned = await runPass(pool, manager: manager)

        XCTAssertEqual(spawned, ["sona-worker-5"], "5 was Added; 6 is only a leftover row")
    }

    /// With no `target` passed, the guard uses the same count that
    /// maintainPoolSize plans with.
    func test_defaultTarget_isConfiguredPoolSize() {
        let manager = WorkerManager()
        let size = WorkerManager.defaultWorkerCount
        var spawned: [String] = []
        XCTAssertTrue(manager.attemptSlotResurrection(sessionLabel: "sona-worker-\(size)") { spawned.append($0) })
        XCTAssertFalse(manager.attemptSlotResurrection(sessionLabel: "sona-worker-\(size + 1)") { spawned.append($0) })
        XCTAssertEqual(spawned, ["sona-worker-\(size)"])
    }

    func test_poolSlotIndex() {
        XCTAssertEqual(WorkerManager.poolSlotIndex(ofLabel: "sona-worker-12"), 12)
        XCTAssertNil(WorkerManager.poolSlotIndex(ofLabel: "sona-worker-x"))
        XCTAssertNil(WorkerManager.poolSlotIndex(ofLabel: "supervisor"))
    }
}
