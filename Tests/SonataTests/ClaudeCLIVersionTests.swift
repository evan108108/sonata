import XCTest
@testable import Sonata

final class ClaudeCLIVersionTests: XCTestCase {

    // MARK: - --version parsing

    func testParseTakesFirstToken() {
        XCTAssertEqual(ClaudeCLIVersion.parse(versionOutput: "2.1.332 (Claude Code)\n"), "2.1.332")
        XCTAssertEqual(ClaudeCLIVersion.parse(versionOutput: "  2.1.314\n"), "2.1.314")
    }

    func testParseRejectsNonVersions() {
        XCTAssertNil(ClaudeCLIVersion.parse(versionOutput: ""))
        XCTAssertNil(ClaudeCLIVersion.parse(versionOutput: "error: unknown option\n"))
    }

    // MARK: - Spawn-time reading, cached per path + mtime

    private func makeFakeBinary(version: String) throws -> String {
        let dir = NSTemporaryDirectory() + "cliver-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/claude"
        try "#!/bin/sh\necho '\(version) (Claude Code)'\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testVersionIsCachedUntilTheBinaryChanges() throws {
        let path = try makeFakeBinary(version: "2.1.331")
        let before = ClaudeCLIVersion.execCount
        XCTAssertEqual(ClaudeCLIVersion.version(ofBinary: path), "2.1.331")
        XCTAssertEqual(ClaudeCLIVersion.version(ofBinary: path), "2.1.331")
        XCTAssertEqual(ClaudeCLIVersion.execCount - before, 1, "same path + mtime runs --version once")

        // The nightly updater replaces the binary in place: new bytes, new mtime.
        try "#!/bin/sh\necho '2.1.332 (Claude Code)'\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755, .modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: path)
        XCTAssertEqual(ClaudeCLIVersion.version(ofBinary: path), "2.1.332")
        XCTAssertEqual(ClaudeCLIVersion.execCount - before, 2, "a new mtime re-reads")
    }

    func testMissingBinaryIsNilNotAThrow() {
        XCTAssertNil(ClaudeCLIVersion.version(ofBinary: "/nonexistent/claude"))
    }

    // MARK: - Transcript reading

    private func line(_ version: String?, type: String = "user", extra: String = "") -> String {
        let v = version.map { #""version":"\#($0)","# } ?? ""
        return #"{"sessionId":"abc",\#(v)"type":"\#(type)","message":{"content":"hi"}\#(extra)}"#
    }

    func testDistinctTopLevelVersionsInOrder() {
        let jsonl = [
            #"{"type":"mode","mode":"normal"}"#,
            line("2.1.331"), line("2.1.331"), line("2.1.332"), line("2.1.332"),
        ].joined(separator: "\n")
        XCTAssertEqual(ClaudeCLIVersion.versions(inTranscript: jsonl), ["2.1.331", "2.1.332"])
    }

    /// A tool result that quotes a package.json carries "version" nested,
    /// not at the top level. It must not become a cli tag.
    func testNestedVersionIsIgnored() {
        let jsonl = [
            line(nil, extra: #","toolUseResult":{"version":"9.9.9"}"#),
            line("2.1.332"),
        ].joined(separator: "\n")
        XCTAssertEqual(ClaudeCLIVersion.versions(inTranscript: jsonl), ["2.1.332"])
    }

    // MARK: - Tagging

    private func makeProjectsRoot(sessionId: String, jsonl: String) throws -> String {
        let root = NSTemporaryDirectory() + "cliver-projects-\(UUID().uuidString)"
        let project = root + "/-Users-x--sonata-worker"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try jsonl.write(toFile: "\(project)/\(sessionId).jsonl", atomically: true, encoding: .utf8)
        return root
    }

    func testSessionTranscriptGetsCLITag() throws {
        let sid = "5a4f0663-5a84-41c4-aaae-e3e25111084c"
        let root = try makeProjectsRoot(sessionId: sid, jsonl: line("2.1.332"))
        let tags = ["session-transcript", "session:\(sid)", "project:worker"]
        XCTAssertEqual(
            ClaudeCLIVersion.addingCLITags(to: tags, projectsRoot: root),
            tags + ["cli:2.1.332"])
    }

    func testOtherMemoriesAndExistingTagsPassThrough() throws {
        let sid = "5a4f0663-5a84-41c4-aaae-e3e25111084c"
        let root = try makeProjectsRoot(sessionId: sid, jsonl: line("2.1.332"))
        let plain = ["session:\(sid)", "notes"]
        XCTAssertEqual(ClaudeCLIVersion.addingCLITags(to: plain, projectsRoot: root), plain,
                       "only session-transcript memories are tagged")
        let already = ["session-transcript", "session:\(sid)", "cli:2.1.330"]
        XCTAssertEqual(ClaudeCLIVersion.addingCLITags(to: already, projectsRoot: root), already,
                       "a caller-supplied cli tag wins")
        let missing = ["session-transcript", "session:00000000-0000-0000-0000-000000000000"]
        XCTAssertEqual(ClaudeCLIVersion.addingCLITags(to: missing, projectsRoot: root), missing,
                       "no transcript, no tag")
    }

    func testSessionIdCannotEscapeProjectsRoot() throws {
        let root = try makeProjectsRoot(sessionId: "deadbeef", jsonl: line("2.1.332"))
        XCTAssertNil(ClaudeCLIVersion.transcriptPath(sessionId: "../../etc/passwd", projectsRoot: root))
        XCTAssertNotNil(ClaudeCLIVersion.transcriptPath(sessionId: "deadbeef", projectsRoot: root))
    }
}
