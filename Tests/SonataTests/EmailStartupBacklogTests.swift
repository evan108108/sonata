import XCTest
import GRDB
@testable import Sonata

/// Mail that arrives while Sonata is down, or in the seconds before its email
/// handler is up, used to be stored as 'read' by the first poll: no worker
/// event, no log line, no retry. These cover telling that mail apart from old
/// history, and sending it through the same chain as any later email.
final class EmailStartupBacklogTests: XCTestCase {

    private static let inbox = "sona@agentmail.to"
    private static let friend = "evan@example.com"
    private static let minuteMs: Int64 = 60 * 1000
    private static let hourMs: Int64 = 60 * minuteMs
    private static let dayMs: Int64 = 24 * hourMs

    // MARK: - Helpers

    private struct Mail {
        let id: String
        let threadId: String
        let from: String
        let sentMs: Int64
        init(_ id: String, thread: String? = nil, from: String = EmailStartupBacklogTests.friend, sentMs: Int64) {
            self.id = id
            self.threadId = thread ?? "T-\(id)"
            self.from = from
            self.sentMs = sentMs
        }
    }

    private actor FakeMailbox {
        private(set) var mail: [Mail]
        private(set) var sentSubjects: [String] = []
        private var listFailures: Int
        private var fetchFailures: [String: Int]
        private var onFetch: (@Sendable (String) async -> Void)?

        init(_ mail: [Mail], listFailures: Int = 0, fetchFailures: [String: Int] = [:]) {
            self.mail = mail
            self.listFailures = listFailures
            self.fetchFailures = fetchFailures
        }
        func deliver(_ m: Mail) { mail.append(m) }
        func setOnFetch(_ hook: @escaping @Sendable (String) async -> Void) { onFetch = hook }
        func recordSend(_ subject: String) { sentSubjects.append(subject) }

        func threads() throws -> [EmailThreadSummary] {
            if listFailures > 0 { listFailures -= 1; throw EmailError.apiFailed("threads", 503) }
            let latest = Dictionary(grouping: mail, by: \.threadId)
                .compactMap { $0.value.max { $0.sentMs < $1.sentMs } }
                .sorted { $0.sentMs > $1.sentMs }
            return latest.map { EmailThreadSummary(threadId: $0.threadId, lastMessageId: $0.id, subject: "s-\($0.id)") }
        }
        func message(_ id: String) async throws -> Mail {
            if let left = fetchFailures[id], left > 0 {
                fetchFailures[id] = left - 1
                throw EmailError.apiFailed("message", 503)
            }
            if let hook = onFetch { await hook(id) }
            guard let m = mail.first(where: { $0.id == id }) else { throw EmailError.apiFailed("message", 404) }
            return m
        }
        /// Every message, sent and received, newest first: AgentMail's listing.
        func recent() -> [EmailMessageRef] {
            mail.sorted { $0.sentMs > $1.sentMs }.map {
                EmailMessageRef(messageId: $0.id, threadId: $0.threadId, from: $0.from,
                                subject: "s-\($0.id)", timestamp: EmailStartupBacklogTests.iso($0.sentMs))
            }
        }
        func latestSender(threadId: String) -> String? {
            mail.filter { $0.threadId == threadId }.max { $0.sentMs < $1.sentMs }?.from
        }
    }

    private struct FakeProvider: EmailProvider {
        let box: FakeMailbox
        var isConfigured: Bool { true }
        func listThreads(inbox: String) async throws -> [EmailThreadSummary] { try await box.threads() }
        func listRecentMessages(inbox: String) async throws -> [EmailMessageRef] { await box.recent() }
        func fetchMessage(inbox: String, messageId: String) async throws -> EmailMessage {
            let m = try await box.message(messageId)
            return EmailMessage(from: m.from, subject: nil, body: "body", timestamp: EmailStartupBacklogTests.iso(m.sentMs))
        }
        func fetchThreadMessages(inbox: String, threadId: String) async throws -> [EmailMessage] { [] }
        func latestMessageSender(inbox: String, threadId: String) async throws -> String? {
            await box.latestSender(threadId: threadId)
        }
        func send(inbox: String, to: [String], subject: String, text: String) async throws {
            await box.recordSend(subject)
        }
        func reply(inbox: String, messageId: String, text: String) async throws {}
    }

