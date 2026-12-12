import XCTest
@testable import Sonata

// Regression tests for the two defects in SchedulerActor.runShellCommand that produced
// the 2026-07-18 NIOAsyncWriter deinit crashes on .17.
//
// 1. COOPERATIVE-POOL STARVATION / SELF-DEADLOCK. The old implementation called
//    process.waitUntilExit() — a blocking wait — from inside an async function, i.e. on
//    one of Swift's cooperative pool threads (one per core). Concurrent long-running
//    shell jobs therefore consumed the whole pool for up to the full 300s timeout.
//    Sonata's own HTTP server is served from that same pool, so a `mem task add` job
//    whose curl hits localhost:3211 waited on a thread its sibling jobs were holding.
//
// 2. PIPE DEADLOCK ON LARGE OUTPUT. readDataToEndOfFile() was called AFTER
//    waitUntilExit(). Nothing drained the pipe while the child ran, so any job emitting
//    more than the ~64KB pipe buffer blocked forever writing, while we blocked forever
//    waiting for it to exit. Neither side could advance.
//
// Both tests below HANG on the old implementation, which is what makes them real
// regression tests rather than assertions that merely restate the new code.
final class SchedulerShellCommandTests: XCTestCase {

    /// Defect #2. 512KB of output is 8x the pipe buffer; the old read-after-wait
    /// ordering deadlocks here. Asserts the output is not merely non-empty but COMPLETE.
    func testLargeOutputExceedingPipeBufferIsCapturedInFull() async throws {
        let lineCount = 20_000
        let output = try await SchedulerActor.runShellCommand(
            "for i in $(seq 1 \(lineCount)); do echo \"line-$i-padding-padding-padding\"; done"
        )

        let lines = output.split(separator: "\n")
        XCTAssertEqual(lines.count, lineCount, "every line must survive; a truncated read is silent data loss")
        XCTAssertGreaterThan(output.utf8.count, 64 * 1024, "test is only meaningful above the pipe buffer")
        XCTAssertEqual(lines.first, "line-1-padding-padding-padding")
        XCTAssertEqual(lines.last, "line-\(lineCount)-padding-padding-padding")
    }

