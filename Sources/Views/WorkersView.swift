import SwiftUI
import SwiftTerm
import AppKit
import Combine
import GRDB

// MARK: - Worker Model

class Worker: ObservableObject, Identifiable {
    let id: String
    let label: String
    let sessionId: String  // Claude --session-id UUID for cycling/resume
    let engine: WorkerEngine  // Claude (default) or Goose — see WorkerEngine.swift
    /// Optional model override. nil → engine's hardcoded default (Anthropic-hosted).
    /// Prefix `local/` → resolve to the local chat server (Phase F.1 redirect).
    /// Bare name (no prefix) → passed through as `--model <name>` to the runner;
    /// useful for Anthropic model selection (claude-opus-4-7 etc., Phase F.4 UI).
    let model: String?

    @Published var status: WorkerStatus = .starting
    @Published var currentTask: String = ""
    @Published var currentEventId: String = ""
    @Published var taskStartedAt: Int64 = 0
    @Published var eventsHandled: Int = 0
    @Published var tasksSinceSpawn: Int = 0
    @Published var currentEventTokens: Int = 0
    @Published var currentSlug: String = ""
    @Published var currentCacheReadTokens: Int = 0
    @Published var currentInputTokens: Int = 0

    var currentCacheHitRate: Double? {
        currentInputTokens > 0
            ? Double(currentCacheReadTokens) / Double(currentInputTokens)
            : nil
    }

    let terminalView: LocalProcessTerminalView
    var coordinator: WorkerCoordinator?

    /// PID of the currently-running claude process, captured at spawn time
    /// (see WorkerCoordinator.startProcess). This is the SOURCE OF TRUTH for
    /// the kill path — it survives even when the coordinator's `weak var
    /// terminalView` collapses (SwiftUI view lifecycle can release the strong
    /// reference; the coordinator's weak ref then nils, `?.` chains all
    /// short-circuit to 0, and removeWorker's `if shellPid > 0` guard
    /// silently skips SIGKILL, leaking the process as a ghost). Zero means
    /// no process has been captured yet (fresh Worker, not-yet-started, or
    /// recovery pre-startProcess). Cleared on confirmed process exit.
    @Published var spawnedPid: pid_t = 0

    init(label: String, engine: WorkerEngine = WorkerEngine.defaultEngine, model: String? = nil) {
        self.id = "worker-\(Date().timeIntervalSince1970.description.replacingOccurrences(of: ".", with: "").suffix(10))"
        self.label = label
        self.sessionId = UUID().uuidString.lowercased()
        self.engine = engine
        self.model = model
        self.terminalView = DropEnabledTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        terminalView.applyWarmChrome()
    }

    /// Recovery init: reuse a candidate's prior workerId + sessionId so the
    /// engine resumes the existing session on relaunch (sonata-restart-recovery-v0-plan §4).
    /// Engine defaults to `.claude` — recovered workers stay on Claude until the
    /// `engine` column is persisted in the workers table (T4 follow-up).
    init(label: String, workerId: String, sessionId: String, engine: WorkerEngine = .claude, model: String? = nil) {
        self.id = workerId
        self.label = label
        self.sessionId = sessionId
        self.engine = engine
        self.model = model
        self.terminalView = DropEnabledTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        terminalView.applyWarmChrome()
    }

    func startProcess(restartNudge: Bool = false, taskId: String? = nil, lastEventId: String? = nil) {
        let coord = WorkerCoordinator(worker: self)
        self.coordinator = coord
        terminalView.processDelegate = coord
        coord.terminalView = terminalView
        coord.startProcess(restartNudge: restartNudge, taskId: taskId, lastEventId: lastEventId)
    }

    enum WorkerStatus: String {
        case starting = "Starting"
        case idle = "Idle"
        case busy = "Busy"
        case offline = "Offline"
        case restarting = "Restarting"
        case draining = "Draining"

        var color: SwiftUI.Color {
            switch self {
            case .starting, .restarting: return .yellow
            case .idle: return .green
            case .busy: return .orange
            case .offline: return .red
            case .draining: return .purple
            }
        }

        var icon: String {
            switch self {
            case .starting: return "arrow.clockwise.circle"
            case .idle: return "checkmark.circle"
            case .busy: return "bolt.circle.fill"
            case .offline: return "xmark.circle"
            case .restarting: return "arrow.clockwise"
            case .draining: return "arrow.triangle.2.circlepath"
            }
        }
    }
}

// MARK: - Worker Manager

class WorkerManager: ObservableObject {
    static let shared = WorkerManager()

    @Published var workers: [Worker] = []
    @Published var selectedWorkerId: String?
    @Published var isCyclingPaused: Bool = CycleSettings.shared.pauseCycling

    /// Live count of workers in `.busy` status. Kept in sync via Combine
    /// subscriptions to each `Worker.$status` because `Worker` is a class —
    /// mutating `workers[i].status` does NOT trigger `@Published var workers`
    /// to re-emit. Without this, the nav-rail badge only refreshes when the
    /// containing view re-renders for some unrelated reason (clicking any
    /// nav-rail item triggered a re-render via the `selectedTab` change).
    @Published var busyWorkerCount: Int = 0

    private var healthTimer: Timer?
    private let cycleStrategy: CycleStrategy = TaskCountStrategy()
    private var cycleFailureCount: [String: Int] = [:]  // worker label → consecutive failures
    /// Workers with a cycle or removal in flight (cycleWorker / removeWorker
    /// started and has not finished or aborted). This, not worker.status, is
    /// what makes cycleWorkerById skip: pollHealth copies the DB's 'draining'
    /// into worker.status every 5s, so a worker someone drained with
    /// worker_drain would otherwise never be cyclable.
    /// Internal (not private) so tests can stage a retiring worker.
    var retiringWorkerIds = Set<String>()
    private var statusObservers: [String: AnyCancellable] = [:]  // worker.id → status sub
    private var workersArraySub: AnyCancellable?

    /// Labels the user explicitly removed via the Remove menu. Read by
    /// `computePoolMaintainPlan` to distinguish user-intended empty slots
    /// (leave gone) from vanished workers (refill). Not persisted — after
    /// an app restart the full pool comes back. Users who want a smaller
    /// standing pool set `defaultWorkerCount` in Settings.
    ///
    /// Cycle (Restart) does NOT populate this — cycling wants a
    /// replacement, so the slot is intentionally re-spawned right after
    /// the old process exits. Only Remove writes here.
    private var userRemovedLabels: Set<String> = []

    /// Slots the user opened with an Add button since launch, i.e. on
    /// purpose, even above `defaultWorkerCount`. Read by
    /// `attemptSlotResurrection`, which otherwise leaves slots above the
    /// count dead. Not persisted, for the same reason as
    /// `userRemovedLabels`: after a restart the pool is 1...defaultWorkerCount.
    private var userAddedLabels: Set<String> = []

    private static let poolSlotPrefix = "sona-worker-"

    /// N for `sona-worker-N`, nil for any other label.
    static func poolSlotIndex(ofLabel label: String) -> Int? {
        guard label.hasPrefix(poolSlotPrefix) else { return nil }
        return Int(label.dropFirst(poolSlotPrefix.count))
    }

