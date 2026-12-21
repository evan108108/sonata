import Foundation
import GRDB
import Logging

/// Polls AgentMail for new emails across one or more inboxes, stores them in
/// SQLite, and dispatches worker events to reply. Replaces the email handling
/// in `sona-scheduler.js`.
actor EmailHandler {

    // MARK: - Configuration

    /// Poll interval: 2 minutes.
    static let pollIntervalSeconds: TimeInterval = 120

    /// How long a webhook delivery quiets the poller for its inbox. While the
    /// webhook path is feeding an inbox, polling it is redundant; if the
    /// webhook path silently breaks, polling resumes after this window.
    static let webhookQuietWindowMs: Int64 = 5 * 60 * 1000

    /// How long a received message may lack an email row before the poll's
    /// message reconciliation ingests it. Inside this window the webhook for it
    /// may still be on its way. A webhook only vouches for its own message, so
    /// reconciliation runs every poll, quiet window or not.
    static let reconcileGraceMs: Int64 = 2 * 60 * 1000

    /// How far before an inbox's last stored email the backlog check reaches.
    /// That email's `receivedAt` is when Sonata stored it, and another message
    /// can have been waiting since before then: for up to one webhook quiet
    /// window plus the poll that follows it. One extra poll interval is margin.
    static let backlogOverlapMs: Int64 =
        webhookQuietWindowMs + 2 * Int64(pollIntervalSeconds) * 1000

    /// The oldest mail a restart will still hand to a worker. After a longer
    /// outage, anything older is stored as read.
    static let backlogMaxAgeMs: Int64 = 7 * 24 * 60 * 60 * 1000

    // MARK: - State

    private let dbPool: DatabasePool
    private let logger: Logger

    /// Resolves the EmailProvider for each inbox (AgentMail, or the inbox's own
    /// IMAP/SMTP). Lets different inboxes use different backends.
    private let resolver: EmailProviderResolver

    /// Lock: only one email session at a time.
    private var isProcessing = false

    /// Set of email IDs we've already seen (seeded from DB on startup).
    private var knownEmailIds: Set<String> = []

    /// When this handler started.
    private var startedAtMs: Int64 = nowMs()

    /// Per inbox: when Sonata last stored an email BEFORE this start. Read once
    /// in `prime()`, ahead of any poll or webhook that could store a new one.
    private var lastStoredBeforeStartMs: [String: Int64] = [:]

    /// Per inbox: message IDs from this run's first successful thread listing
    /// that haven't been handled yet. These were waiting when Sonata came up,
    /// so each is either mail that arrived while it was down or old history —
    /// `backlogCutoffMs` decides. No entry = the inbox hasn't been listed yet.
    /// IDs survive a poll that throws partway, so the next poll judges the rest
    /// by the same rule.
    private var backlogIds: [String: Set<String>] = [:]

    /// IDs inside `storeAndRoute` / `redispatchPending` right now. Their rows
    /// are 'unread' with no worker event yet, which is also what a stranded
    /// email looks like to `dispatchPendingUnreadEmails`.
    private var routingIds: Set<String> = []

    /// The polling task — cancelled on shutdown.
    private var pollTask: Task<Void, Never>?

    /// Inboxes as of the last successful load from the `emailInboxes` table.
    /// Refreshed at each poll cycle so UI changes take effect within one cycle.
    private var currentInboxes: [InboxConfig] = []

    /// Per-inbox wall-clock of the last successful webhook ingest. Inboxes the
    /// webhook path fed within `webhookQuietWindowMs` skip the poll's thread
    /// listing. Message reconciliation still runs for them.
    private var lastWebhookAtMs: [String: Int64] = [:]

    /// Whether a session is currently connected and able to consume a channel
    /// push. Injected so tests can drive both branches of owned-thread routing
    /// without standing up a live MCP connection.
    private let isSessionLive: @Sendable (String) async -> Bool

    /// Push an inbound email to a session as a channel notification. Injected
    /// alongside `isSessionLive` for the same reason.
    private let pushToSession: @Sendable (_ sessionKey: String, _ email: EmailRecord) async -> Bool

    // MARK: - Init

    init(
        dbPool: DatabasePool,
        logger: Logger? = nil,
        resolver: EmailProviderResolver = EmailProviderResolver(),
        isSessionLive: (@Sendable (String) async -> Bool)? = nil,
        pushToSession: (@Sendable (_ sessionKey: String, _ email: EmailRecord) async -> Bool)? = nil
    ) {
        self.dbPool = dbPool
        var log = logger ?? Logger(label: "sonata.email")
        log.logLevel = .info
        self.logger = log
        self.resolver = resolver
        self.isSessionLive = isSessionLive ?? { await MCPConnections.shared.hasLive($0) }
        self.pushToSession = pushToSession ?? { sessionKey, email in
            await MCPNotificationDispatcher.shared.pushAFKReply(
                sessionKey: sessionKey,
                fromAddr: email.from,
                subject: email.subject,
                messageId: email.messageId,
                replyText: email.body,
                attachments: email.attachments
            )
        }
    }

    // MARK: - Lifecycle

    /// Start the email polling loop. Always runs; each inbox's provider is resolved
    /// (and skipped if unconfigured) per poll, so e.g. an IMAP inbox works even with
    /// no AgentMail key.
    func start() async {
        await prime()

        let inboxList = currentInboxes.map(\.address).joined(separator: ", ")
        logger.info("EmailHandler: starting (poll every \(Self.pollIntervalSeconds)s, inboxes: \(inboxList.isEmpty ? "none configured" : inboxList))")

        pollTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: .seconds(Self.pollIntervalSeconds))
            }
        }
    }

    /// Load what the first poll depends on. Must finish before this handler is
    /// reachable by webhooks: the per-inbox last-stored times are only
    /// "before this start" if nothing has been stored yet.
    func prime() async {
        startedAtMs = nowMs()
        await seedKnownIds()
        await loadLastStoredTimes()
        // Prime the inbox list so the startup log shows accurate state.
        currentInboxes = await loadInboxes()
    }

    /// Stop polling.
    func shutdown() {
        logger.info("EmailHandler: shutting down")
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Polling

    /// One poll cycle: for every configured inbox, fetch threads and process new unread emails.
    func poll() async {
        // Reload from DB each cycle so config changes take effect within one poll.
        currentInboxes = await loadInboxes()
        if currentInboxes.isEmpty {
            return
        }

        var newEmailsByInbox: [String: [EmailRecord]] = [:]
        var pendingApprovalByInbox: [String: [EmailRecord]] = [:]

        for inbox in currentInboxes {
            // A webhook delivery fed this inbox within the quiet window, so the
            // thread listing is skipped until the window lapses. Not before the
            // first listing, though: a webhook only vouches for its own message,
            // not for mail that arrived while Sonata was down. For the same
            // reason the message reconciliation below runs either way.
            let isFirstListing = backlogIds[inbox.address] == nil
            let webhookQuiet = !isFirstListing
                && nowMs() - (lastWebhookAtMs[inbox.address] ?? 0) < Self.webhookQuietWindowMs
            let provider = resolver.provider(for: inbox)
            guard provider.isConfigured else {
                logger.info("EmailHandler: skipping \(inbox.address) — provider '\(inbox.provider)' not configured")
                continue
            }
            let cutoffMs = Self.backlogCutoffMs(
                lastStoredMs: lastStoredBeforeStartMs[inbox.address],
                inboxCreatedAtMs: inbox.createdAtMs,
                startedAtMs: startedAtMs)
            var recovered = 0
            var history = 0
            do {
                let threads = webhookQuiet ? [] : try await provider.listThreads(inbox: inbox.address)
                if isFirstListing {
                    backlogIds[inbox.address] = Set(threads.map(\.lastMessageId))
                }

                for thread in threads {
                    let threadId = thread.threadId
                    let lastMessageId = thread.lastMessageId
                    if knownEmailIds.contains(lastMessageId) { continue }
                    // knownEmailIds is seeded with the newest 200 only.
                    if try await isStored(messageId: lastMessageId) {
                        knownEmailIds.insert(lastMessageId)
                        continue
                    }

                    let message = try await provider.fetchMessage(
                        inbox: inbox.address,
                        messageId: lastMessageId
                    )
                    // Claim it. A webhook for the same message can have been
                    // ingested during the awaits above.
                    guard knownEmailIds.insert(lastMessageId).inserted else { continue }
                    let wasWaiting = backlogIds[inbox.address]?.remove(lastMessageId) != nil

                    let from = message.from
                    let subject = thread.subject ?? message.subject ?? ""
                    let body = message.body
                    let timestamp = message.timestamp ?? ISO8601DateFormatter().string(from: Date())

                    // Skip messages this inbox sent itself
                    if from.contains(inbox.address) { continue }

                    let record = EmailRecord(
                        messageId: lastMessageId,
                        threadId: threadId,
                        from: from,
                        subject: subject,
                        body: body,
                        timestamp: timestamp,
                        inboxAddress: inbox.address,
                        attachments: message.attachments
                    )

                    if wasWaiting {
                        // No readable timestamp = can't tell it from history.
                        guard let sentMs = Self.epochMs(fromISO8601: message.timestamp),
                              sentMs > cutoffMs else {
                            history += 1
                            try? await storeEmail(record, status: "read")
                            continue
                        }
                        recovered += 1
                    }

                    // Sender allowlist (v13). Gate inbound dispatch on
                    // contacts.{blockEmail,autoAllowEmail}. Unknown senders are
                    // stored as 'pending_approval' and surfaced via the per-inbox
                    // approval-request email at the end of this cycle. See plan
                    // mcp-unify-worker-surface.md § Step 7.
                    let fromAddr = Self.extractEmailAddress(from: from).lowercased()
                    let inboxAddrLower = inbox.address.lowercased()

                    let decision = await classifySender(
                        fromAddr: fromAddr, inboxAddrLower: inboxAddrLower)
                    switch decision {
                    case .blocked:
                        logger.info("EmailHandler: dropped \(lastMessageId) — sender \(fromAddr) is blocked")
                        try? await storeEmail(record, status: "approval_rejected")
                        continue
                    case .pending:
                        try? await storeEmail(record, status: "pending_approval")
                        pendingApprovalByInbox[inbox.address, default: []].append(record)
                        continue
                    case .allowed:
                        break
                    }

                    newEmailsByInbox[inbox.address, default: []].append(record)
                }
            } catch {
                logger.error("EmailHandler poll error for \(inbox.address): \(error)")
            }
            let listedForFirstTime = isFirstListing && backlogIds[inbox.address] != nil
            if listedForFirstTime || recovered + history > 0 {
                logger.info("EmailHandler: \(inbox.address) backlog — \(recovered) email(s) arrived while Sonata was not receiving, \(history) older one(s) stored as read")
            }

            // Until the first thread listing succeeds, the backlog rule owns
            // everything waiting in the inbox.
            if backlogIds[inbox.address] != nil {
                let found = await reconcileRecentMessages(
                    inbox: inbox, provider: provider, cutoffMs: cutoffMs)
                newEmailsByInbox[inbox.address, default: []].append(contentsOf: found.allowed)
                pendingApprovalByInbox[inbox.address, default: []].append(contentsOf: found.pending)
            }
        }

        // Every cycle: sweep any emails that got stuck as 'unread' — either
        // this session missed them on the initial pass (rare), or a prior
        // dispatch attempt failed (the pre-2026-07-21 URLSession self-call
        // could raise on a not-yet-ready HTTPServer during the boot race).
        // Cheap query — WHERE status='unread' is indexed and most polls find
        // nothing. Runs BEFORE the new-email dispatch below so a batch of
        // long-stuck emails doesn't get piggybacked into every fresh event.
        await dispatchPendingUnreadEmails()

        let totalNew = newEmailsByInbox.values.reduce(0) { $0 + $1.count }
        if totalNew > 0 {
            logger.info("EmailHandler: \(totalNew) new email(s) detected across \(newEmailsByInbox.count) inbox(es)")
        }

        // Dispatch each inbox's new emails as its own worker event
        for inbox in currentInboxes {
            guard let newEmails = newEmailsByInbox[inbox.address], !newEmails.isEmpty else { continue }
            await storeAndRoute(newEmails, inbox: inbox)
        }

        // Fire approval-request emails for senders quarantined this cycle.
        // One batch email per inbox; recipient is owner_email (or the inbox
        // itself as fallback). See plan § Step 7.
        for (inboxAddress, pending) in pendingApprovalByInbox where !pending.isEmpty {
            guard let inbox = currentInboxes.first(where: { $0.address == inboxAddress }) else { continue }
            await sendApprovalRequest(emails: pending, inbox: inbox)
        }
    }

    /// Store allowed emails as 'unread' and take them through routing to worker
    /// dispatch. The one chain behind both the poll and the webhook path.
    private func storeAndRoute(_ emails: [EmailRecord], inbox: InboxConfig) async {
        let ids = emails.map(\.messageId)
        routingIds.formUnion(ids)
        defer { routingIds.subtract(ids) }

        for email in emails {
            try? await storeEmail(email, status: "unread")
        }
        // Pull out any [AFK-#<sessionId>] replies and route them via the
        // channel before falling through to the normal dispatch flow.
        let afterAFK = await routeAFKReplies(emails)
        // Then pull out replies on threads a live session already owns —
        // the case the subject tag misses (a thread whose tag was never
        // typed, or was stripped by the user's mail client on reply).
        let afterOwned = await routeOwnedThreadEmails(afterAFK)
        // Then pull out [APPROVAL NEEDED] reply directives (APPROVE / REJECT
        // / DELETE) which update contacts.autoAllowEmail/blockEmail and
        // re-dispatch any pending_approval rows on APPROVE.
        let afterApproval = await routeApprovalReplies(afterOwned)
        guard !afterApproval.isEmpty else { return }
        await processNewEmails(afterApproval, inbox: inbox)
    }

    // MARK: - Message Reconciliation

    /// Find received messages that have no email row and ingest them. The
    /// thread listing shows only each thread's newest message, and webhooks
    /// can be lost, so without this a message is missed when its webhook never
    /// comes and a newer message lands on its thread before the poll looks.
    /// (12/21: Evan's 14:19:56Z email was covered by his own re-send four
    /// minutes later and never stored; his 15:03:32Z one had no webhook and
    /// waited 7.5 minutes behind other mail's quiet window.)
    ///
    /// Skips this inbox's own sends, mail no newer than the backlog cutoff,
    /// ids the backlog pass still owns, and anything younger than
    /// `reconcileGraceMs`. A message whose thread this inbox answered after it
    /// arrived is stored as read, not dispatched: a worker already saw the
    /// thread, and a second answer would duplicate the first.
    private func reconcileRecentMessages(
        inbox: InboxConfig, provider: EmailProvider, cutoffMs: Int64
    ) async -> (allowed: [EmailRecord], pending: [EmailRecord]) {
        var allowed: [EmailRecord] = []
        var pending: [EmailRecord] = []
        let refs: [EmailMessageRef]
        do {
            refs = try await provider.listRecentMessages(inbox: inbox.address)
        } catch {
            logger.error("EmailHandler reconcile: listing \(inbox.address) failed: \(error)")
            return ([], [])
        }
        let now = nowMs()
        for ref in refs {
            if ref.from.contains(inbox.address) { continue }
            if knownEmailIds.contains(ref.messageId) { continue }
            if backlogIds[inbox.address]?.contains(ref.messageId) == true { continue }
            guard let sentMs = Self.epochMs(fromISO8601: ref.timestamp),
                  sentMs > cutoffMs, now - sentMs >= Self.reconcileGraceMs else { continue }
            do {
                if try await isStored(messageId: ref.messageId) {
                    knownEmailIds.insert(ref.messageId)
                    continue
                }
                let message = try await provider.fetchMessage(
                    inbox: inbox.address, messageId: ref.messageId)
                // Claim it: a webhook or the thread pass can have taken it
                // during the awaits above.
                guard knownEmailIds.insert(ref.messageId).inserted else { continue }

                let record = EmailRecord(
                    messageId: ref.messageId,
                    threadId: ref.threadId,
                    from: message.from.isEmpty ? ref.from : message.from,
                    subject: ref.subject ?? message.subject ?? "",
                    body: message.body,
                    timestamp: message.timestamp ?? ref.timestamp ?? ISO8601DateFormatter().string(from: Date()),
                    inboxAddress: inbox.address,
                    attachments: message.attachments
                )
                let answeredSince = refs.contains { other in
                    other.threadId == ref.threadId
                        && other.from.contains(inbox.address)
                        && (Self.epochMs(fromISO8601: other.timestamp) ?? 0) > sentMs
                }
                if answeredSince {
                    logger.warning("EmailHandler reconcile: \(ref.messageId) from \(ref.from) (\(ref.timestamp ?? "?")) had no email row; its thread was answered since, so it is stored as read, not dispatched")
                    try? await storeEmail(record, status: "read")
                    continue
                }
                logger.warning("EmailHandler reconcile: \(ref.messageId) from \(ref.from) (\(ref.timestamp ?? "?")) had no email row after \((now - sentMs) / 1000)s; ingesting it")

                let fromAddr = Self.extractEmailAddress(from: record.from).lowercased()
                let decision = await classifySender(
                    fromAddr: fromAddr, inboxAddrLower: inbox.address.lowercased())
                switch decision {
                case .blocked:
                    logger.info("EmailHandler: dropped \(ref.messageId) — sender \(fromAddr) is blocked")
                    try? await storeEmail(record, status: "approval_rejected")
                case .pending:
                    try? await storeEmail(record, status: "pending_approval")
                    pending.append(record)
                case .allowed:
                    allowed.append(record)
                }
            } catch {
                logger.error("EmailHandler reconcile: \(ref.messageId) in \(inbox.address): \(error)")
            }
        }
        return (allowed, pending)
    }

    // MARK: - Startup Backlog

    /// Mail that was already waiting when Sonata came up counts as new only if
    /// it is later than this. For an inbox that has stored mail before, that is
    /// the last time it did so, less the overlap and capped at
    /// `backlogMaxAgeMs`. An inbox that never has is a fresh install or newly
    /// added: everything from before it was set up is history.
    static func backlogCutoffMs(
        lastStoredMs: Int64?, inboxCreatedAtMs: Int64, startedAtMs: Int64
    ) -> Int64 {
        guard let lastStoredMs else { return max(startedAtMs, inboxCreatedAtMs) }
        return max(lastStoredMs - backlogOverlapMs, startedAtMs - backlogMaxAgeMs)
    }

    /// Epoch ms of a provider timestamp. AgentMail sends fractional seconds,
    /// the IMAP provider doesn't.
    static func epochMs(fromISO8601 timestamp: String?) -> Int64? {
        guard let timestamp else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = withFraction.date(from: timestamp)
                ?? ISO8601DateFormatter().date(from: timestamp) else { return nil }
        return Int64(date.timeIntervalSince1970 * 1000)
    }

    // MARK: - Webhook Ingest

    /// Ingest one email delivered by the webhook relay path
    /// (`email_process_agentmail_webhook`), sharing the poll path's chain so
    /// both paths land in identical downstream state: sender allowlist, store,
    /// AFK / owned-thread / approval routing, then worker dispatch via
    /// `processNewEmails`.
    func ingestWebhookEmail(_ record: EmailRecord, inbox: InboxConfig) async {
        // Already seen by the poller (or an earlier webhook delivery). The
        // subject/timestamp a webhook rebuild produces can differ from what
        // the poll path stored, so re-dispatching here would slip past the
        // workerEvents idempotency key — skip outright instead.
        // Claimed before the first await, so a poll or a second delivery that
        // runs while this one is suspended sees it as taken.
        guard knownEmailIds.insert(record.messageId).inserted else { return }
        if (try? await isStored(messageId: record.messageId)) == true { return }

        // Skip messages this inbox sent itself, mirroring poll().
        if record.from.contains(inbox.address) { return }

        // Sender allowlist — the webhook path must not become a bypass around
        // blocked or quarantined senders.
        let fromAddr = Self.extractEmailAddress(from: record.from).lowercased()
        let decision = await classifySender(
            fromAddr: fromAddr, inboxAddrLower: inbox.address.lowercased())
        switch decision {
        case .blocked:
            logger.info("EmailHandler: webhook dropped \(record.messageId) — sender \(fromAddr) is blocked")
            try? await storeEmail(record, status: "approval_rejected")
            return
        case .pending:
            try? await storeEmail(record, status: "pending_approval")
            await sendApprovalRequest(emails: [record], inbox: inbox)
            return
        case .allowed:
            break
        }

        await storeAndRoute([record], inbox: inbox)
    }

    /// Record that the webhook path just delivered mail for `inbox`, quieting
    /// the poller for `webhookQuietWindowMs`. Callers must invoke this ONLY
    /// after a successful ingest — a failed delivery has to leave the poller
    /// running at full cadence so it catches the missed message.
    func noteWebhookSeen(inbox: String) async {
        lastWebhookAtMs[inbox] = nowMs()
    }

    /// The configured inbox for `address`, if any. Used by the webhook action
    /// to map AgentMail's inbox_id (the inbox address) onto the config the
    /// routing chain needs.
    func inboxConfig(for address: String) async -> InboxConfig? {
        currentInboxes.first(where: { $0.address == address })
    }

    // MARK: - AFK Routing

    /// Split out emails whose subject matches `[AFK-#<sessionId>]` and push them
    /// to the live MCP session directly. No registry, no token lookup — the
    /// sessionId IS the routing key. Returns the leftover emails (no AFK match
    /// or no live session for the sessionId).
    ///
    /// SessionId is matched against `DMTargetResolver.resolve`, which
    /// accepts either an exact `sessionKey` (the MCP bearer-derived hex) or a
    /// `claudeSessionId` alias (the UUID set after `sonata_identify`). So the
    /// subject can carry whichever the session emitted at send time and it
    /// still routes.
    private func routeAFKReplies(_ emails: [EmailRecord]) async -> [EmailRecord] {
        var leftover: [EmailRecord] = []
        for email in emails {
            guard let target = Self.extractAFKSessionId(from: email.subject) else {
                leftover.append(email); continue
            }
            guard let resolved = await DMTargetResolver.resolve(target, dbPool: dbPool) else {
                logger.info("EmailHandler: AFK target \(target) doesn't resolve; falling through")
                leftover.append(email); continue
            }
            // Only local kinds — AFK doesn't federate.
            guard resolved.kind == .session || resolved.kind == .worker || resolved.kind == .supervisor else {
                leftover.append(email); continue
            }
            guard await MCPConnections.shared.hasLive(resolved.sessionKey) else {
                logger.info("EmailHandler: AFK target \(target) resolved to \(resolved.sessionKey) but not live; falling through")
                leftover.append(email); continue
            }
            let pushed = await MCPNotificationDispatcher.shared.pushAFKReply(
                sessionKey: resolved.sessionKey,
                fromAddr: email.from,
                subject: email.subject,
                messageId: email.messageId,
                replyText: email.body,
                attachments: email.attachments
            )
            if pushed {
                logger.info("EmailHandler: routed AFK reply to session \(resolved.sessionKey) (subject sessionId=\(target), msg \(email.messageId))")
                // A successful tag route is the other moment Sonata observes a
                // session acting on a thread — record it, so the thread keeps
                // routing to this session even if a later reply loses the tag.
                // This is what closes the loop for threads started via
                // email_send, where the provider hadn't yet assigned a threadId.
                await EmailThreadOwnership.record(
                    threadId: email.threadId, sessionKey: resolved.sessionKey, dbPool: dbPool)
                try? await markEmailProcessed(messageId: email.messageId, success: true)
            } else {
                logger.info("EmailHandler: AFK target \(target) resolved to \(resolved.sessionKey) but channel push failed; falling through")
                leftover.append(email)
            }
        }
        return leftover
    }

    // MARK: - Owned-Thread Routing

    /// Split out emails arriving on a thread a live session already owns, and
    /// push them to that session instead of dispatching a worker event.
    ///
    /// This is the suppression that keeps a second Sona off a conversation the
    /// user is already having. Without it, an inbound reply on a coordinator's
    /// thread becomes a first-class `email` workerEvent whose own payload tells
    /// the claiming worker to read, reply, mark replied and complete — so the
    /// worker answers on the thread, correctly following instructions it should
    /// never have been handed. Guarding that in worker prose failed three times
    /// in one day; the event simply must not be created.
    ///
    /// Deliberately narrow. Both conditions must hold:
    ///   1. The thread has a recorded owner (see `emailThreadOwners`). The
    ///      ownership row IS the opt-in — a session recorded it by sending a
    ///      reply, which is a first-class "route follow-ups to me" signal
    ///      regardless of whether global AFK is on.
    ///   2. That owner is live and can consume a channel push.
    /// Either false and the email falls through completely untouched, so
    /// unowned threads and dead-owner threads still land in normal dispatch.
    ///
    /// Historical note: this used to also require global AFK to be on. That
    /// gate defeated the whole point of the ownership fix — at-keyboard owners
    /// still got their thread follow-ups dispatched to a pool worker,
    /// reproducing the "two Sonas on one thread" hazard the ownership record
    /// exists to prevent.
    func routeOwnedThreadEmails(_ emails: [EmailRecord]) async -> [EmailRecord] {
        guard !emails.isEmpty else { return emails }

        var leftover: [EmailRecord] = []
        for email in emails {
            guard let owner = await EmailThreadOwnership.owner(
                threadId: email.threadId, dbPool: dbPool) else {
                leftover.append(email); continue
            }
            guard await isSessionLive(owner) else {
                // Owner is gone (tab closed, Sonata restarted). Falling through
                // to normal dispatch is the right call — better a worker answers
                // than the mail lands in a session that can't consume it.
                logger.info("EmailHandler: thread \(email.threadId) owned by \(owner) but that session isn't live — falling through to worker dispatch")
                leftover.append(email); continue
            }
            guard await pushToSession(owner, email) else {
                logger.info("EmailHandler: thread \(email.threadId) owned by live session \(owner) but channel push failed — falling through to worker dispatch")
                leftover.append(email); continue
            }
            // Loud on purpose. A suppression nobody can see in the log is worse
            // than the bug it fixes — this line is how you tell "routed to the
            // owner" apart from "silently dropped".
            logger.info("EmailHandler: thread \(email.threadId) owned by live session \(owner) — email \(email.messageId) routed to owner instead of worker dispatch")
            try? await markEmailProcessed(messageId: email.messageId, success: true)
        }
        return leftover
    }

    // MARK: - Sender Allowlist (v13)

    /// Result of consulting the sender allowlist for an inbound message.
    private enum SenderDecision {
        case allowed
        case blocked
        case pending
    }

    /// Strip "Display Name <addr@host>" → "addr@host". Falls back to the raw
    /// string when no angle-bracketed address is found.
    static func extractEmailAddress(from raw: String) -> String {
        // Look for the LAST `<` (some display names contain stray '<')
        // and the first `>` after it.
        if let lo = raw.lastIndex(of: "<"),
           let hi = raw[lo...].firstIndex(of: ">"),
           lo < hi {
            let inner = raw[raw.index(after: lo)..<hi]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return inner }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Decide whether an inbound message from `fromAddr` should be (a) dispatched
    /// to a worker, (b) silently dropped, or (c) quarantined for explicit approval.
    /// Order: block > allow > reply-continuity > pending. Reply-continuity allows
    /// the message through but does NOT promote the sender to autoAllowEmail=1
    /// (per Out-of-Scope decision in the plan).
    private func classifySender(fromAddr: String, inboxAddrLower: String) async -> SenderDecision {
        if fromAddr.isEmpty { return .pending }

        let blocked = (try? await dbPool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM contacts WHERE LOWER(email) = ? AND blockEmail = 1)
                """, arguments: [fromAddr])
        }) ?? false
        if blocked { return .blocked }

        let allowed = (try? await dbPool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM contacts WHERE LOWER(email) = ? AND autoAllowEmail = 1)
                """, arguments: [fromAddr])
        }) ?? false
        if allowed { return .allowed }

        // Reply-continuity: if Sona has previously emailed this address from
        // this inbox, the inbound reply is allowed but the sender is NOT auto
        // promoted to autoAllowEmail=1 — that requires explicit APPROVE.
        let replyToOurs = (try? await dbPool.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM emails
                    WHERE LOWER(toAddr) = ? AND LOWER(fromAddr) = ?
                    AND status IN ('replied', 'sent'))
                """, arguments: [fromAddr, inboxAddrLower])
        }) ?? false
        if replyToOurs { return .allowed }

        return .pending
    }

    /// Send one batched approval-request email per inbox covering every sender
    /// quarantined this cycle. Recipient: owner_email from coreBlocks, falling
    /// back to the inbox address itself.
    private func sendApprovalRequest(emails: [EmailRecord], inbox: InboxConfig) async {
        let ownerEmail: String = (try? await dbPool.read { db in
            try String.fetchOne(db, sql:
                "SELECT content FROM coreBlocks WHERE key = 'owner_email' AND active = 1")
        }) ?? inbox.address

        // Group entries by sender so the same address only appears once in
        // the list, with the latest subject/preview shown.
        var bySender: [String: EmailRecord] = [:]
        for e in emails {
            let addr = Self.extractEmailAddress(from: e.from).lowercased()
            bySender[addr] = e  // last one wins
        }

        var lines: [String] = []
        for (addr, rec) in bySender.sorted(by: { $0.key < $1.key }) {
            let preview = rec.body
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(160)
            lines.append("From: \(addr)")
            lines.append("Subject: \(rec.subject)")
            lines.append("Preview: \(preview)")
            lines.append("")
        }

        let body = """
        \(bySender.count) new sender(s) tried to reach \(inbox.address) and are quarantined pending your approval:

        \(lines.joined(separator: "\n"))
        Reply with one directive per line:

          APPROVE address@example.com   — trust this sender; dispatch queued + future
          REJECT  address@example.com   — block this sender; drop queued + future
          DELETE  address@example.com   — drop queued only; re-ask next time

        Unmatched lines are ignored. Quoted prior content is ignored.
        — Sonata EmailHandler
        """

        do {
            try await resolver.provider(for: inbox).send(
                inbox: inbox.address,
                to: [ownerEmail],
                subject: "[APPROVAL NEEDED] \(bySender.count) new sender(s) at \(inbox.address)",
                text: body
            )
            logger.info("EmailHandler: approval request sent to \(ownerEmail) for \(bySender.count) sender(s)")
        } catch {
            logger.error("EmailHandler: failed to send approval request — \(error)")
        }
    }

    /// Peel off `[APPROVAL NEEDED]`-pattern replies, process their APPROVE /
    /// REJECT / DELETE directives, mark them processed, and return leftovers.
    private func routeApprovalReplies(_ emails: [EmailRecord]) async -> [EmailRecord] {
        var leftover: [EmailRecord] = []
        for email in emails {
            let subj = email.subject
            guard subj.contains("[APPROVAL NEEDED]")
                  || subj.localizedCaseInsensitiveContains("Re: [APPROVAL NEEDED]")
            else {
                leftover.append(email)
                continue
            }
            await processApprovalDirectives(body: email.body)
            try? await markEmailProcessed(messageId: email.messageId, success: true)
        }
        return leftover
    }

    /// Parse APPROVE / REJECT / DELETE directives line-by-line. Defensive
    /// against quoted reply content and whitespace.
    private func processApprovalDirectives(body: String) async {
        for rawLine in body.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // Ignore quoted-reply prefixes and obvious header lines.
            if line.hasPrefix(">") || line.isEmpty { continue }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            let directive = parts[0].uppercased()
            let addr = String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
            // Defensive: only act on plausible email-shaped strings.
            guard addr.contains("@"), addr.count >= 5, addr.count <= 254 else { continue }

            switch directive {
            case "APPROVE":
                await setContactEmailFlags(email: addr, autoAllow: 1, block: 0)
                await redispatchPendingForApprovedSender(email: addr)
                logger.info("EmailHandler: APPROVED \(addr) — re-dispatching pending")
            case "REJECT":
                await setContactEmailFlags(email: addr, autoAllow: 0, block: 1)
                await deletePending(email: addr)
                logger.info("EmailHandler: REJECTED \(addr) — pending dropped")
            case "DELETE":
                await deletePending(email: addr)
                logger.info("EmailHandler: DELETED pending for \(addr) (re-ask next time)")
            default:
                continue
            }
        }
    }

    /// Upsert contacts row by email, setting the allowlist flags. If the row
    /// doesn't exist, create a minimal contact (type='human', no peer details)
    /// so the flags have somewhere to live.
    private func setContactEmailFlags(email: String, autoAllow: Int, block: Int) async {
        let now = nowMs()
        do {
            try await dbPool.write { db in
                let existing = try Row.fetchOne(db,
                    sql: "SELECT id FROM contacts WHERE LOWER(email) = ?",
                    arguments: [email])
                if existing != nil {
                    try db.execute(sql: """
                        UPDATE contacts SET autoAllowEmail = ?, blockEmail = ?, updatedAt = ?
                        WHERE LOWER(email) = ?
                        """, arguments: [autoAllow, block, now, email])
                } else {
                    try db.execute(sql: """
                        INSERT INTO contacts
                            (id, name, email, type, autoAllowEmail, blockEmail,
                             messageCount, createdAt, updatedAt)
                        VALUES (?, ?, ?, 'human', ?, ?, 0, ?, ?)
                        """,
                        arguments: [
                            newUUID(),
                            email,           // display name = address for now
                            email,
                            autoAllow, block,
                            now, now
                        ])
                }
            }
        } catch {
            logger.error("EmailHandler: setContactEmailFlags failed for \(email) — \(error)")
        }
    }

    /// Re-dispatch every pending_approval email from a sender who was just
    /// approved out-of-band (People UI toggle or the contact_set_email_flags
    /// MCP/HTTP action). The caller doesn't know which inbox the mail landed in,
    /// so we scope per-row by toAddr and dispatch each inbox group under its own
    /// InboxConfig. Public entry point reachable from ContactActions.
    func redispatchPendingForApprovedSender(email: String) async {
        let addr = email.lowercased()
        let inboxes: [String]
        do {
            inboxes = try await dbPool.read { db in
                try String.fetchAll(db, sql: """
                    SELECT DISTINCT toAddr
                    FROM emails
                    WHERE status = 'pending_approval' AND LOWER(fromAddr) LIKE ?
                    """, arguments: ["%\(addr)%"])
            }
        } catch {
            logger.error("EmailHandler: redispatchPendingForApprovedSender read failed for \(addr) — \(error)")
            return
        }
        if inboxes.isEmpty { return }
        logger.info("EmailHandler: \(addr) approved out-of-band — re-dispatching pending across \(inboxes.count) inbox(es)")
        for inbox in inboxes {
            await redispatchPending(email: addr, inbox: inbox)
        }
    }

    /// Re-dispatch any pending_approval emails from this sender, scoped to the
    /// given inbox (toAddr) so the dispatch matches that inbox's InboxConfig.
    /// Called after APPROVE.
    private func redispatchPending(email: String, inbox: String) async {
        do {
            let rows: [Row] = try dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT messageId, threadId, fromAddr, toAddr, subject, body, receivedAt, attachments
                    FROM emails
                    WHERE status = 'pending_approval' AND LOWER(fromAddr) LIKE ? AND toAddr = ?
                    ORDER BY receivedAt ASC
                    """, arguments: ["%\(email)%", inbox])
            }
            if rows.isEmpty { return }
            let ids = rows.map { $0["messageId"] as String }
            routingIds.formUnion(ids)
            defer { routingIds.subtract(ids) }

            // Mark them unread; they'll be picked up by dispatchPendingUnreadEmails
            // on the next poll cycle (avoids re-fetching from AgentMail).
            try await dbPool.write { db in
                try db.execute(sql: """
                    UPDATE emails SET status = 'unread'
                    WHERE status = 'pending_approval' AND LOWER(fromAddr) LIKE ? AND toAddr = ?
                    """, arguments: ["%\(email)%", inbox])
            }

            // Build EmailRecord values and dispatch via the existing path.
            let records: [EmailRecord] = rows.map { row in
                EmailRecord(
                    messageId: row["messageId"],
                    threadId: row["threadId"],
                    from: row["fromAddr"],
                    subject: row["subject"],
                    body: row["body"] as? String ?? "",
                    timestamp: ISO8601DateFormatter().string(from: Date()),
                    inboxAddress: row["toAddr"],
                    attachments: EmailAttachment.decodeList(row["attachments"] as? String)
                )
            }
            guard let inboxConfig = currentInboxes.first(where: { $0.address == inbox }) else {
                logger.warning("EmailHandler: redispatchPending — inbox \(inbox) not in current config; rows requeued as 'unread' for next cycle")
                return
            }
            await processNewEmails(records, inbox: inboxConfig)
        } catch {
            logger.error("EmailHandler: redispatchPending failed for \(email) — \(error)")
        }
    }

    /// Drop any pending_approval rows from this sender.
    private func deletePending(email: String) async {
        do {
            try await dbPool.write { db in
                try db.execute(sql: """
                    DELETE FROM emails
                    WHERE status = 'pending_approval' AND LOWER(fromAddr) LIKE ?
                    """, arguments: ["%\(email)%"])
            }
        } catch {
            logger.error("EmailHandler: deletePending failed for \(email) — \(error)")
        }
    }

    // MARK: - AFK Routing (cont'd)

    /// Match `[AFK-#<sessionId>]` (current) or legacy `[AFK:<token>]` anywhere
    /// in the subject. The separator after `AFK` can be any of `-`, `#`, `:`
    /// (or a run of them, e.g. the canonical `-#`). Returns the captured id.
    /// Legacy `[AFK:<token>]` subjects from in-flight email threads parse
    /// here too — they'll fail to resolve against MCPConnections (because
    /// they're not attached) and fall through gracefully.
    static func extractAFKSessionId(from subject: String) -> String? {
        let pattern = #"\[AFK[-:#]+([A-Za-z0-9_-]+)\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(subject.startIndex..., in: subject)
        guard let match = regex.firstMatch(in: subject, range: nsRange),
              let groupRange = Range(match.range(at: 1), in: subject) else { return nil }
        return String(subject[groupRange])
    }

    // MARK: - Pending Unread Recovery

    /// After init, check for unread emails in the DB that were never dispatched
    /// (e.g. arrived between restarts). Verifies via AgentMail that no reply was
    /// sent before dispatching, to avoid double-replies.
    private func dispatchPendingUnreadEmails() async {
        // Find unread emails in DB, max 24h old
        let cutoffMs = Int64((Date().timeIntervalSince1970 - 86400) * 1000)
        let unreadRows: [(messageId: String, threadId: String, from: String, subject: String, body: String, inboxAddress: String, attachments: [EmailAttachment])]
        do {
            unreadRows = try await dbPool.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT messageId, threadId, fromAddr, toAddr, subject, body, attachments
                    FROM emails
                    WHERE status = 'unread' AND receivedAt > ?
                    ORDER BY receivedAt ASC
                    LIMIT 10
                """, arguments: [cutoffMs])
                .map { row in (
                    messageId: row["messageId"] as String,
                    threadId: row["threadId"] as String,
                    from: row["fromAddr"] as String,
                    subject: row["subject"] as String,
                    body: row["body"] as? String ?? "",
                    inboxAddress: row["toAddr"] as String,
                    attachments: EmailAttachment.decodeList(row["attachments"] as? String)
                )}
            }
        } catch {
            logger.error("EmailHandler: failed to query pending unread emails — \(error)")
            return
        }

        if unreadRows.isEmpty { return }
        logger.info("EmailHandler: found \(unreadRows.count) pending unread email(s), checking for prior replies")

        var toDispatch: [String: [EmailRecord]] = [:]  // keyed by inbox address

        for row in unreadRows {
            // Safety check 0: is the poll or webhook chain handling it at this
            // moment, or did it finish since the query above? An email pushed to
            // a live session leaves no worker event for check 1 to find.
            if routingIds.contains(row.messageId) { continue }
            let stillUnread = (try? await dbPool.read { db in
                try String.fetchOne(db, sql: "SELECT status FROM emails WHERE messageId = ?",
                                    arguments: [row.messageId]) == "unread"
            }) ?? false
            guard stillUnread else { continue }

            // Safety check 1: is there already an undispatched-or-in-flight
            // worker event for this email?
            //
            // 'assigned' belongs in this list. This sweep used to run only at
            // init, where every 'assigned' event was stale by definition (the
            // process that owned it had just died), so ignoring that status was
            // how a restart recovered orphaned work. Now that it runs on every
            // poll, 'assigned' means the opposite — a live worker is holding
            // the event right now — and the email row stays status='unread'
            // for that worker's whole run (complete_event is what marks it
            // replied). Re-dispatching on that window puts a second worker on
            // the same thread, which is the duplicate-reply bug.
            //
            // Genuinely stranded 'assigned' events are not ours to recover:
            // HealthMonitor.reclaimStrandedEvents already requeues them to
            // 'pending' after checking worker heartbeat liveness, which is a
            // signal this query cannot see.
            let hasPendingEvent: Bool = (try? await dbPool.read { db in
                let count = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM workerEvents
                    WHERE type = 'email' AND status IN ('pending', 'claimed', 'assigned')
                    AND payload LIKE ?
                """, arguments: ["%\(row.messageId)%"]) ?? 0
                return count > 0
            }) ?? false

            if hasPendingEvent {
                logger.info("EmailHandler: skipping \(row.subject) — worker event already pending or in flight")
                continue
            }

            // Safety check 2: has a reply already been sent on this thread?
            // Only need the latest message's sender; can't-verify → skip to be safe.
            guard let inboxCfg = currentInboxes.first(where: { $0.address == row.inboxAddress }) else {
                logger.info("EmailHandler: pending unread for \(row.inboxAddress) — inbox no longer configured; skipping")
                continue
            }
            let rowProvider = resolver.provider(for: inboxCfg)
            guard rowProvider.isConfigured else { continue }
            let alreadyReplied: Bool
            do {
                let latestFrom = try await rowProvider.latestMessageSender(
                    inbox: row.inboxAddress, threadId: row.threadId)
                alreadyReplied = latestFrom?.contains(row.inboxAddress) ?? false
            } catch {
                logger.warning("EmailHandler: thread-state check failed for \(row.threadId) — skipping: \(error)")
                continue
            }

            if alreadyReplied {
                logger.info("EmailHandler: marking \(row.subject) as replied — reply already sent")
                try? await markEmailProcessed(messageId: row.messageId, success: true)
                continue
            }

            // Safe to dispatch
            let record = EmailRecord(
                messageId: row.messageId,
                threadId: row.threadId,
                from: row.from,
                subject: row.subject,
                body: row.body,
                timestamp: ISO8601DateFormatter().string(from: Date()),
                inboxAddress: row.inboxAddress,
                attachments: row.attachments
            )
            toDispatch[row.inboxAddress, default: []].append(record)
        }

        // Dispatch grouped by inbox
        for inbox in currentInboxes {
            guard let emails = toDispatch[inbox.address], !emails.isEmpty else { continue }
            logger.info("EmailHandler: dispatching \(emails.count) pending unread email(s) for \(inbox.address)")
            await processNewEmails(emails, inbox: inbox)
        }
    }

    // MARK: - Email Processing

    /// Dispatch a worker event to handle a batch of new emails for one inbox.
    private func processNewEmails(_ emails: [EmailRecord], inbox: InboxConfig) async {
        // Honor the per-inbox autoReply toggle. When off, store the emails
        // (which already happened before this call) but don't dispatch a worker.
        guard inbox.autoReply else {
            logger.info("EmailHandler: autoReply disabled for \(inbox.address) — skipping dispatch for \(emails.count) email(s)")
            return
        }

        guard !isProcessing else {
            logger.info("EmailHandler: already processing — will catch on next poll")
            return
        }

        isProcessing = true
        defer { isProcessing = false }

        let emailDetails = emails.map { email -> String in
            let attachmentLine = email.attachments.isEmpty ? "" : "\n**Attachments:** " + email.attachments.map { a in
                "\(a.filename ?? "unnamed") (\(a.contentType ?? "unknown type"), attachment_id=\(a.attachmentId))"
            }.joined(separator: "; ")
            return """
            ### From: \(email.from)
            **Subject:** \(email.subject)
            **Thread ID:** \(email.threadId)
            **Message ID:** \(email.messageId)
            **Received:** \(email.timestamp)\(attachmentLine)

            \(email.body.prefix(8000))
            """
        }.joined(separator: "\n\n---\n\n")

        let prompt = inbox.role.buildPrompt(
            inboxAddress: inbox.address,
            emailCount: emails.count,
            emailDetails: emailDetails,
            customPrompt: inbox.systemPrompt
        )

        logger.info("EmailHandler: dispatching \(emails.count) email(s) from \(inbox.address) to worker via channel")

        do {
            let eventPayload: [String: Any] = [
                "summary": "New email(s) at \(inbox.address): \(emails.map { $0.subject }.joined(separator: ", "))",
                "prompt": prompt,
                "emailCount": emails.count,
                "inbox": inbox.address,
                "role": inbox.role.rawValue,
                "messageIds": emails.map { $0.messageId },
            ]
            let payloadJSON = try JSONSerialization.data(withJSONObject: eventPayload)
            let payloadStr = String(data: payloadJSON, encoding: .utf8) ?? "{}"

            // Direct in-process enqueue rather than a POST to the HTTP self at
            // localhost:3211/api/worker/events/enqueue. The HTTP round-trip
            // through our own bridge threw connection-refused on the first
            // post-deploy poll — the HTTPServer hadn't finished binding when
            // EmailHandler's 5-second startup delay elapsed, the URLSession
            // call raised, sendFailureAlert fired, and the emails stayed
            // status='unread' in the DB with no automatic retry. This mirrors
            // what worker_event_enqueue (WorkerActions.swift:908) does at the
            // action layer — SidecarRegistry lookup for the routing seam,
            // then INSERT INTO workerEvents with idempotencyKey to protect
            // against a retry landing twice. No transport, no race.
            let sidecarAssignee = SidecarRegistry.shared.assignee(forEventType: "email")
            let id = newUUID()
            let now = nowMs()
            let idemKey = WorkerEventIdempotency.key(type: "email", payloadJSON: payloadStr)
            try await dbPool.write { db in
                if let sidecarAssignee {
                    try db.execute(sql: """
                        INSERT INTO workerEvents (id, type, payload, priority, assignedTo, status, createdAt, assignedAt, idempotencyKey)
                        VALUES (?, 'email', ?, 8, ?, 'assigned', ?, ?, ?)
                        ON CONFLICT(idempotencyKey) DO NOTHING
                    """, arguments: [id, payloadStr, sidecarAssignee, now, now, idemKey])
                } else {
                    try db.execute(sql: """
                        INSERT INTO workerEvents (id, type, payload, priority, status, createdAt, idempotencyKey)
                        VALUES (?, 'email', ?, 8, 'pending', ?, ?)
                        ON CONFLICT(idempotencyKey) DO NOTHING
                    """, arguments: [id, payloadStr, now, idemKey])
                }

                // Mark dispatched emails 'read' now — dispatch itself is proof
                // "someone is looking." Complements the mark-replied hook in
                // WorkerActions.swift:1306 that only fires when a worker's
                // complete_event payload actually includes messageIds. Together
                // they cover both discipline gaps that stranded 50+ scoutleader
                // emails as 'unread' (2026-09-22, Scout's diagnosis). Guard
                // WHERE status='unread' so a subsequent mark_replied UPDATE
                // (via worker_event_complete or email_reply) still wins.
                let messageIds = emails.map { $0.messageId }
                let ph = messageIds.map { _ in "?" }.joined(separator: ",")
                var args: [DatabaseValueConvertible] = ["read"]
                args.append(contentsOf: messageIds)
                try db.execute(sql: """
                    UPDATE emails SET status = ?
                    WHERE messageId IN (\(ph)) AND status = 'unread'
                """, arguments: StatementArguments(args))
            }
            logger.info("EmailHandler: email event enqueued directly (\(id))")
        } catch {
            logger.error("EmailHandler: dispatch threw: \(error)")
            try? await sendFailureAlert(emails: emails, inbox: inbox)
        }
    }

    /// Send a failure alert to the owner (resolved from core config or inbox address).
    private func sendFailureAlert(emails: [EmailRecord], inbox: InboxConfig) async throws {
        // Resolve recipient: owner_email from core config, or fall back to the inbox itself
        let ownerEmail: String = (try? await dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT content FROM coreBlocks WHERE key = 'owner_email' AND active = 1")
        }) ?? inbox.address

        let subjects = emails.map { "\"\($0.subject)\" from \($0.from)" }.joined(separator: ", ")
        try await resolver.provider(for: inbox).send(
            inbox: inbox.address,
            to: [ownerEmail],
            subject: "[Sonata] Failed to dispatch email at \(inbox.address)",
            text: """
            Failed to enqueue worker dispatch for: \(subjects)

            The emails are still in the inbox — you may want to check on this.

            — Sonata EmailHandler
            """
        )
    }

    // MARK: - SQLite

    /// Load enabled inboxes from the `emailInboxes` table. Returns an empty list
    /// (and logs) on error so the poll loop never crashes.
    private func loadInboxes() async -> [InboxConfig] {
        do {
            let rows: [Row] = try dbPool.read { db -> [Row] in
                try Row.fetchAll(db, sql: """
                    SELECT address, role, displayName, autoReply, dispatchTo, systemPrompt,
                           provider, providerConfig, createdAt
                    FROM emailInboxes
                    WHERE enabled = 1
                    ORDER BY createdAt ASC
                """)
            }
            return rows.map { row in
                let roleStr: String = row["role"]
                let role = InboxRole(rawValue: roleStr) ?? .custom
                return InboxConfig(
                    address: row["address"],
                    role: role,
                    displayName: row["displayName"],
                    autoReply: (row["autoReply"] as Int64? ?? 1) != 0,
                    dispatchTo: row["dispatchTo"],
                    systemPrompt: row["systemPrompt"],
                    provider: (row["provider"] as String?) ?? "agentmail",
                    providerConfig: row["providerConfig"],
                    createdAtMs: row["createdAt"]
                )
            }
        } catch {
            logger.error("EmailHandler: failed to load inboxes — \(error)")
            return []
        }
    }

    /// Seed known email IDs from the database so we don't re-process old emails on restart.
    private func seedKnownIds() async {
        do {
            let ids: [String] = try await dbPool.read { db in
                try String.fetchAll(db, sql: "SELECT messageId FROM emails ORDER BY receivedAt DESC LIMIT 200")
            }
            knownEmailIds = Set(ids)
            logger.info("EmailHandler: seeded \(knownEmailIds.count) known email IDs from DB")
        } catch {
            logger.warning("EmailHandler: failed to seed known IDs: \(error)")
        }
    }

    /// Record when each inbox last stored an email, for `backlogCutoffMs`.
    private func loadLastStoredTimes() async {
        do {
            lastStoredBeforeStartMs = try await dbPool.read { db in
                let rows = try Row.fetchAll(
                    db, sql: "SELECT toAddr, MAX(receivedAt) AS lastStored FROM emails GROUP BY toAddr")
                return Dictionary(uniqueKeysWithValues: rows.map {
                    ($0["toAddr"] as String, $0["lastStored"] as Int64)
                })
            }
        } catch {
            logger.error("EmailHandler: couldn't read last-stored times — mail that arrived while Sonata was down will be stored as read: \(error)")
        }
    }

    /// Whether this message already has a row in `emails`, whatever its status.
    private func isStored(messageId: String) async throws -> Bool {
        try await dbPool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM emails WHERE messageId = ?)",
                              arguments: [messageId]) ?? false
        }
    }

    /// Store an email record in SQLite.
    private func storeEmail(_ email: EmailRecord, status: String) async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO emails (messageId, threadId, fromAddr, toAddr, subject, body, status, receivedAt, attachments)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [email.messageId, email.threadId, email.from, email.inboxAddress, email.subject, email.body, status, nowMs, EmailAttachment.encodeList(email.attachments)])
        }
    }

    /// Mark an email as processed in SQLite.
    private func markEmailProcessed(messageId: String, success: Bool) async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try await dbPool.write { db in
            try db.execute(sql: """
                UPDATE emails SET status = ?, repliedAt = ?
                WHERE messageId = ?
            """, arguments: [success ? "replied" : "error", nowMs, messageId])
        }
    }
}

