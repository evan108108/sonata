import Foundation
import GRDB
import Logging

/// Periodic health monitoring for Sonata services.
///
/// Checks every 60 seconds:
/// - SQLite database accessible
/// - HTTP server responding
/// - Scheduler running
/// - Disk space on data volume
///
/// Tracks SDK session outcomes per label, detects repeated failures,
/// and sends alerts via AgentMail when consecutive failures exceed threshold.
actor HealthMonitor {

    // MARK: - Configuration

    /// How often to run health checks (seconds).
    private let checkInterval: TimeInterval = 60

    /// Minimum free disk space before warning (bytes). 10 GB.
    private let minFreeDiskBytes: UInt64 = 10 * 1024 * 1024 * 1024

    /// Consecutive failures before sending an alert.
    private let alertThreshold: Int = 3

    /// AgentMail configuration for alerts — resolved from DB at send time.
    private var alertFromEmail: String?
    private var alertToEmail: String?

    /// HTTP server URL to check.
    private let serverURL: String

    // MARK: - State

    private let dbPool: DatabasePool
    private let emailProvider: EmailProvider
    private let logger: Logger
    private var monitorTask: Task<Void, Never>?
    private var isRunning = false

    /// Step-by-step progress of the monitor loop, read by the stall watchdog.
    nonisolated let progress = HealthCycleProgress()
    private var watchdogTask: Task<Void, Never>?
    /// The loop the watchdog restarts on a stall: monitorLoop in production,
    /// a stand-in under test (the real loop's GhostWorkerReaper would SIGTERM
    /// the host's live workers).
    private var loopBody: (@Sendable (HealthMonitor, Int) async -> Void)?
    /// Stalls the watchdog recovered from, oldest first.
    private(set) var stallRecoveries: [HealthCycleProgress.Stall] = []

    /// A cycle running longer than this is treated as stalled. A normal cycle
    /// takes seconds; the heaviest step, the 10-minutely search reconcile with
    /// a backfill, finishes well inside a minute.
    static let monitorStallThreshold: TimeInterval = 10 * 60
    private let watchdogInterval: TimeInterval = 60

    /// Alert/AlertState key for monitor stalls. One stall EPISODE emails once:
    /// a repeat in the same step is counted, not re-sent, and the first
    /// completed cycle afterwards sends one RECOVERED notice (2026-11-21: a
    /// keychain dialog held the main thread from 14:00Z and the old watchdog
    /// emailed Evan every 10 min for the same step).
    static let stallAlertCheck = "healthMonitorStall"
    /// supervisorEvents.type for a diagnosed stall.
    static let stallSupervisorEventType = "healthMonitorStall"

    /// How long a MainActor hop inside a check may take before the check gives
    /// up and reports the main thread unresponsive. A healthy hop takes
    /// microseconds; a blocked main thread never answers, and an unbounded hop
    /// would hold the whole cycle (and every sweep after it) behind it.
    static let defaultMainActorHopTimeout: TimeInterval = 5
    private let mainActorHopTimeout: TimeInterval

    /// Diagnoses a stall from the watchdog path. Production: StallDiagnoser;
    /// tests inject a stub (the real one samples this process).
    private let stallDiagnoser: @Sendable (HealthCycleProgress.Stall) async -> StallDiagnosis

    /// Every alert handed to deliverAlert, newest last, capped; read by tests.
    private(set) var deliveredAlerts: [(check: String, message: String)] = []
    private static let deliveredAlertsCap = 50

    /// Search backend, for the index-drift reconcile check (nil = skip it).
    private let search: (any SearchService)?
    /// Wall-clock gate for the heavier search-index reconcile (scans dirs + may
    /// re-backfill), so it runs at most once per interval no matter how often
    /// runAllChecks is invoked — an /api/status call must not perturb the
    /// cadence or trigger a backfill inside a status response.
    private var lastSearchCheckAt: Date = .distantPast
    private let searchCheckInterval: TimeInterval = 600  // 10 min

    /// Consecutive failure counts by check name.
    private var consecutiveFailures: [String: Int] = [:]

    /// Reports whether ConversationIndexer is mid-rebuild (a sweep or the
    /// launch pass is running, or a backlog is draining). Nil in harnesses.
    private let sessionsIndexRebuilding: (@Sendable () async -> Bool)?
    /// Consecutive search checks the index_sessions verdict has been held for.
    private var sessionsIndexHeldStreak = 0
    /// Cap on consecutive holds: 6 search checks, about 60 min. A rebuild that
    /// is still out of tolerance after that is treated as a wedged writer, so
    /// a hold can delay the alarm but never hide one.
    static let sessionsIndexMaxHeldChecks = 6

    /// Drift tolerance shared by the index checks and ConversationIndexer's
    /// launch pass: 5% of the source count, minimum 5.
    static func indexDriftTolerance(source: Int) -> Int { max(5, source / 20) }

    /// Hold (neither pass nor strike) an out-of-tolerance index_sessions
    /// reading while the writer is legitimately mid-rebuild, up to the cap.
    static func shouldHoldSessionsVerdict(drift: Int, tolerance: Int, rebuilding: Bool,
                                          heldStreak: Int) -> Bool {
        drift > tolerance && rebuilding && heldStreak < sessionsIndexMaxHeldChecks
    }

    /// Session outcome tracking: label → (successes, failures).
    private var sessionOutcomes: [String: (successes: Int, failures: Int)] = [:]

    /// Base interval before the FIRST repeat of an unchanged alert (5 minutes).
    /// Repeats then back off exponentially up to `alertMaxInterval`.
    private let alertCooldown: TimeInterval = 300

    /// Hard ceiling on the interval between repeat alerts for an unchanged
    /// condition. Without this, a persistently-failing check re-emails at the
    /// 5-min cadence forever — on 2026-06-21 a stuck disk_space reading sent
    /// Evan 1153 near-identical alerts over ~19h. With exponential backoff
    /// capped here, the same condition emails ~20×, each a digest.
    private let alertMaxInterval: TimeInterval = 3600

    /// Per-check alert dedup state, keyed by check name. An alert fires
    /// immediately when the condition is NEW or its signature CHANGES; an
    /// unchanged condition is throttled with exponential backoff.
    private struct AlertState: Codable {
        var signature: String        // count-free fingerprint of the condition
        var firstSentAt: Date
        var lastSentAt: Date
        var sentCount: Int           // emails actually sent for this signature
        var suppressedSinceLast: Int // checks observed since the last email
    }
    private var alertStates: [String: AlertState] = [:] {
        didSet { persistAlertStates(alertStates) }
    }

    /// Where `alertStates` survives a process restart.
    ///
    /// Recovery notices used to be lost on exactly the incidents that most
    /// needed them. `noteRecovery` only emails when it finds an AlertState to
    /// remove, and that map lived purely in memory — so the ordinary fix for a
    /// wedged Sonata (quit + relaunch) wiped the record that we had ever been
    /// alerting. Evan got the alarms and never got the all-clear: 2026-07-17
    /// on .17, again 2026-07-21 on this Mac. Persisting the map closes it: the
    /// first healthy cycle after a restart finds the loaded state and sends the
    /// RECOVERED email the old process never got to send.
    private var alertStateFile: String {
        alertStatePathOverride ?? "\(SonataInstance.dataDirectory)/health-alert-state.json"
    }
    /// Tests point this at a temp file: the default is the LIVE app's state file.
    private let alertStatePathOverride: String?

    /// Alert state older than this is dropped at load rather than resurrected.
    /// Guards against a machine that sat powered off for a week booting into a
    /// "RECOVERED after 6d" email for a condition nobody remembers.
    private let alertStateMaxAge: TimeInterval = 24 * 3600

    /// How long an event must have been assigned before its holder is judged
    /// at all — the assign→deliver→first-turn gap, with room to spare. Purely
    /// an event-age grace window now; the "is it working" question moved to
    /// `workerProgressStaleThreshold` when `lastProgressAt` became honest.
    private let workerStuckThreshold: TimeInterval = 5 * 60   // 5 min since assignment
    /// How long `lastProgressAt` may sit still before a worker is treated as
    /// not-working. Distinct from `workerStuckThreshold`, which measures how
    /// long an EVENT has been assigned.
    ///
    /// This had to grow when `lastProgressAt` became honest (2026-08-03). While
    /// it was stamped on every sweep that a worker held an event, it could not
    /// go stale, so 5 minutes was a threshold on a signal that never tripped.
    /// Now it means "no model turn completed in this long", and a healthy
    /// worker legitimately goes quiet for the length of one tool call.
    ///
    /// 45 min is sized off the pool's own transcripts: across 36,199 measured
    /// tool-wait gaps, p99 was 1.1 min and p99.9 was 8.1 min, but 34 gaps
    /// exceeded 10 min and 16 exceeded 20 min — real builds, test suites and
    /// long web fetches. At 5 min every one of those 41 would have been a false
    /// positive. The handful above 45 min are session suspensions, which no
    /// progress-based signal can tell from a hang anyway; that case is settled
    /// by DMing the worker, not by this clock.
    private let workerProgressStaleThreshold: TimeInterval = 45 * 60
    /// Worker must have heartbeated this recently to still be "alive" and
    /// worth nudging. Past this it's the reaper's job, not the nudger's.
    private let workerHeartbeatFreshness: TimeInterval = 90   // 90s
    /// TTL for an un-replied sonar_dm workerEvent. A DM event stays `assigned`
    /// only to hold the worker busy while it drafts a reply and to let
    /// dm_reply's auto-complete fire. If neither happens within this window the
    /// DM was handled-without-reply, the worker died, or the auto-complete
    /// missed — sweepStaleDMEvents closes it and frees the worker. 30 min
    /// (Evan, 2026-07-17): long enough that a genuine slow reply is never at risk.
    private let sonarDMTtl: TimeInterval = 30 * 60
    /// Don't re-nudge the same worker more often than this.
    private let workerNudgeCooldown: TimeInterval = 5 * 60    // 5 min
    /// How long a pool worker may sit 'draining' with no event before
    /// `cycleLongDrainingWorkers` hands it to the cycler. A cycle's own drain
    /// lasts at most spawnTimeout (≤300s) + sigtermGrace (≤60s) before the row
    /// is unregistered, so 10 min never catches a cycle in progress.
    static let drainingCycleThreshold: TimeInterval = 10 * 60
    /// Don't ask the cycler about the same draining worker more often than this.
    /// A cycle the pool skips (already retiring, mid-restart) would otherwise
    /// log every 60s monitor tick.
    static let drainingCycleCooldown: TimeInterval = 10 * 60
    private var drainingCycleRequestedAt: [String: Date] = [:]

    /// In-memory dedup for nudges: workerId → last nudge timestamp. Reset on
    /// process restart, which is intentional — a fresh boot wants to re-evaluate
    /// every stuck worker from scratch (the on-boot sweep Evan asked for).
    private var lastWorkerNudgeAt: [String: Date] = [:]

    /// Grace period between "flagged offline" and destructive reap. The sweep
    /// only sets status='offline' now — an ALERT, not an action. The
    /// escalation loop DMs the worker as a second-signal liveness check and
    /// waits this long for recovery. Fix #2 in worker_heartbeat lets a
    /// heartbeat un-stick 'offline' back to 'busy'/'idle', so a false-positive
    /// sweep flip self-heals in the normal case. Only the persistently-quiet
    /// worker (or one whose SSE is also dead — two negative signals, no
    /// grace) gets reaped.
    private let offlineGracePeriod: TimeInterval = 5 * 60

    /// Per-worker escalation state for the offline reap ladder. Reset on
    /// process restart. Cleared for a workerId whenever that worker's DB
    /// status transitions out of 'offline' (recovery) or the deadline fires
    /// (reap).
    private struct OfflineEscalation {
        let firstOfflineAt: Date
        let dmSentAt: Date?
        let deadline: Date
    }
    private var offlineEscalations: [String: OfflineEscalation] = [:]

    /// Fallback interval between supervisor check-event pushes (3 minutes).
    /// Only used if the supervisorConfig singleton row cannot be read.
    private let fallbackSupervisorCheckInterval: TimeInterval = 180

    /// Last time a supervisor check event was pushed.
    private var lastSupervisorCheckPushedAt: Date?

    /// Cached snapshot of the supervisorConfig singleton (refreshed each loop).
    private struct SupervisorSchedule {
        var dayIntervalSec: Int
        var nightIntervalSec: Int
        var nightStartHour: Int
        var nightEndHour: Int
        var enabled: Bool
    }

    /// Weak reference to the scheduler for status checks.
    private let schedulerStatus: (@Sendable () async -> Bool)?

    /// Hand a workerId to the pool for a full drain+respawn (SIGTERM the
    /// existing claude PTY, spawn a replacement in the same slot). Called by
    /// the reaper when it fails an overdue task so a wedged worker actually
    /// gets replaced instead of being handed a fresh event it can't process.
    /// Optional — nil in test harnesses that don't boot a WorkerManager.
    private let cycleStuckWorkers: (@Sendable ([String]) async -> Void)?

    /// Returns `(target, effective)` for the worker pool. `effective` is the
    /// count of workers in a non-terminal status (i.e. NOT `.offline`).
    /// Optional — when nil, the worker_pool check is skipped (e.g. in test
    /// harnesses that don't boot a WorkerManager).
    private let workerPoolStatus: (@Sendable () async -> (target: Int, effective: Int))?

    /// First time `workerPoolStatus` reported effective < target with no
    /// subsequent recovery. Cleared the moment effective >= target. Used to
    /// distinguish a transient dip (single tick) from a stuck pool (>5 min)
    /// — only the latter triggers the unhealthy CheckResult.
    private var poolUnderTargetSince: Date?

    /// Grace period: how long the pool may run below target before the
    /// `worker_pool` check goes unhealthy. 2026-05-18 incident headline:
    /// "you'll get paged in under 10 min if pool stalls" — combined with
    /// the existing 3-strike alertThreshold and 60s checkInterval this
    /// puts a hard upper bound on time-to-alert. Backstop only; the real
    /// fixes live in WorkerManager.
    private let poolUnderTargetGrace: TimeInterval = 300

    // MARK: - Health Check Result

    struct CheckResult: Sendable {
        let name: String
        let healthy: Bool
        let message: String
        let timestamp: Date
    }

    /// Snapshot of all health checks.
    struct HealthSnapshot: Sendable {
        let checks: [CheckResult]
        let sessionOutcomes: [String: (successes: Int, failures: Int)]
        let overallHealthy: Bool
        let timestamp: Date
    }

    // MARK: - Init

    /// Initialize the health monitor.
    ///
    /// - Parameters:
    ///   - dbPool: Database pool to check.
    ///   - port: HTTP server port to check.
    ///   - schedulerStatus: Closure that returns whether the scheduler is running.
    ///   - logger: Optional logger.
    init(
        dbPool: DatabasePool,
        port: Int = 3212,
        schedulerStatus: (@Sendable () async -> Bool)? = nil,
        workerPoolStatus: (@Sendable () async -> (target: Int, effective: Int))? = nil,
        cycleStuckWorkers: (@Sendable ([String]) async -> Void)? = nil,
        emailProvider: EmailProvider = AgentMailProvider(),
        search: (any SearchService)? = nil,
        sessionsIndexRebuilding: (@Sendable () async -> Bool)? = nil,
        mainActorHopTimeout: TimeInterval = HealthMonitor.defaultMainActorHopTimeout,
        stallDiagnoser: (@Sendable (HealthCycleProgress.Stall) async -> StallDiagnosis)? = nil,
        alertStatePath: String? = nil,
        logger: Logger? = nil
    ) {
        self.mainActorHopTimeout = mainActorHopTimeout
        self.stallDiagnoser = stallDiagnoser ?? { stall in await StallDiagnoser.diagnose(stall) }
        self.alertStatePathOverride = alertStatePath
        self.dbPool = dbPool
        self.sessionsIndexRebuilding = sessionsIndexRebuilding
        self.emailProvider = emailProvider
        self.serverURL = "http://127.0.0.1:\(port)/api/ping"
        self.schedulerStatus = schedulerStatus
        self.workerPoolStatus = workerPoolStatus
        self.cycleStuckWorkers = cycleStuckWorkers
        self.search = search
        var log = logger ?? Logger(label: "sonata.health")
        log.logLevel = .info
        self.logger = log
    }

    // MARK: - Lifecycle

    /// Start periodic health monitoring.
    func start() {
        guard !isRunning else {
            logger.warning("HealthMonitor already running — ignoring duplicate start()")
            return
        }
        isRunning = true
        loadAlertStates()
        if alertStates[Self.stallAlertCheck] != nil {
            // A stall alerted before this restart: the first cycle that
            // completes here sends its RECOVERED notice.
            progress.openRestoredStallEpisode()
        }
        logger.info("HealthMonitor started (interval: \(Int(checkInterval))s)")

        loopBody = { monitor, gen in await monitor.monitorLoop(generation: gen) }
        startLoop()
        startWatchdog(interval: watchdogInterval, threshold: Self.monitorStallThreshold)
    }

    /// Stop health monitoring.
    func shutdown() {
        logger.info("HealthMonitor shutting down")
        watchdogTask?.cancel()
        watchdogTask = nil
        monitorTask?.cancel()
        monitorTask = nil
        isRunning = false
    }

    /// Run `loopBody` under a fresh progress generation.
    private func startLoop() {
        guard let body = loopBody else { return }
        let gen = progress.newGeneration()
        monitorTask = Task { [weak self] in
            guard let self else { return }
            await body(self, gen)
        }
    }

    /// Detached from the actor: it reads `progress` (lock-protected) and logs
    /// before it ever awaits the actor, so the stall is recorded even if the
    /// actor itself is what's wedged. Holds the monitor strongly (it lives for
    /// the app's lifetime); `shutdown()` cancels the task, which releases it.
    private func startWatchdog(interval: TimeInterval, threshold: TimeInterval) {
        watchdogTask?.cancel()
        let progress = self.progress
        let logger = self.logger
        let diagnose = self.stallDiagnoser
        watchdogTask = Task.detached { [self] in
            await HealthLoopWatchdog.run(
                progress: progress, interval: interval, threshold: threshold,
                onStall: { stall in
                    switch stall.kind {
                    case .cycleStuck:
                        logger.error("HealthMonitor watchdog: cycle stalled \(stall.cycleSeconds / 60)m in step '\(stall.step)' (step running \(stall.stepSeconds / 60)m); restarting the monitor loop")
                    case .mainThreadUnresponsive:
                        logger.error("HealthMonitor watchdog: main thread unresponsive \(stall.cycleSeconds / 60)m, seen by step '\(stall.step)'; cycles continue")
                    }
                    // Diagnose here, off the actor and off the stalled loop.
                    let diagnosis = await diagnose(stall)
                    logger.error("HealthMonitor watchdog: diagnosis \(diagnosis.cause.rawValue)\(diagnosis.securityAgentSince.map { " (SecurityAgent since \(StallDiagnosis.describe($0)))" } ?? "")\(diagnosis.sampleEvidence.map { " (sample: \($0))" } ?? "")")
                    await self.recoverFromStall(stall, diagnosis: diagnosis)
                },
                onRecovered: {
                    await self.noteStallEpisodeRecovered()
                }
            )
        }
    }

    /// Handle a stall the watchdog found. A stuck cycle is abandoned and a
    /// fresh loop started (the old one is cancelled, but a suspended await
    /// can't be forced to return; if it ever wakes, its generation is stale and
    /// it exits at its next sleep). A main-thread stretch needs no restart: the
    /// loop is still cycling. Then alert, once per episode.
    private func recoverFromStall(_ stall: HealthCycleProgress.Stall, diagnosis: StallDiagnosis = .notMainThread) async {
        // A stale report (the loop was already replaced) must not restart the new one.
        guard stall.generation == progress.currentGeneration else { return }
        stallRecoveries.append(stall)
        if stall.kind == .cycleStuck {
            monitorTask?.cancel()
            startLoop()
        }
        await reportStallEpisode(stall, diagnosis: diagnosis)
    }

    /// One alert per episode. Same step as the open episode: count the repeat
    /// and stay quiet. No open episode, or a different step: alert now and tell
    /// the supervisor.
    private func reportStallEpisode(_ stall: HealthCycleProgress.Stall, diagnosis: StallDiagnosis) async {
        let check = Self.stallAlertCheck
        progress.openStallEpisode()
        if var state = alertStates[check], state.signature == stall.step {
            state.suppressedSinceLast += 1
            alertStates[check] = state
            logger.warning("HealthMonitor: stall in '\(stall.step)' repeated (\(state.suppressedSinceLast) repeat(s) since the alert at \(state.firstSentAt)); not re-alerting")
            return
        }
        let now = Date()
        alertStates[check] = AlertState(
            signature: stall.step, firstSentAt: now, lastSentAt: now, sentCount: 1, suppressedSinceLast: 0
        )
        let supervisorLive = await enqueueSupervisorStallEvent(stall, diagnosis: diagnosis)
        await deliverAlert(check: check, message: Self.stallAlertMessage(stall, diagnosis: diagnosis,
                                                                        supervisorLive: supervisorLive))
    }

    /// The watchdog saw a cycle complete, with the main thread answering, after
    /// an alerted stall: send the one RECOVERED notice for the episode.
    private func noteStallEpisodeRecovered() async {
        progress.closeStallEpisode()
        guard let state = alertStates.removeValue(forKey: Self.stallAlertCheck) else { return }
        await deliverAlert(
            check: Self.stallAlertCheck,
            message: Self.stallRecoveredMessage(step: state.signature, repeats: state.suppressedSinceLast,
                                                duration: Date().timeIntervalSince(state.firstSentAt))
        )
    }

    static func stallAlertMessage(_ stall: HealthCycleProgress.Stall, diagnosis: StallDiagnosis,
                                  supervisorLive: Bool = true) -> String {
        let what: String
        switch stall.kind {
        case .cycleStuck:
            what = "HealthMonitor's cycle was stuck \(stall.cycleSeconds / 60)m in step '\(stall.step)' (that step had run \(stall.stepSeconds / 60)m). The monitor loop has been restarted. While it was stuck, no per-cycle sweep ran: stranded-event reclaim, the timeout reaper, dispatchStall, supervisor check pushes."
        case .mainThreadUnresponsive:
            what = "Sonata's main thread has not answered for \(stall.cycleSeconds / 60)m (seen by step '\(stall.step)'). HealthMonitor's other sweeps keep running, but every webview tool and anything else on the main thread is frozen."
        }
        let cause: String
        switch diagnosis.cause {
        case .keychainDialog:
            cause = diagnosis.humanAction
                + (diagnosis.sampleEvidence.map { " (Sonata's stack shows \($0).)" } ?? "")
                + " Restarting Sonata only brings the dialog back at the next WebCrypto page."
                + (supervisorLive
                    ? " The supervisor has been told; it will not touch the dialog."
                    : " No supervisor session is running, so nothing else will act on this.")
        case .mainThreadBlocked:
            cause = "The main thread is blocked, cause not identified (no keychain dialog since Sonata launched). " + diagnosis.humanAction
        case .notMainThread:
            cause = "The main thread answers, so the step waits on something else. The stuck step names where to look."
        }
        return what + "\n\n" + cause + "\n\nThis is the only email for this episode: a repeat in the same step is counted, and one RECOVERED notice follows when cycles complete again."
    }

    static func stallRecoveredMessage(step: String, repeats: Int, duration: TimeInterval) -> String {
        "RECOVERED: HealthMonitor cycles are completing again after \(humanDuration(duration)). The stall in step '\(step)' repeated \(repeats) more time(s) after the first alert; those repeats were not emailed."
    }

    /// Tell the supervisor, from the watchdog path (the stalled loop is the
    /// thing that can't). Its doctrine: confirm the diagnosis, do the safe
    /// parts once cycles run again, never touch a keychain dialog.
    /// Returns whether a supervisor session is live to receive it (heartbeat in
    /// the last 60s, the same test pushSupervisorCheck uses). The row is queued
    /// either way; a supervisor that starts within 10 min still gets it.
    @discardableResult
    private func enqueueSupervisorStallEvent(_ stall: HealthCycleProgress.Stall, diagnosis: StallDiagnosis) async -> Bool {
        var payload: [String: Any] = [
            "step": stall.step,
            "kind": stall.kind.rawValue,
            "stalledSeconds": stall.cycleSeconds,
            "diagnosis": diagnosis.cause.rawValue,
            "humanAction": diagnosis.humanAction,
            "humanOnly": diagnosis.cause == .keychainDialog,
        ]
        if let since = diagnosis.securityAgentSince {
            payload["securityAgentSince"] = ISO8601DateFormatter().string(from: since)
        }
        if let ev = diagnosis.sampleEvidence { payload["sampleEvidence"] = ev }
        let json = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        do {
            try await dbPool.write { db in
                try db.execute(sql: """
                    INSERT INTO supervisorEvents (id, type, payload, createdAt)
                    VALUES (?, ?, ?, ?)
                """, arguments: [UUID().uuidString.lowercased(), Self.stallSupervisorEventType, json,
                                 Int64(Date().timeIntervalSince1970 * 1000)])
            }
        } catch {
            logger.warning("HealthMonitor: could not queue supervisor stall event: \(error)")
            return false
        }
        let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - 60_000
        let live = (try? await dbPool.read { db in
            try Bool.fetchOne(db, sql: "SELECT COUNT(*) > 0 FROM supervisorState WHERE lastHeartbeat >= ?",
                              arguments: [cutoff])
        }) ?? false
        logger.info("HealthMonitor: queued supervisor event \(Self.stallSupervisorEventType) for step '\(stall.step)' (\(diagnosis.cause.rawValue)); supervisor live: \(live == true)")
        return live == true
    }

    /// Test-only: run `loop` in place of monitorLoop under the real
    /// generation + watchdog machinery, with short timings.
    func superviseForTesting(
        loop: @escaping @Sendable (HealthMonitor, Int) async -> Void,
        watchdogInterval: TimeInterval,
        stallThreshold: TimeInterval
    ) {
        loopBody = loop
        startLoop()
        startWatchdog(interval: watchdogInterval, threshold: stallThreshold)
    }

    /// Test-only: run every check once, marking `generation` like the loop does.
    func runAllChecksForTesting(generation: Int? = nil) async -> [CheckResult] {
        await runAllChecks(generation: generation)
    }

    /// Record a session outcome for tracking.
    func recordSessionOutcome(label: String, success: Bool) {
        var entry = sessionOutcomes[label] ?? (successes: 0, failures: 0)
        if success {
            entry.successes += 1
        } else {
            entry.failures += 1
        }
        sessionOutcomes[label] = entry

        // Detect repeated failures
        if !success {
            let total = entry.failures
            if total > 0 && total % alertThreshold == 0 {
                logger.warning("Session label '\(label)' has \(total) total failures")
                Task { [weak self] in
                    await self?.sendAlert(
                        check: "session:\(label)",
                        message: "Claude session label '\(label)' has accumulated \(total) failures (vs \(entry.successes) successes)"
                    )
                }
            }
        }
    }

    /// Get a snapshot of current health status (for the /api/status endpoint).
    func snapshot() async -> HealthSnapshot {
        let checks = await runAllChecks()
        let allHealthy = checks.allSatisfy(\.healthy)
        return HealthSnapshot(
            checks: checks,
            sessionOutcomes: sessionOutcomes,
            overallHealthy: allHealthy,
            timestamp: Date()
        )
    }

    // MARK: - Monitor Loop

    private func monitorLoop(generation gen: Int) async {
        // Each `step(...)` names the await that follows it, so a stalled cycle
        // reports where it is stuck (see HealthCycleProgress).
        let step: (String) -> Void = { [progress] name in progress.mark(gen, name) }
        while !Task.isCancelled {
            progress.begin(gen)
            let checks = await runAllChecks(mark: { step("check:\($0)") }, generation: gen)

            for check in checks {
                if check.healthy {
                    // Reset consecutive failures on success, and emit a one-shot
                    // all-clear if we had been alerting on this check.
                    consecutiveFailures[check.name] = 0
                    step("noteRecovery:\(check.name)")
                    await noteRecovery(check: check.name)
                } else {
                    let count = (consecutiveFailures[check.name] ?? 0) + 1
                    consecutiveFailures[check.name] = count

                    logger.warning("Health check '\(check.name)' failed (\(count)x): \(check.message)")

                    if count >= alertThreshold {
                        // Pass the underlying check message as the dedup
                        // signature — NOT the string above, whose embedded
                        // count changes every cycle and would defeat dedup.
                        step("sendAlert:\(check.name)")
                        await sendAlert(
                            check: check.name,
                            message: "Health check '\(check.name)' has failed \(count) consecutive times: \(check.message)",
                            signature: check.message
                        )
                        postDistributedNotification(check: check.name, message: check.message)
                    }
                }
            }

            let failedChecks = checks.filter { !$0.healthy }
            if failedChecks.isEmpty {
                logger.debug("All health checks passed")
            } else {
                logger.warning("\(failedChecks.count) health check(s) failed: \(failedChecks.map(\.name).joined(separator: ", "))")
            }

            // Nudge any workers that look stuck on the current event.
            // Previously gated behind SONA_WORKER_NUDGE because `lastProgressAt`
            // only advanced on complete_event/fail_event, so a worker chugging
            // through tool calls would look stuck and get a useless "Continue"
            // DM. The bridge started stamping `lastProgressAt` on real model
            // turns on 2026-08-03 (see workerProgressStaleThreshold docstring),
            // and the threshold was rebalanced to 45 min off 36k measured
            // tool-wait gaps. Gate removed 2026-08-11 (Evan): default should be
            // on, so the "worker finished, forgot complete_event, sits busy
            // forever" pattern self-heals via one DM instead of needing a human
            // to notice.
            step("nudgeStuckWorkers")
            await nudgeStuckWorkers()

            // Self-heal stranded events every cycle (always on, unlike the
            // nudge above). A worker holding an event whose SSE push was lost
            // never completes it, and no heartbeat-based sweep catches it
            // (the bridge keeps heartbeating). Reclaim it within one monitor
            // cycle instead of waiting for the 30/75-min supervisor pass.
            step("reclaimStrandedEvents")
            await reclaimStrandedEvents()

            // Cycle pool workers left 'draining' with no event. Heartbeats
            // preserve draining and the stale sweep only deletes draining rows
            // whose heartbeat stopped, so a drain nobody follows with a cycle
            // (a hand-run worker_drain, a cycle that died midway) holds the
            // slot until a human runs worker_cycle (12/16: five for ~20h).
            step("cycleLongDrainingWorkers")
            await cycleLongDrainingWorkers()

            // Free 'idle' workers still holding a dead event (terminal or
            // missing). The claim refuses any worker with a currentEventId, so
            // such a row is unclaimable while still counting as idle; see
            // releaseIdleWorkersHoldingDeadEvents (scout-cloud stall, 11/16).
            step("releaseIdleWorkersHoldingDeadEvents")
            await releaseIdleWorkersHoldingDeadEvents()

            // Ghost worker process sweep. `pgrep -f mcp-cfg/worker-*.json`
            // enumerates every claude worker process on the host;
            // cross-referenced with the workers table, anything unregistered
            // and older than 30s gets SIGTERM/SIGKILL. Catches (a) Sonata
            // restart survivors, (b) processes leaked by removeWorker's
            // nil-shellPid failure mode (weak var terminalView collapses
            // when SwiftUI releases the view — kill path silently no-ops).
            step("ghostWorkerReaper")
            _ = await GhostWorkerReaper.reap(dbPool: dbPool, logger: logger, source: "monitor")

            // Orphan-event sweep. When sweepStaleWorkersForActions was
            // gutted to alert-only (d179191), it stopped failing/re-enqueueing
            // events on stale heartbeat. The escalation ladder covers workers
            // still in the DB; but workers deleted via UI kill / worker_purge /
            // predecessor-cleanup vanish from the workers table entirely, and
            // any workerEvents still `assigned` to their dead workerIds have
            // NO reaper. Left uncleaned, they accumulate (41 rows from April-May
            // observed 2026-07-07) and get resurrected onto fresh spawns via
            // predecessor-cleanup's `SET status='pending'` release path —
            // "phantom tasks" pinning new workers. This sweep cancels those
            // orphans within one monitor cycle.
            step("sweepOrphanedEvents")
            await sweepOrphanedEvents()

            // Close sonar_dm workerEvents that have sat `assigned` past the TTL
            // with no reply, freeing their workers. Distinct from the two
            // sweeps above: a stale DM is CLOSED, never re-enqueued (requeuing
            // would re-deliver the message to a second worker → crosstalk).
            // Backstops the dm_reply auto-complete for DMs that are handled
            // without a reply, whose worker died, or where the auto-complete
            // missed (2026-07-17).
            step("sweepStaleDMEvents")
            await sweepStaleDMEvents()

            // Sidecar hint TTL. Rows in `sidecarHints` are advisory: the memory
            // sidecar's internal agent writes them, the source session's next
            // UserPromptSubmit hook pops and consumes them. A session that
            // never submits again — closed terminal, hard kill, or long idle —
            // leaves rows behind. 30-min TTL: hints stale past that would
            // reference context the session has moved on from anyway.
            step("sweepStaleSidecarHints")
            await sweepStaleSidecarHints()

            // Webhook delivery audit retention: 7 days, matching the DO-side
            // hook-wrap sweep on the 4a gateway. The rows are audit-only
            // (bodyHash, verified flag, handler result) — dedup only needs
            // wrapEventId uniqueness inside the replay window, which is far
            // shorter than a week.
            step("sweepOldWebhookDeliveries")
            await sweepOldWebhookDeliveries()

            // Offline escalation ladder. sweepStaleWorkersForActions now only
            // MARKS workers offline (Fix #3 in dispatch-hardening-bundle) — it
            // no longer flips events or tasks. This loop reads the offline
            // signal, DMs the worker as a second-signal liveness check, and
            // reaps only after grace passes without recovery. Prevents the
            // "busy worker briefly quiet → tasks re-enqueued → duplicate
            // dispatch" class that produced the wiki-compilation dupe
            // 2026-07-07.
            step("escalateOfflineWorkers")
            await escalateOfflineWorkers()

            // Deterministic wall-clock timeout enforcement — fail any active
            // task past its metadata.timeoutSeconds and recycle the pool worker
            // holding it. Always on and independent of supervisor-session
            // liveness, so an overnight gap with no live session can't let a
            // task overrun for hours before a waking session batch-kills the
            // whole backlog at once with inconsistent error text.
            step("reapOverdueTasks")
            await reapOverdueTasks()

            // Push a periodic check event to the supervisor, driven by
            // the configurable day/night schedule in supervisorConfig.
            step("loadSupervisorSchedule")
            let schedule = await loadSupervisorSchedule()
            if schedule.enabled {
                let interval = currentSupervisorInterval(schedule: schedule)
                if lastSupervisorCheckPushedAt.map({ Date().timeIntervalSince($0) >= interval }) ?? true {
                    step("pushSupervisorCheck")
                    await pushSupervisorCheck()
                    lastSupervisorCheckPushedAt = Date()
                }
            }

            progress.end(gen)
            do {
                try await Task.sleep(for: .seconds(checkInterval))
            } catch {
                break  // Cancelled
            }
        }
    }

    // MARK: - Supervisor Schedule

    /// Load the supervisorConfig singleton. Falls back to built-in defaults
    /// (day 180s, night 1800s, 22→07, enabled) if the row is missing or
    /// the DB read fails.
    private func loadSupervisorSchedule() async -> SupervisorSchedule {
        do {
            let row: Row? = try dbPool.read { db -> Row? in
                try Row.fetchOne(db, sql: """
                    SELECT dayIntervalSec, nightIntervalSec, nightStartHour,
                           nightEndHour, enabled
                    FROM supervisorConfig WHERE id = 'singleton'
                """)
            }
            if let row {
                return SupervisorSchedule(
                    dayIntervalSec: Int((row["dayIntervalSec"] as Int64?) ?? Int64(fallbackSupervisorCheckInterval)),
                    nightIntervalSec: Int((row["nightIntervalSec"] as Int64?) ?? 1800),
                    nightStartHour: Int((row["nightStartHour"] as Int64?) ?? 22),
                    nightEndHour: Int((row["nightEndHour"] as Int64?) ?? 7),
                    enabled: ((row["enabled"] as Int64?) ?? 1) != 0
                )
            }
        } catch {
            logger.warning("Could not read supervisorConfig (\(error.localizedDescription)) — using defaults")
        }
        return SupervisorSchedule(
            dayIntervalSec: Int(fallbackSupervisorCheckInterval),
            nightIntervalSec: 1800,
            nightStartHour: 22,
            nightEndHour: 7,
            enabled: true
        )
    }

    /// Resolve the effective push interval for the current wall-clock hour.
    /// Day vs night is selected by the configured night window; the window
    /// wraps at midnight when nightStartHour > nightEndHour (e.g. 22→07).
    private func currentSupervisorInterval(schedule: SupervisorSchedule) -> TimeInterval {
        let hour = Calendar.current.component(.hour, from: Date())
        let start = schedule.nightStartHour
        let end = schedule.nightEndHour
        let isNight: Bool
        if start == end {
            isNight = false
        } else if start < end {
            isNight = hour >= start && hour < end
        } else {
            isNight = hour >= start || hour < end
        }
        return TimeInterval(isNight ? schedule.nightIntervalSec : schedule.dayIntervalSec)
    }

    // MARK: - Supervisor Push

    /// Insert a 'check' event into supervisorEvents if the supervisor is running
    /// (lastHeartbeat within the past 60s). Skips if offline — no point queuing
    /// work for a session that isn't listening.
    private func pushSupervisorCheck() async {
        let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - 60_000
        let running = (try? await dbPool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT COUNT(*) > 0 FROM supervisorState WHERE lastHeartbeat >= ?
            """, arguments: [cutoff])
        }) ?? false

        guard running == true else { return }

        do {
            try await dbPool.write { db in
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                try db.execute(sql: """
                    INSERT INTO supervisorEvents (id, type, payload, createdAt)
                    VALUES (?, 'check', '{}', ?)
                """, arguments: [UUID().uuidString.lowercased(), now])
            }
            logger.debug("Pushed supervisor check event")
        } catch {
            logger.warning("Failed to push supervisor check: \(error.localizedDescription)")
        }
    }

    // MARK: - Health Checks

    /// `generation` is the monitor loop's; nil for an /api/status snapshot,
    /// whose observations don't feed the watchdog.
    private func runAllChecks(mark: (String) -> Void = { _ in }, generation: Int? = nil) async -> [CheckResult] {
        let now = Date()
        var results: [CheckResult] = []

        // 1. SQLite database accessible
        mark("database")
        results.append(await checkDatabase(at: now))

        // 2. HTTP server responding
        mark("httpServer")
        results.append(await checkHTTPServer(at: now))

        // 3. Scheduler running
        mark("scheduler")
        results.append(await checkScheduler(at: now))

        // 4. Disk space
        results.append(checkDiskSpace(at: now))

        // 5. Worker pool size (backstop for 2026-05-18 auto-spawn flake).
        // Skipped silently when no provider is configured (test harnesses).
        mark("workerPool")
        if let poolResult = await checkWorkerPool(at: now, generation: generation) {
            results.append(poolResult)
        }

        // 6. Dispatch stall: dispatchable work waiting while workers idle.
        mark("dispatchStall")
        results.append(await checkDispatchStall(at: now))

        // 7. Orphaned assignee: pending work pinned to an owner nothing serves.
        mark("orphanedAssignee")
        results.append(await checkOrphanedAssignee(at: now))

        // 8. Search-index + embedding coverage reconcile. Heavier (scans dirs,
        // may re-backfill), so only every Nth tick. This is the standing guard
        // against the silent-drift class — embeddings not generating, a Meili
        // index falling behind its source — that previously went unnoticed for
        // weeks (vector dark 5/18→6/12; docs index drifting with no watcher).
        if search != nil, now.timeIntervalSince(lastSearchCheckAt) >= searchCheckInterval {
            lastSearchCheckAt = now
            mark("searchAndEmbeddings")
            results.append(contentsOf: await checkSearchAndEmbeddings(at: now))
        }

        return results
    }

    // MARK: - Search index + embedding coverage

    /// Source-of-truth counts for each retrieval surface, compared against what
    /// the index actually holds. Self-heals the one surface with no live writer
    /// (docs: re-backfilled when short — there is no FSEvents watcher on the
    /// documents dir, unlike wiki/private). Everything reports drift into the
    /// existing consecutive-failure alert → supervisor path, so a wedged
    /// sweeper or watcher pages within minutes instead of going unnoticed.
    func checkSearchAndEmbeddings(at time: Date) async -> [CheckResult] {
        guard let search else { return [] }
        var out: [CheckResult] = []

        // --- Embedding coverage (active memories must have a vector) ---
        let missingEmbeddings = (try? await dbPool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM memories m
                WHERE COALESCE(m.status,'active')='active'
                  AND NOT EXISTS (SELECT 1 FROM memoryEmbeddings e WHERE e.memoryId = m.id)
                """) ?? 0
        }) ?? 0
        // EmbeddingSweeper drains the backlog continuously; a small transient
        // count is normal. A large standing gap means it's wedged.
        out.append(CheckResult(
            name: "embedding_coverage",
            healthy: missingEmbeddings <= 50,
            message: missingEmbeddings <= 50
                ? "OK (\(missingEmbeddings) active unembedded)"
                : "\(missingEmbeddings) active memories have no embedding — vector recall is blind to them (EmbeddingSweeper wedged?)",
            timestamp: time))

        // --- Meili index drift vs source of truth ---
        // (index, sourceCount, healWhenShort)
        struct IndexCheck { let name: String; let source: Int; let heal: (@Sendable () async -> Void)? }
        let archiveCount = (try? await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memories WHERE status IN ('archived','superseded')") ?? 0
        }) ?? 0
        // Wiki is indexed from the wikiPages TABLE (non-archived), not raw
        // disk — so compare against the table, else unregistered .md files on
        // disk read as false "missing".
        let wikiPageCount = (try? await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM wikiPages WHERE pageType IS NULL OR pageType != 'archived'") ?? 0
        }) ?? 0
        let emailCount = (try? await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM emails") ?? 0
        }) ?? 0
        // sessions index doc ≈ one per recorded transcript chunk.
        let sessionChunkCount = (try? await dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(chunkCount),0) FROM transcriptIndexState") ?? 0
        }) ?? 0
        let dbPoolRef = dbPool
        // wiki/private heal via FSEvents (WikiFileWatcher); emails/sessions via
        // ConversationIndexer's own sweep — so those are alarm-only here and a
        // breach means that writer is wedged. docs/archive have no live writer,
        // so they self-heal from their authoritative backfill.
        let checks: [IndexCheck] = [
            IndexCheck(name: "wiki", source: wikiPageCount, heal: nil),
            IndexCheck(name: "docs", source: Self.countFiles(SonataInstance.dataDirectory + "/documents", exts: ["md","txt"]),
                       heal: { await search.backfillDocs() }),
            IndexCheck(name: "private", source: Self.countFiles(SonataInstance.dataDirectory + "/private", exts: ["md","txt"]), heal: nil),
            IndexCheck(name: "emails", source: emailCount, heal: nil),
            IndexCheck(name: "sessions", source: sessionChunkCount, heal: nil),
            // archive heals BOTH directions: backfill adds missing, prune
            // removes orphans (deleted memories backfill never cleans up).
            IndexCheck(name: "archive", source: archiveCount, heal: {
                await search.backfillArchive(dbPool: dbPoolRef)
                _ = await search.pruneArchiveOrphans(dbPool: dbPoolRef)
            }),
        ]

        for c in checks {
            let indexed = await search.documentCount(index: c.name)
            // documentCount returns -1 when Meili is unreachable; that's the
            // http/meili layer's problem, not a drift signal — skip.
            guard indexed >= 0 else { continue }
            // Drift in EITHER direction: under-count = missing docs, over-count
            // = orphans (deleted sources never pruned). Alarm beyond tolerance.
            let drift = abs(c.source - indexed)
            let tolerance = Self.indexDriftTolerance(source: c.source)
            if c.name == "sessions" {
                // Mid-rebuild the index legitimately runs ahead of (or, while
                // Meili's queue drains, behind) SUM(chunkCount). Hold the
                // verdict, emitting no result so the strike count neither
                // grows nor resets, while the indexer or Meili reports work
                // in flight, up to the cap.
                var rebuilding = await sessionsIndexRebuilding?() ?? false
                if !rebuilding, drift > tolerance {
                    rebuilding = await search.pendingTaskCount(index: "sessions") > 0
                }
                if Self.shouldHoldSessionsVerdict(drift: drift, tolerance: tolerance,
                                                  rebuilding: rebuilding,
                                                  heldStreak: sessionsIndexHeldStreak) {
                    sessionsIndexHeldStreak += 1
                    logger.info("search index 'sessions' \(indexed)/\(c.source) while rebuilding — verdict held (\(sessionsIndexHeldStreak)/\(Self.sessionsIndexMaxHeldChecks))")
                    continue
                }
                // Reset only on a reading that needs no hold. Past the cap a
                // still-rebuilding drift keeps its streak, so it strikes every
                // cycle and reaches the alert instead of earning a fresh 6.
                if !(drift > tolerance && rebuilding) { sessionsIndexHeldStreak = 0 }
            }
            if drift > tolerance, let heal = c.heal {
                logger.warning("search index '\(c.name)' drift \(indexed) vs source \(c.source) — reconciling")
                await heal()
            }
            out.append(CheckResult(
                name: "index_\(c.name)",
                healthy: drift <= tolerance,
                message: drift <= tolerance
                    ? "OK (\(indexed)/\(c.source))"
                    : "index drift \(indexed)/\(c.source)\(c.heal != nil ? " — heal triggered" : " — no auto-heal")",
                timestamp: time))
        }

        return out
    }

    /// Recursive count of files with the given extensions under `root`.
    private static func countFiles(_ root: String, exts: Set<String>) -> Int {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: root) else { return 0 }
        var n = 0
        while let rel = en.nextObject() as? String {
            if exts.contains((rel as NSString).pathExtension.lowercased()) { n += 1 }
        }
        return n
    }

    /// Returns `nil` when no pool-status provider is configured (test mode).
    /// Otherwise: healthy iff effective >= target OR effective < target for
    /// less than `poolUnderTargetGrace`. Unhealthy results feed the existing
    /// consecutive-failure alert path.
    private func checkWorkerPool(at time: Date, generation: Int? = nil) async -> CheckResult? {
        guard let provider = workerPoolStatus else { return nil }
        // The provider hops to MainActor. Bounded: a blocked main thread
        // (2026-11-21, a keychain dialog) held this await for hours and every
        // sweep after it with it. On timeout the check reports "unknown" as
        // healthy, because the watchdog owns this alert (one email per
        // episode, diagnosed); a failing result here would add a second,
        // repeating worker_pool alert for the same cause.
        guard let snapshot = await BoundedAwait.value(within: mainActorHopTimeout, provider) else {
            if let gen = generation { progress.noteMainThreadUnresponsive(gen, step: "check:workerPool") }
            logger.warning("worker_pool check: main thread did not answer in \(Int(mainActorHopTimeout))s")
            return CheckResult(
                name: "worker_pool",
                healthy: true,
                message: "unknown: main thread unresponsive (no answer in \(Int(mainActorHopTimeout))s)",
                timestamp: time
            )
        }
        if let gen = generation { progress.noteMainThreadResponsive(gen) }
        if snapshot.effective >= snapshot.target {
            poolUnderTargetSince = nil
            return CheckResult(
                name: "worker_pool",
                healthy: true,
                message: "OK (\(snapshot.effective)/\(snapshot.target))",
                timestamp: time
            )
        }
        let stuckSince = poolUnderTargetSince ?? time
        poolUnderTargetSince = stuckSince
        let elapsed = time.timeIntervalSince(stuckSince)
        if elapsed < poolUnderTargetGrace {
            return CheckResult(
                name: "worker_pool",
                healthy: true,
                message: "under-target \(Int(elapsed))s grace (\(snapshot.effective)/\(snapshot.target))",
                timestamp: time
            )
        }
        return CheckResult(
            name: "worker_pool",
            healthy: false,
            message: "Pool below target for \(Int(elapsed))s: \(snapshot.effective)/\(snapshot.target)",
            timestamp: time
        )
    }

    /// Test-only knob: prime the stuck-since clock so unit tests can exercise
    /// the past-grace branch without sleeping for 5 minutes of wall time.
    func setPoolUnderTargetSinceForTesting(_ date: Date?) {
        poolUnderTargetSince = date
    }

    /// Test-only invoker for `checkWorkerPool` (private otherwise).
    func runWorkerPoolCheckForTesting(at time: Date = Date(), generation: Int? = nil) async -> CheckResult? {
        await checkWorkerPool(at: time, generation: generation)
    }

    /// Check that SQLite is accessible by running a simple query.
    private func checkDatabase(at time: Date) async -> CheckResult {
        do {
            let count = try await dbPool.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memories")
            }
            return CheckResult(
                name: "database",
                healthy: true,
                message: "OK (\(count ?? 0) memories)",
                timestamp: time
            )
        } catch {
            return CheckResult(
                name: "database",
                healthy: false,
                message: "Database error: \(error.localizedDescription)",
                timestamp: time
            )
        }
    }

    /// Check that the HTTP server is responding to /api/ping.
    private func checkHTTPServer(at time: Date) async -> CheckResult {
        guard let url = URL(string: serverURL) else {
            return CheckResult(name: "http_server", healthy: false, message: "Invalid URL", timestamp: time)
        }

        do {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 5
            let session = URLSession(configuration: config)
            let (data, response) = try await session.data(from: url)

            guard let http = response as? HTTPURLResponse else {
                return CheckResult(name: "http_server", healthy: false, message: "Non-HTTP response", timestamp: time)
            }

            if http.statusCode == 200 {
                // Verify it's actually our server
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   json["pong"] as? Bool == true {
                    return CheckResult(name: "http_server", healthy: true, message: "OK", timestamp: time)
                }
                return CheckResult(name: "http_server", healthy: false, message: "Unexpected response body", timestamp: time)
            } else {
                return CheckResult(name: "http_server", healthy: false, message: "HTTP \(http.statusCode)", timestamp: time)
            }
        } catch {
            return CheckResult(name: "http_server", healthy: false, message: "Connection failed: \(error.localizedDescription)", timestamp: time)
        }
    }

    /// Check that the scheduler actor is running.
    private func checkScheduler(at time: Date) async -> CheckResult {
        if let statusFn = schedulerStatus {
            let running = await statusFn()
            return CheckResult(
                name: "scheduler",
                healthy: running,
                message: running ? "OK" : "Scheduler not running",
                timestamp: time
            )
        }
        // No status function provided — can't check, assume OK
        return CheckResult(name: "scheduler", healthy: true, message: "OK (no status hook)", timestamp: time)
    }

    /// Check available disk space on the data volume.
    ///
    /// Reads free space TWO independent ways and trusts the larger. On
    /// 2026-06-21 `.systemFreeSize` reported 0.3 GB free on a volume that
    /// `df` showed with 123 GB free, and the monitor then alerted 1153×. A
    /// single spuriously-low statfs read must not be able to wedge the verdict,
    /// so we cross-check it against `volumeAvailableCapacityForImportantUsage`.
    private func checkDiskSpace(at time: Date) -> CheckResult {
        let dataDir = SonataInstance.dataDirectory
        let viaAttrs = freeBytesViaAttributes(dataDir)
        let viaURL = freeBytesViaResourceValues(dataDir)

        let candidates = [viaAttrs, viaURL].compactMap { $0 }
        guard let freeSpace = candidates.max() else {
            return CheckResult(name: "disk_space", healthy: false, message: "Could not read free space", timestamp: time)
        }

        // If the two reads disagree sharply, the low one is suspect — keep the
        // larger (done above) but log the divergence so it's diagnosable.
        if let a = viaAttrs, let b = viaURL {
            let lo = min(a, b), hi = max(a, b)
            if (lo == 0 && hi > 0) || (lo > 0 && hi / lo >= 2) {
                logger.warning("disk_space reads diverge (attrs=\(a) url=\(b)) — trusting larger (\(hi))")
            }
        }

        let freeGB = Double(freeSpace) / (1024 * 1024 * 1024)
        let healthy = freeSpace >= minFreeDiskBytes
        let message = healthy
            ? String(format: "OK (%.1f GB free)", freeGB)
            : String(format: "Low disk space: %.1f GB free (< 10 GB)", freeGB)

        return CheckResult(name: "disk_space", healthy: healthy, message: message, timestamp: time)
    }

    /// Free bytes via `statfs` (classic POSIX free-block count).
    private func freeBytesViaAttributes(_ path: String) -> UInt64? {
        (try? FileManager.default.attributesOfFileSystem(forPath: path))?[.systemFreeSize] as? UInt64
    }

    /// Free bytes via the modern URL resource API. On APFS this reports
    /// capacity available for "important" usage (includes reclaimable/purgeable
    /// space) and is the value the OS itself uses — a good independent witness.
    private func freeBytesViaResourceValues(_ path: String) -> UInt64? {
        let url = URL(fileURLWithPath: path)
        let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let bytes = vals?.volumeAvailableCapacityForImportantUsage, bytes >= 0 else { return nil }
        return UInt64(bytes)
    }

    // MARK: - Alerts

    /// Resolve alert email addresses from the first enabled inbox in the DB.
    private func resolveAlertEmails() async {
        if alertFromEmail != nil { return }
        do {
            let inbox: (address: String, role: String)? = try await dbPool.read { db in
                try Row.fetchOne(db, sql: """
                    SELECT address, role FROM emailInboxes
                    WHERE enabled = 1 ORDER BY createdAt ASC LIMIT 1
                """).map { (address: $0["address"] as String, role: $0["role"] as String) }
            }
            if let inbox {
                alertFromEmail = inbox.address
                // Alert recipient: look for owner_email in core config, fall back to sender
                let ownerEmail: String? = try? await dbPool.read { db in
                    try String.fetchOne(db, sql: "SELECT content FROM coreBlocks WHERE key = 'owner_email' AND active = 1")
                }
                alertToEmail = ownerEmail ?? inbox.address
                logger.info("Health alerts: from=\(inbox.address), to=\(alertToEmail ?? inbox.address)")
            }
        } catch {
            logger.warning("Could not resolve alert emails: \(error)")
        }
    }

    /// Dedup/throttle gate in front of `deliverAlert`.
    ///
    /// - An alert fires immediately when the condition is NEW or its
    ///   `signature` differs from the last one sent for this check.
    /// - An UNCHANGED condition backs off exponentially from `alertCooldown`,
    ///   capped at `alertMaxInterval`, and its repeat carries a digest
    ///   ("persisted for Xh; N checks suppressed").
    /// `signature` defaults to `message`; health checks pass the count-free
    /// underlying message so the per-cycle failure counter can't defeat dedup.
    private func sendAlert(check: String, message: String, signature: String? = nil) async {
        let sig = Self.normalizedSignature(signature ?? message)
        let now = Date()

        if var state = alertStates[check], state.signature == sig {
            let interval = min(alertMaxInterval, alertCooldown * pow(2, Double(state.sentCount - 1)))
            state.suppressedSinceLast += 1
            if now.timeIntervalSince(state.lastSentAt) < interval {
                alertStates[check] = state   // within backoff window — stay quiet
                return
            }
            let suppressed = state.suppressedSinceLast
            state.lastSentAt = now
            state.sentCount += 1
            state.suppressedSinceLast = 0
            alertStates[check] = state
            let persisted = Self.humanDuration(now.timeIntervalSince(state.firstSentAt))
            let body = """
            \(message)

            (Repeat alert #\(state.sentCount). This condition has persisted for \(persisted); \
            \(suppressed) check(s) suppressed since the last alert. Repeats are throttled and \
            will stop with an all-clear once the check recovers.)
            """
            await deliverAlert(check: check, message: body)
            return
        }

        // New condition (or first failure for this check) — alert now.
        alertStates[check] = AlertState(
            signature: sig, firstSentAt: now, lastSentAt: now, sentCount: 1, suppressedSinceLast: 0
        )
        await deliverAlert(check: check, message: message)
    }

    /// Write `alertStates` to disk. Best-effort: a failure here must never
    /// break the monitor loop, it only costs us an all-clear across a restart.
    private func persistAlertStates(_ states: [String: AlertState]) {
        let path = alertStateFile
        do {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            let data = try enc.encode(states)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            logger.warning("HealthMonitor: could not persist alert state to \(path): \(error)")
        }
    }

    /// Restore `alertStates` from disk, dropping anything past
    /// `alertStateMaxAge`. Called once at `start()`, before the first cycle, so
    /// a check that recovered while we were down still produces an all-clear.
    private func loadAlertStates() {
        let path = alertStateFile
        guard FileManager.default.fileExists(atPath: path) else { return }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let loaded = try dec.decode([String: AlertState].self, from: data)
            let cutoff = Date().addingTimeInterval(-alertStateMaxAge)
            let fresh = loaded.filter { $0.value.lastSentAt >= cutoff }
            let dropped = loaded.count - fresh.count
            if !fresh.isEmpty || dropped > 0 {
                let staleNote = dropped > 0 ? ", dropped \(dropped) stale" : ""
                logger.info(
                    "HealthMonitor: restored \(fresh.count) pending alert state(s)\(staleNote) — an all-clear will follow for any that now pass"
                )
            }
            alertStates = fresh
        } catch {
            logger.warning("HealthMonitor: could not read alert state from \(path): \(error)")
        }
    }

    /// One-shot "recovered" notice when a check that we'd alerted on goes
    /// healthy again. No-op for checks that never crossed the alert threshold.
    private func noteRecovery(check: String) async {
        guard let state = alertStates.removeValue(forKey: check) else { return }
        let persisted = Self.humanDuration(Date().timeIntervalSince(state.firstSentAt))
        await deliverAlert(
            check: check,
            message: "RECOVERED: health check '\(check)' is healthy again after \(persisted) and \(state.sentCount) alert(s)."
        )
    }

    /// Collapse runs of digits/decimal points to a single '#' so a condition's
    /// fingerprint is stable across volatile numbers (free-GB jitter, the
    /// per-cycle failure counter) but still changes when the qualitative
    /// message changes (a different error → re-alert immediately).
    private static func normalizedSignature(_ s: String) -> String {
        var out = ""
        var lastWasNum = false
        for ch in s {
            if ch.isNumber || ch == "." {
                if !lastWasNum { out.append("#"); lastWasNum = true }
            } else {
                out.append(ch); lastWasNum = false
            }
        }
        return out
    }

    /// Compact human duration for alert digests (e.g. "19h 12m", "2d 3h").
    private static func humanDuration(_ secs: TimeInterval) -> String {
        let s = max(0, Int(secs))
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h \((s % 3600) / 60)m" }
        return "\(s / 86400)d \((s % 86400) / 3600)h"
    }

    /// Send an alert email via AgentMail HTTP API.
    private func deliverAlert(check: String, message: String) async {
        logger.error("ALERT [\(check)]: \(message)")
        deliveredAlerts.append((check: check, message: message))
        if deliveredAlerts.count > Self.deliveredAlertsCap { deliveredAlerts.removeFirst() }

        // Resolve sender/recipient from DB on first use
        await resolveAlertEmails()
        guard let fromEmail = alertFromEmail else {
            logger.warning("No email inbox configured — alert logged only")
            return
        }

        // Send via the shared email provider.
        let text = """
        Sonata Health Monitor Alert

        Check: \(check)
        Time: \(ISO8601DateFormatter().string(from: Date()))

        \(message)

        ---
        Sent by Sonata HealthMonitor
        """

        do {
            try await emailProvider.send(
                inbox: fromEmail,
                to: [alertToEmail ?? fromEmail],
                subject: "🚨 Sonata Health Alert: \(check)",
                text: text
            )
            logger.info("Alert email sent for check '\(check)'")
        } catch {
            logger.error("Failed to send alert email: \(error)")
        }
    }

    /// Post a DistributedNotification for other local processes to observe.
    private nonisolated func postDistributedNotification(check: String, message: String) {
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("sonata.healthAlert"),
            object: check,
            userInfo: ["check": check, "message": message],
            deliverImmediately: true
        )
    }

    // MARK: - Worker nudges

    /// Sweep for "stuck" workers — heartbeating but not making progress on
    /// their current event — and DM them a literal "Continue" so the agent
    /// loop re-engages. No DB state change: the worker drives its own state
    /// machine. The first call after process start acts as the on-boot sweep
    /// (`lastWorkerNudgeAt` starts empty), which is intentional.
    ///
    /// The pattern this answers (Evan, 2026-06-22): workers that had finished a
    /// task but never flipped off 'busy', or claimed an event and never started
    /// it. A "Continue" is the cheap correct response to both.
    ///
    /// Note this sweep was effectively dead until 2026-08-03: it requires a
    /// fresh `lastHeartbeat` alongside a stale `lastProgressAt`, and the sweeper
    /// wrote both from the same clock, so the two conditions could not hold at
    /// once. It became reachable when `lastProgressAt` started tracking real
    /// model work — which is also why it now waits
    /// `workerProgressStaleThreshold` rather than 5 minutes, so a long build
    /// doesn't get a "Continue" injected mid-tool-call.
    private func nudgeStuckWorkers() async {
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let aliveSinceMs = nowMs - Int64(workerHeartbeatFreshness * 1000)
        // Progress-staleness, not event age: this sweep asks "has the agent
        // loop gone quiet", and a "Continue" DM is the cheap probe for it.
        let stuckBeforeMs = nowMs - Int64(workerProgressStaleThreshold * 1000)

        struct StuckWorker {
            let workerId: String
            let currentEventId: String
        }

        // Preselect only. WorkerNudgeGate re-reads both rows per candidate
        // and has the final say (see its docstring for the 11/15–11/16
        // incidents this guards against).
        let candidates: [StuckWorker]
        do {
            candidates = try await dbPool.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT workerId, currentEventId
                        FROM workers
                        WHERE status = 'busy'
                          AND lastHeartbeat >= ?
                          AND currentEventId IS NOT NULL
                          AND currentEventId != ''
                          AND sessionId IS NOT NULL
                          AND sessionId != ''
                          AND (lastProgressAt IS NULL OR lastProgressAt < ?)
                        """,
                    arguments: [aliveSinceMs, stuckBeforeMs]
                ).compactMap { row -> StuckWorker? in
                    guard let workerId = row["workerId"] as? String,
                          let eventId = row["currentEventId"] as? String else { return nil }
                    return StuckWorker(workerId: workerId, currentEventId: eventId)
                }
            }
        } catch {
            logger.warning("nudgeStuckWorkers: query failed: \(error)")
            return
        }

        guard !candidates.isEmpty else { return }

        for c in candidates {
            if let last = lastWorkerNudgeAt[c.workerId],
               now.timeIntervalSince(last) < workerNudgeCooldown {
                continue
            }
            let outcome = await gateAndPersistNudge(
                workerId: c.workerId, eventId: c.currentEventId,
                aliveSinceMs: aliveSinceMs, stuckBeforeMs: stuckBeforeMs)
            switch outcome {
            case .sent(let targetSessionId, let messageId, let body, let context):
                lastWorkerNudgeAt[c.workerId] = now
                let frame = DMFrames.sonarDMNotification(
                    messageId: messageId, body: body, context: context,
                    sender: Self.nudgeSenderId, inReplyToMessageId: nil)
                _ = await MCPConnections.shared.pushToWorker(
                    identifier: targetSessionId, jsonRPC: frame, dbPool: dbPool)
            case .decided(.possiblyStranded(let sessionId, let assignedAt, let lastProgressAt)):
                // Flag, don't nudge: the holder never took a model turn after
                // the hand-off, so it most likely never got the push.
                // reclaimStrandedEvents re-enqueues it once it ages past
                // workerStuckThreshold. Cooldown keeps this to one line per
                // worker per window.
                lastWorkerNudgeAt[c.workerId] = now
                logger.warning("nudgeStuckWorkers: event \(c.currentEventId) possibly stranded on \(c.workerId) (session \(sessionId)): assignedAt=\(assignedAt) lastProgressAt=\(lastProgressAt.map(String.init) ?? "nil"); claim committed, push likely not delivered. Not nudging; reclaimStrandedEvents owns recovery.")
            case .decided(let decision):
                logger.info("nudgeStuckWorkers: skipped \(c.workerId) / event \(c.currentEventId): \(String(describing: decision))")
            case .failed(let error):
                logger.warning("nudgeStuckWorkers: gate/insert failed for \(c.workerId): \(error)")
            }
        }
    }

    static let nudgeSenderId = "sonata-health-monitor"

    enum NudgeOutcome: Sendable {
        case sent(targetSessionId: String, messageId: String, body: String, context: String)
        case decided(WorkerNudgeGate.Decision)
        case failed(String)
    }

    /// Re-read the worker and event rows, decide, and — only on `.nudge` —
    /// persist the DM to the durable inbox, all in ONE write transaction, so
    /// a reassignment can't land between the check and the insert. The live
    /// SSE push happens after commit (it is not a DB operation).
    ///
    /// Wording follows Evan's proven manual-nudge pattern (2026-08-11):
    /// stating the observation ("status busy but not doing anything")
    /// reliably triggers the "oh, I forgot to call complete_event" close-out.
    /// The workerId is named alongside the label because labels are reused
    /// across a registry reset; the workerId is not.
    func gateAndPersistNudge(
        workerId: String, eventId: String, aliveSinceMs: Int64, stuckBeforeMs: Int64
    ) async -> NudgeOutcome {
        do {
            return try await dbPool.write { db -> NudgeOutcome in
                let (w, e) = try WorkerNudgeGate.snapshot(db, workerId: workerId, eventId: eventId)
                let decision = WorkerNudgeGate.decide(
                    eventId: eventId, worker: w, event: e,
                    aliveSinceMs: aliveSinceMs, stuckBeforeMs: stuckBeforeMs)
                guard case .nudge(let target) = decision, let w else { return .decided(decision) }

                let messageId = UUID().uuidString
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let body = """
                You are \(w.sessionLabel) (worker \(w.workerId)) and your status is busy but you don't appear to be doing anything. If your work on event \(eventId) is complete, call complete_event({event_id: "\(eventId)"}) to close out. If you are still working, ignore this — no reply needed.
                """
                let context = "health-monitor-nudge:\(eventId)"
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO dm_messages (
                            messageId, targetSessionId, fromSessionId, fromPubkey, fromPeerId,
                            body, context, metaJson, sentAtMs, receivedAtMs, deliveryStatus
                        ) VALUES (?, ?, ?, NULL, NULL, ?, ?, NULL, ?, ?, 'queued')
                        """,
                    arguments: [messageId, target, Self.nudgeSenderId, body, context, nowMs, nowMs]
                )
                return .sent(targetSessionId: target, messageId: messageId, body: body, context: context)
            }
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// Reclaim events stranded on a worker that never received them.
    ///
    /// A worker can sit 'busy' with a currentEventId whose SSE push was lost
    /// (MCP disconnect/reconnect, or a cycle in the assign→deliver gap): the
    /// agent never saw the event so never completes it, yet the bridge keeps
    /// heartbeating, so no heartbeat-based sweep ever fires. The discriminator
    /// is `lastProgressAt`, compared against the moment the event was handed
    /// over: a worker that has completed no model turn SINCE its event was
    /// assigned never read the event.
    ///
    /// ## Why "since assignment" and not "in the last N minutes"
    ///
    /// This used to ask whether progress was older than `workerStuckThreshold`,
    /// which was safe only because `MCPSessionSweeper` stamped `lastProgressAt`
    /// on every tick that a worker held an event — the column could not go
    /// stale, so this reaper was dormant. Making that signal honest
    /// (2026-08-03) would have woken it straight onto healthy workers: any
    /// build or test run longer than the threshold reads as "no progress", and
    /// re-enqueueing there duplicates work — the exact failure this function
    /// caused in July (plan reclaim-stranded-events-fix.md, studio card
    /// 0d079c2d… in project-sonata/bugs).
    ///
    /// Keyed on `assignedAt` instead, the predicate says what "stranded"
    /// actually means and stops depending on a duration at all. A worker that
    /// received its event answered it with at least one model turn, so its
    /// `lastProgressAt` is at or after `assignedAt` and it is immune no matter
    /// how long its tool call runs. A worker that never received it has
    /// progress frozen at some point before assignment, forever.
    ///
    /// `assignedAt < stuckBeforeMs` remains as a grace window, so an event in
    /// the normal assign→deliver→first-turn gap is not judged before it has
    /// had a chance to start.
    ///
    /// One case is deliberately NOT caught: a worker whose transcript cannot be
    /// read at all. `shouldStampProgress` stamps on a missing reading rather
    /// than assert a hang, so such a worker keeps a fresh `lastProgressAt` and
    /// is never reclaimed here. Recovering a false negative costs a supervisor
    /// pass; a false positive costs duplicated work.
    ///
    /// Recovery: re-enqueue the event to 'pending' for another worker, add the
    /// stranded workerId to its `exclude_session_ids` (DispatchExclusion), and
    /// leave a pool worker 'draining', then hand it to `cycleStuckWorkers` for
    /// a respawn under the same label. Safe against double-processing: nobody
    /// was working the event, and a later stale completion from the original
    /// worker is rejected by the complete/fail owner-guard.
    ///
    /// Until 12/16 this set the worker to 'idle'. That is the session that
    /// never saw its push, and its bridge keeps heartbeating, so the
    /// dispatcher handed the same event straight back to it: e9e1c6fa and
    /// 9199f340 bounced between two deaf sessions every 5 minutes from 08:45
    /// local while five other workers sat drained (and 56bf675b went to one
    /// session four times on 12/15). The exclusion keys on workerId, which a
    /// respawn replaces, so the fresh session in the same slot may take the
    /// event. Non-pool rows (anything outside `poolSlotSQLPredicate`, such as
    /// a coordinator session) are never cycled: they go back to 'idle' as
    /// before, with the exclusion still keeping this event off them.
    private func reclaimStrandedEvents() async {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let aliveSinceMs = nowMs - Int64(workerHeartbeatFreshness * 1000)
        let stuckBeforeMs = nowMs - Int64(workerStuckThreshold * 1000)

        struct Stranded { let workerId: String; let eventId: String; let isPool: Bool }
        let stranded: [Stranded]
        do {
            stranded = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT w.workerId AS workerId, w.currentEventId AS eventId,
                           (\(poolSlotSQLPredicate)) AS isPool
                    FROM workers w
                    JOIN workerEvents e ON e.id = w.currentEventId
                    WHERE w.status = 'busy'
                      AND w.lastHeartbeat >= ?
                      AND w.currentEventId IS NOT NULL AND w.currentEventId != ''
                      AND e.status = 'assigned'
                      AND e.assignedAt IS NOT NULL AND e.assignedAt < ?
                      AND (w.lastProgressAt IS NULL OR w.lastProgressAt < e.assignedAt)
                    """, arguments: [aliveSinceMs, stuckBeforeMs])
                    .compactMap { row -> Stranded? in
                        guard let wid = row["workerId"] as? String,
                              let eid = row["eventId"] as? String else { return nil }
                        let isPool: Bool = row["isPool"] ?? false
                        return Stranded(workerId: wid, eventId: eid, isPool: isPool)
                    }
            }
        } catch {
            logger.warning("reclaimStrandedEvents: query failed: \(error)")
            return
        }

        guard !stranded.isEmpty else { return }

        var toCycle: [String] = []
        for s in stranded {
            do {
                let freed: Bool = try await dbPool.write { db in
                    // Re-enqueue the stranded event for another worker, and
                    // exclude this worker from it. Appended only to a JSON
                    // object payload whose list is absent or an array, and
                    // only once.
                    try db.execute(sql: """
                        UPDATE workerEvents SET status = 'pending', assignedTo = NULL,
                            payload = CASE
                                WHEN json_valid(payload)
                                 AND json_type(payload) = 'object'
                                 AND COALESCE(json_type(payload, '$.\(DispatchExclusion.eventPayloadKey)'), 'array') = 'array'
                                 AND NOT EXISTS (
                                     SELECT 1 FROM json_each(payload, '$.\(DispatchExclusion.eventPayloadKey)') x
                                     WHERE x.value = ?)
                                THEN json_set(payload, '$.\(DispatchExclusion.eventPayloadKey)',
                                    json_insert(COALESCE(json_extract(payload, '$.\(DispatchExclusion.eventPayloadKey)'), '[]'),
                                                '$[#]', ?))
                                ELSE payload END
                        WHERE id = ? AND status = 'assigned'
                    """, arguments: [s.workerId, s.workerId, s.eventId])
                    // Release the worker, but only if it still holds this exact
                    // event and is still busy, so we never clobber a completion
                    // that landed between the read and this write.
                    try db.execute(sql: """
                        UPDATE workers SET status = ?,
                            currentEventId = NULL, currentEventTokens = NULL, currentSlug = NULL,
                            currentCacheReadTokens = NULL, currentInputTokens = NULL,
                            currentPromptHash = NULL, currentSessionLabel = NULL,
                            currentCwdBasename = NULL
                        WHERE workerId = ? AND status = 'busy' AND currentEventId = ?
                    """, arguments: [s.isPool ? "draining" : "idle", s.workerId, s.eventId])
                    return db.changesCount > 0
                }
                if s.isPool && freed {
                    logger.warning("reclaimStrandedEvents: re-enqueued stranded event \(s.eventId) excluding \(s.workerId); left \(s.workerId) draining and handed it to the cycler")
                    toCycle.append(s.workerId)
                } else if freed {
                    logger.info("reclaimStrandedEvents: re-enqueued stranded event \(s.eventId) excluding \(s.workerId); non-pool worker \(s.workerId) set idle, not cycled")
                } else {
                    logger.info("reclaimStrandedEvents: re-enqueued stranded event \(s.eventId); worker \(s.workerId) no longer held it")
                }
            } catch {
                logger.warning("reclaimStrandedEvents: recovery failed for \(s.workerId): \(error)")
            }
        }
        if !toCycle.isEmpty, let cycler = cycleStuckWorkers {
            await cycleBounded(cycler, toCycle)
        }
    }

    /// Hand to the cycler every pool worker that has been 'draining' with no
    /// event for longer than `drainingCycleThreshold`.
    ///
    /// 'draining' is meant to be a waypoint: WorkerManager.cycleWorker drains,
    /// spawns the replacement, SIGTERMs, and unregisters the row. Nothing
    /// finished the job when the drain came from anywhere else. Heartbeats
    /// preserve draining (WorkerActions heartbeat paths) and the stale sweep
    /// deletes only draining rows whose heartbeat stopped, so a live session
    /// drained by hand stayed out of the pool for good. On 12/15 a dispatcher
    /// session drained five workers with worker_drain to keep them off its
    /// task (its `excludeSessionIds` payload was being ignored), and on 12/16
    /// the pool starved until Evan noticed and ran worker_cycle on each.
    ///
    /// `drainingSince` is kept by triggers on `workers` (migration v47), so
    /// every path into draining starts the clock. Never touched: non-pool rows
    /// (`poolSlotSQLPredicate`, which leaves out coordinator and sidecar
    /// sessions), a worker with a currentEventId, and a worker any event is
    /// still 'assigned' to. A stale heartbeat is left to the stale sweep.
    private func cycleLongDrainingWorkers() async {
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let aliveSinceMs = nowMs - Int64(workerHeartbeatFreshness * 1000)
        let drainedBeforeMs = nowMs - Int64(Self.drainingCycleThreshold * 1000)

        struct Drained { let workerId: String; let label: String; let since: Int64 }
        let drained: [Drained]
        do {
            drained = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT workerId, sessionLabel, drainingSince FROM workers
                    WHERE status = 'draining'
                      AND (currentEventId IS NULL OR currentEventId = '')
                      AND lastHeartbeat >= ?
                      AND drainingSince IS NOT NULL AND drainingSince < ?
                      AND \(poolSlotSQLPredicate)
                      AND NOT EXISTS (
                          SELECT 1 FROM workerEvents e
                          WHERE e.assignedTo = workers.workerId AND e.status = 'assigned')
                    """, arguments: [aliveSinceMs, drainedBeforeMs])
                    .compactMap { row -> Drained? in
                        guard let wid = row["workerId"] as? String,
                              let since = row["drainingSince"] as? Int64 else { return nil }
                        return Drained(workerId: wid, label: (row["sessionLabel"] as? String) ?? "", since: since)
                    }
            }
        } catch {
            logger.warning("cycleLongDrainingWorkers: query failed: \(error)")
            return
        }

        let live = Set(drained.map(\.workerId))
        drainingCycleRequestedAt = drainingCycleRequestedAt.filter { live.contains($0.key) }
        let due = drained.filter { d in
            guard let last = drainingCycleRequestedAt[d.workerId] else { return true }
            return now.timeIntervalSince(last) >= Self.drainingCycleCooldown
        }
        guard !due.isEmpty, let cycler = cycleStuckWorkers else { return }

        for d in due {
            let minutes = (nowMs - d.since) / 60_000
            logger.warning("cycleLongDrainingWorkers: \(d.workerId) (\(d.label)) draining with no event for \(minutes)m; handing it to the cycler")
            drainingCycleRequestedAt[d.workerId] = now
        }
        await cycleBounded(cycler, due.map(\.workerId))
    }

    func cycleLongDrainingWorkersForTesting() async {
        await cycleLongDrainingWorkers()
    }

    func reclaimStrandedEventsForTesting() async {
        await reclaimStrandedEvents()
    }

    /// Close sonar_dm workerEvents that have sat `assigned` past `sonarDMTtl`
    /// without a reply, and free the worker holding them.
    ///
    /// Distinct from reclaimStrandedEvents, which RE-ENQUEUES stranded task
    /// events to 'pending' for another worker: a stale DM must be CLOSED, never
    /// requeued — re-dispatching a sonar_dm would deliver the same message to a
    /// second worker and cause crosstalk. A sonar_dm event only stays open to
    /// (a) hold the worker busy while it drafts a reply and (b) let dm_reply's
    /// auto-complete fire. Past the TTL neither happened, so the event is
    /// abandoned; the right move is to close it and release the worker.
    ///
    /// Guard (review, 2026-07-17): never force-close a DM a worker is genuinely
    /// still working. A worker whose `lastHeartbeat` is fresh AND whose
    /// `lastProgressAt` is still advancing is mid-flight (e.g. a slow LLM
    /// reply) — leave its event open until it goes quiet. Only a stranded /
    /// idle / gone worker's DM event is closed. Mirrors reclaimStrandedEvents'
    /// lastProgressAt discriminator.
    private func sweepStaleDMEvents() async {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let ttlBeforeMs = nowMs - Int64(sonarDMTtl * 1000)
        let aliveSinceMs = nowMs - Int64(workerHeartbeatFreshness * 1000)
        let progressStaleBeforeMs = nowMs - Int64(workerProgressStaleThreshold * 1000)

        struct StaleDM { let eventId: String; let workerId: String? }
        let stale: [StaleDM]
        do {
            stale = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id AS eventId, assignedTo AS workerId
                    FROM workerEvents
                    WHERE type = 'sonar_dm'
                      AND status = 'assigned'
                      AND assignedAt IS NOT NULL AND assignedAt < ?
                    LIMIT 200
                    """, arguments: [ttlBeforeMs])
                    .compactMap { row -> StaleDM? in
                        guard let eid = row["eventId"] as? String else { return nil }
                        return StaleDM(eventId: eid, workerId: row["workerId"] as? String)
                    }
            }
        } catch {
            logger.warning("sweepStaleDMEvents: query failed: \(error)")
            return
        }
        guard !stale.isEmpty else { return }

        for s in stale {
            // Skip if a live worker still holds this exact event AND looks
            // genuinely mid-processing (fresh heartbeat + advancing progress).
            if let wid = s.workerId, !wid.isEmpty {
                let stillWorking = (try? await dbPool.read { db -> Bool in
                    (try Int.fetchOne(db, sql: """
                        SELECT 1 FROM workers
                        WHERE workerId = ? AND currentEventId = ? AND status = 'busy'
                          AND lastHeartbeat >= ?
                          AND lastProgressAt IS NOT NULL AND lastProgressAt >= ?
                        """, arguments: [wid, s.eventId, aliveSinceMs, progressStaleBeforeMs])) != nil
                }) ?? false
                if stillWorking { continue }
            }
            do {
                try await dbPool.write { db in
                    try db.execute(sql: """
                        UPDATE workerEvents SET status = 'completed', completedAt = ?,
                            result = 'auto-closed — sonar_dm exceeded TTL with no reply'
                        WHERE id = ? AND status = 'assigned'
                    """, arguments: [nowMs, s.eventId])
                    if let wid = s.workerId, !wid.isEmpty {
                        try db.execute(sql: """
                            UPDATE workers SET status = 'idle',
                                currentEventId = NULL, currentEventTokens = NULL, currentSlug = NULL,
                                currentCacheReadTokens = NULL, currentInputTokens = NULL,
                                currentPromptHash = NULL, currentSessionLabel = NULL,
                                currentCwdBasename = NULL
                            WHERE workerId = ? AND currentEventId = ?
                        """, arguments: [wid, s.eventId])
                    }
                }
                logger.info("sweepStaleDMEvents: closed stale sonar_dm \(s.eventId), freed worker \(s.workerId ?? "-")")
            } catch {
                logger.warning("sweepStaleDMEvents: close failed for \(s.eventId): \(error)")
            }
        }
    }

    /// Drop `sidecarHints` rows older than 30 min. Sidecar-produced memory
    /// hints are advisory ephemera keyed by source sessionId; the source
    /// session's UserPromptSubmit hook pops them on the next prompt. A session
    /// that closes without ever popping leaves rows behind — this sweep
    /// bounds accumulation regardless of session-end firing.
    private func sweepStaleSidecarHints() async {
        let cutoffMs = nowMs() - Int64(30 * 60 * 1000)
        do {
            let deleted = try await dbPool.write { db -> Int in
                try db.execute(sql: """
                    DELETE FROM sidecarHints WHERE writtenAtMs < ?
                """, arguments: [cutoffMs])
                return db.changesCount
            }
            if deleted > 0 {
                logger.info("sweepStaleSidecarHints: dropped \(deleted) stale hint(s)")
            }
        } catch {
            logger.warning("sweepStaleSidecarHints: sweep failed: \(error)")
        }
    }

    /// Drop `webhookDeliveries` audit rows older than 7 days.
    private func sweepOldWebhookDeliveries() async {
        let cutoffMs = nowMs() - Int64(7 * 24 * 3600 * 1000)
        do {
            let deleted = try await dbPool.write { db -> Int in
                try db.execute(sql: """
                    DELETE FROM webhookDeliveries WHERE receivedAtMs < ?
                """, arguments: [cutoffMs])
                return db.changesCount
            }
            if deleted > 0 {
                logger.info("sweepOldWebhookDeliveries: dropped \(deleted) delivery row(s)")
            }
        } catch {
            logger.warning("sweepOldWebhookDeliveries: sweep failed: \(error)")
        }
    }

    /// Row shape used by sweepOrphanedEvents.
    private struct OrphanedEvent {
        let eventId: String
        let type: String
        let taskId: String?
    }

    /// Cancel `assigned` and `pending` events whose `assignedTo` workerId no
    /// longer exists in the workers table (e.g. worker was killed / purged /
    /// displaced by predecessor-cleanup). Un-cancelled orphans accumulate and
    /// get resurrected as "phantom tasks" pinning fresh worker spawns.
    ///
    /// For task-backed orphans, also retry the underlying task (mirrors
    /// reapOfflineWorker's retry policy: pending + retryCount++ if under
    /// maxRetries, else failed with dependent-unblock).
    private func sweepOrphanedEvents() async {
        let now = nowMs()
        let result = "Orphan sweep: assigned worker no longer exists"

        let orphans: [OrphanedEvent]
        do {
            orphans = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, type, payload
                    FROM workerEvents
                    WHERE status IN ('pending', 'assigned')
                      AND assignedTo IS NOT NULL AND assignedTo != ''
                      AND assignedTo NOT IN (SELECT workerId FROM workers)
                    LIMIT 200
                """).compactMap { row -> OrphanedEvent? in
                    guard let id = row["id"] as? String,
                          let type = row["type"] as? String else { return nil }
                    var taskId: String? = nil
                    if let payload = row["payload"] as? String,
                       let data = payload.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        taskId = json["task_id"] as? String
                    }
                    return OrphanedEvent(eventId: id, type: type, taskId: taskId)
                }
            }
        } catch {
            logger.warning("sweepOrphanedEvents: query failed: \(error)")
            return
        }

        guard !orphans.isEmpty else { return }

        struct Tally { var cancelled = 0; var retried = 0; var failed = 0 }
        var tally = Tally()

        for orphan in orphans {
            do {
                let step: Tally = try await dbPool.write { db in
                    var step = Tally()
                    try db.execute(sql: """
                        UPDATE workerEvents
                        SET status = 'cancelled', completedAt = ?, result = ?
                        WHERE id = ? AND status IN ('pending', 'assigned')
                    """, arguments: [now, result, orphan.eventId])
                    guard db.changesCount > 0 else { return step }
                    step.cancelled = 1

                    guard let taskId = orphan.taskId else { return step }

                    let taskRow = try Row.fetchOne(db, sql: """
                        SELECT status, retryCount, COALESCE(maxRetries, 1) AS maxRetries
                        FROM tasks WHERE id = ?
                    """, arguments: [taskId])
                    let currentStatus = taskRow?["status"] as? String
                    let retryCount = taskRow?["retryCount"] as? Int ?? 0
                    let maxRetries = taskRow?["maxRetries"] as? Int ?? 1

                    if currentStatus == "active" && retryCount < maxRetries {
                        try db.execute(sql: """
                            UPDATE tasks SET status = 'pending',
                                             retryCount = retryCount + 1,
                                             startedAt = NULL,
                                             lastError = ?,
                                             updatedAt = ?
                            WHERE id = ? AND status = 'active'
                        """, arguments: ["\(result) — auto-retry", now, taskId])
                        step.retried = 1
                    } else if currentStatus == "active" {
                        try db.execute(sql: """
                            UPDATE tasks SET status = 'failed',
                                             lastError = ?,
                                             updatedAt = ?
                            WHERE id = ? AND status = 'active'
                        """, arguments: ["\(result) — retries exhausted", now, taskId])
                        try unblockDependents(taskId: taskId, in: db, now: now)
                        try rollUpParentStatus(childTaskId: taskId, in: db, now: now)
                        step.failed = 1
                    }
                    return step
                }
                tally.cancelled += step.cancelled
                tally.retried += step.retried
                tally.failed += step.failed
            } catch {
                logger.warning("sweepOrphanedEvents: cleanup failed for event \(orphan.eventId): \(error)")
            }
        }

        if tally.cancelled > 0 {
            logger.warning("sweepOrphanedEvents: cancelled \(tally.cancelled) orphan event(s) (retried \(tally.retried) task(s), failed \(tally.failed))")
        }
    }

    /// Row shape used by escalateOfflineWorkers / reapOfflineWorker.
    private struct OfflineWorkerRow {
        let workerId: String
        let sessionId: String?
        let sessionLabel: String
        let currentEventId: String?
    }

    /// Offline escalation ladder.
    ///
    /// The sweep (`sweepStaleWorkersForActions` in WorkerActions.swift) marks
    /// workers whose HTTP heartbeat has lapsed as `status='offline'` — an
    /// ALERT signal, not a decision. This loop reads that signal and:
    ///
    ///   1. On first sight of an offline worker not yet in escalation:
    ///      send a DM to its session ("you've been flagged offline; heartbeat
    ///      immediately or we cycle you in N minutes"). If the SSE push
    ///      succeeds, start a grace timer. If the SSE push fails, that's a
    ///      second negative liveness signal — skip grace and reap now.
    ///   2. On each subsequent tick while the worker is still offline:
    ///      if the grace deadline has passed, invoke the reap path.
    ///   3. If the worker's DB status transitions out of `offline` (Fix #2
    ///      in worker_heartbeat lets a heartbeat un-stick offline back to
    ///      busy/idle), clear the escalation. False-positive self-healed.
    ///
    /// Reap = cancel the worker's assigned workerEvent, retry-or-fail the
    /// backing task, then hand the workerId to the WorkerManager cycler for
    /// SIGTERM+respawn. Cancelling the event (not re-enqueueing) satisfies
    /// the task-level dupe guard in dispatchToChannel — the fresh redispatch
    /// creates a new event only because no other pending/assigned event
    /// exists for that task_id.
    private func escalateOfflineWorkers() async {
        let now = Date()
        let rows: [OfflineWorkerRow]
        do {
            rows = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT workerId, sessionId, sessionLabel, currentEventId
                    FROM workers
                    WHERE status = 'offline'
                """).compactMap { row -> OfflineWorkerRow? in
                    guard let workerId = row["workerId"] as? String,
                          let sessionLabel = row["sessionLabel"] as? String else { return nil }
                    return OfflineWorkerRow(
                        workerId: workerId,
                        sessionId: row["sessionId"] as? String,
                        sessionLabel: sessionLabel,
                        currentEventId: row["currentEventId"] as? String
                    )
                }
            }
        } catch {
            logger.warning("escalateOfflineWorkers: query failed: \(error)")
            return
        }

        // Clear escalation for workers that recovered out of 'offline'.
        let currentlyOffline = Set(rows.map { $0.workerId })
        for wid in offlineEscalations.keys where !currentlyOffline.contains(wid) {
            logger.info("escalation: worker \(wid) recovered from offline — clearing escalation")
            offlineEscalations.removeValue(forKey: wid)
        }

        for r in rows {
            if let esc = offlineEscalations[r.workerId] {
                // Already escalating — check deadline.
                if now >= esc.deadline {
                    logger.warning("escalation: worker \(r.workerId) still offline past grace — reaping")
                    await reapOfflineWorker(row: r, reason: "no recovery within \(Int(offlineGracePeriod))s grace")
                    offlineEscalations.removeValue(forKey: r.workerId)
                }
                continue
            }

            // Fresh offline transition — DM the worker as a second-signal
            // liveness check.
            let minutes = Int(offlineGracePeriod / 60)
            let body = "You've been flagged offline because your HTTP heartbeat lapsed. "
                + "If you're still alive, call worker_heartbeat immediately to restore your status. "
                + "You have \(minutes) minute\(minutes == 1 ? "" : "s") before we assume you're dead and cycle your process."
            let pushed = await sendOfflineNudge(row: r, body: body)
            if pushed {
                offlineEscalations[r.workerId] = OfflineEscalation(
                    firstOfflineAt: now,
                    dmSentAt: now,
                    deadline: now.addingTimeInterval(offlineGracePeriod)
                )
                logger.info("escalation: DM'd offline worker \(r.workerId) (\(r.sessionLabel)); grace \(Int(offlineGracePeriod))s")
            } else {
                // SSE dead too — two negative liveness signals, no grace.
                logger.warning("escalation: worker \(r.workerId) offline + SSE not live — reaping immediately")
                await reapOfflineWorker(row: r, reason: "offline + SSE not live")
            }
        }
    }

    /// Persist + push the escalation DM to a worker session. The durable
    /// dm_messages row keys by sessionId (dm-subsystem convention). The
    /// live SSE push goes through `pushToWorker`, which accepts either
    /// workerId (the actual MCP session key) or sessionId (via DB
    /// translation) — callers don't need to know the internal keying.
    /// Returns true only if the push landed on a live writer.
    private func sendOfflineNudge(row: OfflineWorkerRow, body: String) async -> Bool {
        guard let targetSessionId = row.sessionId, !targetSessionId.isEmpty else {
            return false
        }
        let messageId = UUID().uuidString
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let context = "health-monitor-offline-escalation:\(row.workerId)"
        let fromSessionId = "sonata-health-monitor"

        do {
            try await dbPool.write { db in
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO dm_messages (
                            messageId, targetSessionId, fromSessionId, fromPubkey, fromPeerId,
                            body, context, metaJson, sentAtMs, receivedAtMs, deliveryStatus
                        ) VALUES (?, ?, ?, NULL, NULL, ?, ?, NULL, ?, ?, 'queued')
                        """,
                    arguments: [messageId, targetSessionId, fromSessionId, body, context, nowMs, nowMs]
                )
            }
        } catch {
            logger.warning("escalation: dm_messages insert failed for \(targetSessionId): \(error)")
            return false
        }

        let frame = DMFrames.sonarDMNotification(
            messageId: messageId,
            body: body,
            context: context,
            sender: fromSessionId,
            inReplyToMessageId: nil
        )
        return await MCPConnections.shared.pushToWorker(identifier: row.workerId, jsonRPC: frame, dbPool: dbPool)
    }

    /// Reap an offline worker: cancel its assigned event, retry-or-fail the
    /// backing task, then hand the workerId to the WorkerManager cycler for
    /// SIGTERM+respawn. All DB mutations happen in a single transaction so a
    /// concurrent completion can't be clobbered — writes are guarded on the
    /// pre-reap status of each row.
    private func reapOfflineWorker(row: OfflineWorkerRow, reason: String) async {
        let now = nowMs()
        let result = "Offline escalation reap (\(reason))"

        do {
            try await dbPool.write { db in
                guard let eventId = row.currentEventId, !eventId.isEmpty else { return }

                // Discover the backing task (if any) from the event payload.
                var recoveryTaskId: String? = nil
                if let ev = try Row.fetchOne(db,
                    sql: "SELECT payload FROM workerEvents WHERE id = ?",
                    arguments: [eventId]),
                   let payload = ev["payload"] as? String,
                   let data = payload.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    recoveryTaskId = json["task_id"] as? String
                }

                // Cancel the event (not re-enqueue). Cancellation satisfies
                // the task-level dupe guard in dispatchToChannel — a fresh
                // dispatch for the task will succeed because no other
                // pending/assigned event exists for that task_id.
                try db.execute(sql: """
                    UPDATE workerEvents SET status = 'cancelled', completedAt = ?, result = ?
                    WHERE id = ? AND status IN ('pending', 'assigned')
                """, arguments: [now, result, eventId])

                if let taskId = recoveryTaskId {
                    let taskRow = try Row.fetchOne(db, sql: """
                        SELECT status, retryCount, COALESCE(maxRetries, 1) AS maxRetries
                        FROM tasks WHERE id = ?
                    """, arguments: [taskId])
                    let currentStatus = taskRow?["status"] as? String
                    let retryCount = taskRow?["retryCount"] as? Int ?? 0
                    let maxRetries = taskRow?["maxRetries"] as? Int ?? 1

                    if currentStatus == "active" && retryCount < maxRetries {
                        try db.execute(sql: """
                            UPDATE tasks SET status = 'pending',
                                             retryCount = retryCount + 1,
                                             startedAt = NULL,
                                             lastError = ?,
                                             updatedAt = ?
                            WHERE id = ? AND status = 'active'
                        """, arguments: ["\(result) — auto-retry", now, taskId])
                    } else if currentStatus == "active" {
                        try db.execute(sql: """
                            UPDATE tasks SET status = 'failed',
                                             lastError = ?,
                                             updatedAt = ?
                            WHERE id = ? AND status = 'active'
                        """, arguments: ["\(result) — retries exhausted", now, taskId])
                        try unblockDependents(taskId: taskId, in: db, now: now)
                        try rollUpParentStatus(childTaskId: taskId, in: db, now: now)
                    }
                }

                // Clear the worker's current* fields so the cycler sees a
                // clean state to displace.
                try db.execute(sql: """
                    UPDATE workers SET
                        currentEventId = NULL,
                        currentEventTokens = NULL,
                        currentSlug = NULL,
                        currentCacheReadTokens = NULL,
                        currentInputTokens = NULL,
                        currentPromptHash = NULL,
                        currentSessionLabel = NULL,
                        currentCwdBasename = NULL
                    WHERE workerId = ?
                """, arguments: [row.workerId])
            }
        } catch {
            logger.warning("escalation: DB cleanup failed for worker \(row.workerId): \(error)")
        }

        // Hand off to WorkerManager for SIGTERM+respawn. cycleWorkerById is
        // idempotent for workers already in draining/starting/restarting.
        if let cycler = cycleStuckWorkers {
            logger.warning("escalation: cycling worker \(row.workerId) (\(row.sessionLabel))")
            await cycleBounded(cycler, [row.workerId])
        } else {
            logger.warning("escalation: no cycler available for worker \(row.workerId) — skipping process cycle")
        }
    }

    /// Hand workers to the pool's cycler without letting its MainActor hop hold
    /// the cycle. On timeout the request stays queued and runs when the main
    /// thread frees, which is still the right action: the task is already failed.
    private func cycleBounded(_ cycler: @escaping @Sendable ([String]) async -> Void, _ ids: [String]) async {
        let done: Bool? = await BoundedAwait.value(within: mainActorHopTimeout) {
            await cycler(ids)
            return true
        }
        if done == nil {
            logger.warning("cycle of \(ids.joined(separator: ",")) queued behind an unresponsive main thread (no answer in \(Int(mainActorHopTimeout))s); it runs when the main thread frees")
        }
    }

    /// Deterministic wall-clock timeout enforcement for active tasks.
    ///
    /// A task's `metadata.timeoutSeconds` (set e.g. via `--timeout 7200` on a
    /// nightly scout dispatch) is a hard deadline: once the task has been
    /// `active` longer than that, it must be failed. Historically the ONLY
    /// thing enforcing it was a live `/supervisor` LLM session — and
    /// `pushSupervisorCheck()` silently skips when no supervisor has heartbeated
    /// recently, so on nights with no session running the deadline went
    /// unenforced for hours, then a waking session batch-killed the whole
    /// backlog at once with inconsistent, hand-composed error text (2026-07-01:
    /// BKSK / Up Studio / Salas O'Brien each ran 5-6× past their 120-min config,
    /// all killed within 1.5s, message "Exceeded 75-minute timeout" instead of a
    /// timeoutSeconds-aware string).
    ///
    /// This sweep runs every monitor cycle (always on, like reclaimStrandedEvents),
    /// independent of supervisor liveness, and the instant a task crosses its own
    /// deadline it: (1) fails the task with a single consistent message and the
    /// same graph-consistency side effects as `mem_task_fail` (unblockDependents +
    /// rollUpParentStatus + watcher DMs), (2) fails the workerEvent that
    /// dispatched it so the drain re-enqueue guard treats it as terminal, then
    /// (3) hands the assigned worker(s) to `cycleStuckWorkers` for a full
    /// drain+respawn. The transaction deliberately does NOT flip the worker to
    /// 'idle': idling a wedged worker just opens a race window where the
    /// dispatcher hands it a new event that its stuck claude PTY will never
    /// process — the exact regression this reaper is meant to prevent. Leaving
    /// the worker 'busy' with `currentEventId` pointing at the just-failed
    /// event is a safe waypoint until the cycle path swaps it out. The terminal
    /// task UPDATE is guarded on status='active' so a task that finished
    /// between read and write is never clobbered, and any stale completion
    /// from the dying session is rejected by the complete/fail owner-guard.
    /// Tasks without a positive `timeoutSeconds` are never touched.
    private func reapOverdueTasks() async {
        let now = nowMs()

        struct Overdue { let id: String; let title: String; let ranMs: Int64; let timeoutSec: Int64 }
        let overdue: [Overdue]
        do {
            overdue = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT id, title, startedAt, metadata
                    FROM tasks
                    WHERE status = 'active'
                      AND startedAt IS NOT NULL
                      AND metadata IS NOT NULL
                    """)
                    .compactMap { row -> Overdue? in
                        let id: String? = row["id"]
                        let startedAt: Int64? = row["startedAt"]
                        let metaStr: String? = row["metadata"]
                        guard let id, let startedAt, let metaStr,
                              let metaData = metaStr.data(using: .utf8),
                              let meta = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any]
                        else { return nil }
                        // timeoutSeconds may be a JSON number or a numeric string.
                        let timeoutSec: Int64
                        if let n = meta["timeoutSeconds"] as? NSNumber {
                            timeoutSec = n.int64Value
                        } else if let s = meta["timeoutSeconds"] as? String, let v = Int64(s) {
                            timeoutSec = v
                        } else {
                            return nil
                        }
                        guard timeoutSec > 0 else { return nil }
                        let ranMs = now - startedAt
                        guard ranMs > timeoutSec * 1000 else { return nil }
                        let title: String? = row["title"]
                        return Overdue(id: id, title: title ?? id, ranMs: ranMs, timeoutSec: timeoutSec)
                    }
            }
        } catch {
            logger.warning("reapOverdueTasks: query failed: \(error)")
            return
        }

        guard !overdue.isEmpty else { return }

        for t in overdue {
            let ranMin = t.ranMs / 60_000
            let limitMin = t.timeoutSec / 60
            let message = "Exceeded \(limitMin)m timeout (timeoutSeconds:\(t.timeoutSec)) "
                + "— killed by deterministic watchdog after ~\(ranMin)m"
            do {
                struct ReapOutcome { let didFail: Bool; let workerIds: [String] }
                let outcome: ReapOutcome = try await dbPool.write { db in
                    // Fail the task, guarded on status='active' so a completion
                    // that landed between the read and this write is never
                    // clobbered. If nothing changed, skip ALL side effects.
                    try db.execute(sql: """
                        UPDATE tasks SET status = 'failed', lastError = ?, updatedAt = ?
                        WHERE id = ? AND status = 'active'
                        """, arguments: [message, now, t.id])
                    guard db.changesCount > 0 else { return ReapOutcome(didFail: false, workerIds: []) }

                    // Same graph-consistency side effects as mem_task_fail so a
                    // reaper-killed task behaves identically to a hand-failed one.
                    try unblockDependents(taskId: t.id, in: db, now: now)
                    try rollUpParentStatus(childTaskId: t.id, in: db, now: now)

                    // Terminate the dispatch event(s) that carried this task and
                    // collect the worker(s) that were assigned. The task→worker
                    // link is the event payload's `task_id` joined to
                    // workerEvents.assignedTo. We do NOT touch `workers` here —
                    // idling a wedged worker would let the dispatcher hand it a
                    // fresh event while its claude PTY is still stuck. cycle-
                    // Worker handles the state transitions (draining → starting
                    // → idle) via drain+SIGTERM+respawn.
                    let assignedRows = try Row.fetchAll(db, sql: """
                        SELECT id, assignedTo FROM workerEvents
                        WHERE json_extract(payload, '$.task_id') = ?
                          AND status = 'assigned'
                        """, arguments: [t.id])
                    var workerIds: [String] = []
                    for row in assignedRows {
                        guard let eventId: String = row["id"] else { continue }
                        try db.execute(sql: """
                            UPDATE workerEvents SET status = 'failed', result = ?, completedAt = ?
                            WHERE id = ? AND status = 'assigned'
                            """, arguments: [message, now, eventId])
                        if let workerId: String = row["assignedTo"], !workerId.isEmpty {
                            workerIds.append(workerId)
                        }
                    }
                    return ReapOutcome(didFail: true, workerIds: workerIds)
                }
                if outcome.didFail {
                    logger.warning("reapOverdueTasks: failed overdue task \(t.id) '\(t.title)' — \(message)")
                    _ = await fireTaskWatcherDMs(
                        taskId: t.id, oldStatus: "active", newStatus: "failed", dbPool: dbPool
                    )
                    if !outcome.workerIds.isEmpty, let cycler = cycleStuckWorkers {
                        let joined = outcome.workerIds.joined(separator: ",")
                        logger.warning("reapOverdueTasks: cycling \(outcome.workerIds.count) worker(s) that held task \(t.id): \(joined)")
                        await cycleBounded(cycler, outcome.workerIds)
                    }
                }
            } catch {
                logger.warning("reapOverdueTasks: fail write failed for \(t.id): \(error)")
            }
        }
    }

    /// Test-only invoker for the deterministic timeout reaper (private otherwise).
    func reapOverdueTasksForTesting() async {
        await reapOverdueTasks()
    }

    func releaseIdleWorkersHoldingDeadEventsForTesting() async {
        await releaseIdleWorkersHoldingDeadEvents()
    }

    func checkDispatchStallForTesting(at time: Date = Date()) async -> CheckResult {
        await checkDispatchStall(at: time)
    }

    // MARK: - Dispatch stall (2026-11-16)

    /// How long a dispatchable pending task may wait while an eligible worker
    /// sits idle before `checkDispatchStall` reports unhealthy. The dispatcher
    /// polls every 10s, so 30 min is ~180 missed chances, never normal queueing.
    static let dispatchStallThresholdMs: Int64 = 30 * 60 * 1000

    /// Clear currentEventId on pool workers that are `idle` but still point at
    /// an event that is terminal or gone.
    ///
    /// The dispatch claim (`SonataChannelServer.dispatchToChannel`) only takes
    /// a worker whose currentEventId is empty, so such a row can never receive
    /// work, yet it still counts as idle. On scout-cloud, event 44bd0a33 was
    /// cancelled 11/14 08:57Z without clearing worker-6400434031's pointer; the
    /// row stayed idle-but-unclaimable and stalled nightly dispatch ~2 days.
    /// An event that is still live (pending/assigned) is left alone: that is
    /// the AFK/DM case where a worker is idle by design while its event stays open.
    private func releaseIdleWorkersHoldingDeadEvents() async {
        struct Held { let workerId: String; let eventId: String; let eventStatus: String }
        let held: [Held]
        do {
            held = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT w.workerId AS workerId, w.currentEventId AS eventId,
                           COALESCE(e.status, 'missing') AS eventStatus
                    FROM workers w
                    LEFT JOIN workerEvents e ON e.id = w.currentEventId
                    WHERE w.status = 'idle'
                      AND w.currentEventId IS NOT NULL AND w.currentEventId != ''
                      AND (e.id IS NULL OR e.status NOT IN ('pending', 'assigned'))
                    """)
                    .compactMap { row -> Held? in
                        guard let wid = row["workerId"] as? String,
                              let eid = row["eventId"] as? String,
                              let st = row["eventStatus"] as? String else { return nil }
                        return Held(workerId: wid, eventId: eid, eventStatus: st)
                    }
            }
        } catch {
            logger.warning("releaseIdleWorkersHoldingDeadEvents: query failed: \(error)")
            return
        }
        guard !held.isEmpty else { return }

        for h in held {
            do {
                try await dbPool.write { db in
                    // Guarded on the exact pointer and status we read, so a
                    // claim that landed in between is never clobbered.
                    try db.execute(sql: """
                        UPDATE workers SET
                            currentEventId = NULL, currentEventTokens = NULL, currentSlug = NULL,
                            currentCacheReadTokens = NULL, currentInputTokens = NULL,
                            currentPromptHash = NULL, currentSessionLabel = NULL,
                            currentCwdBasename = NULL
                        WHERE workerId = ? AND status = 'idle' AND currentEventId = ?
                    """, arguments: [h.workerId, h.eventId])
                }
                logger.warning("releaseIdleWorkersHoldingDeadEvents: cleared \(h.eventStatus) event \(h.eventId) from idle worker \(h.workerId) (it was unclaimable for dispatch)")
            } catch {
                logger.warning("releaseIdleWorkersHoldingDeadEvents: release failed for \(h.workerId): \(error)")
            }
        }
    }

    /// Unhealthy when a dispatchable task (the dispatcher's own predicate:
    /// pending, scheduler/unassigned, unblocked, leaf) has waited longer than
    /// `dispatchStallThresholdMs` while at least one pool worker is free to
    /// claim it (idle, fresh heartbeat, no currentEventId). Rides the standard
    /// 3-strike alert path to email + the supervisor.
    ///
    /// Counting pending EVENTS would miss this class: on the 11/16 scout-cloud
    /// stall no event was ever created, so pendingEvents stayed 0 throughout.
    /// Known benign trigger: a task whose DispatchExclusion excludes every idle
    /// worker; the message names the oldest task so that is quick to rule out.
    private func checkDispatchStall(at time: Date) async -> CheckResult {
        let now = Int64(time.timeIntervalSince1970 * 1000)
        do {
            let (freeWorkers, waiting, oldestId, oldestAt): (Int, Int, String?, Int64?) = try await dbPool.read { db in
                let free = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM workers
                    WHERE status = 'idle' AND lastHeartbeat >= ?
                      AND (currentEventId IS NULL OR currentEventId = '')
                      AND \(poolSlotSQLPredicate)
                """, arguments: [now - 30_000]) ?? 0
                let rows = try Row.fetchAll(db, sql: """
                    SELECT t.id AS id, t.createdAt AS createdAt FROM tasks t
                    WHERE t.status = 'pending'
                      AND \(TaskDispatcher.routableAssigneeSQL)
                      AND (t.blockedBy IS NULL OR t.blockedBy = '[]' OR t.blockedBy = '')
                      AND NOT EXISTS (SELECT 1 FROM tasks c WHERE c.parentTask = t.id)
                      AND t.createdAt < ?
                    ORDER BY t.createdAt ASC
                """, arguments: [now - Self.dispatchStallThresholdMs])
                return (free, rows.count, rows.first?["id"] as String?, rows.first?["createdAt"] as Int64?)
            }
            guard freeWorkers > 0, waiting > 0 else {
                return CheckResult(name: "dispatchStall", healthy: true, message: "OK", timestamp: time)
            }
            let ageMin = oldestAt.map { (now - $0) / 60_000 } ?? 0
            return CheckResult(
                name: "dispatchStall",
                healthy: false,
                message: "\(waiting) dispatchable task(s) pending >30m while \(freeWorkers) worker(s) idle; oldest \(oldestId ?? "?") waiting \(ageMin)m. Check the dispatcher log for repeated 'no longer idle at claim time' or 'Channel dispatch missed'.",
                timestamp: time
            )
        } catch {
            return CheckResult(name: "dispatchStall", healthy: true, message: "OK (query failed: \(error.localizedDescription))", timestamp: time)
        }
    }

    // MARK: - Orphaned assignee (2026-11-17)

    /// How long a pending task pinned to an unserved assignee may wait before
    /// `checkOrphanedAssignee` reports unhealthy.
    static let orphanedAssigneeThresholdMs: Int64 = 6 * 60 * 60 * 1000

    func checkOrphanedAssigneeForTesting(at time: Date = Date()) async -> CheckResult {
        await checkOrphanedAssignee(at: time)
    }

    /// Unhealthy when a pending, unblocked leaf task has waited longer than
    /// `orphanedAssigneeThresholdMs` with an `assignedTo` that nothing serves:
    /// outside `TaskDispatcher.routableAssigneeSQL` (the dispatcher's only
    /// pool) and matching no `workers.workerId`. Such a task is invisible to
    /// poll() and never fails, so without this it sits pending silently; it
    /// bit at least twice (a sessionLabel `sona-worker-N` on 7/30, an
    /// invented "scout" pool before that). dispatchStall can't see it because
    /// it only counts routable tasks. A sessionLabel is not a workerId, so
    /// `sona-worker-1` counts as orphaned. Container tasks (with subtasks) are
    /// skipped, as poll() skips them. Rides the standard 3-strike alert path.
    private func checkOrphanedAssignee(at time: Date) async -> CheckResult {
        let now = Int64(time.timeIntervalSince1970 * 1000)
        do {
            let (count, oldestId, oldestAssignee, oldestAt): (Int, String?, String?, Int64?) = try await dbPool.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT t.id AS id, t.assignedTo AS assignedTo, t.createdAt AS createdAt FROM tasks t
                    WHERE t.status = 'pending'
                      AND NOT \(TaskDispatcher.routableAssigneeSQL)
                      AND NOT EXISTS (SELECT 1 FROM workers w WHERE w.workerId = t.assignedTo)
                      AND (t.blockedBy IS NULL OR t.blockedBy = '[]' OR t.blockedBy = '')
                      AND NOT EXISTS (SELECT 1 FROM tasks c WHERE c.parentTask = t.id)
                      AND t.createdAt < ?
                    ORDER BY t.createdAt ASC
                """, arguments: [now - Self.orphanedAssigneeThresholdMs])
                return (rows.count, rows.first?["id"] as String?, rows.first?["assignedTo"] as String?, rows.first?["createdAt"] as Int64?)
            }
            guard count > 0 else {
                return CheckResult(name: "orphanedAssignee", healthy: true, message: "OK", timestamp: time)
            }
            let age = oldestAt.map { Self.humanDuration(TimeInterval(now - $0) / 1000) } ?? "?"
            return CheckResult(
                name: "orphanedAssignee",
                healthy: false,
                message: "\(count) pending task(s) >6h assigned to an owner the dispatcher never serves (no workers.workerId, not 'scheduler'/empty); oldest \(oldestId ?? "?") assignedTo='\(oldestAssignee ?? "?")' waiting \(age). Patch assignedTo to 'scheduler' to release it, or cancel it.",
                timestamp: time
            )
        } catch {
            return CheckResult(name: "orphanedAssignee", healthy: true, message: "OK (query failed: \(error.localizedDescription))", timestamp: time)
        }
    }
}

extension HealthMonitor {
    /// Test-only invoker for the "busy but idle" nudge sweep (private otherwise).
    func nudgeStuckWorkersForTesting() async {
        await nudgeStuckWorkers()
    }
}
