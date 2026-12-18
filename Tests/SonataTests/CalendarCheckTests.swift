import XCTest
import GRDB
import Logging
@testable import Sonata

/// v48 calendar `checkCommand`: a shell check that runs before a calendar fire.
/// PASS records the result and spawns nothing; FAIL fires as usual with the
/// check's output in front of the prompt. Pins:
///   1. the verdict (pass / exit / timeout / checkExpect mismatch), on real processes;
///   2. the fire path through SchedulerActor.triggerNow with a recording runner:
///      no task on PASS, the prefixed prompt on FAIL;
///   3. calendar_create / calendar_update storage, clears, validation and warning.
final class CalendarCheckTests: XCTestCase {

    private let logger = Logger(label: "test.calendar-check")

    private func spec(_ command: String, timeout: Int? = nil, expect: String? = nil) -> CalendarCheck.Spec {
        CalendarCheck.Spec(command: command, timeoutSec: timeout, expect: expect)!
    }

    // MARK: - Verdict, on real processes

    func testPassRecordsOutputAndSpawnsNothing() async {
        let verdict = await CalendarCheck.run(spec("echo vite 7.1.11 pinned"), logger: logger)
        XCTAssertEqual(verdict, .pass(result: "PASS (check): vite 7.1.11 pinned\n"))
    }

    func testPassKeepsOnlyTheLast500Characters() async {
        let verdict = await CalendarCheck.run(spec("printf 'x%.0s' {1..600}; printf END"), logger: logger)
        guard case .pass(let result) = verdict else { return XCTFail("expected pass, got \(verdict)") }
        XCTAssertEqual(result.count, "PASS (check): ".count + 500)
        XCTAssertTrue(result.hasSuffix("END"), result)
    }

    func testNonZeroExitFailsWithExitCodeAndOutputInThePrefix() async {
        let verdict = await CalendarCheck.run(spec("echo still on 7.1.9; exit 3"), logger: logger)
        XCTAssertEqual(verdict, .fail(
            promptPrefix: "Check command exited 3. Output:\nstill on 7.1.9\n\n\n",
            summary: "check exited 3"))
    }

    func testFailPrefixKeepsOnlyTheLast2000Characters() async {
        let verdict = await CalendarCheck.run(spec("printf 'y%.0s' {1..2500}; printf TAIL; exit 1"), logger: logger)
        guard case .fail(let prefix, _) = verdict else { return XCTFail("expected fail, got \(verdict)") }
        let header = "Check command exited 1. Output:\n"
        XCTAssertTrue(prefix.hasPrefix(header), prefix)
        XCTAssertEqual(prefix.count, header.count + 2000 + 2)
        XCTAssertTrue(prefix.hasSuffix("TAIL\n\n"))
    }