    private actor Pushes {
        private(set) var entries: [String] = []
        func add(_ key: String, _ messageId: String) { entries.append("\(key):\(messageId)") }
    }

    /// AgentMail's shape: UTC with milliseconds.
    fileprivate static func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    private func makePool() throws -> DatabasePool {
        let h = try MCPTestHarness.make()
        addTeardownBlock { h.teardown() }
        return h.dbPool
    }

    private func seedInbox(_ pool: DatabasePool, createdMs: Int64) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO emailInboxes (address, role, enabled, autoReply, provider, createdAt, updatedAt)
                VALUES (?, 'sona', 1, 1, 'agentmail', ?, ?)
            """, arguments: [Self.inbox, createdMs, createdMs])
        }
    }

    private func seedContact(_ pool: DatabasePool, _ email: String, allow: Int, block: Int) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO contacts (id, name, email, type, autoAllowEmail, blockEmail, messageCount, createdAt, updatedAt)
                VALUES (?, ?, ?, 'human', ?, ?, 0, 0, 0)
            """, arguments: [newUUID(), email, email, allow, block])
        }
    }

    private func seedStored(_ pool: DatabasePool, _ id: String, atMs: Int64, status: String = "replied") async throws {
        try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO emails (messageId, threadId, fromAddr, toAddr, subject, body, status, receivedAt)
                VALUES (?, ?, ?, ?, 's', 'b', ?, ?)
            """, arguments: [id, "T-\(id)", Self.friend, Self.inbox, status, atMs])
        }
    }

    /// An inbox that has been running for a month and last stored mail an hour ago.
    private func establishedPool() async throws -> DatabasePool {
        let pool = try makePool()
        try await seedInbox(pool, createdMs: nowMs() - 30 * Self.dayMs)
        try await seedContact(pool, Self.friend, allow: 1, block: 0)
        try await seedStored(pool, "BEFORE", atMs: nowMs() - Self.hourMs)
        return pool
    }

    private func handler(
        _ pool: DatabasePool, _ box: FakeMailbox, live: Set<String> = [], pushes: Pushes = Pushes()
    ) -> EmailHandler {
        EmailHandler(
            dbPool: pool,
            resolver: EmailProviderResolver(defaultProvider: FakeProvider(box: box)),
            isSessionLive: { live.contains($0) },
            pushToSession: { key, email in await pushes.add(key, email.messageId); return true })
    }

    /// messageIds of every email worker event, one entry per mention.
    private func dispatched(_ pool: DatabasePool) async throws -> [String] {
        let payloads = try await pool.read { db in
            try String.fetchAll(db, sql: "SELECT payload FROM workerEvents WHERE type = 'email'")
        }
        return payloads.flatMap { p -> [String] in
            let json = (try? JSONSerialization.jsonObject(with: Data(p.utf8))) as? [String: Any]
            return json?["messageIds"] as? [String] ?? []
        }.sorted()
    }

    private func status(_ pool: DatabasePool, _ id: String) async throws -> String? {
        try await pool.read { db in
            try String.fetchOne(db, sql: "SELECT status FROM emails WHERE messageId = ?", arguments: [id])
        }
    }

    // MARK: - The bug

    func testMailThatArrivedWhileDownIsDispatchedOnce() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([Mail("MISSED", sentMs: nowMs() - 5 * Self.minuteMs)])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let first = try await dispatched(pool)
        XCTAssertEqual(first, ["MISSED"])
        await h.poll()
        let second = try await dispatched(pool)
        XCTAssertEqual(second, ["MISSED"], "a later poll must not dispatch it again")
    }

    /// The next process to start must not pick it up either.
    func testRecoveredMailIsNotDispatchedAgainAfterAnotherRestart() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([Mail("MISSED", sentMs: nowMs() - 5 * Self.minuteMs)])
        for _ in 0..<2 {
            let h = handler(pool, box)
            await h.prime()
            await h.poll()
        }
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["MISSED"])
    }

    // MARK: - What must stay quiet

    func testFreshInstallDispatchesNothingThenWorksNormally() async throws {
        let pool = try makePool()
        try await seedInbox(pool, createdMs: nowMs())
        try await seedContact(pool, Self.friend, allow: 1, block: 0)
        let box = FakeMailbox([
            Mail("OLD-1", sentMs: nowMs() - 5 * Self.minuteMs),
            Mail("OLD-2", sentMs: nowMs() - 3 * Self.dayMs),
        ])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let none = try await dispatched(pool)
        XCTAssertEqual(none, [])
        let old = try await status(pool, "OLD-1")
        XCTAssertEqual(old, "read")

        await box.deliver(Mail("NEW", sentMs: nowMs()))
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["NEW"])
    }

    /// Added while Sonata is running: its history stays quiet, but a test email
    /// sent right after adding it, before the next poll, is dispatched.
    func testInboxAddedWhileRunningDispatchesOnlyMailSentSinceThen() async throws {
        let pool = try makePool()
        try await seedContact(pool, Self.friend, allow: 1, block: 0)
        let box = FakeMailbox([Mail("HISTORY", sentMs: nowMs() - Self.hourMs)])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let added = nowMs()
        try await seedInbox(pool, createdMs: added)
        await box.deliver(Mail("HELLO", sentMs: added + 1000))
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["HELLO"])
    }

    func testOldUnknownMailIsStoredAsRead() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([Mail("ANCIENT", sentMs: nowMs() - 2 * Self.dayMs)])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [])
        let s = try await status(pool, "ANCIENT")
        XCTAssertEqual(s, "read")
    }

    func testAgeCapAppliesAfterALongOutage() async throws {
        let pool = try makePool()
        try await seedInbox(pool, createdMs: nowMs() - 60 * Self.dayMs)
        try await seedContact(pool, Self.friend, allow: 1, block: 0)
        try await seedStored(pool, "BEFORE", atMs: nowMs() - 30 * Self.dayMs)
        let box = FakeMailbox([
            Mail("IN-CAP", sentMs: nowMs() - EmailHandler.backlogMaxAgeMs + Self.hourMs),
            Mail("OVER-CAP", sentMs: nowMs() - EmailHandler.backlogMaxAgeMs - Self.hourMs),
        ])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["IN-CAP"])
        let s = try await status(pool, "OVER-CAP")
        XCTAssertEqual(s, "read")
    }

    func testThreadAlreadyAnsweredFromOurInboxIsNotDispatched() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([
            Mail("QUESTION", thread: "T", sentMs: nowMs() - 10 * Self.minuteMs),
            Mail("OUR-ANSWER", thread: "T", from: "Sona <\(Self.inbox)>", sentMs: nowMs() - 5 * Self.minuteMs),
        ])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [])
    }

    /// knownEmailIds holds the newest 200 only; the table is the authority.
    func testStoredMailOutsideTheSeededWindowIsNotDispatched() async throws {
        let pool = try await establishedPool()
        let seen = nowMs() - 5 * Self.minuteMs
        try await seedStored(pool, "HANDLED", atMs: seen)
        for i in 0..<200 { try await seedStored(pool, "FILL-\(i)", atMs: seen + 1 + Int64(i)) }
        let h = handler(pool, FakeMailbox([Mail("HANDLED", sentMs: seen)]))
        await h.prime()
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [])
    }

    // MARK: - Same chain as later mail

    func testBlockedAndUnknownSendersAreStillGated() async throws {
        let pool = try await establishedPool()
        try await seedContact(pool, "spam@example.com", allow: 0, block: 1)
        let t = nowMs() - 5 * Self.minuteMs
        let box = FakeMailbox([
            Mail("BLOCKED", from: "spam@example.com", sentMs: t),
            Mail("STRANGER", from: "New <who@example.com>", sentMs: t),
        ])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [])
        let blocked = try await status(pool, "BLOCKED")
        XCTAssertEqual(blocked, "approval_rejected")
        let stranger = try await status(pool, "STRANGER")
        XCTAssertEqual(stranger, "pending_approval")
        let sent = await box.sentSubjects
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.hasPrefix("[APPROVAL NEEDED] 1 new sender") ?? false)
    }

    func testThreadOwnedByALiveSessionGoesToThatSession() async throws {
        let pool = try await establishedPool()
        await EmailThreadOwnership.record(threadId: "OWNED", sessionKey: "session-abc", dbPool: pool)
        let box = FakeMailbox([Mail("REPLY", thread: "OWNED", sentMs: nowMs() - 5 * Self.minuteMs)])
        let pushes = Pushes()
        let h = handler(pool, box, live: ["session-abc"], pushes: pushes)
        await h.prime()
        await h.poll()
        await h.poll()
        let pushed = await pushes.entries
        XCTAssertEqual(pushed, ["session-abc:REPLY"])
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [])
    }

    // MARK: - Webhook and failure interleavings

    private func webhookRecord(_ id: String) -> EmailRecord {
        EmailRecord(messageId: id, threadId: "T-\(id)", from: Self.friend, subject: "from webhook",
                    body: "body", timestamp: Self.iso(nowMs()), inboxAddress: Self.inbox)
    }

    /// The webhook lands while the first poll is suspended fetching the same message.
    func testWebhookDuringTheFirstPollDoesNotDoubleDispatch() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([Mail("BOTH", sentMs: nowMs() - Self.minuteMs)])
        let h = handler(pool, box)
        await h.prime()
        let config = InboxConfig(address: Self.inbox, role: .sona)
        let record = webhookRecord("BOTH")
        await box.setOnFetch { _ in await h.ingestWebhookEmail(record, inbox: config) }
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["BOTH"])
    }

    /// The stranded-unread sweep runs while the webhook chain holds the same
    /// email: its row is 'unread' with no worker event, as a stranded one's is.
    func testSweepSkipsAnEmailStillBeingRouted() async throws {
        let pool = try await establishedPool()
        let record = webhookRecord("HOOKED")
        await EmailThreadOwnership.record(threadId: record.threadId, sessionKey: "session-abc", dbPool: pool)
        let box = FakeMailbox([])
        let pushes = Pushes()
        let relay = PollDuringPush()
        let h = EmailHandler(
            dbPool: pool,
            resolver: EmailProviderResolver(defaultProvider: FakeProvider(box: box)),
            isSessionLive: { _ in true },
            pushToSession: { key, email in
                await relay.handler?.poll()
                await pushes.add(key, email.messageId)
                return true
            })
        await relay.set(h)
        await h.prime()
        await h.ingestWebhookEmail(record, inbox: InboxConfig(address: Self.inbox, role: .sona))
        let pushed = await pushes.entries
        XCTAssertEqual(pushed, ["session-abc:HOOKED"])
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [], "the session has it; a worker must not get it too")
    }

    private actor PollDuringPush {
        private(set) var handler: EmailHandler?
        func set(_ h: EmailHandler) { handler = h }
    }

    /// A webhook before the first poll quiets the poller, but it says nothing
    /// about the mail that arrived while Sonata was down.
    func testEarlyWebhookDoesNotPostponeTheBacklog() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([Mail("MISSED", sentMs: nowMs() - 5 * Self.minuteMs)])
        let h = handler(pool, box)
        await h.prime()
        await h.ingestWebhookEmail(webhookRecord("HOOKED"), inbox: InboxConfig(address: Self.inbox, role: .sona))
        await h.noteWebhookSeen(inbox: Self.inbox)
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["HOOKED", "MISSED"])
    }

    /// The network is often not up yet on the first poll after a reboot.
    func testFailedFirstListingStillJudgesTheBacklogNextTime() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([
            Mail("MISSED", sentMs: nowMs() - 5 * Self.minuteMs),
            Mail("ANCIENT", sentMs: nowMs() - 2 * Self.dayMs),
        ], listFailures: 1)
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["MISSED"])
    }

    /// The first poll throws partway; what it didn't reach keeps the same rule.
    func testBacklogLeftByAFailedFetchKeepsTheRule() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([
            Mail("MISSED", sentMs: nowMs() - 5 * Self.minuteMs),
            Mail("ANCIENT", sentMs: nowMs() - 2 * Self.dayMs),
        ], fetchFailures: ["MISSED": 1])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        let none = try await dispatched(pool)
        XCTAssertEqual(none, [])
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["MISSED"])
        let s = try await status(pool, "ANCIENT")
        XCTAssertEqual(s, "read")
    }

    // MARK: - Message reconciliation

    /// 12/21 15:03:32Z: no webhook ever came for a message, and webhooks for
    /// other mail kept the poller's thread listing quiet for 7.5 minutes.
    func testLostWebhookIsCaughtInsideAnotherMessagesQuietWindow() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        await box.deliver(Mail("LOST", sentMs: nowMs() - 3 * Self.minuteMs))
        await h.ingestWebhookEmail(webhookRecord("HOOKED"), inbox: InboxConfig(address: Self.inbox, role: .sona))
        await h.noteWebhookSeen(inbox: Self.inbox)
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["HOOKED", "LOST"])
    }

    /// 12/21 14:19:56Z: the thread listing shows only the newest message, so
    /// a re-send on the same thread hid the first one for good.
    func testMessageCoveredByANewerOneOnItsThreadIsDispatched() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        await box.deliver(Mail("FIRST", thread: "T", sentMs: nowMs() - 5 * Self.minuteMs))
        await box.deliver(Mail("SECOND", thread: "T", sentMs: nowMs() - 3 * Self.minuteMs))
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["FIRST", "SECOND"])
        await h.poll()
        let again = try await dispatched(pool)
        XCTAssertEqual(again, ["FIRST", "SECOND"], "a later poll must not dispatch them again")
    }

    /// Inside the grace period the message's webhook may still be on its way.
    func testReconcileLeavesAFreshMessageToItsWebhook() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        await box.deliver(Mail("FRESH", thread: "T", sentMs: nowMs() - 30 * 1000))
        await box.deliver(Mail("NEWEST", thread: "T", sentMs: nowMs() - 20 * 1000))
        await h.ingestWebhookEmail(webhookRecord("NEWEST"), inbox: InboxConfig(address: Self.inbox, role: .sona))
        await h.noteWebhookSeen(inbox: Self.inbox)
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, ["NEWEST"])
        let s = try await status(pool, "FRESH")
        XCTAssertNil(s)
    }

    /// A worker already answered the thread after the missed message: store
    /// it, don't send a second answer.
    func testMissedMessageOnAThreadAnsweredSinceIsStoredAsRead() async throws {
        let pool = try await establishedPool()
        let box = FakeMailbox([])
        let h = handler(pool, box)
        await h.prime()
        await h.poll()
        await box.deliver(Mail("ASKED", thread: "T", sentMs: nowMs() - 8 * Self.minuteMs))
        await box.deliver(Mail("ASKED-AGAIN", thread: "T", sentMs: nowMs() - 6 * Self.minuteMs))
        await box.deliver(Mail("OUR-ANSWER", thread: "T", from: "Sona <\(Self.inbox)>", sentMs: nowMs() - 5 * Self.minuteMs))
        await h.poll()
        let ids = try await dispatched(pool)
        XCTAssertEqual(ids, [])
        let s = try await status(pool, "ASKED")
        XCTAssertEqual(s, "read")
    }

    // MARK: - Pure pieces

    func testTimestampParsing() {
        XCTAssertEqual(EmailHandler.epochMs(fromISO8601: "2026-12-14T02:01:55.250Z"), 1_797_213_715_250)
        XCTAssertEqual(EmailHandler.epochMs(fromISO8601: "2026-12-14T02:01:55Z"), 1_797_213_715_000)
        XCTAssertNil(EmailHandler.epochMs(fromISO8601: "yesterday"))
        XCTAssertNil(EmailHandler.epochMs(fromISO8601: nil))
    }
}