    /// Defect #1. Runs far more concurrent jobs than the machine has cores. If each one
    /// blocks a cooperative thread, these serialize into core-count-sized batches; with
    /// termination-handler completion they overlap and finish in roughly one sleep.
    func testConcurrentJobsDoNotSerializeOnCooperativeThreads() async throws {
        let jobCount = 32
        let sleepSeconds = 1.0
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        // Blocking would need at least ceil(32/cores) sequential rounds. Land safely
        // between "fully overlapped" and that serialized floor.
        let serializedFloor = (Double(jobCount) / cores).rounded(.up) * sleepSeconds

        let start = Date()
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<jobCount {
                group.addTask { try await SchedulerActor.runShellCommand("sleep \(sleepSeconds); echo done") }
            }
            for try await result in group {
                XCTAssertEqual(result.trimmingCharacters(in: .whitespacesAndNewlines), "done")
            }
        }
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, serializedFloor,
                          "\(jobCount) concurrent jobs took \(elapsed)s; serialized floor on \(Int(cores)) cores is \(serializedFloor)s — threads are being blocked")
    }

    /// The async path must not swallow the HTTP-server-starving case's sibling concern:
    /// while shell jobs run, unrelated async work still has to make progress.
    func testUnrelatedAsyncWorkProgressesWhileShellJobsRun() async throws {
        async let shellJobs: Void = withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<32 {
                group.addTask { try await SchedulerActor.runShellCommand("sleep 1; echo done") }
            }
            for try await _ in group {}
        }

        // Independent work, started after the jobs are in flight.
        var ticks = 0
        for _ in 0..<5 {
            try await Task.sleep(nanoseconds: 50_000_000)
            ticks += 1
        }
        XCTAssertEqual(ticks, 5, "unrelated async work must not be starved by shell jobs")

        try await shellJobs
    }

    func testSuccessfulCommandReturnsStdout() async throws {
        let output = try await SchedulerActor.runShellCommand("echo hello-sonata")
        XCTAssertEqual(output.trimmingCharacters(in: .whitespacesAndNewlines), "hello-sonata")
    }

    /// A non-zero exit must still surface the captured output — the scheduler logs it,
    /// and an empty message is how a failing job becomes unattributable.
    func testFailingCommandThrowsWithExitCodeAndOutput() async throws {
        do {
            _ = try await SchedulerActor.runShellCommand("echo failing-output; exit 3")
            XCTFail("expected shellFailed")
        } catch let SchedulerError.shellFailed(exitCode, output) {
            XCTAssertEqual(exitCode, 3)
            XCTAssertTrue(output.contains("failing-output"), "output was: \(output)")
        }
    }

    /// Output that is not valid UTF-8 must still come back. The failable
    /// String(data:encoding:) returned nil here, and `?? ""` recorded a successful run
    /// with an empty lastResult. 0x94 is a lone continuation byte: where
    /// `tail -c N` lands when it cuts an em dash (E2 80 94) after its first two bytes.
    func testOutputStartingWithLoneContinuationByteIsNotDropped() async throws {
        let output = try await SchedulerActor.runShellCommand(#"printf '\x94 hello\n'"#)
        XCTAssertFalse(output.isEmpty, "invalid UTF-8 must not decode to an empty result")
        XCTAssertTrue(output.contains("hello"), "output was: \(output)")
        XCTAssertTrue(output.contains("\u{FFFD}"), "the bad byte should become U+FFFD, output was: \(output)")
    }

    /// The real-world shape: a byte-count tail that starts inside a multibyte character.
    func testByteCountTailSplittingMultibyteCharacterKeepsOutput() async throws {
        // "a—b" is 61 E2 80 94 62; `tail -c 2` keeps 94 62, starting mid-character.
        let output = try await SchedulerActor.runShellCommand(#"printf 'a\xe2\x80\x94b' | tail -c 2"#)
        XCTAssertTrue(output.hasSuffix("b"), "output was: \(output.unicodeScalars.map { String($0.value, radix: 16) })")
    }

    /// The failure path decodes the same bytes: the thrown output must keep its text too.
    func testFailingCommandWithInvalidUTF8KeepsOutput() async throws {
        do {
            _ = try await SchedulerActor.runShellCommand(#"printf '\x94 oops\n'; exit 3"#)
            XCTFail("expected shellFailed")
        } catch let SchedulerError.shellFailed(exitCode, output) {
            XCTAssertEqual(exitCode, 3)
            XCTAssertTrue(output.contains("oops"), "output was: \(output)")
        }
    }

    /// stderr is merged into the same pipe; a job that only writes to stderr must not
    /// come back blank.
    func testStderrIsCaptured() async throws {
        do {
            _ = try await SchedulerActor.runShellCommand("echo to-stderr >&2; exit 1")
            XCTFail("expected shellFailed")
        } catch let SchedulerError.shellFailed(_, output) {
            XCTAssertTrue(output.contains("to-stderr"), "output was: \(output)")
        }
    }

    /// A job that backgrounds a long-lived grandchild keeps the write end of the pipe
    /// open past its own exit. EOF never arrives, so completion must fall back to the
    /// post-exit grace period rather than stranding the continuation forever.
    func testBackgroundedGrandchildHoldingPipeDoesNotStrandTheCall() async throws {
        let start = Date()
        let output = try await SchedulerActor.runShellCommand("(sleep 30 &) ; echo parent-done")
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(output.contains("parent-done"), "output was: \(output)")
        XCTAssertLessThan(elapsed, 10, "must complete on the grace path, not wait for the grandchild")
    }

    // MARK: - Timeout kills the job's process group (12/11 scout-driftmon incident, 6e0e1b4b)
    //
    // Mutation controls, run 12/12 on macOS 15.3:
    // - Timeout that sends kill(wrapperPid, SIGTERM) only: (a), (b) and (c) all fail. The
    //   job's bash and children are reparented to pid 1, the trap never runs, sleeps survive.
    // - The old `process.terminate()`: (a) and (b) PASS, because Foundation's terminate()
    //   already signals the child's whole process group on Darwin; only (c) fails, since
    //   nothing escalated to SIGKILL. (a) and (b) guard the group semantics that
    //   runShellCommand now provides explicitly rather than through undocumented
    //   Foundation behaviour.

    /// A unique `sleep` duration doubles as a pgrep marker (`sleep 600.<n>` is valid).
    private func uniqueSleepMarker() -> String {
        "600.\(UInt32.random(in: 100_000...999_999))"
    }

    private func survivors(of marker: String) async -> [String] {
        guard let outcome = await OffPoolProcess.run("/usr/bin/pgrep", ["-f", "sleep \(marker)"]) else { return [] }
        return outcome.text.split(separator: "\n").map(String.init)
    }

    private func reap(_ marker: String) async {
        _ = await OffPoolProcess.run("/usr/bin/pkill", ["-KILL", "-f", "sleep \(marker)"])
    }

    /// (a) A TERM trap in the job must run on timeout. The trailing `; echo after` keeps
    /// zsh alive as a wrapper (a lone command would be exec'd), as in real scheduler jobs.
    func testTimeoutRunsTheJobsTermTrap() async throws {
        let marker = uniqueSleepMarker()
        defer { Task { await self.reap(marker) } }
        do {
            _ = try await SchedulerActor.runShellCommand(
                "bash -c 'trap \"echo TRAPPED; exit 0\" TERM; sleep \(marker)'; echo after",
                timeout: 1,
                killGrace: 2
            )
            XCTFail("a timed-out job must not report success")
        } catch let SchedulerError.shellFailed(_, output) {
            XCTAssertTrue(output.contains("TRAPPED"), "the job's TERM trap never ran; output was: \(output)")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let left = await survivors(of: marker)
        XCTAssertTrue(left.isEmpty, "sleep \(marker) survived the timeout: pids \(left)")
    }

    /// (b) A backgrounded child must not survive the timeout.
    func testTimeoutLeavesNoBackgroundedChild() async throws {
        let marker = uniqueSleepMarker()
        defer { Task { await self.reap(marker) } }
        do {
            _ = try await SchedulerActor.runShellCommand("sleep \(marker) & wait", timeout: 1, killGrace: 2)
            XCTFail("a timed-out job must not report success")
        } catch SchedulerError.shellFailed {}
        try await Task.sleep(nanoseconds: 500_000_000)
        let left = await survivors(of: marker)
        XCTAssertTrue(left.isEmpty, "backgrounded sleep \(marker) survived the timeout: pids \(left)")
    }

    /// (c) A child that ignores SIGTERM gets SIGKILL after the grace. SIG_IGN is inherited
    /// across exec, so `trap '' TERM` makes the sleep itself immune to TERM.
    func testTimeoutEscalatesToSigkillWhenTermIsIgnored() async throws {
        let marker = uniqueSleepMarker()
        defer { Task { await self.reap(marker) } }
        // Timeout at t=1s (SIGTERM), SIGKILL at t=3s. Sample at t=2s, between the two.
        let run = Task {
            _ = try? await SchedulerActor.runShellCommand(
                "bash -c \"trap '' TERM; sleep \(marker)\"; echo after",
                timeout: 1,
                killGrace: 2
            )
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        // Control: after SIGTERM but before the grace ends, the TERM-immune sleep must
        // still be alive, or this test cannot tell SIGKILL from SIGTERM.
        let afterTerm = await survivors(of: marker)
        await run.value
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let afterKill = await survivors(of: marker)
        XCTAssertFalse(afterTerm.isEmpty, "control: the TERM-immune sleep should outlive SIGTERM until the grace ends")
        XCTAssertTrue(afterKill.isEmpty, "TERM-immune sleep \(marker) survived SIGKILL escalation: pids \(afterKill)")
    }

    /// A job that finishes before its timeout is untouched: same output, no signal.
    func testFastJobUnderInjectedTimeoutCompletesNormally() async throws {
        let output = try await SchedulerActor.runShellCommand("echo quick", timeout: 5, killGrace: 1)
        XCTAssertEqual(output.trimmingCharacters(in: .whitespacesAndNewlines), "quick")
    }
}
