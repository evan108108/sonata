import XCTest
import GRDB
@testable import Sonata

/// Tests for the unresolved-id warning on mem_store / mem_patch / mem_revise.
///
/// The incident it guards: d8ac934e (11/14) named "task 6bd1f5d4", an id
/// typed before the create call returned. The real task was 847b4a53, and the
/// memory was corrected by hand after a reader noticed. These tests go through
/// the real handlers on the real migrator schema.
final class LabeledIdCheckTests: XCTestCase {

    /// The corrected id from d8ac934e, padded to 32 hex chars.
    private let realTaskId = "847b4a5364fb4fe7b79ba863f6b8a1c0"
    /// d8ac934e's pre-correction id, which never named a row.
    private let typedTaskPrefix = "6bd1f5d4"

    private func makePool() throws -> DatabasePool {
        let (pool, path) = try TestDatabase.makePool()
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return pool
    }

    private func action(_ name: String) -> SonataAction {
        memoryActions.first { $0.name == name }!
    }

    private func call(_ name: String, _ pool: DatabasePool, _ params: [String: Any]) async throws -> [String: Any] {
        let response = try await action(name).handler(ActionContext(params: ActionParams(params), dbPool: pool))
        let data = try JSONEncoder().encode(LabeledIdEncodableShim(value: response))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// l0/l1 are supplied so the handler skips Pith (the local llama-server).
    private func store(_ pool: DatabasePool, _ content: String, l0: String = "l0") async throws -> [String: Any] {
        try await call("mem_store", pool, ["content": content, "type": "observation", "l0": l0, "l1": "l1"])
    }

    private func warnings(_ body: [String: Any]) -> [String] {
        body["warnings"] as? [String] ?? []
    }

    private func insertTask(_ pool: DatabasePool, id: String) async throws {
        try await pool.write { db in
            try db.execute(
                sql: "INSERT INTO tasks (id, title, source, createdAt, updatedAt) VALUES (?, 'fixture', 'test', 0, 0)",
                arguments: [id]
            )
        }
    }

    private func randomHex32() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    // MARK: - Acceptance (1)

    func testContentNamingARealTaskGivesNoWarning() async throws {
        let pool = try makePool()
        try await insertTask(pool, id: realTaskId)

        let body = try await store(pool, "It is filed as pending task 847b4a53 and as task \(realTaskId).")
        XCTAssertNil(body["warnings"], "a task id that exists, by prefix or in full, must not warn; got \(body)")
    }

    func testContentNamingARandomHexAsTaskWarns() async throws {
        let pool = try makePool()
        let bogus = randomHex32()

        let body = try await store(pool, "Filed as task \(bogus).")
        XCTAssertEqual(warnings(body), [
            "id \(bogus) named as task does not resolve: written before its create call returned?"
        ])
        XCTAssertEqual(body["success"] as? Bool, true, "the warning never blocks the write")
        let id = try XCTUnwrap(body["id"] as? String)
        let stored = try await pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM memories WHERE id = ?", arguments: [id])
        }
        XCTAssertEqual(stored, 1)
    }

    /// The d8ac934e control: the corrected id resolves, the typed one doesn't.
    func testD8ac934eReplay() async throws {
        let pool = try makePool()
        try await insertTask(pool, id: realTaskId)

        let corrected = try await store(pool, "It is filed as pending task 847b4a53.")
        XCTAssertNil(corrected["warnings"])

        let original = try await store(pool, "It is filed as pending task \(typedTaskPrefix).")
        XCTAssertEqual(warnings(original), [LabeledIdCheck.warning(for: .init(label: "task", id: typedTaskPrefix))])
    }

    // MARK: - What is resolved against

    func testMemoryWorkerEventAndCalendarIdsResolve() async throws {
        let pool = try makePool()
        let earlier = try await store(pool, "fixture memory")
        let memoryId = try XCTUnwrap(earlier["id"] as? String)
        let eventId = randomHex32()
        let calendarId = randomHex32()
        try await pool.write { db in
            try db.execute(
                sql: "INSERT INTO workerEvents (id, type, payload, createdAt) VALUES (?, 'task', '{}', 0)",
                arguments: [eventId]
            )
            try db.execute(
                sql: """
                INSERT INTO calendarEvents (id, title, scheduledAt, taskType, createdAt, updatedAt)
                VALUES (?, 'fixture', 0, 'prompt', 0, 0)
                """,
                arguments: [calendarId]
            )
        }

        // "canary task 48816e06" in f7011d06 named a worker event, not a task.
        let body = try await store(pool, """
            See memory \(memoryId.prefix(8)), canary task \(eventId.prefix(8)) \
            and decision \(calendarId.prefix(12)).
            """)
        XCTAssertNil(body["warnings"], "got \(body)")
    }

    // MARK: - What is not scanned

    func testUnlabeledAndOutOfScopeTokensAreIgnored() async throws {
        let pool = try makePool()
        let body = try await store(pool, """
            commit 9a9b993c on main; sha f4ebfaff146b59dafb601a483b5aca6c16bdc99e; \
            thread 53b05584-f010-4541-8d26-e43c13f0dc2e; task 53b05584-f010-4541-8d26-e43c13f0dc2e; \
            trigger deadbeefdeadbeef; task DEADBEEF; subtask deadbeef; task 1234567; \
            msg <010001a222cd5bd6-1c76766c@email.amazonses.com>
            """)
        XCTAssertNil(body["warnings"], "only lowercase 8-32 hex directly after a label is checked; got \(body)")
    }

    func testEachUnresolvedIdWarnsOnceAndL0IsScanned() async throws {
        let pool = try makePool()
        let a = randomHex32().prefix(8), b = randomHex32().prefix(10)
        let body = try await store(pool, "Task \(a), again task \(a), and mem_task \(b).", l0: "learning \(a) repeated")
        XCTAssertEqual(warnings(body), [
            "id \(a) named as task does not resolve: written before its create call returned?",
            "id \(b) named as mem_task does not resolve: written before its create call returned?",
        ])
    }

    // MARK: - mem_patch / mem_revise

    func testPatchWarnsOnlyOnTextItWasGiven() async throws {
        let pool = try makePool()
        let bogus = randomHex32().prefix(8)
        let stored = try await store(pool, "plain body")
        let id = try XCTUnwrap(stored["id"] as? String)

        let patched = try await call("mem_patch", pool, ["id": id, "content": "now names task \(bogus)", "l0": "x", "l1": "y"])
        XCTAssertEqual(warnings(patched), [LabeledIdCheck.warning(for: .init(label: "task", id: String(bogus)))])

        let tagOnly = try await call("mem_patch", pool, ["id": id, "tags": ["t"]])
        XCTAssertNil(tagOnly["warnings"], "a patch that writes no text re-checks nothing")

        let l1Only = try await call("mem_patch", pool, ["id": id, "l1": "see decision \(bogus)"])
        XCTAssertEqual(warnings(l1Only), [LabeledIdCheck.warning(for: .init(label: "decision", id: String(bogus)))])
    }

    func testReviseWarns() async throws {
        let pool = try makePool()
        let bogus = randomHex32().prefix(8)
        let stored = try await store(pool, "plain body")
        let id = try XCTUnwrap(stored["id"] as? String)

        let revised = try await call("mem_revise", pool, [
            "originalId": id, "content": "revised, names memory \(bogus)", "l0": "l0", "l1": "l1",
        ])
        XCTAssertEqual(warnings(revised), [LabeledIdCheck.warning(for: .init(label: "memory", id: String(bogus)))])
    }
}

private struct LabeledIdEncodableShim: Encodable {
    let value: any Encodable
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
