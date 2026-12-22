import XCTest
import GRDB
@testable import Sonata

/// mem_task_create / mem_task_patch coerce an unroutable `assignedTo` to
/// 'scheduler' (2026-12-22). TaskDispatcher.poll() serves only 'scheduler',
/// '' and NULL, so a task filed with assignedTo='scoutleader' (2 on 12/21-22,
/// 4 on 12/14-15) sat pending until the orphanedAssignee alarm fired 6h later.
///
/// Every test that expects a coerce reads the row back through
/// `routableAssigneeSQL`, the predicate poll() uses, and pairs it with an
/// uncoerced control row that the same predicate must NOT select. Without the
/// control, a predicate that matched everything would pass.
final class TaskAssigneeCoerceTests: XCTestCase {

    // MARK: - Helpers

    private func call(_ h: MCPTestHarness, _ tool: String, _ args: [String: Any], id: Int) async throws -> (result: [String: Any], body: [String: Any]) {
        let raw = await h.handle(
            sessionKey: "worker-assignee", role: .worker,
            method: "tools/call", id: id,
            params: ["name": tool, "arguments": args])
        let data = try XCTUnwrap(try XCTUnwrap(raw).data(using: .utf8))
        let response = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertNotEqual(result["isError"] as? Bool, true, "\(tool) must succeed; got \(result)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            "tool text is not a JSON object: \(text)")
        return (result, body)
    }

    private func assignee(_ h: MCPTestHarness, id: String) async throws -> String? {
        try await h.dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT assignedTo FROM tasks WHERE id = ?", arguments: [id])
        }
    }

    /// Ids poll()'s assignee predicate selects, among the given ones.
    private func routableIds(_ h: MCPTestHarness, _ ids: [String]) async throws -> Set<String> {
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return Set(try await h.dbPool.read { db in
            try String.fetchAll(db, sql: """
                SELECT t.id FROM tasks t
                WHERE t.id IN (\(marks)) AND \(TaskDispatcher.routableAssigneeSQL)
                """, arguments: StatementArguments(ids))
        })
    }

