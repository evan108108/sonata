import XCTest
@testable import Sonata

/// 12/23 worker-pool loop (scout-cloud, then Evan's Mac): a coordinator whose
/// Worker had left `WorkerManager.workers` kept `autoRestartEnabled = true`.
/// GhostWorkerReaper SIGTERMed its row-less process, it auto-restarted under
/// the same workerId, its registration deleted the in-pool sibling's row
/// (worker_register removes every other row with the label), and the
/// sibling's coordinator then did the same. restartAttempts reset on each
/// registration, so the 3-attempt bound never tripped.
///
/// Each test uses its own WorkerManager (never `.shared`) and never starts a
/// process: `scheduleRestart` is captured instead of run.
@MainActor
final class OrphanedCoordinatorRestartTests: XCTestCase {

    private func makeCoordinator(label: String = "sona-worker-6") -> (Worker, WorkerCoordinator) {
        let worker = Worker(label: label)
        let coordinator = WorkerCoordinator(worker: worker)
        worker.coordinator = coordinator
        return (worker, coordinator)
    }

    /// The regression test. With the ownership guard removed from
    /// handleExit, this returns .restart and schedules a restart.
    func test_orphanedCoordinator_isNotRestarted() {
        let manager = WorkerManager()
        let (_, coordinator) = makeCoordinator()
        var scheduled = 0

        let decision = coordinator.handleExit(exitCode: 36608, manager: manager) { _, _ in scheduled += 1 }

        XCTAssertEqual(decision, .orphaned)
        XCTAssertEqual(scheduled, 0, "an orphaned coordinator must not schedule a restart")
        XCTAssertFalse(coordinator.autoRestartEnabled, "the orphan is frozen so no later path revives it")
    }

    /// Control: the same exit on a Worker the pool owns does restart, so the
    /// orphan test can't pass on a handleExit that never restarts anything.
    func test_ownedCoordinator_isRestarted() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        manager.workers = [worker]
        var scheduled = 0

        let decision = coordinator.handleExit(exitCode: 36608, manager: manager) { _, _ in scheduled += 1 }

        if case .restart = decision {} else { XCTFail("expected .restart, got \(decision)") }
        XCTAssertEqual(scheduled, 1)
        XCTAssertTrue(coordinator.autoRestartEnabled)
    }

    /// Ownership is identity, not id: a different Worker carrying the same
    /// workerId (recovery init) doesn't make this coordinator's Worker owned.
    func test_sameIdDifferentInstance_isOrphaned() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        manager.workers = [Worker(label: worker.label, workerId: worker.id, sessionId: worker.sessionId)]

        XCTAssertEqual(coordinator.handleExit(exitCode: 36608, manager: manager) { _, _ in }, .orphaned)
    }

    /// A worker with a cycle or removal in flight is not restarted.
    func test_retiringWorker_isNotRestarted() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        manager.workers = [worker]
        manager.retiringWorkerIds.insert(worker.id)

        XCTAssertEqual(coordinator.handleExit(exitCode: 36608, manager: manager) { _, _ in }, .orphaned)
    }

    /// The Worker leaves the pool during the 3s restart delay: the delayed
    /// restart re-checks and stands down.
    func test_orphanedDuringDelay_restartStandsDown() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        manager.workers = [worker]
        var pending: (@MainActor () -> Void)?

        _ = coordinator.handleExit(exitCode: 36608, manager: manager) { _, work in pending = work }
        manager.workers = []

        XCTAssertFalse(coordinator.restartStillWanted(manager: manager))
        XCTAssertFalse(coordinator.autoRestartEnabled)
        XCTAssertNotNil(pending)
    }

    /// Registrations reset restartAttempts between exits (the 12/23 loop),
    /// but the time-window count still trips the bound.
    func test_restartBound_tripsAcrossRegistrations() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        manager.workers = [worker]
        let max = CycleSettings.shared.maxAutoRestarts
        let start = Date()
        var decisions: [WorkerCoordinator.ExitDecision] = []
        for i in 0...max {
            coordinator.restartAttempts = 0  // what each successful register does
            decisions.append(coordinator.handleExit(
                exitCode: 36608, manager: manager, now: start.addingTimeInterval(Double(i) * 60)) { _, _ in })
        }
        XCTAssertEqual(decisions.last, .bounded)
        XCTAssertFalse(coordinator.autoRestartEnabled)
    }

    /// Restarts spread wider than the window don't accumulate.
    func test_restartBound_windowExpires() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        manager.workers = [worker]
        let max = CycleSettings.shared.maxAutoRestarts
        let start = Date()
        for i in 0...max {
            coordinator.restartAttempts = 0
            let decision = coordinator.handleExit(
                exitCode: 36608, manager: manager,
                now: start.addingTimeInterval(Double(i) * (WorkerCoordinator.autoRestartWindow + 1))) { _, _ in }
            if case .restart = decision {} else { XCTFail("exit \(i): expected .restart, got \(decision)") }
        }
    }

    /// Every removal path that isn't removeWorker or a cycle teardown goes
    /// through detachWorkers, which freezes the coordinator.
    func test_detachWorkers_freezesCoordinator() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        let (other, otherCoordinator) = makeCoordinator(label: "sona-worker-5")
        manager.workers = [worker, other]

        manager.detachWorkers([worker.id], reason: "test")

        XCTAssertFalse(manager.workers.contains { $0 === worker })
        XCTAssertFalse(coordinator.autoRestartEnabled)
        XCTAssertTrue(otherCoordinator.autoRestartEnabled, "untouched workers keep auto-restart")
        XCTAssertEqual(coordinator.handleExit(exitCode: 36608, manager: manager) { _, _ in }, .stopped)
    }

    /// A late registration from an orphan, or from a process that already
    /// exited, must not go out: it would delete the live sibling's row.
    func test_registerSkipReason() {
        let manager = WorkerManager()
        let (worker, coordinator) = makeCoordinator()
        XCTAssertNotNil(coordinator.registerSkipReason(spawnPid: 0, manager: manager), "orphan")

        manager.workers = [worker]
        XCTAssertNil(coordinator.registerSkipReason(spawnPid: 0, manager: manager), "pid not captured: ownership decides")

        let me = getpid()
        worker.spawnedPid = me
        XCTAssertNil(coordinator.registerSkipReason(spawnPid: me, manager: manager), "live, current pid")

        worker.spawnedPid = 0  // what handleExit does on exit
        XCTAssertNotNil(coordinator.registerSkipReason(spawnPid: me, manager: manager), "process already exited")
    }
}
