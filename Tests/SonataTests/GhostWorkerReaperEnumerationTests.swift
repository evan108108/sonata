import XCTest
@testable import Sonata

/// Worker-process liveness must come back as a real list or as "unknown",
/// never as a silent empty list.
///
/// THE INCIDENT (2026-12-11, event bb71d66b): `enumerateWorkerProcesses` ran
/// `pgrep -a -f`. On macOS `-a` means "include ancestors", not "print argv",
/// so pgrep printed bare pids and every line failed the pid+argv parse. Every
/// caller saw "no worker process is alive": maintainPoolSize displaced six
/// live workers at 18:59:37Z, and dispatchToChannel then sent bb71d66b to one
/// of them (worker-7709965265), whose session was still holding its SSE
/// stream. The reaper never reaped either: 21 worker processes for 11
/// `workers` rows.
final class GhostWorkerReaperEnumerationTests: XCTestCase {

    func testBarePidOutputIsUnknownNotEmpty() {
        // What macOS `pgrep -a -f` printed: pids only.
        XCTAssertNil(GhostWorkerReaper.parseWorkerProcessList("50665\n32819\n"))
    }

    func testLongFullOutputParsesWorkerIds() {
        let out = """
            50665 /Users/evan/bin/claude-patched --session-id bd225eae-872e-47f4-b661-369bb44a19a0 --dangerously-skip-permissions --mcp-config /Users/evan/.sonata/mcp-cfg/worker-7709965265.json
            32819 /Users/evan/bin/claude-patched --session-id 7a093e3c-7233-4df7-8336-97269389c98b --mcp-config /Users/evan/.sonata/mcp-cfg/worker-6082052902.json

            """
        XCTAssertEqual(GhostWorkerReaper.parseWorkerProcessList(out), [
            .init(pid: 50665, workerId: "worker-7709965265"),
            .init(pid: 32819, workerId: "worker-6082052902"),
        ])
    }

    func testEmptyOutputIsAnEmptyList() {
        XCTAssertEqual(GhostWorkerReaper.parseWorkerProcessList(""), [])
    }

    func testArgvWithoutMcpConfigFragmentIsSkipped() {
        // A pgrep self-match or a wrapper whose argv names no mcp-cfg file.
        XCTAssertEqual(
            GhostWorkerReaper.parseWorkerProcessList("123 /usr/bin/grep worker-42\n"), [])
    }

    /// Runs the real pgrep with the real arguments against a live process, so
    /// it fails if the flags stop printing argv on this OS (the `-a` bug).
    func testEnumerationFindsALiveProcessByItsMcpConfigPath() async throws {
        let workerId = "worker-\(UInt32.random(in: 1_000_000_000...4_000_000_000))"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        // `$0` for `sh -c` is the next argv entry; it only has to appear in argv.
        // The trailing `; :` stops sh from exec-ing sleep in its place.
        proc.arguments = ["-c", "sleep 30; :", "/tmp/mcp-cfg/\(workerId).json"]
        try proc.run()
        addTeardownBlock { if proc.isRunning { proc.terminate() } }

        let found = await GhostWorkerReaper.enumerateWorkerProcesses()
        XCTAssertNotNil(found, "liveness came back unknown")
        XCTAssertEqual(found?.first(where: { $0.workerId == workerId })?.pid,
                       proc.processIdentifier)
    }
}