    private func insertControl(_ h: MCPTestHarness, id: String, assignedTo: String) async throws {
        let now = nowMs()
        try await h.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO tasks (id, title, prompt, status, source, assignedTo, createdAt, updatedAt)
                VALUES (?, 'control', 'x', 'pending', 'test', ?, ?, ?)
                """, arguments: [id, assignedTo, now, now])
        }
    }

    // MARK: - Pure function

    func testRoutableValuesPassThroughAndOthersCoerce() {
        XCTAssertTrue(TaskDispatcher.routableAssignee(nil) == (nil, nil))
        XCTAssertTrue(TaskDispatcher.routableAssignee("") == ("", nil))
        XCTAssertTrue(TaskDispatcher.routableAssignee("scheduler") == ("scheduler", nil))
        for bad in ["scoutleader", "sona-worker-3", "worker-2754725552", "Scheduler", " scheduler"] {
            let (value, warning) = TaskDispatcher.routableAssignee(bad)
            XCTAssertEqual(value, "scheduler", "'\(bad)' must coerce")
            XCTAssertTrue(warning?.contains("'\(bad)'") == true, "warning names '\(bad)': \(warning ?? "nil")")
        }
    }

    // MARK: - mem_task_create

    func testCreateCoercesLabelAndWarns() async throws {
        let h = try MCPTestHarness.make()
        defer { h.teardown() }

        let (_, body) = try await call(h, "mem_task_create",
            ["title": "pinned to a label", "source": "test", "assignedTo": "scoutleader"], id: 1)
        let id = try XCTUnwrap(body["id"] as? String)
        let warnings = try XCTUnwrap(body["warnings"] as? [String], "a coerce must say so: \(body)")
        XCTAssertTrue(warnings.contains { $0.contains("'scoutleader'") && $0.contains("'scheduler'") }, "\(warnings)")
        let stored = try await assignee(h, id: id)
        XCTAssertEqual(stored, "scheduler")

        try await insertControl(h, id: "control-label", assignedTo: "scoutleader")
        let routable = try await routableIds(h, [id, "control-label"])
        XCTAssertEqual(routable, [id], "poll() must see the coerced task and not the raw-label control")
    }

    /// A live workerId is coerced as well: nothing routes a task to a named
    /// worker, so accepting it would park the task like a label does.
    func testCreateCoercesLiveWorkerId() async throws {
        let h = try MCPTestHarness.make()
        defer { h.teardown() }
        let now = nowMs()
        try await h.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO workers (workerId, sessionLabel, status, lastHeartbeat, registeredAt)
                VALUES ('worker-1234567890', 'sona-worker-1', 'idle', ?, ?)
                """, arguments: [now, now])
        }
        let (_, body) = try await call(h, "mem_task_create",
            ["title": "pinned to a worker", "source": "test", "assignedTo": "worker-1234567890"], id: 2)
        let id = try XCTUnwrap(body["id"] as? String)
        XCTAssertNotNil(body["warnings"], "\(body)")
        let stored = try await assignee(h, id: id)
        XCTAssertEqual(stored, "scheduler")

        try await insertControl(h, id: "control-worker", assignedTo: "worker-1234567890")
        let routable = try await routableIds(h, [id, "control-worker"])
        XCTAssertEqual(routable, [id])
    }

    func testCreateKeepsRoutableValuesWithoutWarning() async throws {
        let h = try MCPTestHarness.make()
        defer { h.teardown() }

        var ids: [String] = []
        for (n, args) in [
            ["title": "unset", "source": "test"],
            ["title": "empty", "source": "test", "assignedTo": ""],
            ["title": "scheduler", "source": "test", "assignedTo": "scheduler"],
        ].enumerated() {
            let (_, body) = try await call(h, "mem_task_create", args, id: 10 + n)
            XCTAssertNil(body["warnings"], "routable \(args) must not warn: \(body)")
            ids.append(try XCTUnwrap(body["id"] as? String))
        }
        let unset = try await assignee(h, id: ids[0])
        let empty = try await assignee(h, id: ids[1])
        let scheduler = try await assignee(h, id: ids[2])
        XCTAssertNil(unset)
        XCTAssertEqual(empty, "")
        XCTAssertEqual(scheduler, "scheduler")

        try await insertControl(h, id: "control-keep", assignedTo: "scoutleader")
        let routable = try await routableIds(h, ids + ["control-keep"])
        XCTAssertEqual(routable, Set(ids))
    }

    // MARK: - mem_task_patch

    func testPatchCoercesLabelAndWarns() async throws {
        let h = try MCPTestHarness.make()
        defer { h.teardown() }

        let (_, created) = try await call(h, "mem_task_create", ["title": "to patch", "source": "test"], id: 20)
        let id = try XCTUnwrap(created["id"] as? String)

        let (_, body) = try await call(h, "mem_task_patch", ["id": id, "assignedTo": "scoutleader"], id: 21)
        let warnings = try XCTUnwrap(body["warnings"] as? [String], "\(body)")
        XCTAssertTrue(warnings.contains { $0.contains("'scoutleader'") }, "\(warnings)")
        let stored = try await assignee(h, id: id)
        XCTAssertEqual(stored, "scheduler")

        try await insertControl(h, id: "control-patch", assignedTo: "scoutleader")
        let routable = try await routableIds(h, [id, "control-patch"])
        XCTAssertEqual(routable, [id])
    }

    /// The manual heal ("patch assignedTo to 'scheduler'") still works, and a
    /// patch that doesn't name assignedTo leaves it alone.
    func testPatchKeepsRoutableAndUntouchedAssignee() async throws {
        let h = try MCPTestHarness.make()
        defer { h.teardown() }

        try await insertControl(h, id: "parked", assignedTo: "scoutleader")
        let (_, healed) = try await call(h, "mem_task_patch", ["id": "parked", "assignedTo": "scheduler"], id: 30)
        XCTAssertNil(healed["warnings"], "\(healed)")
        let healedValue = try await assignee(h, id: "parked")
        XCTAssertEqual(healedValue, "scheduler")

        try await insertControl(h, id: "untouched", assignedTo: "scoutleader")
        let (_, other) = try await call(h, "mem_task_patch", ["id": "untouched", "title": "renamed"], id: 31)
        XCTAssertNil(other["warnings"], "\(other)")
        let untouched = try await assignee(h, id: "untouched")
        XCTAssertEqual(untouched, "scoutleader", "a patch without assignedTo must not rewrite it")
    }
}