    /// Default number of workers to spawn on launch — stored in UserDefaults.
    static var defaultWorkerCount: Int {
        get {
            let val = UserDefaults.standard.integer(forKey: "defaultWorkerCount")
            return val > 0 ? val : 2
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "defaultWorkerCount")
        }
    }

    /// Whether to respawn recovery workers on app launch (sonata-restart-recovery v0).
    /// Defaults to ON (the feature is the point of v0). Stored in UserDefaults so
    /// settings UI can toggle without env-var fiddling. Reads SONATA_RESTART_RECOVERY
    /// env as an override for testing if set to "0" or "1".
    static var restartRecoveryEnabled: Bool {
        get {
            if let env = ProcessInfo.processInfo.environment["SONATA_RESTART_RECOVERY"] {
                return env == "1"
            }
            if UserDefaults.standard.object(forKey: "restartRecoveryEnabled") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "restartRecoveryEnabled")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "restartRecoveryEnabled")
        }
    }

    /// Config — mirrors SonaWorkers Config. Resolution lives in `ClaudeBinary`.
    static var claudeBinary: String { ClaudeBinary.resolvedPath() }

    /// Goose binary path (no-fork engine, T3) — `SONA_GOOSE_BINARY` override or
    /// the usual install locations. Delegates to the pure resolver in
    /// `GooseEngineBinding` so it stays testable.
    static var gooseBinary: String {
        GooseEngineBinding.binary()
    }

    /// Resolve the executable for a worker's engine. Claude is the default;
    /// Goose is opt-in. New engines slot in here.
    static func binary(for engine: WorkerEngine) -> String {
        switch engine {
        case .claude: return claudeBinary
        case .goose: return gooseBinary
        }
    }

    static var workingDirectory: String {
        ProcessInfo.processInfo.environment["SONA_WORKING_DIR"]
            ?? "\(ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory())/.sonata/worker"
    }

    static var skipPermissions: Bool {
        ProcessInfo.processInfo.environment["SONA_SKIP_PERMISSIONS"] != "0"
    }

    static var channelServer: String? {
        ProcessInfo.processInfo.environment["SONA_CHANNEL_SERVER"] ?? "sonata-bridge"
    }

    static var healthEndpoint: String? {
        ProcessInfo.processInfo.environment["SONA_HEALTH_ENDPOINT"] ?? "http://localhost:3211/api/worker/status"
    }

    init() {
        // Health polling is started by SonataApp boot AFTER respawnRecoveryWorkers
        // and spawnDefaultWorkers populate the workers collection. Starting it here
        // would race the recovery: pollHealth → maintainPoolSize → addWorker(label:)
        // would spawn fresh-ID Workers in slots before the recovery workers appear.

        // Re-subscribe to each Worker's @Published status whenever the workers
        // array changes (spawn / remove / restart). Keeps busyWorkerCount in
        // sync so the nav-rail badge updates without waiting for any other
        // view to force a re-render of ContentView.
        workersArraySub = $workers.sink { [weak self] newWorkers in
            self?.reconcileWorkerStatusObservers(for: newWorkers)
        }
    }

    private func reconcileWorkerStatusObservers(for currentWorkers: [Worker]) {
        let liveIds = Set(currentWorkers.map(\.id))
        // Drop subscriptions for workers that left the pool.
        for id in statusObservers.keys where !liveIds.contains(id) {
            statusObservers.removeValue(forKey: id)
        }
        // Add subscriptions for workers we haven't seen yet. Worker.$status
        // emits on initial subscribe AND every mutation, so the first sink
        // also seeds busyWorkerCount correctly.
        for worker in currentWorkers where statusObservers[worker.id] == nil {
            statusObservers[worker.id] = worker.$status
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.recomputeBusyWorkerCount()
                }
        }
        recomputeBusyWorkerCount()
    }

    private func recomputeBusyWorkerCount() {
        let next = workers.filter { $0.status == .busy }.count
        if busyWorkerCount != next {
            busyWorkerCount = next
        }
    }

    /// Spawn the default number of workers on app launch.
    /// Called from SonataApp after the HTTP server is ready.
    ///
    /// `reservingFor` is the count of recovery workers already pre-populated by
    /// `respawnRecoveryWorkers()`. Slot indices `1...reservingFor` are skipped so
    /// recovery workers and fresh-default workers don't double-allocate the pool
    /// (sonata-restart-recovery-v0-plan §4).
    @MainActor
    func spawnDefaultWorkers(reservingFor: Int = 0) {
        // `reservingFor` is the count of recovery workers respawnRecoveryWorkers
        // already populated, but recovery preserves each worker's ORIGINAL
        // label (sona-worker-2, sona-worker-4, etc.) — so we can't assume the
        // first `reservingFor` slots (1..N) are taken. Scan in-memory workers
        // by label, then fill any sona-worker-<i> slot up to defaultWorkerCount
        // whose label isn't already in use. Fixes the 3/4 startup hang on
        // Scout 2026-06-22 where sona-worker-1 had been offline pre-restart
        // so recovery brought back 2/3/4 — and the old prefix-count loop
        // tried to spawn sona-worker-4 as a duplicate, leaving slot 1 empty.
        let target = WorkerManager.defaultWorkerCount
        guard target > 0 else { return }
        var existingLabels = Set(workers.map { $0.label })
        var slotIdx = 1
        let maxSlotScan = max(target, 32) * 4   // safety bound against runaway
        while workers.count < target && slotIdx <= maxSlotScan {
            let label = "sona-worker-\(slotIdx)"
            if !existingLabels.contains(label) {
                addWorker(label: label)
                existingLabels.insert(label)
            }
            slotIdx += 1
        }
    }

    /// Try to respawn a worker into the given slot label. Respects
    /// `userRemovedLabels` — if the user explicitly Removed this slot,
    /// don't resurrect it. Callers (the periodic offline-resurrect task)
    /// should DELETE the stale DB row first, THEN call this to spawn a
    /// fresh replacement in the same slot.
    ///
    /// Slots above the pool size are skipped too, unless the user Added
    /// them since launch. `userRemovedLabels` is empty after a restart, so
    /// without this the leftover rows of slots that were cut came back 90
    /// minutes later, and maintainPoolSize never prunes above the target
    /// (scout-cloud, 12/23: slots 5-7 of a 4-slot pool). A slot the user
    /// Added is the case this path was built for (2026-07-15): nothing else
    /// refills it when its worker dies.
    ///
    /// Returns true if a new Worker was spawned. Returns false when the
    /// slot was intentionally removed, is above the pool size, or a Worker
    /// with the same label somehow already exists in the local array
    /// (defense against the resurrection racing with a natural addWorker path).
    ///
    /// `target` defaults to the count maintainPoolSize plans with. Tests
    /// pass it, and `spawn`, so that no process is started.
    @MainActor
    @discardableResult
    func attemptSlotResurrection(
        sessionLabel: String,
        target: Int = WorkerManager.defaultWorkerCount,
        spawn: ((String) -> Void)? = nil
    ) -> Bool {
        if userRemovedLabels.contains(sessionLabel) {
            print("[resurrect] skipped \(sessionLabel) — in userRemovedLabels")
            return false
        }
        guard let slot = WorkerManager.poolSlotIndex(ofLabel: sessionLabel) else {
            print("[resurrect] skipped \(sessionLabel) — not a numbered pool slot")
            return false
        }
        if slot > target && !userAddedLabels.contains(sessionLabel) {
            print("[resurrect] skipped \(sessionLabel) — above pool size \(target)")
            return false
        }
        if workers.contains(where: { $0.label == sessionLabel }) {
            print("[resurrect] skipped \(sessionLabel) — a Worker with that label already exists locally")
            return false
        }
        print("[resurrect] spawning fresh worker into \(sessionLabel)")
        if let spawn { spawn(sessionLabel) } else { addWorker(label: sessionLabel) }
        return true
    }

    /// On-demand repair for the "DB has a worker the UI doesn't" drift.
    ///
    /// Motivation: `pollHealth`'s reconciliation is one-way — it looks up
    /// LOCAL Workers in the server's list and updates them; it never goes
    /// the reverse direction. So if the local `workers` array loses a
    /// Worker instance while the underlying claude process keeps running
    /// and heartbeating (see the maintainPoolSize false-positive-displace
    /// path, since fixed; or a cycle spawn whose new Worker never gets
    /// appended; or any future drift path), there is no automatic route
    /// back. The affected slot is invisible in the UI even though it's
    /// doing real work.
    ///
    /// This method is the manual reconciliation counterpart. Callers pass
    /// a list of DB workerId/label/sessionId triples that a query proved
    /// are in the workers table but not in `self.workers`. For each
    /// candidate whose claude process is still alive on the host (pgrep
    /// via `GhostWorkerReaper.enumerateWorkerProcesses`), a fresh Worker
    /// is constructed via the recovery init (which preserves the id) and
    /// appended, with `spawnedPid` set from the pgrep result.
    ///
    /// Adoption limitation: no `WorkerCoordinator` is attached to the
    /// process (the PTY that owns it belongs to a prior spawn path that
    /// SwiftUI can't rebuild across boots). Consequences:
    ///   • Visible in UI with correct status/heartbeat/currentEventId — YES.
    ///   • Receives dispatched events via its own MCP SSE — YES.
    ///   • GhostWorkerReaper reaps if the process truly dies — YES.
    ///   • "Remove" menu still kills it via `worker.spawnedPid` pgrep
    ///     fallback — YES.
    ///   • Coordinator's auto-restart on process crash — NO, but the
    ///     pool maintainer's next-tick refill covers that.
    ///
    /// Returns the workerIds actually adopted.
    @MainActor
    func adoptOrphans(
        candidates: [(workerId: String, label: String, sessionId: String)]
    ) async -> [String] {
        let knownIds = Set(workers.map { $0.id })
        // Unknown liveness adopts nothing: adoption needs a known pid. Two
        // pids for one workerId (a restart overlapping its predecessor) keep
        // the first; uniqueKeysWithValues would trap on them, a path that
        // never ran on real data while pgrep returned nothing (pre-12/11).
        let livePidByWorkerId: [String: pid_t] = Dictionary(
            (await GhostWorkerReaper.enumerateWorkerProcesses() ?? [])
                .map { ($0.workerId, $0.pid) },
            uniquingKeysWith: { first, _ in first }
        )
        var adopted: [String] = []
        for c in candidates {
            if knownIds.contains(c.workerId) { continue }
            guard let pid = livePidByWorkerId[c.workerId] else { continue }
            let worker = Worker(
                label: c.label,
                workerId: c.workerId,
                sessionId: c.sessionId
            )
            worker.spawnedPid = pid
            // No startProcess — the process is already running; a fresh
            // startProcess would spawn a duplicate. Leave coordinator nil;
            // pollHealth's forward loop will fill status/currentEventId
            // from serverState on the next tick.
            workers.append(worker)
            adopted.append(c.workerId)
            print("[reconcile] adopted \(c.label) workerId=\(c.workerId) pid=\(pid)")
        }
        return adopted
    }

    /// Restart-recovery v0 (T4): on app boot, find workers whose `lastHeartbeat`
    /// is stale AND whose `currentEventId` points to a still-active task, then
    /// spawn replacement processes reusing the prior `workerId`/`sessionId`/
    /// `sessionLabel`. claude resumes the existing JSONL session and the bridge
    /// fires a one-shot `sonata_restart` channel event so the worker knows it's
    /// resumed. Returns the count of recoveries actually started so
    /// `spawnDefaultWorkers(reservingFor:)` doesn't double-allocate slots.
    @MainActor
    func respawnRecoveryWorkers(dbPool: DatabasePool) async -> Int {
        let now = nowMs()
        // Boot-time recovery: every existing worker is dead (Sonata just started;
        // none have heartbeated yet). The runtime 30s stale threshold doesn't
        // apply — pass Int64.max so the lastHeartbeat filter accepts any row.
        let candidates = findStaleWorkersWithActiveWork(
            in: dbPool,
            cutoffMs: Int64.max,
            taskMaxAgeMs: now - 86_400_000
        )
        if candidates.isEmpty {
            return 0
        }

        var spawned = 0
        for candidate in candidates {
            let priorAgeSec: Int64
            do {
                priorAgeSec = try await dbPool.write { db -> Int64 in
                    let row = try Row.fetchOne(db, sql: """
                        SELECT lastHeartbeat FROM workers WHERE workerId = ?
                    """, arguments: [candidate.workerId])
                    let age = (row?["lastHeartbeat"] as? Int64).map { (now - $0) / 1000 } ?? 0
                    // Set status='busy' directly — the worker has currentEventId
                    // pointing at an active task, so the derived-state rule is
                    // already busy. Setting 'recovering' first and letting heartbeat
                    // resolve it adds 15-30s of UI lag where the worker shows idle.
                    try db.execute(sql: """
                        UPDATE workers SET status = 'busy', lastHeartbeat = ?
                        WHERE workerId = ?
                    """, arguments: [now, candidate.workerId])
                    return age
                }
            } catch {
                print("[restart-recovery] skipped workerId=\(candidate.workerId) taskId=\(candidate.taskId) reason=db-write-failed:\(error.localizedDescription)")
                continue
            }

            print("[restart-recovery] respawning workerId=\(candidate.workerId) taskId=\(candidate.taskId) priorSessionAge=\(priorAgeSec)")

            let label = candidate.sessionLabel.isEmpty ? "sona-worker-recovery" : candidate.sessionLabel
            let worker = Worker(label: label, workerId: candidate.workerId, sessionId: candidate.sessionId)
            workers.append(worker)
            selectedWorkerId = worker.id
            let taskId = candidate.taskId
            let lastEventId = candidate.currentEventId
            // Only resume the prior Claude session if its JSONL actually
            // exists on disk. Otherwise `claude --resume <id>` exits with
            // "No conversation found with session ID: <id>" and the worker
            // crash-loops forever. This guard exists in the auto-restart
            // path (line ~1255) but was missing here — surfaced 2026-06-22
            // on Scout where a worker had its sessionId persisted in the
            // DB but no transcript was ever written (probably crashed
            // before the first JSONL flush). The auto-restart path then
            // also picks the no-resume path via the same helper, but
            // doesn't carry forward `lastEventId`, so the recovered
            // worker has no event context — the typed-Continue nudge
            // (now gated on DB currentEventId, not lastEventId) picks
            // that up at +14s.
            let canResume = WorkerCoordinator.sessionJSONLExists(sessionId: candidate.sessionId)
            if !canResume {
                print("[restart-recovery] sessionJSONL missing for workerId=\(candidate.workerId) sessionId=\(candidate.sessionId) — spawning fresh (--session-id) instead of --resume")
            }
            DispatchQueue.main.async {
                worker.startProcess(restartNudge: canResume, taskId: taskId, lastEventId: lastEventId)
            }
            spawned += 1
        }

        print("[restart-recovery] recovered \(spawned) workers")
        return spawned
    }

    /// Pure value type carrying the planned mutations for `maintainPoolSize`.
    /// Exposed so unit tests can exercise the planning logic without
    /// instantiating real `Worker` objects (which spin up AppKit views).
    struct PoolMaintainPlan: Equatable {
        /// Labels of new workers to spawn (e.g. "sona-worker-2").
        let toSpawn: [String]
        /// IDs of stale `.offline` workers to displace before spawning their
        /// slot's replacement.
        let toDisplace: [String]
    }

    /// Minimal projection of `Worker` fields used by `computePoolMaintainPlan`.
    struct WorkerSlotInfo: Equatable {
        let id: String
        let label: String
        let status: Worker.WorkerStatus
    }

    /// Pure planning function for pool maintenance. Distinguishes three
    /// slot states:
    ///   • Slot has a live occupant  → nothing to do.
    ///   • Slot has ONLY .offline occupants (stale) → toDisplace + toSpawn.
    ///   • Slot has NO occupants → depends on whether the user removed it.
    ///     If the label is in `userRemovedLabels` the slot stays empty;
    ///     otherwise the worker vanished (crashed / process died / cycled
    ///     without a replacement landing) and the slot gets refilled.
    ///
    /// In-flight states (`.starting`, `.restarting`, `.draining`) still
    /// occupy the slot so a normal cycle doesn't double-spawn.
    ///
    /// History:
    ///   2026-05-18: status-aware refill landed for the pool-stuck-at-1/2
    ///     incident — `.offline` was being treated as occupied.
    ///   2026-06-10 (63f7e71): refill restricted to stale slots only — the
    ///     intent was to stop user-removed workers respawning on the next
    ///     health tick. Correct intent, wrong signal: "empty slot" also
    ///     matched the vanish path (worker completed a task and its
    ///     process/row disappeared), so vanished slots stopped refilling
    ///     too. AE II reported the regression 2026-07-13 after a healthy
    ///     2-worker pool dropped to 1/2 and never healed.
    ///   2026-07-13: added `userRemovedLabels` set as the explicit signal
    ///     for "the user removed this slot." Menu-removal writes to it;
    ///     addWorker clears the label from it (explicit re-add). Vanish
    ///     paths never touch it, so vanished slots refill correctly.
    static func computePoolMaintainPlan(
        target: Int,
        workers: [WorkerSlotInfo],
        userRemovedLabels: Set<String> = []
    ) -> PoolMaintainPlan {
        guard target > 0 else { return PoolMaintainPlan(toSpawn: [], toDisplace: []) }
        var bySlot: [Int: [WorkerSlotInfo]] = [:]
        for w in workers {
            guard let idx = poolSlotIndex(ofLabel: w.label) else { continue }
            bySlot[idx, default: []].append(w)
        }
        var toSpawn: [String] = []
        var toDisplace: [String] = []
        for idx in 1...target {
            let label = "\(poolSlotPrefix)\(idx)"
            let occupants = bySlot[idx] ?? []
            if occupants.isEmpty {
                // Vanish vs user-removed. The user-removed set is the
                // authoritative "leave this alone" signal; anything else
                // gets refilled.
                if userRemovedLabels.contains(label) { continue }
                toSpawn.append(label)
                continue
            }
            let liveOccupants = occupants.filter { $0.status != .offline }
            if liveOccupants.isEmpty {
                for stale in occupants where stale.status == .offline {
                    toDisplace.append(stale.id)
                }
                toSpawn.append(label)
            }
        }
        return PoolMaintainPlan(toSpawn: toSpawn, toDisplace: toDisplace)
    }

    /// Ensure the pool has a Worker for every slot index in 1...defaultWorkerCount.
    /// Called from pollHealth and from any removal path so that pollHealth-driven
    /// removals (displaced predecessors, drained-and-vanished) and coordinator-driven
    /// removals don't leave the pool below its configured size. Fills gaps by index
    /// (e.g. sona-worker-1 missing while sona-worker-2 exists → spawn sona-worker-1)
    /// rather than appending sona-worker-N+1, which would create duplicate-label
    /// drift over time. Status-aware via `computePoolMaintainPlan`.
    /// `async` because the liveness cross-check shells out to `pgrep`; that runs
    /// off both the cooperative pool and the main thread (SCT-4 / UI hang).
    @MainActor
    @discardableResult
    /// True while the pool still owns `worker`: this exact Worker instance
    /// (identity, not label or id) is in `workers` and no cycle or removal
    /// has claimed it. A coordinator whose Worker fails this check is an
    /// orphan. Nothing shows it, nothing kills it on purpose, and its
    /// registration deletes the rows of the Workers that ARE in the pool
    /// (worker_register removes every other row with its sessionLabel).
    /// 12/23 on scout-cloud and on Evan's Mac: two coordinators per slot
    /// took turns registering, the reaper SIGTERMed whichever had no row,
    /// and its auto-restart re-registered it, forever.
    func ownsLiveWorker(_ worker: Worker) -> Bool {
        workers.contains { $0 === worker } && !retiringWorkerIds.contains(worker.id)
    }

    /// The only way to take Workers out of `workers` without going through
    /// removeWorker or a cycle teardown. It freezes each coordinator and
    /// kills its process first, so no path can leave a live, auto-restarting
    /// coordinator behind with no Worker in the pool. A worker with a cycle or
    /// removal in flight is only frozen: that path owns its kill.
    func detachWorkers(_ ids: Set<String>, reason: String) {
        guard !ids.isEmpty else { return }
        let grace = CycleSettings.shared.sigtermGrace
        for worker in workers where ids.contains(worker.id) {
            worker.coordinator?.autoRestartEnabled = false
            let pid = worker.spawnedPid
            if retiringWorkerIds.contains(worker.id) || pid <= 0 {
                print("[pool] detach (\(reason)): \(worker.label) \(worker.id) — coordinator frozen")
                continue
            }
            print("[pool] detach (\(reason)): \(worker.label) \(worker.id) — coordinator frozen, SIGTERM pid=\(pid)")
            kill(pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
                if kill(pid, 0) == 0 {
                    print("[pool] detach: pid \(pid) survived SIGTERM — SIGKILL")
                    kill(pid, SIGKILL)
                }
            }
        }
        workers.removeAll { ids.contains($0.id) }
        if let selected = selectedWorkerId, ids.contains(selected) {
            selectedWorkerId = workers.first?.id
        }
    }

    func maintainPoolSize() async -> [String] {
        let target = WorkerManager.defaultWorkerCount
        let snapshot = workers.map {
            WorkerSlotInfo(id: $0.id, label: $0.label, status: $0.status)
        }
        let plan = WorkerManager.computePoolMaintainPlan(
            target: target,
            workers: snapshot,
            userRemovedLabels: userRemovedLabels
        )

        // Live-process guard against false-positive .offline displacement.
        //
        // `pollHealth` marks a Worker `.offline` when `/api/worker/list`
        // doesn't include its workerId in a single tick — which happens
        // routinely during MCP reconnect at task-pickup, brief heartbeat
        // gaps under load, or when a fresh cycle-spawned Worker's
        // registration lags its process. If maintainPoolSize acted on
        // that transient state, it dropped the local Worker instance from
        // the SwiftUI array WITHOUT killing the process or unregistering
        // the DB row (the displace path was array-removeAll only). The
        // actual claude process kept running, kept heartbeating, kept
        // picking up dispatched events — but the UI could no longer show
        // it because no local Worker instance held its id. Evan hit this
        // 2026-07-13: the Workers tab showed only slots 2-3-4 while a
        // prStar review ran to completion on the invisible sona-worker-1
        // (worker-8454177961, pid 85207).
        //
        // Guard: before displacing a .offline Worker, cross-check whether
        // the claude process for that slot is actually still alive. If
        // yes, the .offline was noise — skip the displace and skip the
        // matching refill. Symmetric with the supervisor rulebook stance
        // (`Sources/Sonata/Resources/supervisor/CLAUDE.md`): offline is
        // a NOISY liveness signal; process-dead is the real one.
        var displacedSet = Set(plan.toDisplace)
        var toSpawn = plan.toSpawn
        if !displacedSet.isEmpty {
            // Unknown liveness (pgrep failed or unparseable) counts every
            // candidate as alive: displacing a live worker strands its
            // session outside the pool with its SSE stream still open.
            let liveWorkerIds: Set<String>
            if let processes = await GhostWorkerReaper.enumerateWorkerProcesses() {
                liveWorkerIds = Set(processes.map { $0.workerId })
            } else {
                print("[pool] process liveness unknown — displacing nothing this pass")
                liveWorkerIds = displacedSet
            }
            var kept: [String] = []
            for staleId in plan.toDisplace {
                guard let stale = workers.first(where: { $0.id == staleId }) else { continue }
                // The Worker.id is the workerId the local instance registered
                // under, so it's the exact key pgrep would surface in an
                // mcp-cfg path. If the pgrep list contains it, the process
                // is up.
                if liveWorkerIds.contains(stale.id) {
                    displacedSet.remove(staleId)
                    // Also cancel the refill for that slot — a live process
                    // occupies it, we don't want to double-spawn.
                    if let idx = toSpawn.firstIndex(of: stale.label) {
                        toSpawn.remove(at: idx)
                    }
                    kept.append(stale.label)
                }
            }
            if !kept.isEmpty {
                print("[pool] kept \(kept.count) offline worker(s) with live process — refill skipped: \(kept.joined(separator: ", "))")
            }
        }

        // Displace remaining stale .offline workers (process really dead)
        // so addWorker's max-index search and pollHealth's later reconcile
        // pass don't observe two entries for the same slot.
        for displacedId in displacedSet {
            if let stale = workers.first(where: { $0.id == displacedId }) {
                print("[pool] displaced offline worker \(stale.label)")
                alertSupervisor(message: "Replacing offline worker \(stale.label) — auto-spawn refilling slot")
            }
        }
        // pgrep found no process, but the coordinator may be inside its 3s
        // auto-restart window. Freeze it so it can't come back as an orphan.
        detachWorkers(displacedSet, reason: "displaced offline")

        // The plan came from a snapshot taken before the pgrep await above.
        // Re-check each slot now: a cycle's replacement or a restart may
        // have filled it meanwhile, and a second Worker on one label is how
        // the 12/23 loop started (14:15:39 local: cycle spawned
        // worker-3339524111, then "missing slot" spawned worker-3349560546).
        var spawned: [String] = []
        for label in toSpawn {
            if workers.contains(where: { $0.label == label && $0.status != .offline }) {
                print("[pool] slot \(label) filled since plan — spawn skipped")
                continue
            }
            print("[pool] missing slot — spawning \(label)")
            addWorker(label: label)
            spawned.append(label)
        }
        return spawned
    }

    /// Label for a worker the user is Adding (the Add buttons pass no label;
    /// every programmatic refill names its slot). Records the slot as
    /// user-added so it can be resurrected above the pool size.
    func claimNextAddedSlot() -> String {
        let highest = workers.compactMap { WorkerManager.poolSlotIndex(ofLabel: $0.label) }.max() ?? 0
        let label = "\(WorkerManager.poolSlotPrefix)\(highest + 1)"
        userAddedLabels.insert(label)
        return label
    }

    func addWorker(label: String? = nil, engine: WorkerEngine = WorkerEngine.defaultEngine, model: String? = nil) {
        let workerLabel = label ?? claimNextAddedSlot()
        // Explicit re-add clears any prior user-removal for this label so
        // maintainPoolSize resumes treating vanishes here as refill-worthy.
        userRemovedLabels.remove(workerLabel)
        let worker = Worker(label: workerLabel, engine: engine, model: model)
        workers.append(worker)
        selectedWorkerId = worker.id
        DispatchQueue.main.async {
            worker.startProcess()
        }
    }

    /// Remove a worker permanently. Guarantees three things end-state:
    ///   (a) the underlying claude PTY is dead — verified via kill(pid, 0),
    ///       not just "we sent SIGKILL and hoped." An unkillable process
    ///       fires a supervisor alert instead of leaking silently.
    ///   (b) the workers DB row is DELETEd — so no dispatcher can pick this
    ///       workerId again, even if the process somehow survives.
    ///   (c) any in-flight event is re-enqueued (assignedTo=NULL,
    ///       status='pending') atomically with the row DELETE, via
    ///       worker_unregister — no lost work.
    ///
    /// Failure mode this replaces: the previous flow marked the row
    /// 'draining', SIGTERM'd, then SIGKILL'd after sigtermGrace and left DB
    /// cleanup to the 30s-stale sweeper. If SIGTERM/SIGKILL didn't take (PTY
    /// child reparented, monitor cancelled early, whatever), the process kept
    /// heartbeating, the sweeper's `lastHeartbeat < cutoff` guard never
    /// matched, the row lingered as 'draining', and — in the observed bug —
    /// some other path (worker_undrain from a racing spawn-failure recovery,
    /// or a lost drain POST that never landed) flipped it back to 'idle',
    /// letting `SonataChannelServer.findIdleWorker` re-dispatch to a UI-
    /// invisible ghost worker that kept eating memory and completing tasks.
    ///
    /// Sequence: freeze coordinator → capture shellPid → drain (belt for the
    /// race window before SIGKILL) → SIGTERM → wait sigtermGrace → verify via
    /// kill(pid, 0) → SIGKILL if still alive → verify again with 2s of
    /// polling → alert if refused to die → unregister (DELETE + re-enqueue)
    /// → remove from UI. Every step runs even if a prior step failed, so we
    /// never leave the DB row alive on a kill failure.
    /// `async` for the same reason as `maintainPoolSize` — the `pgrep` fallback
    /// that recovers a lost shell pid must not block the caller's thread.
    ///
    /// Deliberately NOT `@MainActor`: the post-SIGTERM verify below has to stay
    /// on a GCD queue (it sleeps in 200ms slices, which must not land on the
    /// cooperative pool), and isolating the whole method to the main actor would
    /// make that closure capture a main-actor-bound `self`. The two terminal-view
    /// touches are awaited individually instead.
    func removeWorker(_ worker: Worker) async {
        let slotLabel = worker.label
        let sigtermGrace = CycleSettings.shared.sigtermGrace
        let workerId = worker.id
        let port = Int(ProcessInfo.processInfo.environment["SONATA_PORT"] ?? "") ?? 3211

        // Record the user intent BEFORE draining. Once the label is in this
        // set, computePoolMaintainPlan will skip that slot; without it, the
        // next pollHealth tick would treat the resulting empty slot as a
        // vanish and immediately respawn — which is exactly the "silently
        // respawn on tick" bug 63f7e71 tried to fix.
        userRemovedLabels.insert(slotLabel)
        userAddedLabels.remove(slotLabel)

        // Resolve the pid via three fallback sources in order of trust:
        //   1. Worker.spawnedPid — captured at startProcess time on the Worker
        //      instance (strong ref). Survives coordinator/terminalView being
        //      released (SwiftUI view lifecycle nils the coordinator's
        //      `weak var terminalView`).
        //   2. Coordinator chain (legacy) — worker.coordinator?.terminalView?
        //      .process?.shellPid. Silently returns 0 when the weak ref
        //      collapses. Historical primary source; the load-bearing bug
        //      that caused ghost workers before D1 (2026-07-08).
        //   3. pgrep by mcp-cfg path — asks the OS for the current pid
        //      running with THIS workerId's mcp-cfg. Belt for the case where
        //      spawnedPid was never captured (fresh Worker construction that
        //      predates the fix, recovery init) and the coordinator chain
        //      is already nil.
        let spawnedPid = worker.spawnedPid
        let coordPid = await worker.coordinator?.terminalView?.process?.shellPid ?? 0
        var pgrepPid: pid_t = 0
        if spawnedPid == 0 && coordPid == 0 {
            pgrepPid = (await GhostWorkerReaper.enumerateWorkerProcesses() ?? [])
                .first(where: { $0.workerId == workerId })?.pid ?? 0
        }
        let shellPid: pid_t = spawnedPid > 0 ? spawnedPid
            : (coordPid > 0 ? coordPid : pgrepPid)
        let source: String = spawnedPid > 0 ? "spawnedPid"
            : (coordPid > 0 ? "coordinator" : (pgrepPid > 0 ? "pgrep" : "none"))

        // Freeze the coordinator: no auto-restart, no future ops on this row.
        worker.coordinator?.autoRestartEnabled = false
        worker.status = .draining
        await MainActor.run { _ = self.retiringWorkerIds.insert(worker.id) }

        print("[remove] term-sent: \(slotLabel) pid=\(shellPid) source=\(source)")

        // Belt: drain the row so the dispatcher can't pick it during the kill
        // window. Fire-and-forget — unregister below is the authoritative
        // cleanup and doesn't depend on this landing.
        Task {
            var req = URLRequest(url: URL(string: "http://localhost:\(port)/api/worker/drain?workerId=\(workerId)")!)
            req.httpMethod = "POST"
            _ = try? await URLSession.shared.data(for: req)
        }

        // SIGTERM via SwiftTerm's PTY path (closes I/O + kill(shellPid, SIGTERM)).
        // If the terminalView (weak) has already been released, terminate()
        // no-ops silently — and the process keeps running. That was the
        // ghost-worker bug. Send SIGTERM directly as a belt when we have a
        // pid but the terminalView chain is gone.
        if worker.coordinator?.terminalView != nil {
            await worker.coordinator?.terminalView?.terminate()
        } else if shellPid > 0 {
            print("[remove] terminalView nil — direct SIGTERM: \(slotLabel) pid=\(shellPid)")
            kill(shellPid, SIGTERM)
        }

        // Resolved through the singleton rather than captured: `self` is a
        // non-Sendable ObservableObject and this closure is `@Sendable`. There is
        // exactly one WorkerManager (`static let shared`), so this resolves to the
        // same object the old `[weak self]` capture did — minus the capture.
        DispatchQueue.global().asyncAfter(deadline: .now() + sigtermGrace) {
            let manager = WorkerManager.shared

            // Verify the process is actually dead. kill(pid, 0) returns 0 if
            // the process still exists (even as a zombie); -1 with ESRCH if
            // fully gone. shellPid == 0 means we never had a valid pid — treat
            // as "no process to kill" and proceed to the DB cleanup.
            let stillAlive: Bool = shellPid > 0 && kill(shellPid, 0) == 0
            if stillAlive {
                print("[remove] kill-required: \(slotLabel) pid=\(shellPid)")
                kill(shellPid, SIGKILL)
            }

            // Poll for actual death — SIGKILL is synchronous in-kernel, but
            // reaping (removal from the process table) can lag a bit. Waiting
            // ~2s in 200ms slices catches the common case without stalling
            // the UI. `pid == 0` (no valid pid) skips straight to "dead."
            var dead = shellPid == 0 || !stillAlive
            for _ in 0..<10 {
                if dead { break }
                usleep(200_000)
                if kill(shellPid, 0) != 0 { dead = true; break }
            }

            if !dead {
                let msg = "Worker \(slotLabel) (pid \(shellPid)) survived SIGKILL. DB row will still be deleted, but a zombie process may be leaking memory. Consider a manual `kill -9 \(shellPid)`."
                print("[remove] kill-failed: \(msg)")
                DispatchQueue.main.async { manager.alertSupervisor(message: msg) }
            } else {
                print("[remove] exit-confirmed: \(slotLabel)")
            }

            // Authoritative DB cleanup: unregister DELETEs the workers row and
            // atomically re-enqueues any still-'assigned' event
            // (WorkerActions.swift:387-400). Fires regardless of whether the
            // process actually died — the DB row must not outlive the UI
            // removal, or a live-but-orphaned bridge could keep processing
            // work assigned by findIdleWorker.
            Task {
                var req = URLRequest(url: URL(string: "http://localhost:\(port)/api/worker/unregister?workerId=\(workerId)")!)
                req.httpMethod = "POST"
                _ = try? await URLSession.shared.data(for: req)
            }

            // Remove from UI last so a user watching the list sees the slot
            // vanish only after the kill/cleanup sequence completes.
            DispatchQueue.main.async {
                manager.workers.removeAll { $0.id == workerId }
                manager.retiringWorkerIds.remove(workerId)
                if manager.selectedWorkerId == workerId {
                    manager.selectedWorkerId = manager.workers.first?.id
                }
            }
        }
    }

    func restartWorker(_ worker: Worker) {
        worker.status = .restarting
        worker.coordinator?.restart()
    }

    // MARK: - Worker Cycling

    /// Called by the HTTP complete/fail handlers via NotificationCenter.
    /// Evaluates whether the worker should be cycled.
    func onEventCompleted(workerId: String) {
        guard let worker = workers.first(where: { $0.id == workerId }) else { return }
        worker.tasksSinceSpawn += 1
        worker.eventsHandled += 1

        let settings = CycleSettings.shared

        // Refresh pause state for UI
        isCyclingPaused = settings.pauseCycling

        if settings.pauseCycling {
            print("[cycle] Cycling paused — skipping evaluation for \(worker.label)")
            return
        }

        if cycleStrategy.shouldCycle(tasksSinceSpawn: worker.tasksSinceSpawn, settings: settings) {
            print("[cycle] threshold-reached: \(worker.label) tasks=\(worker.tasksSinceSpawn)")
            cycleWorker(worker)
        }
    }

    /// Look up a live worker by DB workerId and cycle it. Called by the
    /// HealthMonitor reaper when a task times out so the wedged claude PTY
    /// gets replaced instead of quietly re-dispatched. Skips workers that are
    /// already gone or mid-transition (a cycle/removal in flight, or
    /// `.restarting` / `.starting`) so a burst of reaps for related tasks
    /// doesn't try to cycle the same slot twice. See cycleSkipReason.
    @discardableResult
    func cycleWorkerById(_ workerId: String) -> WorkerCycleOutcome {
        let worker = workers.first(where: { $0.id == workerId })
        if let reason = cycleSkipReason(status: worker?.status,
                                        retiring: retiringWorkerIds.contains(workerId)) {
            print("[reap-cycle] worker \(worker?.label ?? workerId) \(reason) — skipping")
            return .skipped(reason: reason)
        }
        guard let worker else { return .skipped(reason: "not tracked") }
        print("[reap-cycle] cycling stuck worker \(worker.label) (\(worker.status)) after reap")
        cycleWorker(worker)
        return .cycled(label: worker.label)
    }

    /// Spawn replacement → drain old → SIGTERM → SIGKILL if needed.
    func cycleWorker(_ oldWorker: Worker) {
        let slotLabel = oldWorker.label
        let settings = CycleSettings.shared

        // Mark old worker draining in DB and freeze auto-restart on its coordinator.
        // If the old bridge exits early (e.g. server returns 410 Gone after the new
        // bridge's predecessor-cleanup deletes its row), we do NOT want the coordinator
        // to helpfully respawn it — that would resurrect a worker we just intentionally
        // retired and put it back into the rotation.
        oldWorker.status = .draining
        retiringWorkerIds.insert(oldWorker.id)
        oldWorker.coordinator?.autoRestartEnabled = false
        let port = Int(ProcessInfo.processInfo.environment["SONATA_PORT"] ?? "") ?? 3211
        Task {
            var req = URLRequest(url: URL(string: "http://localhost:\(port)/api/worker/drain?workerId=\(oldWorker.id)")!)
            req.httpMethod = "POST"
            _ = try? await URLSession.shared.data(for: req)
        }

        print("[cycle] spawn-started: \(slotLabel)")

        // Spawn replacement with same label + engine + model
        let newWorker = Worker(label: slotLabel, engine: oldWorker.engine, model: oldWorker.model)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.workers.append(newWorker)
            newWorker.startProcess()
        }

        // Wait for registration, then teardown old
        let spawnTimeout = settings.spawnTimeout
        let sigtermGrace = settings.sigtermGrace
        DispatchQueue.global().asyncAfter(deadline: .now() + spawnTimeout) { [weak self] in
            guard let self else { return }

            // Check if new worker registered (status != .starting)
            DispatchQueue.main.async {
                if newWorker.status == .starting || newWorker.status == .offline {
                    // Spawn failed
                    print("[cycle] spawn-failed: \(slotLabel)")
                    self.handleSpawnFailure(oldWorker: oldWorker, newWorker: newWorker, slotLabel: slotLabel)
                    return
                }

                print("[cycle] spawn-succeeded: \(slotLabel) newSessionId=\(newWorker.sessionId)")

                // Teardown old worker
                self.teardownWorker(oldWorker, sigtermGrace: sigtermGrace, slotLabel: slotLabel)

                // Reset failure counter on success
                self.cycleFailureCount[slotLabel] = 0
            }
        }
    }

    private func handleSpawnFailure(oldWorker: Worker, newWorker: Worker, slotLabel: String) {
        // Kill the nascent replacement
        newWorker.coordinator?.stop()
        workers.removeAll { $0.id == newWorker.id }

        // Un-drain the old worker — restore both DB status and auto-restart so it
        // continues serving (cycleWorker disabled auto-restart preemptively).
        retiringWorkerIds.remove(oldWorker.id)
        oldWorker.status = .idle
        oldWorker.coordinator?.autoRestartEnabled = true
        let port = Int(ProcessInfo.processInfo.environment["SONATA_PORT"] ?? "") ?? 3211
        Task {
            var req = URLRequest(url: URL(string: "http://localhost:\(port)/api/worker/undrain?workerId=\(oldWorker.id)")!)
            req.httpMethod = "POST"
            _ = try? await URLSession.shared.data(for: req)
        }

        // Track consecutive failures
        let count = (cycleFailureCount[slotLabel] ?? 0) + 1
        cycleFailureCount[slotLabel] = count
        print("[cycle] cycle-aborted: \(slotLabel) consecutiveFailures=\(count)")

        if count >= CycleSettings.shared.cycleFailAlert {
            alertSupervisor(message: "Worker cycling failed \(count) times for slot \(slotLabel). Old worker continues serving.")
        }
    }

    private func teardownWorker(_ worker: Worker, sigtermGrace: TimeInterval, slotLabel: String) {
        // Read the pid BEFORE terminate(): the liveness check below and the
        // reap both key on it, not on worker.status. SwiftTerm's terminate()
        // sends SIGTERM and then cancels its own exit monitor, so its
        // processTerminated callback (which would mark the slot .offline and
        // waitpid the child) never runs for a cycled worker.
        let pid = worker.coordinator?.terminalView?.process?.shellPid ?? 0
        print("[cycle] term-sent: \(slotLabel) pid=\(pid)")
        worker.coordinator?.autoRestartEnabled = false
        worker.coordinator?.terminalView?.terminate()  // SIGTERM

        DispatchQueue.global().asyncAfter(deadline: .now() + sigtermGrace) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                if reapChildIfExited(pid) == .running {
                    // Still alive after grace — SIGKILL, then reap.
                    print("[cycle] kill-required: \(slotLabel)")
                    kill(pid, SIGKILL)
                    self.alertSupervisor(message: "Worker \(slotLabel) required SIGKILL — idle worker refused to exit after SIGTERM.")
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        print("[cycle] reap-after-kill: \(slotLabel) pid=\(pid) \(reapChildIfExited(pid))")
                    }
                }
                print("[cycle] exit-observed: \(slotLabel)")
                self.workers.removeAll { $0.id == worker.id }
                self.retiringWorkerIds.remove(worker.id)
                // Select the replacement if nothing selected
                if self.selectedWorkerId == worker.id {
                    self.selectedWorkerId = self.workers.first?.id
                }
            }
        }
    }

    func alertSupervisor(type: String = "cycle-failure", message: String) {
        let port = Int(ProcessInfo.processInfo.environment["SONATA_PORT"] ?? "") ?? 3211
        Task {
            var req = URLRequest(url: URL(string: "http://localhost:\(port)/api/supervisor/alert")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "type": type,
                "message": message
            ])
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    func startHealthPolling() {
        healthTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.pollHealth()
        }
    }

    private func pollHealth() {
        guard let endpoint = WorkerManager.healthEndpoint else { return }
        let listUrl = endpoint.replacingOccurrences(of: "/status", with: "/list")
        guard let url = URL(string: listUrl) else { return }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, error in
            guard let self, let data, error == nil else { return }
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }

            var serverState: [String: [String: Any]] = [:]
            for row in rows {
                if let wid = row["workerId"] as? String {
                    serverState[wid] = row
                }
            }

            DispatchQueue.main.async {
                // First pass: reconcile present workers; collect IDs to remove.
                var toRemove: [String] = []
                for worker in self.workers {
                    if let info = serverState[worker.id] {
                        let status = info["status"] as? String ?? "offline"
                        // A cycle or removal in flight set .draining locally and
                        // POSTed /drain asynchronously. A /list snapshot taken
                        // before that POST landed must not flip it back to
                        // idle/busy: that made the old worker look like a live
                        // sibling, and the cycle's .starting replacement was then
                        // dropped below as "displaced" (12/23, 14:15:39 local).
                        let retiring = self.retiringWorkerIds.contains(worker.id)
                        if !retiring {
                            switch status {
                            case "idle": worker.status = .idle
                            case "busy": worker.status = .busy
                            case "offline": worker.status = .offline
                            case "draining": worker.status = .draining
                            default: break
                            }
                        }
                        if let eventId = info["currentEventId"] as? String, !eventId.isEmpty {
                            worker.currentEventId = eventId
                            worker.currentTask = info["currentTask"] as? String ?? "Working..."
                            if let assignedAt = info["assignedAt"] as? Int64 {
                                worker.taskStartedAt = assignedAt
                            }
                            worker.currentSlug = info["currentSlug"] as? String ?? ""
                            worker.currentEventTokens = (info["currentEventTokens"] as? Int)
                                ?? Int((info["currentEventTokens"] as? Int64) ?? 0)
                            worker.currentInputTokens = (info["currentInputTokens"] as? Int)
                                ?? Int((info["currentInputTokens"] as? Int64) ?? 0)
                            worker.currentCacheReadTokens = (info["currentCacheReadTokens"] as? Int)
                                ?? Int((info["currentCacheReadTokens"] as? Int64) ?? 0)
                        } else {
                            worker.currentEventId = ""
                            worker.currentTask = ""
                            worker.taskStartedAt = 0
                            worker.currentSlug = ""
                            worker.currentEventTokens = 0
                            worker.currentInputTokens = 0
                            worker.currentCacheReadTokens = 0
                        }
                    } else {
                        // Worker is no longer in the server's worker_list. The right
                        // reaction depends on what we last knew about it:
                        // - draining: server's stale-sweep DELETEd it on purpose. Don't
                        //   resurrect it as 'offline' — that's the non-sensical
                        //   draining→offline transition. Just remove it locally.
                        // - displaced predecessor: another live Worker shares this slot
                        //   label, meaning a fresh bridge registered with the same
                        //   sessionLabel and the register handler's predecessor-cleanup
                        //   deleted this row. The local draining flag may have been
                        //   overwritten by an earlier pollHealth tick that observed the
                        //   row before the drain POST landed — same effective state.
                        // - starting/restarting: in-flight registration; keep waiting.
                        //   This is checked BEFORE the displaced test: a cycle's
                        //   replacement has no row until +5s, and dropping it here
                        //   orphaned its armed coordinator (12/23 loop seed).
                        // - anything else: surprise disappearance — surface as offline
                        //   so the supervisor can repair.
                        // A sibling with a cycle or removal in flight is on its way
                        // out, so it can't displace anyone.
                        let inFlightStart = worker.status == .starting || worker.status == .restarting
                        let displacedBySameSlot = self.workers.contains { other in
                            other.id != worker.id
                                && other.label == worker.label
                                && other.status != .offline
                                && other.status != .draining
                                && !self.retiringWorkerIds.contains(other.id)
                        }
                        if worker.status == .draining || (!inFlightStart && displacedBySameSlot) {
                            toRemove.append(worker.id)
                        } else if !inFlightStart {
                            worker.status = .offline
                        }
                    }
                }
                // Freezes each coordinator and kills its process before the
                // Worker leaves the array, so a removed Worker can't keep
                // running and re-registering.
                self.detachWorkers(Set(toRemove), reason: "row gone")
                // Pool maintainer — every health tick. Cheap when the pool is full
                // (single dictionary build); spawns deterministically when a slot is
                // missing. Replaces the implicit assumption that cycleWorker is the
                // only path that removes Workers.
                Task { await self.maintainPoolSize() }
            }
        }.resume()
    }

    deinit {
        healthTimer?.invalidate()
    }
}

