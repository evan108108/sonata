import XCTest
import GRDB
import Hummingbird
import HummingbirdTesting
@testable import Sonata

// A parameter the action doesn't declare used to vanish: mem_recent with
// `afterr` returned 200 and ordinary rows, mem_patch with `append` returned
// success and wrote nothing. The call still succeeds, but the caller is told.

final class UnknownParamsTests: XCTestCase {

    private final class LogSink: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private func makePool() throws -> DatabasePool {
        let tmp = NSTemporaryDirectory() + "sonata-unknown-params-\(UUID().uuidString).sqlite"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: tmp) }
        return try DatabasePool(path: tmp)
    }

    private func echo(
        _ name: String, path: String, method: ActionMethod = .get, group: String = "/api/unknown-test",
        params: [ActionParam] = [], additional: Bool = false, forwards: Bool = false
    ) -> SonataAction {
        SonataAction(
            name: name, description: "", group: group, path: path, method: method, params: params,
            mcpAllowAdditionalArgs: additional, forwardsUndeclaredArgs: forwards,
            handler: { ctx in ["keys": ctx.params.all.keys.sorted().joined(separator: ",")] }
        )
    }

    private func makeRegistry(sink: LogSink = LogSink()) -> ActionRegistry {
        let registry = ActionRegistry(unknownParamLog: UnknownParamLog { sink.append($0) })
        registry.register([
            echo("t_recent", path: "/recent", params: [
                ActionParam("limit", .integer), ActionParam("after", .string), ActionParam("before", .string),
            ]),
            echo("t_write", path: "/write", method: .post, params: [ActionParam("id", .string, required: true)]),
            echo("t_none", path: "/none"),
            echo("t_router", path: "/router", params: [ActionParam("domain", .string)], additional: true),
        ])
        return registry
    }

    private func header(
        _ registry: ActionRegistry, _ uri: String, method: HTTPRequest.Method = .get, body: String? = nil,
        expect status: HTTPResponse.Status = .ok, line: UInt = #line
    ) async throws -> (header: String?, json: [String: Any]?) {
        let router = Router()
        registry.mountHTTP(on: router, dbPool: try makePool())
        registry.mountMetaRoutes(on: router, dbPool: try makePool())
        return try await Application(router: router).test(.router) { client in
            try await client.execute(
                uri: uri, method: method, headers: [.contentType: "application/json"],
                body: body.map { ByteBuffer(string: $0) }
            ) { response in
                XCTAssertEqual(response.status, status, line: line)
                let json = try? JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: Any]
                return (response.headers[UnknownParams.headerName], json)
            }
        }
    }

    // MARK: suggestions

    func testNearestName() {
        let cases: [(key: String, declared: [String], want: String?)] = [
            ("afterr", ["before", "limit", "after"], "after"),
            ("eventId", ["result", "event_id"], "event_id"),
            ("message_id", ["messageId"], "messageId"),
            ("taskId", ["title", "id"], "id"),
            ("query", ["limit", "q"], "q"),
            ("inboxId", ["text", "inbox"], "inbox"),
            ("append", ["id", "content", "tags", "type"], nil),
            ("content", ["state", "skills", "project", "sessionId"], nil),
            ("pr", ["repo_id", "status", "limit"], nil),
            ("anything", [], nil),
        ]
        for c in cases {
            XCTAssertEqual(UnknownParams.nearest(to: c.key, in: c.declared), c.want, c.key)
        }
    }

    // MARK: HTTP

    func testHTTPTypoIsReportedInHeaderAndBodyIsUnchanged() async throws {
        let registry = makeRegistry()
        let typo = try await header(registry, "/api/unknown-test/recent?afterr=2030-01-01&limit=3")
        XCTAssertEqual(typo.header, "afterr (did you mean after?)")
        XCTAssertEqual(typo.json?["keys"] as? String, "limit", "the body keeps its shape, with no note in it")
        XCTAssertEqual(typo.json?.count, 1)
    }

    func testHTTPDeclaredKeysAndNoParamActionsAreNotReported() async throws {
        let registry = makeRegistry()
        let declared = try await header(registry, "/api/unknown-test/recent?after=2030-01-01&limit=3")
        XCTAssertNil(declared.header)
        let none = try await header(registry, "/api/unknown-test/none")
        XCTAssertNil(none.header)
        let extra = try await header(registry, "/api/unknown-test/none?foo=1")
        XCTAssertEqual(extra.header, "foo")
    }

    func testHTTPBodyKeyIsReportedEvenWhenTheCallFails() async throws {
        let missing = try await header(
            makeRegistry(), "/api/unknown-test/write", method: .post, body: #"{"taskId":"a"}"#, expect: .badRequest)
        XCTAssertEqual(missing.header, "taskId (did you mean id?)")
    }

    func testHTTPHeaderValueCannotCarryCallerControlledBytes() async throws {
        let r = try await header(
            makeRegistry(), "/api/unknown-test/write", method: .post, body: #"{"id":"a","x\r\nSet-Cookie: é":1}"#)
        let value = try XCTUnwrap(r.header)
        XCTAssertFalse(value.contains("\r") || value.contains("\n") || value.contains(":"), value)
    }

    func testPluginPathCaptureIsNotReported() async throws {
        let registry = makeRegistry()
        // Mounted first, registered after: served by the runtime wildcard.
        let router = Router()
        registry.mountHTTP(on: router, dbPool: try makePool())
        registry.register([echo(
            "plug_forward", path: "/message/:message_id/forward", method: .post, group: "/api/plugins/plug",
            params: [ActionParam("to", .string)], forwards: true)])
        try await Application(router: router).test(.router) { client in
            func post(_ body: String) async throws -> (String?, String) {
                try await client.execute(
                    uri: "/api/plugins/plug/message/m1/forward", method: .post,
                    headers: [.contentType: "application/json"], body: ByteBuffer(string: body)
                ) { ($0.headers[UnknownParams.headerName], String(buffer: $0.body)) }
            }
            let clean = try await post(#"{"to":"x"}"#)
            XCTAssertNil(clean.0)
            XCTAssertTrue(clean.1.contains("message_id"), "the capture still reaches the handler: \(clean.1)")
            let typo = try await post(#"{"to":"x","too":"y"}"#)
            XCTAssertEqual(typo.0, "too (did you mean to?)")
        }
    }

    func testMCPCallRouteUsesTheHeaderAndLeavesResultParsed() async throws {
        let r = try await header(
            makeRegistry(), "/api/mcp/call", method: .post,
            body: #"{"name":"t_recent","arguments":{"afterr":"2030-01-01"}}"#)
        XCTAssertEqual(r.header, "afterr (did you mean after?)")
        XCTAssertNotNil(r.json?["result"] as? [String: Any], "result must still be nested JSON")
    }

    // MARK: MCP

    private func call(_ registry: ActionRegistry, _ tool: String, _ args: [String: Any]) async throws -> [String] {
        let raw = await MCPHandshake.handle(
            method: "tools/call", id: 1, params: ["name": tool, "arguments": args],
            sessionKey: "session-test", role: .interactive, actionRegistry: registry, dbPool: try makePool())
        let json = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any]
        let content = (json?["result"] as? [String: Any])?["content"] as? [[String: Any]]
        return try XCTUnwrap(content).compactMap { $0["text"] as? String }
    }

    func testMCPTypoAddsANoteAfterTheResult() async throws {
        let blocks = try await call(makeRegistry(), "t_recent", ["afterr": "2030-01-01"])
        XCTAssertEqual(blocks.count, 2)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(blocks[0].utf8)), "the result stays pure JSON")
        XCTAssertEqual(blocks[1], "[server note] ignored unknown parameter 'afterr' (did you mean 'after'?)")
    }

    func testMCPUnknownKeyWithNoNearNameListsTheDeclaredOnes() async throws {
        let blocks = try await call(makeRegistry(), "t_recent", ["zzz": 1])
        XCTAssertEqual(blocks.last, "[server note] ignored unknown parameter 'zzz' (accepted: limit, after, before)")
    }

    func testMCPQuietCases() async throws {
        let registry = makeRegistry()
        let quiet: [(String, [String: Any])] = [
            ("t_recent", ["after": "2030-01-01"]),
            ("t_none", [:]),
            ("t_router", ["domain": "pr", "pr": "967"]),
            ("no_such_tool", ["x": 1]),
        ]
        for (tool, args) in quiet {
            let blocks = try await call(registry, tool, args)
            XCTAssertEqual(blocks.count, 1, "\(tool): \(blocks)")
        }
    }

    func testMCPProxyWordingAndPathPlaceholder() {
        let registry = makeRegistry()
        registry.register([echo(
            "plug_forward", path: "/message/:message_id/forward", method: .post, group: "/api/plugins/plug",
            params: [ActionParam("to", .string)], forwards: true)])
        XCTAssertNil(registry.unknownMCPParams(tool: "plug_forward", args: ["to": "x", "message_id": "m"]).note)
        let note = registry.unknownMCPParams(tool: "plug_forward", args: ["pr_number": 1]).note ?? ""
        XCTAssertTrue(note.contains("passed to the plugin"), note)
        XCTAssertFalse(note.contains("ignored unknown"), "Sonata can't know the plugin ignored it: \(note)")
    }

    /// The shims accept these spellings, so calling them ignored would be false.
    func testShimAliasesAreQuietAndTypoIsNot() {
        let registry = ActionRegistry(unknownParamLog: UnknownParamLog { _ in })
        registry.register(dmActions)
        func unknown(_ tool: String, _ keys: [String]) -> [String] {
            registry.unknownMCPParams(
                tool: tool, args: Dictionary(uniqueKeysWithValues: keys.map { ($0, "v") }),
                schemaNames: MCPToolSchemas.declaredNames[tool],
                aliases: MCPToolHandlers.acceptedAliases[tool] ?? []
            ).params.map(\.key)
        }
        for (tool, aliases) in MCPToolHandlers.acceptedAliases {
            XCTAssertNotNil(MCPToolSchemas.declaredNames[tool], "\(tool) has no schema")
            XCTAssertEqual(unknown(tool, Array(aliases)), [], tool)
        }
        XCTAssertEqual(unknown("fail_event", ["eventId", "error_message"]), ["error_message"])
        XCTAssertEqual(unknown("read", ["sessionId", "mode"]), ["mode"])
    }

    /// email_send gets sessionKey/role injected server-side; the caller never
    /// sent them, so they must not be reported back.
    func testInjectedIdentityKeysAreNotReported() async throws {
        let registry = makeRegistry()
        registry.register([echo("email_send", path: "/send", method: .post, params: [ActionParam("to", .string)])])
        let blocks = try await call(registry, "email_send", ["to": "x"])
        XCTAssertEqual(blocks.count, 1, "\(blocks)")
        XCTAssertTrue(blocks[0].contains("sessionKey"), "control: the key was injected: \(blocks[0])")
    }

    // MARK: log

    func testEachPairIsLoggedOnce() {
        let sink = LogSink()
        let registry = makeRegistry(sink: sink)
        for _ in 0..<3 { _ = registry.unknownMCPParams(tool: "t_recent", args: ["afterr": 1]) }
        _ = registry.unknownMCPParams(tool: "t_recent", args: ["beforee": 1, "limit": 1])
        _ = registry.unknownMCPParams(tool: "t_none", args: ["afterr": 1])
        XCTAssertEqual(sink.lines, [
            "[unknown-param] action=t_recent key=afterr nearest=after via=mcp",
            "[unknown-param] action=t_recent key=beforee nearest=before via=mcp",
            "[unknown-param] action=t_none key=afterr nearest=none via=mcp",
        ])
    }

    // MARK: callers found by the measurement

    func testTaskCompleteSavesResultAndKeepsItWhenOmitted() async throws {
        let h = try MCPTestHarness.make()
        defer { h.teardown() }
        for id in ["t1", "t2"] {
            try await h.dbPool.write { db in
                try db.execute(sql: """
                    INSERT INTO tasks (id, title, status, source, result, createdAt, updatedAt)
                    VALUES (?, 't', 'active', 'live', 'old', 1, 1)
                    """, arguments: [id])
            }
        }
        let a = await h.actionRegistry.executeMCPTool(
            name: "mem_task_complete", args: ["id": "t1", "result": "new"], dbPool: h.dbPool)
        let b = await h.actionRegistry.executeMCPTool(name: "mem_task_complete", args: ["id": "t2"], dbPool: h.dbPool)
        XCTAssertTrue(a.success && b.success, "\(a) \(b)")
        let rows = try await h.dbPool.read {
            try String.fetchAll($0, sql: "SELECT status || ':' || result FROM tasks ORDER BY id")
        }
        XCTAssertEqual(rows, ["completed:new", "completed:old"])
    }
}