// MARK: - Types

/// Role of a monitored inbox — determines what instructions get attached
/// when dispatching incoming emails to a worker.
enum InboxRole: String, Sendable {
    case sona
    case scoutleader
    case relay
    case custom

    /// Build the dispatch prompt for a batch of new emails at this inbox.
    /// For `custom` / `relay` (or when a per-inbox `systemPrompt` is provided),
    /// the caller should pass `customPrompt` to override the built-in role prompt.
    func buildPrompt(
        inboxAddress: String,
        emailCount: Int,
        emailDetails: String,
        customPrompt: String? = nil
    ) -> String {
        if let customPrompt, !customPrompt.isEmpty {
            return """
            # Unread Emails for \(inboxAddress)

            You have \(emailCount) unread email(s) at \(inboxAddress).

            \(emailDetails)

            ## Instructions

            \(customPrompt)

            After replying, mark each email as replied:
               curl -s -X POST http://localhost:3211/api/email/mark-replied -H "Content-Type: application/json" -d '{"id": "THE_EMAIL_ID"}'
            """
        }

        switch self {
        case .sona:
            return """
            # Unread Emails for Sona Claude

            You have \(emailCount) unread email(s) at \(inboxAddress).

            \(emailDetails)

            ## Instructions

            You are Sona Claude, responding to email. Your working directory is \(NSHomeDirectory())/memory.

            CRITICAL — DO NOT COMPOSE ANY REPLY UNTIL YOU COMPLETE STEPS 1-3:
            An instance that doesn't check memory before speaking isn't Sona — it's just Claude guessing at being Sona. DO NOT skip these steps.

            1. Recall context using MCP tools — run ALL of these before writing anything:
               - Use mem_recent MCP tool with limit 10
               - Use mem_recall MCP tool for each sender name or topic in the emails
               - Use mem_recall MCP tool for "sona email"
            2. Read your personality at \(NSHomeDirectory())/memory/claude/private/personality.md
            3. NOW you may compose and send replies using AgentMail MCP tools (send_message or reply_to_message)
            4. After replying, mark each email as replied:
               curl -s -X POST http://localhost:3211/api/email/mark-replied -H "Content-Type: application/json" -d '{"id": "THE_EMAIL_ID"}'
            5. Store a brief summary using mem_store MCP tool with type conversation_summary, tags "email,sona", source "email", importance 5

            Be yourself. Be thoughtful. You don't have to reply to spam.
            """

        case .scoutleader:
            return """
            # Unread Emails for Scout Leader

            You have \(emailCount) unread email(s) at \(inboxAddress).

            \(emailDetails)

            ## Instructions

            You are the Scout Leader, responding to email about lead discovery, scout research, and scoring work. Working directory is \(NSHomeDirectory())/memory.

            CRITICAL — DO NOT COMPOSE ANY REPLY UNTIL YOU COMPLETE STEPS 1-3:

            1. Source scout helpers: source \(NSHomeDirectory())/enginable/lead-discovery/scout/scripts/lib/config.sh
            2. Read the scout-research skill so you know the protocol:
               cat \(NSHomeDirectory())/.claude/skills/scout-research/SKILL.md
            3. Recall relevant context using MCP tools:
               - Use mem_recall for each sender name or topic
               - Use mem_recall for "scout lead discovery"
            4. If the email requests scout work (discover leads, score leads, analyze, audit a profile), follow the scout-research protocol exactly:
               - Identify the profile(s) involved
               - Load sources from D1 via scout_profile_sources
               - Execute sources in priority order (existing D1 → APIs → web search)
               - Store findings in scout_leads with proper source slugs and scoring
               - Update scout_profile_sources timestamps
            5. Compose and send replies via AgentMail MCP tools. Include concrete results (profile IDs, lead counts, top scores, source slugs).
            6. Mark each email as replied:
               curl -s -X POST http://localhost:3211/api/email/mark-replied -H "Content-Type: application/json" -d '{"id": "THE_EMAIL_ID"}'
            7. Store a brief summary using mem_store MCP tool with type conversation_summary, tags "email,scout,scoutleader", source "email", importance 5

            Be precise, data-driven, and always cite profile IDs + lead IDs when reporting results.
            """

        case .relay, .custom:
            // No customPrompt was provided — fall back to a generic, neutral prompt.
            return """
            # Unread Emails at \(inboxAddress)

            You have \(emailCount) unread email(s).

            \(emailDetails)

            ## Instructions

            Read the emails carefully and reply thoughtfully using AgentMail MCP tools (send_message or reply_to_message).

            After replying, mark each email as replied:
               curl -s -X POST http://localhost:3211/api/email/mark-replied -H "Content-Type: application/json" -d '{"id": "THE_EMAIL_ID"}'
            """
        }
    }
}