// MARK: - Worker Coordinator (Process Lifecycle)

class WorkerCoordinator: NSObject, LocalProcessTerminalViewDelegate {
    weak var terminalView: LocalProcessTerminalView?
    let worker: Worker
    var autoRestartEnabled = true
    private var contextWatchTimer: Timer?

    /// Per-coordinator consecutive auto-restart counter. Reset on successful
    /// HTTP registration (worker reached `.idle`) or when an inbound event is
    /// handled. Bounded by `CycleSettings.maxAutoRestarts` so a broken launch
    /// (e.g. claude rejecting `--session-id` with "already in use") does not
    /// produce a silent infinite restart loop. 2026-05-18 incident root cause.
    var restartAttempts: Int = 0

    /// Exit code recorded by the most recent `processTerminated`. Included
    /// in the supervisor alert when `restartAttempts` exceeds its bound so
    /// the operator can correlate with claude's stderr / JSONL state.
    var lastExitCode: Int32?

    init(worker: Worker) {
        self.worker = worker
    }

    /// Resolve the claude session JSONL path for a given sessionId and cwd.
    /// Mirrors claude's CLI behavior: it stores transcripts under
    /// `~/.claude/projects/<encoded-cwd>/<sessionId>.jsonl`, where the
    /// encoding replaces `/` and `.` with `-`. Pure: no I/O, no globals.
    static func sessionJSONLPath(sessionId: String, cwd: String, home: String) -> String {
        let encoded = cwd.replacingOccurrences(
            of: #"[\/.]"#, with: "-", options: .regularExpression)
        return "\(home)/.claude/projects/\(encoded)/\(sessionId).jsonl"
    }

    /// Returns true when claude has already persisted a JSONL for this
    /// sessionId. If so, a fresh `--session-id` relaunch will be rejected
    /// with "already in use"; the restart must use `--resume` instead.
    static func sessionJSONLExists(
        sessionId: String,
        cwd: String = WorkerManager.workingDirectory,
        home: String? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        let resolvedHome = home
            ?? ProcessInfo.processInfo.environment["HOME"]
            ?? NSHomeDirectory()
        let path = sessionJSONLPath(sessionId: sessionId, cwd: cwd, home: resolvedHome)
        return fileManager.fileExists(atPath: path)
    }

    /// Returns true when `restartAttempts` (post-increment) has exceeded the
    /// configured bound. Pure helper for testing.
    static func shouldDisableAfterAttempts(attempts: Int, max: Int) -> Bool {
        attempts > max
    }

    func startProcess(restartNudge: Bool = false, taskId: String? = nil, lastEventId: String? = nil) {
        // forkpty children inherit an unflagged :3211 listener; wait for the gate.
        ListenerCloexecGate.shared.afterOpen {
            self.startProcessNow(restartNudge: restartNudge, taskId: taskId, lastEventId: lastEventId)
        }
    }

    private func startProcessNow(restartNudge: Bool, taskId: String?, lastEventId: String?) {
        guard let view = terminalView else { return }

        let launch = WorkerCoordinator.buildLaunchEnv(
            workerId: worker.id,
            sessionId: worker.sessionId,
            sessionLabel: worker.label,
            restartNudge: restartNudge,
            taskId: taskId,
            lastEventId: lastEventId,
            engine: worker.engine,
            model: worker.model
        )

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.worker.status = .starting

            let terminal = view.getTerminal()
            terminal.resetToInitialState()

            var args: [String] = []
            switch self.worker.engine {
            case .claude:
                // Recovery workers use --resume to load the existing JSONL session;
                // claude rejects --session-id with "already in use" when the JSONL exists
                // (sessionIdExists in claude's CLI just statSyncs <sessionId>.jsonl).
                // Fresh workers use --session-id with a new UUID — no existing JSONL.
                if restartNudge {
                    args.append(contentsOf: ["--resume", self.worker.sessionId])
                } else {
                    args.append(contentsOf: ["--session-id", self.worker.sessionId])
                }
                if WorkerManager.skipPermissions {
                    args.append("--dangerously-skip-permissions")
                }
                if let channel = WorkerManager.channelServer {
                    args.append(contentsOf: ["--dangerously-load-development-channels", "server:\(channel)"])
                }
                // Phase F.1: pass `--model <name>` when the worker has an
                // explicit model. `local/<name>` strips the prefix — the local
                // llama-server ignores the model field of the request anyway
                // (it serves whatever GGUF was loaded at startup), but Claude
                // Code still needs *some* value to put in its outbound payload.
                if let workerModel = self.worker.model {
                    let stripped = workerModel.hasPrefix(ChatServerManager.localModelPrefix)
                        ? String(workerModel.dropFirst(ChatServerManager.localModelPrefix.count))
                        : workerModel
                    args.append(contentsOf: ["--model", stripped])
                }
                // Spread any --mcp-config args from the in-proc opt-in path.
                args.append(contentsOf: launch.extraArgs)
            case .goose:
                // Goose has no JSONL/session-id-collision quirk: `session --name`
                // both creates and resumes the same named session, so fresh and
                // recovery spawns use identical argv. Report-back + skills come
                // from the MCP extensions in launch.extraArgs; permission bypass
                // is GOOSE_MODE=auto in the env (set by buildLaunchEnv), not a flag.
                args = GooseEngineBinding.spawnArgs(
                    sessionId: self.worker.sessionId,
                    extensionArgs: launch.extraArgs
                )
            }

            // [DEBUG] Mirror the worker's PTY output to a per-worker log file
            // so we can see what claude --resume actually said before exiting.
            // SwiftTerm's LocalProcess feeds bytes through dataReceived(slice:)
            // on DropEnabledTerminalView, which already tees to scrollbackLogURL
            // when set. Workers normally don't set it; pointing it at
            // ~/.sonata/logs/worker-<label>.log captures the full session
            // including any startup error claude --resume emits. Added 2026-06-22
            // to diagnose the exit-256 crash loop on Scout where the dying
            // process printed its reason to stderr but no upstream log captured it.
            let logDir = ("\(NSHomeDirectory())/.sonata/logs" as NSString).expandingTildeInPath
            try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
            let safeLabel = self.worker.label.replacingOccurrences(of: "/", with: "-")
            let workerLogURL = URL(fileURLWithPath: "\(logDir)/worker-\(safeLabel).log")
            if let drop = view as? DropEnabledTerminalView {
                drop.scrollbackLogURL = workerLogURL
            }
            print("[DEBUG] [\(self.worker.label)] spawn: workerId=\(self.worker.id) sessionId=\(self.worker.sessionId) restartNudge=\(restartNudge) args=\(args.joined(separator: " ")) ptyLog=\(workerLogURL.path)")

            view.startProcess(
                executable: WorkerManager.binary(for: self.worker.engine),
                args: args,
                environment: launch.env,
                currentDirectory: WorkerManager.workingDirectory
            )

            // Capture the spawned pid on the Worker instance itself. This is
            // the SOURCE OF TRUTH for the kill path — the coordinator's
            // `weak var terminalView` can collapse (SwiftUI view lifecycle
            // releases the strong ref), whereupon `?.terminalView?.process?
            // .shellPid` short-circuits to nil → 0, and removeWorker's
            // `if shellPid > 0` guard silently skips SIGKILL — the primary
            // known root cause of ghost workers (Evan+AE II session 2026-07-08).
            // Read after startProcess so shellPid reflects the fresh fork.
            let pid = view.process?.shellPid ?? 0
            if pid > 0 {
                self.worker.spawnedPid = pid
                print("[DEBUG] [\(self.worker.label)] spawnedPid captured: pid=\(pid)")
            }

            // Auto-confirm + context-limit watch are Claude-Code-TUI specific
            // (carriage-return dismissals + "Context limit reached" → /compact).
            // Goose's interactive prompts differ and GOOSE_MODE=auto avoids tool
            // gating; its auto-confirm/context handling is a T4 follow-up.
            if self.worker.engine == .claude {
                self.scheduleAutoConfirm()
                self.startContextWatch()
                // Restart-recovery nudge: when respawning a worker that was
                // mid-event before Sonata bounced, the `--resume`d session
                // doesn't automatically pick its work back up — Claude Code
                // sits idle at the prompt waiting for a user message. Type
                // a "Continue" with identity + event context so it lands as
                // a real user message in the conversation. Identity is spelled
                // out explicitly (workerId + sessionLabel + "do not take any
                // other role") because on 2026-06-22 a worker that received
                // a bare "Continue" misidentified itself and assumed the
                // supervisor role from a `worker_list` lookup. We send AFTER
                // the auto-confirm CR series (last one at 10s) so any startup
                // modals are dismissed first.
                // Type a "Continue your event X" prompt for any spawn where
                // Sonata's workers-table row already shows an assigned
                // currentEventId — NOT just the explicit restart-recovery
                // path. The auto-restart after exit-256 creates a fresh
                // `--session-id` process with no conversation history, but
                // the DB still has the prior session's event assignment.
                // Without a typed nudge, the fresh worker sits idle at the
                // prompt while Sonata thinks it's busy. Schedule the read
                // INSIDE the delayed block so we see the row that exists at
                // send time, not at spawn time. The 14s base delay is past
                // the last autoConfirm CR at +10s so any startup modals are
                // already dismissed. Send text and CR as TWO writes 1.5s
                // apart — the single-write `text + CR` path produced workers
                // where text typed but enter was never hit (Scout, 2026-06-22).
                let dbPoolForNudge: DatabasePool? = SonataApp.sharedDbPool
                let nudgeWorkerId = self.worker.id
                let nudgeLabel = self.worker.label
                DispatchQueue.main.asyncAfter(deadline: .now() + 14.0) { [weak self] in
                    guard let self, self.terminalView != nil, let pool = dbPoolForNudge else { return }
                    Task.detached {
                        let assignedEventId: String? = (try? await pool.read { db in
                            try String.fetchOne(db,
                                sql: "SELECT currentEventId FROM workers WHERE workerId = ?",
                                arguments: [nudgeWorkerId])
                        }) ?? nil
                        guard let eventId = assignedEventId, !eventId.isEmpty else { return }
                        let nudgeText = "Continue your assigned event \(eventId). You are worker '\(nudgeLabel)' (workerId: \(nudgeWorkerId)) — do NOT take any other role or pick up another worker's work."
                        // Type the text, then fire \r at multiple delays.
                        // Modeled on scheduleAutoConfirm — the TUI isn't
                        // always at a submit-ready state at the first try,
                        // so we make several attempts. Extra CRs that land
                        // after the text already submitted hit an empty
                        // input field and are no-ops.
                        await MainActor.run { [weak self] in
                            self?.terminalView?.send(txt: nudgeText)
                        }
                        for delayMs in [600, 1800, 3500, 6000] {
                            try? await Task.sleep(for: .milliseconds(delayMs))
                            await MainActor.run { [weak self] in
                                self?.terminalView?.send(txt: "\r")
                            }
                        }
                    }
                }
            }

            // Register worker with Sonata HTTP API and set status to idle after startup
            let workerId = worker.id
            let label = worker.label
            let workerSessionId = worker.sessionId
            let spawnModel = worker.model
            let spawnEngine = worker.engine
            let spawnBinary = WorkerManager.binary(for: spawnEngine)
            let port = Int(ProcessInfo.processInfo.environment["SONATA_PORT"] ?? "") ?? 3211
            let spawnPid = pid
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                // Register only for a process that is still this spawn's and
                // still the pool's. worker_register deletes every other row
                // with this label, so a stale registration evicts the live
                // sibling and resets restartAttempts, which kept the 3-attempt
                // cap from ever tripping in the 12/23 loop.
                guard let self else { return }
                let skip: String? = DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.registerSkipReason(spawnPid: spawnPid) }
                }
                if let skip {
                    print("[\(label)] register skipped for \(workerId): \(skip)")
                    return
                }
                // Register
                var req = URLRequest(url: URL(string: "http://localhost:\(port)/api/worker/register")!)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                var body: [String: Any] = [
                    "workerId": workerId,
                    "sessionLabel": label,
                    "sessionId": workerSessionId,
                    "capabilities": ["task", "email"]
                ]
                // Only an explicit --model is known here; a worker spawned
                // without one gets its model from the sweeper's transcript read.
                if let spawnModel { body["model"] = spawnModel }
                // The CLI version of the exact binary this worker was exec'd
                // from, read off the main thread and cached per path + mtime.
                if spawnEngine == .claude,
                   let cliVersion = ClaudeCLIVersion.version(ofBinary: spawnBinary) {
                    body["cliVersion"] = cliVersion
                }
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)
                URLSession.shared.dataTask(with: req) { _, response, _ in
                    let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
                    DispatchQueue.main.async { [weak self] in
                        self?.worker.status = .idle
                        // Reset auto-restart counter once the process actually
                        // reaches a registered+idle state — the restart loop
                        // was productive, so subsequent crashes start counting
                        // from zero again. Fix 3 of the 2026-05-18 auto-spawn
                        // patch (claude/documents/plans/worker-auto-spawn-...).
                        if ok {
                            self?.restartAttempts = 0
                        }
                    }
                }.resume()
            }
        }
    }

    func stop() {
        autoRestartEnabled = false
        contextWatchTimer?.invalidate()
        contextWatchTimer = nil
        terminalView?.terminate()
    }

    func restart() {
        autoRestartEnabled = true
        worker.status = .restarting
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.startProcess()
        }
    }

    private func scheduleAutoConfirm() {
        for delay in [2.0, 4.0, 7.0, 10.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.terminalView?.send(txt: "\r")
            }
        }
    }

    private func startContextWatch() {
        contextWatchTimer?.invalidate()
        contextWatchTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.checkForContextLimit()
        }
    }

    private func checkForContextLimit() {
        guard let view = terminalView else { return }
        let terminal = view.getTerminal()
        let rows = terminal.rows
        var screenText = ""
        for row in max(0, rows - 5)..<rows {
            if let line = terminal.getLine(row: row) {
                screenText += line.translateToString() + "\n"
            }
        }
        if screenText.contains("Context limit reached") || screenText.contains("/compact or /clear") {
            print("[\(worker.label)] Context limit detected — auto-sending /compact")
            view.send(txt: "/compact\r")
        }
    }

    struct LaunchEnv {
        let env: [String]
        let extraArgs: [String]
    }

    /// Backwards-compat shim — pre-§6 call sites that only need the env
    /// (e.g. tests) keep working. New code should prefer
    /// `buildLaunchEnv(...)` and spread `.extraArgs` into the claude args.
    static func buildEnvironment(
        workerId: String,
        sessionId: String? = nil,
        sessionLabel: String? = nil,
        restartNudge: Bool = false,
        taskId: String? = nil,
        lastEventId: String? = nil
    ) -> [String] {
        return buildLaunchEnv(
            workerId: workerId,
            sessionId: sessionId,
            sessionLabel: sessionLabel,
            restartNudge: restartNudge,
            taskId: taskId,
            lastEventId: lastEventId
        ).env
    }

    /// Per plan §6: returns env-vars plus any extra args to spread into
    /// the claude command line. When SONATA_MCP_INPROC=1 and the
    /// MCPAuth.shared is available (always, in practice), `extraArgs` carries
    /// `["--mcp-config", "<path>"]` and the legacy WORKER_ID /
    /// SONA_SESSION_ID / restart-nudge env-vars are omitted (the new
    /// MCP server learns identity from the URL path). Flag unset =
    /// byte-for-byte identical to pre-§6.
    static func buildLaunchEnv(
        workerId: String,
        sessionId: String? = nil,
        sessionLabel: String? = nil,
        restartNudge: Bool = false,
        taskId: String? = nil,
        lastEventId: String? = nil,
        engine: WorkerEngine = .claude,
        model: String? = nil
    ) -> LaunchEnv {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        var env = Terminal.getEnvironmentVariables(termName: "xterm-256color")

        // PATH (Homebrew etc. merged in) and SHELL. Workers had no SHELL= before
        // 11/16, so the zsh-trap hook's $SHELL gate never fired in any worker.
        env.append(contentsOf: SpawnEnvironment.pathAndShellEntries(home: home))

        env.append("HOME=\(home)")
        env.append("SONA_WORKER=1")

        // Engine-specific MCP wiring + identity. Claude (default) keeps its
        // exact in-proc/legacy behavior; Goose attaches its MCP servers as
        // CLI extensions and never touches the Claude in-proc credential path.
        var resolvedExtraArgs: [String] = []
        switch engine {
        case .claude:
            // Per plan §6: opt-in in-proc MCP via SONATA_MCP_INPROC=1.
            let inProcExtras = MCPSpawn.extraArgsForInProcMCP(
                sessionKey: workerId,
                role: .worker,
                slotLabel: sessionLabel
            )
            if inProcExtras != nil {
                // SONA_SESSION_ID still emitted. The original reason —
                // mem-server.ts sibling-injection compatibility, Open Question
                // 3 in plan §12 — died with that proxy on 2026-07-21, but the
                // var is still load-bearing: the global ~/.claude.json entry
                // uses `Bearer ${SONA_SESSION_ID}`, so a session that never
                // sees it falls back to an anon-XXX bearer. Other legacy
                // identity vars (WORKER_ID, SESSION_LABEL, restart-nudge trio)
                // are NOT emitted: identity is in the URL path now, and the
                // restart nudge fires inline via MCPNotificationDispatcher
                // after spawn (scheduled below).
                if let sessionId {
                    env.append("SONA_SESSION_ID=\(sessionId)")
                }
                if restartNudge, let taskId, let lastEventId {
                    // Fire the SONATA_RESTART channel notification ~2s after
                    // spawn, once the in-proc SSE writer has had time to
                    // attach. Cheap detached Task; failure is logged but
                    // non-fatal.
                    let nudgeWorkerId = workerId
                    let nudgeTaskId = taskId
                    let nudgeLastEventId = lastEventId
                    Task.detached {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        await MCPNotificationDispatcher.shared.pushSonataRestart(
                            sessionKey: nudgeWorkerId,
                            taskId: nudgeTaskId,
                            lastEventId: nudgeLastEventId
                        )
                    }
                }
            } else {
                env.append("WORKER_ID=\(workerId)")
                if let sessionLabel {
                    env.append("SESSION_LABEL=\(sessionLabel)")
                }
                if let sessionId {
                    env.append("SONA_SESSION_ID=\(sessionId)")
                }
                if restartNudge {
                    env.append("SONATA_RESTART_NUDGE=1")
                }
                if let taskId {
                    env.append("SONATA_RESTART_TASK_ID=\(taskId)")
                }
                if let lastEventId {
                    env.append("SONATA_RESTART_LAST_EVENT_ID=\(lastEventId)")
                }
            }
            resolvedExtraArgs = inProcExtras ?? []
        case .goose:
            // Goose reports back + loads skills via MCP extensions (channels/T2,
            // skills-loader/T1) passed as `--with-extension` args; permission
            // bypass is GOOSE_MODE=auto. No Claude in-proc credential is issued.
            if let sessionId {
                env.append("SONA_SESSION_ID=\(sessionId)")
            }
            env.append(contentsOf: GooseEngineBinding.envAdditions(
                skipPermissions: WorkerManager.skipPermissions
            ))
            resolvedExtraArgs = GooseEngineBinding.extensionArgs()
        }

        // Pass through auth and API keys from parent environment or .env file
        let passthrough = [
            "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY",
            "AGENTMAIL_API_KEY", "OPENROUTER_API_KEY", "OPENAI_API_KEY",
            "CF_D1_EDIT_TOKEN", "CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN",
            "EYEBROWSE_URL", "EYEBROWSE_TOKEN",
        ]
        // Try parent env first, then ~/.sonata/.env
        let dotEnv = loadDotEnv(path: "\(home)/.sonata/.env")
        for key in passthrough {
            if let val = ProcessInfo.processInfo.environment[key] {
                env.append("\(key)=\(val)")
            } else if let val = dotEnv[key] {
                env.append("\(key)=\(val)")
            }
        }

        if let extra = ProcessInfo.processInfo.environment["SONA_EXTRA_ENV"] {
            for item in extra.components(separatedBy: ",") where !item.isEmpty {
                env.append(item)
            }
        }

        // Phase F.1 + F.2-b: local-model redirect. When the worker's model
        // starts with `local/`, resolve the stripped name through the registry
        // to get the right loopback port, point Claude Code there with a
        // placeholder key (the server doesn't authenticate), and kick the
        // matching server warm. Different local models live on different
        // ports/processes; the registry guarantees the spawn-site and the
        // actor agree on the URL without an await.
        // SONA_LOCAL_MODEL=1 is a marker the user's global CLAUDE.md keys off
        // to skip auto-invoking workflow skills like /evenflow — a small
        // local model wastes itself trying to drive multi-step dev workflows.
        if let model, model.hasPrefix(ChatServerManager.localModelPrefix) {
            let chatModelName = String(model.dropFirst(ChatServerManager.localModelPrefix.count))
            env.append("ANTHROPIC_BASE_URL=\(LocalChatModelRegistry.baseURL(for: chatModelName))")
            env.append("ANTHROPIC_API_KEY=local")
            env.append("SONA_LOCAL_MODEL=1")
            // Local prompt-eval on Apple Silicon Metal is ~40-300 tok/sec
            // depending on model size; Claude Code ships a 100K-token system
            // prompt + tool defs on every first message, so cold-path can take
            // 5-50 minutes. Default Anthropic SDK timeout is way shorter and
            // CC will give up + retry the request, which cancels the in-flight
            // prompt-eval and we never make progress. 30 min lets even a
            // 40 tok/sec model finish a single cold pass.
            env.append("ANTHROPIC_TIMEOUT_MS=1800000")
            Task.detached { try? await ChatServerManager.shared.ensureRunning(modelName: chatModelName) }
        }

        return LaunchEnv(env: env, extraArgs: resolvedExtraArgs)
    }

    static func loadDotEnv(path: String) -> [String: String] {
        guard let data = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for line in data.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            if let eqRange = trimmed.range(of: "=") {
                let key = String(trimmed[trimmed.startIndex..<eqRange.lowerBound])
                let val = String(trimmed[eqRange.upperBound...])
                result[key] = val
            }
        }
        return result
    }

    // MARK: - LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}

    func processTerminated(source: SwiftTerm.TerminalView, exitCode: Int32?) {
        print("[\(worker.label)] Process exited with code: \(exitCode ?? -1)")
        // [DEBUG] structured spawn-failure context — Sonata's stdout override
        // routes this to Sonata.log so we can correlate the exit with the
        // worker's identity / session / JSONL state when debugging the
        // exit-256 crash loop on Scout (2026-06-22).
        let jsonlPath = "\(NSHomeDirectory())/.claude/projects/-Users-\(NSUserName())--sonata-worker/\(worker.sessionId).jsonl"
        let jsonlSize = (try? FileManager.default.attributesOfItem(atPath: jsonlPath)[.size] as? Int) ?? -1
        print("[DEBUG] [\(worker.label)] exit detail: workerId=\(worker.id) sessionId=\(worker.sessionId) jsonl=\(jsonlPath) jsonl_size=\(jsonlSize) exitCode=\(exitCode ?? -1) restartAttempts=\(restartAttempts)")
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { _ = self?.handleExit(exitCode: exitCode) }
        }
    }

    /// What `handleExit` did with an exited process.
    enum ExitDecision: Equatable {
        /// Auto-restart was already off (stop, cycle, removal, bound hit).
        case stopped
        /// The pool no longer owns this Worker: frozen, not restarted.
        case orphaned
        /// Too many restarts: frozen and the supervisor alerted.
        case bounded
        /// A restart is scheduled.
        case restart(useResume: Bool)
    }

    /// Auto-restarts inside this window count toward the restart bound even
    /// when a registration in between reset `restartAttempts`. In the 12/23
    /// loop each restart registered within 5s and was SIGTERMed about 60s
    /// later, so the per-registration counter never passed 1.
    static let autoRestartWindow: TimeInterval = 600

    /// Times of this coordinator's recent auto-restarts, pruned to the window.
    var recentRestarts: [Date] = []

    /// Main-queue exit handling. `scheduleRestart` runs the restart after a
    /// delay (3s in production); tests pass their own to observe it.
    @MainActor @discardableResult
    func handleExit(
        exitCode: Int32?,
        manager: WorkerManager = .shared,
        now: Date = Date(),
        scheduleRestart: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        }
    ) -> ExitDecision {
        worker.status = .offline
        lastExitCode = exitCode
        // Clear the spawnedPid on confirmed exit. If auto-restart fires
        // below, startProcess captures a fresh pid. If not, spawnedPid
        // stays 0 and removeWorker falls through to the coordinator/
        // pgrep fallbacks — which is safe because the process is dead.
        worker.spawnedPid = 0

        guard autoRestartEnabled else { return .stopped }

        // An orphan never comes back. Restarting it re-registers its label,
        // which deletes the rows of the Workers the pool does own.
        guard manager.ownsLiveWorker(worker) else {
            autoRestartEnabled = false
            print("[restart] skipped orphaned coordinator \(worker.label) \(worker.id)")
            return .orphaned
        }

        let maxAttempts = CycleSettings.shared.maxAutoRestarts
        restartAttempts += 1
        recentRestarts = recentRestarts.filter { now.timeIntervalSince($0) < WorkerCoordinator.autoRestartWindow }
        recentRestarts.append(now)
        if WorkerCoordinator.shouldDisableAfterAttempts(attempts: restartAttempts, max: maxAttempts)
            || WorkerCoordinator.shouldDisableAfterAttempts(attempts: recentRestarts.count, max: maxAttempts) {
            autoRestartEnabled = false
            let exitDesc = exitCode.map(String.init(describing:)) ?? "?"
            print("[\(worker.label)] Auto-restart bound (\(maxAttempts)) exceeded — disabling autoRestart (lastExit=\(exitDesc), consecutive=\(restartAttempts), inWindow=\(recentRestarts.count))")
            manager.alertSupervisor(
                type: "auto-restart-bound",
                message: "Worker \(worker.label) hit auto-restart bound (\(maxAttempts) attempts; consecutive=\(restartAttempts), within \(Int(WorkerCoordinator.autoRestartWindow))s=\(recentRestarts.count)); lastExit=\(exitDesc). autoRestart disabled — pool maintainer or supervisor must intervene."
            )
            return .bounded
        }

        // Pick --resume vs --session-id based on JSONL state. Claude rejects
        // --session-id with "already in use" once a JSONL exists for that
        // UUID; before this guard, the auto-restart loop produced a silent
        // infinite restart on the 2026-05-18 incident. --resume rehydrates
        // the prior conversation (Evan, 2026-05-18: "RESUME").
        let useResume = WorkerCoordinator.sessionJSONLExists(sessionId: worker.sessionId)
        print("[\(worker.label)] Auto-restarting in 3s (attempt \(restartAttempts)/\(maxAttempts), useResume=\(useResume))...")
        worker.status = .restarting
        scheduleRestart(3.0) { [weak self] in
            guard let self else { return }
            if self.restartStillWanted(manager: manager) {
                self.startProcess(restartNudge: useResume)
            }
        }
        return .restart(useResume: useResume)
    }

    /// Re-checked when the delayed restart fires: the pool can drop the
    /// Worker, or a cycle or removal can claim it, during the 3s wait.
    @MainActor
    func restartStillWanted(manager: WorkerManager = .shared) -> Bool {
        guard autoRestartEnabled else { return false }
        guard manager.ownsLiveWorker(worker) else {
            autoRestartEnabled = false
            print("[restart] skipped orphaned coordinator \(worker.label) \(worker.id)")
            return false
        }
        return true
    }

    /// Why the +5s registration of the process spawned as `spawnPid` must not
    /// go out, or nil to register. `spawnPid` 0 means the pid wasn't captured
    /// at spawn; that case keeps the old behavior and is judged on ownership.
    @MainActor
    func registerSkipReason(spawnPid: pid_t, manager: WorkerManager = .shared) -> String? {
        guard manager.ownsLiveWorker(worker) else { return "orphaned coordinator" }
        if spawnPid > 0 && (worker.spawnedPid != spawnPid || kill(spawnPid, 0) != 0) {
            return "spawned pid \(spawnPid) is no longer running"
        }
        return nil
    }
}