    func testTimeoutFails() async {
        let start = Date()
        let verdict = await CalendarCheck.run(spec("echo started; sleep 30", timeout: 1), logger: logger)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15, "the check must be killed at its timeout")
        guard case .fail(let prefix, let summary) = verdict else { return XCTFail("expected fail, got \(verdict)") }
        XCTAssertTrue(prefix.hasPrefix("Check command timed out after 1s"), prefix)
        XCTAssertTrue(prefix.contains("started"), prefix)
        XCTAssertEqual(summary, "check timed out after 1s")
    }

    /// A TERM trap that exits 0 must not turn a timeout into a PASS. A lone command
    /// is exec'd by zsh, so the trap's `exit 0` IS the reported status: without the
    /// timedOut flag this check would PASS (mutation-checked 12/18).
    func testTimeoutIsAFailEvenWhenTheTrapExitsZero() async {
        let verdict = await CalendarCheck.run(
            spec("bash -c 'trap \"exit 0\" TERM; sleep 30 & wait'", timeout: 1),
            logger: logger)
        guard case .fail(_, let summary) = verdict else { return XCTFail("a timed-out check passed: \(verdict)") }
        XCTAssertEqual(summary, "check timed out after 1s")
    }

    func testCheckExpectMismatchFails() async {
        let verdict = await CalendarCheck.run(spec("echo vite 7.1.9", expect: #"vite 7\.1\.1[1-9]"#), logger: logger)
        guard case .fail(let prefix, let summary) = verdict else { return XCTFail("expected fail, got \(verdict)") }
        XCTAssertTrue(prefix.hasPrefix(#"Check command exited 0, but its output did not match checkExpect /vite 7\.1\.1[1-9]/. Output:"#), prefix)
        XCTAssertTrue(prefix.contains("vite 7.1.9"), prefix)
        XCTAssertEqual(summary, "check exited 0 but output did not match checkExpect")
    }

    /// The case checkExpect exists for: a lookup that printed nothing.
    func testEmptyOutputWithCheckExpectFails() async {
        let verdict = await CalendarCheck.run(spec("true", expect: "."), logger: logger)
        guard case .fail = verdict else { return XCTFail("an empty check passed checkExpect: \(verdict)") }
    }

    func testCheckExpectMatchPasses() async {
        let verdict = await CalendarCheck.run(spec("echo vite 7.1.11", expect: #"vite 7\.1\.1[1-9]"#), logger: logger)
        XCTAssertEqual(verdict, .pass(result: "PASS (check): vite 7.1.11\n"))
    }

    func testInvalidStoredCheckExpectFailsSafe() {
        let outcome = SchedulerActor.ShellOutcome(exitCode: 0, output: "anything", timedOut: false)
        guard case .fail = CalendarCheck.evaluate(outcome, spec: spec("true", expect: "(")) else {
            return XCTFail("an unparseable checkExpect must not pass")
        }
    }

    func testBlankCommandIsNoCheck() {
        XCTAssertNil(CalendarCheck.Spec(command: "", timeoutSec: nil, expect: nil))
        XCTAssertNil(CalendarCheck.Spec(command: "  \n", timeoutSec: 5, expect: "x"))
        XCTAssertNil(CalendarCheck.Spec(command: nil, timeoutSec: nil, expect: nil))
    }

    func testPrefixOnlyChangesClaudePrompts() {
        let claude = ScheduledEntry(id: "a", name: "a", jobType: .spawnClaude, nextFireTime: Date(),
                                    payload: .claude(prompt: "do it", workingDir: "/w", model: "m", maxTurns: 3), notifyTarget: nil)
        guard case .claude(let prompt, let dir, let model, let turns) = claude.withPromptPrefix("P: ").payload else {
            return XCTFail("payload kind changed")
        }
        XCTAssertEqual(prompt, "P: do it")
        XCTAssertEqual(dir, "/w"); XCTAssertEqual(model, "m"); XCTAssertEqual(turns, 3)

        let shell = ScheduledEntry(id: "b", name: "b", jobType: .shell, nextFireTime: Date(),
                                   payload: .shellCommand(command: "ls"), notifyTarget: nil)
        guard case .shellCommand(let command) = shell.withPromptPrefix("P: ").payload else { return XCTFail("payload kind changed") }
        XCTAssertEqual(command, "ls", "a shell command must never get prose prepended")
    }

    // MARK: - Fire path (SchedulerActor.triggerNow → fireJob)

    private actor RecordingRunner: ClaudeProcessRunner {
        var prompts: [String] = []
        func run(jobId: String, prompt: String, workingDir: String?, model: String?, maxTurns: Int?) async throws -> String? {
            prompts.append(prompt)
            return "Task created: recorded"
        }
    }

    private func insertEvent(_ pool: DatabasePool, prompt: String, checkCommand: String?, checkExpect: String? = nil) async throws -> String {
        let id = UUID().uuidString.lowercased()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO calendarEvents
                    (id, title, prompt, scheduledAt, taskType, runCount, enabled,
                     checkCommand, checkExpect, createdAt, updatedAt)
                VALUES (?, 'check test', ?, ?, 'spawn-claude', 0, 1, ?, ?, ?, ?)
                """, arguments: [id, prompt, now + 3_600_000, checkCommand, checkExpect, now, now])
        }
        return id
    }

    /// Fire the event and wait for the detached run to write its result.
    private func fire(_ id: String, _ pool: DatabasePool, _ runner: RecordingRunner) async throws -> CalendarEventRow {
        let scheduler = SchedulerActor(dbPool: pool)
        await scheduler.setClaudeRunner(runner)
        await scheduler.triggerNow(jobId: id)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let row = try await pool.read({ db in
                try CalendarEventRow.fetchOne(db, sql: "SELECT * FROM calendarEvents WHERE id = ?", arguments: [id])
            }), row.lastRunAt != nil {
                return row
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("the fire never recorded a result")
        throw CancellationError()
    }

    func testFirePassingCheckSpawnsNothing() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let runner = RecordingRunner()
        let id = try await insertEvent(pool, prompt: "bump vite", checkCommand: "echo lock has 7.1.11", checkExpect: "7\\.1\\.11")

        let row = try await fire(id, pool, runner)
        let prompts = await runner.prompts
        XCTAssertEqual(prompts, [], "a passing check must not spawn a worker")
        XCTAssertEqual(row.lastRunStatus, "success")
        XCTAssertEqual(row.lastResult, "PASS (check): lock has 7.1.11\n")
        XCTAssertEqual(row.runCount, 1)
    }

    func testFireFailingCheckSpawnsWithOutputInThePrompt() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let runner = RecordingRunner()
        let id = try await insertEvent(pool, prompt: "bump vite", checkCommand: "echo lock has 7.1.9; exit 1")

        let row = try await fire(id, pool, runner)
        let prompts = await runner.prompts
        XCTAssertEqual(prompts, ["Check command exited 1. Output:\nlock has 7.1.9\n\n\nbump vite"])
        XCTAssertEqual(row.lastResult, "check exited 1; fired: Task created: recorded")
    }

    func testFireWithoutCheckIsUnchanged() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let runner = RecordingRunner()
        let id = try await insertEvent(pool, prompt: "bump vite", checkCommand: nil)

        let row = try await fire(id, pool, runner)
        let prompts = await runner.prompts
        XCTAssertEqual(prompts, ["bump vite"])
        XCTAssertEqual(row.lastResult, "Task created: recorded")
    }

    // MARK: - calendar_create / calendar_update

    private func run(_ name: String, _ pool: DatabasePool, _ params: [String: Any]) async throws -> [String: Any] {
        let action = calendarActions.first { $0.name == name }!
        let response = try await action.handler(ActionContext(params: ActionParams(params), dbPool: pool))
        let data = try JSONEncoder().encode(CheckEncodableShim(value: response))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func create(_ pool: DatabasePool, _ extra: [String: Any]) async throws -> [String: Any] {
        var params: [String: Any] = [
            "title": "t", "scheduledAt": 1_900_000_000_000, "taskType": "spawn-claude",
            "prompt": "do the thing", "enabled": false,
        ]
        params.merge(extra) { _, new in new }
        return try await run("calendar_create", pool, params)
    }

    private func stored(_ pool: DatabasePool, _ id: String) async throws -> CalendarEventRow {
        try await pool.read { db in
            try XCTUnwrap(CalendarEventRow.fetchOne(db, sql: "SELECT * FROM calendarEvents WHERE id = ?", arguments: [id]))
        }
    }

    func testCreateStoresTheCheckAndReturnsItFromCalendarAll() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let json = try await create(pool, ["checkCommand": "git show origin/main:x | grep y", "checkExpect": "y", "checkTimeoutSec": 30])
        XCTAssertNil(json["warnings"], "a check with checkExpect needs no warning")
        let id = try XCTUnwrap(json["id"] as? String)
        let row = try await stored(pool, id)
        XCTAssertEqual(row.checkCommand, "git show origin/main:x | grep y")
        XCTAssertEqual(row.checkExpect, "y")
        XCTAssertEqual(row.checkTimeoutSec, 30)

        let all = calendarActions.first { $0.name == "calendar_all" }!
        let listed = try await all.handler(ActionContext(params: ActionParams([:]), dbPool: pool))
        let data = try JSONEncoder().encode(CheckEncodableShim(value: listed))
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(events.first?["checkCommand"] as? String, "git show origin/main:x | grep y")
    }

    func testCreateWithoutCheckExpectWarns() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let json = try await create(pool, ["checkCommand": "true"])
        let warnings = try XCTUnwrap(json["warnings"] as? [String])
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("ANY exit 0 is a PASS"), warnings[0])
    }

    func testCreateWithoutCheckKeepsTheOldShape() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let json = try await create(pool, ["checkCommand": ""])
        XCTAssertEqual(Set(json.keys), ["id", "success"])
        let row = try await stored(pool, try XCTUnwrap(json["id"] as? String))
        XCTAssertNil(row.checkCommand, "an empty checkCommand is no check")
    }

    func testCreateRejectsAnInvalidCheckExpect() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        do {
            _ = try await create(pool, ["checkCommand": "true", "checkExpect": "("])
            XCTFail("an invalid regex must be rejected")
        } catch let ActionError.invalidParam(name, _) {
            XCTAssertEqual(name, "checkExpect")
        }
        let count = try await pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM calendarEvents") }
        XCTAssertEqual(count, 0, "nothing is stored when validation fails")
    }

    func testCreateRejectsATimeoutOverTheMax() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        do {
            _ = try await create(pool, ["checkCommand": "true", "checkExpect": "x", "checkTimeoutSec": CalendarCheck.maxTimeoutSec + 1])
            XCTFail("a timeout over the max must be rejected")
        } catch let ActionError.invalidParam(name, _) {
            XCTAssertEqual(name, "checkTimeoutSec")
        }
    }

    func testUpdateSetsAndClearsTheCheck() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let created = try await create(pool, [:])
        let id = try XCTUnwrap(created["id"] as? String)

        let set = try await run("calendar_update", pool, ["id": id, "checkCommand": "true"])
        XCTAssertTrue((set["warnings"] as? [String])?.first?.contains("ANY exit 0") ?? false, "\(set)")
        _ = try await run("calendar_update", pool, ["id": id, "checkExpect": "ok", "checkTimeoutSec": 10])
        var row = try await stored(pool, id)
        XCTAssertEqual(row.checkCommand, "true")
        XCTAssertEqual(row.checkExpect, "ok")
        XCTAssertEqual(row.checkTimeoutSec, 10)

        let cleared = try await run("calendar_update", pool, ["id": id, "checkCommand": "", "checkExpect": "", "checkTimeoutSec": 0])
        XCTAssertNil(cleared["warnings"])
        row = try await stored(pool, id)
        XCTAssertNil(row.checkCommand)
        XCTAssertNil(row.checkExpect)
        XCTAssertNil(row.checkTimeoutSec)
    }

    func testUnrelatedUpdateOfACheckRowStaysQuiet() async throws {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let created = try await create(pool, ["checkCommand": "true"])
        let id = try XCTUnwrap(created["id"] as? String)
        let json = try await run("calendar_update", pool, ["id": id, "title": "renamed"])
        XCTAssertNil(json["warnings"])
    }

    func testLastResultCombinesResultAndError() {
        XCTAssertNil(SchedulerActor.calendarLastResult(result: nil, error: nil))
        XCTAssertEqual(SchedulerActor.calendarLastResult(result: "PASS (check): ok", error: nil), "PASS (check): ok")
        XCTAssertEqual(SchedulerActor.calendarLastResult(result: "check exited 1; fired: ", error: "boom"),
                       "check exited 1; fired:  | error: boom")
    }
}

private struct CheckEncodableShim: Encodable {
    let value: any Encodable
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