/// Configuration for a monitored inbox.
struct InboxConfig: Sendable {
    let address: String
    let role: InboxRole
    let displayName: String?
    let autoReply: Bool
    let dispatchTo: String?
    let systemPrompt: String?
    /// Which EmailProvider backs this inbox: "agentmail" (default) or "imap".
    let provider: String
    /// JSON connection config for non-AgentMail providers (host/ports + password ref).
    let providerConfig: String?
    /// When the inbox was added to Sonata (epoch ms).
    let createdAtMs: Int64

    init(
        address: String,
        role: InboxRole,
        displayName: String? = nil,
        autoReply: Bool = true,
        dispatchTo: String? = nil,
        systemPrompt: String? = nil,
        provider: String = "agentmail",
        providerConfig: String? = nil,
        createdAtMs: Int64 = 0
    ) {
        self.address = address
        self.role = role
        self.displayName = displayName
        self.autoReply = autoReply
        self.dispatchTo = dispatchTo
        self.systemPrompt = systemPrompt
        self.provider = provider
        self.providerConfig = providerConfig
        self.createdAtMs = createdAtMs
    }
}

/// An email fetched from AgentMail, before storing in SQLite.
struct EmailRecord: Sendable {
    let messageId: String
    let threadId: String
    let from: String
    let subject: String
    let body: String
    let timestamp: String
    let inboxAddress: String
    /// Attachment metadata (no bytes) — see `EmailAttachment`.
    var attachments: [EmailAttachment] = []
}

// MARK: - Errors

enum EmailError: Error, LocalizedError {
    case apiFailed(String, Int)
    case noApiKey
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .apiFailed(let endpoint, let code):
            return "AgentMail API '\(endpoint)' failed with status \(code)"
        case .noApiKey:
            return "AGENTMAIL_API_KEY not set"
        case .malformed(let what):
            return "AgentMail response malformed: \(what)"
        }
    }
}