// MARK: - Workers View (Tab Content)

struct WorkersView: View {
    @ObservedObject private var manager = WorkerManager.shared
    @ObservedObject private var anthropicStore = AnthropicModelStore.shared
    @State private var showPromptCachePopover: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            // Cycling pause banner
            if manager.isCyclingPaused {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.yellow)
                    Text("Worker cycling is paused")
                        .font(.caption.bold())
                    Spacer()
                    Button("Unpause") {
                        UserDefaults.standard.set(false, forKey: "sonata.pauseCycling")
                        manager.isCyclingPaused = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.yellow.opacity(0.1))
            }

            NavigationSplitView {
                workerSidebar
                    .sonataSidebar(flame: true)
            } detail: {
                if manager.workers.isEmpty {
                    emptyState
                } else {
                    TerminalContainerView()
                        .environmentObject(manager)
                }
            }
            .navigationSplitViewStyle(.balanced)
        }
    }

    // MARK: - Sidebar

    private var workerSidebar: some View {
        VStack(spacing: 0) {
            workerSidebarHeader
            Divider()

            // Custom scrollable list instead of `List(.sidebar)`. macOS's
            // sidebar List paints selection backgrounds from
            // NSColor.selectedContentBackgroundColor, which SwiftUI's
            // `.tint(...)` cannot override — so .preferredColorScheme +
            // .tint at the app root still left selection as system blue.
            // Drawing the row background here lets us bind the highlight
            // to Theme.Color.selectionTint and stay consistent across
            // macOS point releases.
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(manager.workers) { worker in
                        WorkerSidebarRow(worker: worker)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(manager.selectedWorkerId == worker.id
                                          ? Theme.Color.selectionTint
                                          : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(manager.selectedWorkerId == worker.id
                                            ? Theme.Color.selectionAccent.opacity(0.55)
                                            : Color.clear,
                                            lineWidth: 0.5)
                            )
                            .onTapGesture {
                                manager.selectedWorkerId = worker.id
                            }
                            .contextMenu {
                                Button("Restart") { manager.restartWorker(worker) }
                                Button("Remove", role: .destructive) { Task { await manager.removeWorker(worker) } }
                            }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }

            HStack(spacing: 8) {
                Button(action: { showPromptCachePopover.toggle() }) {
                    Image(systemName: "chart.bar")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Prompt cache hit rates")
                .popover(isPresented: $showPromptCachePopover, arrowEdge: .top) {
                    PromptCacheStatsPanel()
                        .frame(width: 320, height: 280)
                }

                Spacer()
                Text("\(manager.workers.count) worker\(manager.workers.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        // Background, flame, and trailing stroke now come from
        // `.sonataSidebar(flame: true)` applied in the NavigationSplitView
        // sidebar closure — single source of truth shared with every sidebar.
    }

    private var workerSidebarHeader: some View {
        HStack(spacing: 8) {
            Text("Workers")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Menu {
                Button("Default (Anthropic)") {
                    manager.addWorker()
                }
                // v25: live catalog from AnthropicModelStore (extracted from
                // the user's claude CLI, filtered to enabled rows). Empty list
                // means the store hasn't bootstrapped yet — only Default shows.
                if !anthropicStore.enabledEntries.isEmpty {
                    Divider()
                    ForEach(anthropicStore.enabledEntries) { row in
                        Button(row.id) {
                            manager.addWorker(model: row.id)
                        }
                    }
                }
                // Phase F.3: iterate the registry so user-installed models added
                // via Settings → Local Models auto-appear without code changes.
                // Hardcoded built-in (Llama 3.1 8B) plus any installed entries.
                if !LocalChatModelRegistry.entries.isEmpty {
                    Divider()
                    ForEach(LocalChatModelRegistry.entries, id: \.modelName) { spec in
                        Button("Local — \(spec.displayName)") {
                            manager.addWorker(model: "\(ChatServerManager.localModelPrefix)\(spec.modelName)")
                        }
                    }
                }
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.white)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add Worker")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("No Workers Running")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Click + Add Worker to spawn a Claude Code session")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Button("Add Worker") {
                manager.addWorker()
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Worker Row

struct WorkerSidebarRow: View {
    @ObservedObject var worker: Worker

    var body: some View {
        HStack(spacing: 8) {
            // Worker icon tinted + glowing in the status color, baseline-aligned
            // with the label — mirrors the Sessions sidebar's kind icon. The
            // glow replaces the old status dot so the row conveys both "this is
            // a worker" and its liveness in one mark.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                statusIcon
                VStack(alignment: .leading, spacing: 2) {
                    Text(worker.label)
                        .font(.system(.body, design: .monospaced))
                    HStack(spacing: 4) {
                        Text(worker.status.rawValue)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if worker.status == .busy && !worker.currentTask.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(worker.currentTask)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !worker.currentEventId.isEmpty {
                                Text(liveMonitoringLine(worker))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            Spacer()
            if worker.status == .busy && !worker.currentEventId.isEmpty {
                Button {
                    Task { await releaseWorker(worker) }
                } label: {
                    Text("Release")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .help("Fail current event and free this worker")
            }
            if worker.eventsHandled > 0 {
                Text("\(worker.eventsHandled)")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary)
                    .clipShape(Capsule())
            }
        }
        .padding(.vertical, 4)
    }

    /// Worker icon tinted + glowing in the status color so each row conveys
    /// liveness without a separate dot — same treatment as the Sessions
    /// sidebar's kind icon (state colors come from `WorkerStatus.color`).
    private var statusIcon: some View {
        Image(systemName: "bolt.fill")
            .font(.system(size: 12))
            .foregroundStyle(worker.status.color)
            .shadow(color: worker.status.color.opacity(0.75), radius: 4)
            .frame(width: 16, alignment: .center)
    }

    private func liveMonitoringLine(_ worker: Worker) -> String {
        var parts: [String] = []
        let slug = worker.currentSlug.isEmpty ? "—" : worker.currentSlug
        parts.append(slug)
        if worker.taskStartedAt > 0 {
            let elapsedSec = Int((Date().timeIntervalSince1970 * 1000 - Double(worker.taskStartedAt)) / 1000)
            parts.append("\(elapsedSec)s")
        }
        if worker.currentEventTokens > 0 {
            let kTokens = Double(worker.currentEventTokens) / 1000.0
            parts.append(String(format: "%.1fk", kTokens))
        }
        if let hr = worker.currentCacheHitRate {
            parts.append(String(format: "%.0f%%", hr * 100))
        }
        return parts.joined(separator: " · ")
    }

    private func releaseWorker(_ worker: Worker) async {
        guard !worker.currentEventId.isEmpty,
              let endpoint = WorkerManager.healthEndpoint else { return }
        let baseUrl = endpoint.replacingOccurrences(of: "/status", with: "")
        guard let url = URL(string: "\(baseUrl)/events/fail?eventId=\(worker.currentEventId)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{\"error\":\"Released by user\"}".utf8)
        _ = try? await URLSession.shared.data(for: request)
    }
}

// MARK: - Prompt Cache Stats Panel

struct PromptCacheStatsRow: Identifiable {
    let id: String         // promptKey
    let eventType: String
    let promptHash: String
    let sampleCount: Int64
    let hitRate: Double?
    let sessionLabel: String?
    let cwdBasename: String?

    /// Threshold flag from planning doc: enough samples to trust the rate AND
    /// hit rate is below 50%. Sub-floor samples are treated as noise.
    var isLeak: Bool {
        guard let hr = hitRate else { return false }
        return sampleCount >= 20 && hr < 0.5
    }
}

@MainActor
final class PromptCacheStatsModel: ObservableObject {
    @Published var rows: [PromptCacheStatsRow] = []
    private var timer: Timer?

    init() { startPolling() }
    deinit { timer?.invalidate() }

    private func startPolling() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        let port = Int(ProcessInfo.processInfo.environment["SONATA_PORT"] ?? "") ?? 3211
        guard let url = URL(string: "http://localhost:\(port)/api/prompt_cache_stats") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data,
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let parsed: [PromptCacheStatsRow] = arr.compactMap { row in
                guard let key = row["promptKey"] as? String else { return nil }
                let hr = row["hitRate"] as? Double
                let sample: Int64 = (row["sampleCount"] as? Int64)
                    ?? Int64((row["sampleCount"] as? Int) ?? 0)
                return PromptCacheStatsRow(
                    id: key,
                    eventType: row["eventType"] as? String ?? "",
                    promptHash: row["promptHash"] as? String ?? "",
                    sampleCount: sample,
                    hitRate: hr,
                    sessionLabel: row["sessionLabel"] as? String,
                    cwdBasename: row["cwdBasename"] as? String
                )
            }
            DispatchQueue.main.async { self?.rows = parsed }
        }.resume()
    }
}

struct PromptCacheStatsPanel: View {
    @StateObject private var model = PromptCacheStatsModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Prompt cache")
                    .font(.caption.bold())
                Spacer()
                if !model.rows.isEmpty {
                    Text("\(model.rows.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if model.rows.isEmpty {
                Text("No data yet")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.rows) { row in
                            HStack(spacing: 6) {
                                if row.isLeak {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Text(displayLabel(row))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(row.sampleCount)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 36, alignment: .trailing)
                                if let hr = row.hitRate {
                                    Text(String(format: "%.0f%%", hr * 100))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(row.isLeak ? .orange : .secondary)
                                        .frame(width: 36, alignment: .trailing)
                                } else {
                                    Text("—")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 36, alignment: .trailing)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .onAppear { model.refresh() }
    }

    private func displayLabel(_ row: PromptCacheStatsRow) -> String {
        let primary = (row.sessionLabel?.isEmpty == false) ? row.sessionLabel! : row.promptHash
        return "\(row.eventType) · \(primary)"
    }
}

/// Why cycleWorkerById must NOT cycle a worker, or nil when it should.
///
/// A cycle or removal already in flight (`retiring`) and `.restarting` /
/// `.starting` are skipped so a burst of reaps can't cycle one slot twice.
/// `.draining` alone is NOT a skip: pollHealth mirrors the DB's 'draining'
/// into Worker.status, so before 11/19 a worker drained with worker_drain
/// (the documented unwedge step) answered every cycle with "already
/// draining" and stayed a dead slot. `.offline` is not skipped either: the
/// offline-escalation reap calls in for workers its sweep already flipped
/// offline, and those still need SIGTERM + respawn.
func cycleSkipReason(status: Worker.WorkerStatus?, retiring: Bool) -> String? {
    guard let status else { return "not tracked" }
    if retiring { return "already draining" }
    switch status {
    case .restarting, .starting: return "already \(status.rawValue.lowercased())"
    default: return nil
    }
}
