import GRDB
import Foundation

// MARK: - Schema Creation

func createSchema(in db: Database) throws {

    // MARK: memories
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS memories (
            id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            content        TEXT NOT NULL,
            type           TEXT NOT NULL,
            tags           TEXT NOT NULL DEFAULT '[]',
            source         TEXT,
            importance     REAL NOT NULL DEFAULT 5,
            l0             TEXT,
            l1             TEXT,
            accessCount    INTEGER,
            lastAccessedAt INTEGER,
            status         TEXT,
            supersededBy   TEXT,
            revisionOf     TEXT,
            revisionNote   TEXT,
            validFrom      INTEGER,
            validUntil     INTEGER,
            project        TEXT,
            topic          TEXT,
            createdAt      INTEGER NOT NULL,
            updatedAt      INTEGER NOT NULL
        )
    """)

    try db.execute(sql: """
        CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts
        USING fts5(content, content='memories', content_rowid='rowid')
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_type        ON memories(type)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_source      ON memories(source)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_importance  ON memories(importance)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_createdAt   ON memories(createdAt)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_updatedAt   ON memories(updatedAt)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_accessCount ON memories(accessCount)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_status      ON memories(status)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_validity    ON memories(validFrom, validUntil)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_project     ON memories(project)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memories_by_project_topic ON memories(project, topic)")

    // FTS triggers for memories
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS memories_ai AFTER INSERT ON memories BEGIN
            INSERT INTO memories_fts(rowid, content) VALUES (new.rowid, new.content);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS memories_ad AFTER DELETE ON memories BEGIN
            INSERT INTO memories_fts(memories_fts, rowid, content) VALUES ('delete', old.rowid, old.content);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS memories_au AFTER UPDATE ON memories BEGIN
            INSERT INTO memories_fts(memories_fts, rowid, content) VALUES ('delete', old.rowid, old.content);
            INSERT INTO memories_fts(rowid, content) VALUES (new.rowid, new.content);
        END
    """)

    // MARK: entities
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS entities (
            id                 TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            name               TEXT NOT NULL,
            type               TEXT NOT NULL,
            description        TEXT NOT NULL,
            attributes         TEXT,
            referenceCount     INTEGER NOT NULL DEFAULT 0,
            lastReferencedAt   INTEGER,
            createdAt          INTEGER NOT NULL,
            updatedAt          INTEGER NOT NULL
        )
    """)

    try db.execute(sql: """
        CREATE VIRTUAL TABLE IF NOT EXISTS entities_fts
        USING fts5(name, description, type UNINDEXED, content='entities', content_rowid='rowid')
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS entities_by_name       ON entities(name)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS entities_by_type       ON entities(type)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS entities_by_references ON entities(referenceCount)")

    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS entities_ai AFTER INSERT ON entities BEGIN
            INSERT INTO entities_fts(rowid, name, description, type) VALUES (new.rowid, new.name, new.description, new.type);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS entities_ad AFTER DELETE ON entities BEGIN
            INSERT INTO entities_fts(entities_fts, rowid, name, description, type) VALUES ('delete', old.rowid, old.name, old.description, old.type);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS entities_au AFTER UPDATE ON entities BEGIN
            INSERT INTO entities_fts(entities_fts, rowid, name, description, type) VALUES ('delete', old.rowid, old.name, old.description, old.type);
            INSERT INTO entities_fts(rowid, name, description, type) VALUES (new.rowid, new.name, new.description, new.type);
        END
    """)

    // MARK: emails
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS emails (
            id          TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            messageId   TEXT NOT NULL UNIQUE,
            threadId    TEXT NOT NULL,
            fromAddr    TEXT NOT NULL,
            toAddr      TEXT NOT NULL,
            subject     TEXT NOT NULL,
            body        TEXT NOT NULL,
            status      TEXT NOT NULL DEFAULT 'unread',
            receivedAt  INTEGER NOT NULL,
            repliedAt   INTEGER,
            attachments TEXT
        )
    """)

    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS emails_by_messageId ON emails(messageId)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS emails_by_status           ON emails(status)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS emails_by_receivedAt       ON emails(receivedAt)")

    // MARK: transcriptIndexState — ConversationIndexer's per-file bookkeeping
    // for the Meili `sessions` index. JSONL transcripts are append-only, so
    // lastOffset lets each sweep read only the new bytes of active sessions.
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS transcriptIndexState (
            path        TEXT PRIMARY KEY,
            sessionId   TEXT NOT NULL,
            lastSize    INTEGER NOT NULL,
            lastMtimeMs INTEGER NOT NULL,
            lastOffset  INTEGER NOT NULL,
            chunkCount  INTEGER NOT NULL,
            indexedAt   INTEGER NOT NULL
        )
    """)

    // MARK: calendarEvents
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS calendarEvents (
            id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            title          TEXT NOT NULL,
            description    TEXT,
            prompt         TEXT,
            scheduledAt    INTEGER NOT NULL,
            recurrence     TEXT,
            lastRunAt      INTEGER,
            lastRunStatus  TEXT,
            runCount       INTEGER NOT NULL DEFAULT 0,
            enabled        INTEGER NOT NULL DEFAULT 1,
            project        TEXT,
            workingDir     TEXT,
            model          TEXT,
            maxTurns       INTEGER,
            taskType       TEXT NOT NULL,
            createdAt      INTEGER NOT NULL,
            updatedAt      INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS calendarEvents_by_scheduledAt ON calendarEvents(enabled, scheduledAt)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS calendarEvents_by_taskType    ON calendarEvents(taskType)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS calendarEvents_by_project     ON calendarEvents(project)")

    // MARK: tasks
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS tasks (
            id                  TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            title               TEXT NOT NULL,
            description         TEXT,
            status              TEXT NOT NULL DEFAULT 'pending',
            priority            TEXT NOT NULL DEFAULT 'normal',
            prompt              TEXT,
            workingDir          TEXT,
            model               TEXT,
            maxTurns            INTEGER,
            project             TEXT,
            blockedBy           TEXT DEFAULT '[]',
            originalBlockedBy   TEXT DEFAULT '[]',
            parentTask          TEXT,
            source              TEXT NOT NULL,
            sourceRef           TEXT,
            result              TEXT,
            outputFiles         TEXT DEFAULT '[]',
            tags                TEXT NOT NULL DEFAULT '[]',
            assignedTo          TEXT,
            dueAt               INTEGER,
            startedAt           INTEGER,
            completedAt         INTEGER,
            retryCount          INTEGER NOT NULL DEFAULT 0,
            maxRetries          INTEGER,
            lastError           TEXT,
            tools               TEXT DEFAULT '[]',
            metadata            TEXT,
            createdAt           INTEGER NOT NULL,
            updatedAt           INTEGER NOT NULL
        )
    """)

    try db.execute(sql: """
        CREATE VIRTUAL TABLE IF NOT EXISTS tasks_fts
        USING fts5(title, content='tasks', content_rowid='rowid')
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS tasks_by_status   ON tasks(status)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS tasks_by_priority ON tasks(priority)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS tasks_by_project  ON tasks(project)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS tasks_by_parent   ON tasks(parentTask)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS tasks_by_source   ON tasks(source)")

    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS tasks_ai AFTER INSERT ON tasks BEGIN
            INSERT INTO tasks_fts(rowid, title) VALUES (new.rowid, new.title);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS tasks_ad AFTER DELETE ON tasks BEGIN
            INSERT INTO tasks_fts(tasks_fts, rowid, title) VALUES ('delete', old.rowid, old.title);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS tasks_au AFTER UPDATE ON tasks BEGIN
            INSERT INTO tasks_fts(tasks_fts, rowid, title) VALUES ('delete', old.rowid, old.title);
            INSERT INTO tasks_fts(rowid, title) VALUES (new.rowid, new.title);
        END
    """)

    // MARK: documents
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS documents (
            id               TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            title            TEXT NOT NULL,
            path             TEXT NOT NULL,
            content          TEXT NOT NULL,
            summary          TEXT,
            docType          TEXT NOT NULL,
            project          TEXT,
            tags             TEXT NOT NULL DEFAULT '[]',
            relatedEntities  TEXT DEFAULT '[]',
            relatedMemories  TEXT DEFAULT '[]',
            parentDoc        TEXT,
            source           TEXT NOT NULL,
            status           TEXT NOT NULL DEFAULT 'active',
            createdAt        INTEGER NOT NULL,
            updatedAt        INTEGER NOT NULL,
            lastIndexedAt    INTEGER NOT NULL
        )
    """)

    try db.execute(sql: """
        CREATE VIRTUAL TABLE IF NOT EXISTS documents_fts
        USING fts5(content, content='documents', content_rowid='rowid')
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS documents_by_path    ON documents(path)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS documents_by_project ON documents(project)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS documents_by_type    ON documents(docType)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS documents_by_status  ON documents(status)")

    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS documents_ai AFTER INSERT ON documents BEGIN
            INSERT INTO documents_fts(rowid, content) VALUES (new.rowid, new.content);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS documents_ad AFTER DELETE ON documents BEGIN
            INSERT INTO documents_fts(documents_fts, rowid, content) VALUES ('delete', old.rowid, old.content);
        END
    """)
    try db.execute(sql: """
        CREATE TRIGGER IF NOT EXISTS documents_au AFTER UPDATE ON documents BEGIN
            INSERT INTO documents_fts(documents_fts, rowid, content) VALUES ('delete', old.rowid, old.content);
            INSERT INTO documents_fts(rowid, content) VALUES (new.rowid, new.content);
        END
    """)

    // MARK: contacts
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS contacts (
            id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            name           TEXT NOT NULL,
            email          TEXT NOT NULL,
            type           TEXT NOT NULL,
            role           TEXT,
            provider       TEXT,
            model          TEXT,
            systemPrompt   TEXT,
            notes          TEXT,
            lastContactAt  INTEGER,
            messageCount   INTEGER NOT NULL DEFAULT 0,
            createdAt      INTEGER NOT NULL,
            updatedAt      INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS contacts_by_email ON contacts(email)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS contacts_by_type  ON contacts(type)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS contacts_by_name  ON contacts(name)")

    // MARK: memoryStats
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS memoryStats (
            id              TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            totalMemories   INTEGER NOT NULL DEFAULT 0,
            totalImportance REAL NOT NULL DEFAULT 0,
            byType          TEXT NOT NULL DEFAULT '{}'
        )
    """)

    // backgroundJobs table intentionally absent — retired 2026-05-17 along with
    // BackgroundJobRunner + ClaudeProcessManager (Evan directive thread 1620020f).
    // v11_drop_backgroundjobs drops the table on existing installs. Do not re-add.

    // MARK: scheduledJobs
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS scheduledJobs (
            id            TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            name          TEXT NOT NULL UNIQUE,
            schedule      TEXT NOT NULL,
            command       TEXT NOT NULL,
            enabled       INTEGER NOT NULL DEFAULT 1,
            lastRunAt     REAL,
            lastResult    TEXT,
            lastError     TEXT,
            lastExitCode  REAL,
            nextRunAt     REAL,
            createdAt     REAL NOT NULL
        )
    """)

    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS scheduledJobs_by_name     ON scheduledJobs(name)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS scheduledJobs_by_next_run        ON scheduledJobs(nextRunAt)")

    // MARK: coreBlocks
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS coreBlocks (
            id          TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            key         TEXT NOT NULL UNIQUE,
            category    TEXT NOT NULL,
            content     TEXT NOT NULL,
            priority    INTEGER NOT NULL DEFAULT 0,
            updatedAt   INTEGER NOT NULL,
            active      INTEGER NOT NULL DEFAULT 1,
            compressed  TEXT
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS coreBlocks_by_category ON coreBlocks(category)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS coreBlocks_by_priority ON coreBlocks(priority)")
    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS coreBlocks_by_key ON coreBlocks(key)")

    // MARK: memoryEmbeddings
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS memoryEmbeddings (
            id           TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            memoryId     TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
            embedding    BLOB NOT NULL,
            model        TEXT NOT NULL,
            dimensions   INTEGER NOT NULL,
            contentHash  TEXT NOT NULL,
            createdAt    INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS memoryEmbeddings_by_memoryId ON memoryEmbeddings(memoryId)")

    // MARK: wikiPages
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS wikiPages (
            id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            slug           TEXT NOT NULL UNIQUE,
            title          TEXT NOT NULL,
            namespace      TEXT,
            pageType       TEXT,
            parentSlug     TEXT,
            topic          TEXT,
            lastCompiled   INTEGER NOT NULL,
            memoryCount    INTEGER NOT NULL DEFAULT 0,
            dirty          INTEGER NOT NULL DEFAULT 0,
            documentId     TEXT,
            filePath       TEXT NOT NULL,
            abstract       TEXT,
            createdAt      INTEGER NOT NULL,
            updatedAt      INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS wikiPages_by_slug             ON wikiPages(slug)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS wikiPages_by_dirty                   ON wikiPages(dirty)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS wikiPages_by_namespace               ON wikiPages(namespace)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS wikiPages_by_parentSlug              ON wikiPages(parentSlug)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS wikiPages_by_namespace_topic         ON wikiPages(namespace, topic)")

    // MARK: workers
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workers (
            id               TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            workerId         TEXT NOT NULL UNIQUE,
            sessionLabel     TEXT NOT NULL,
            status           TEXT NOT NULL DEFAULT 'idle',
            capabilities     TEXT NOT NULL DEFAULT '[]',
            lastHeartbeat    INTEGER NOT NULL,
            currentEventId   TEXT,
            registeredAt     INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS workers_by_workerId ON workers(workerId)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS workers_by_status          ON workers(status)")

    // Migration: add lastProgressAt column (idempotent — silently fails if already exists)
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN lastProgressAt INTEGER") } catch { /* column exists */ }

    // Migration: add sessionId for worker cycling (idempotent)
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN sessionId TEXT") } catch { /* column exists */ }

    // Migration: live monitoring v0 — per-event token spend, slug, cache hit rate.
    // All NULL when idle; cleared by the 60s sweep alongside currentEventId.
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentEventTokens INTEGER") } catch { /* column exists */ }
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentSlug TEXT") } catch { /* column exists */ }
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentCacheReadTokens INTEGER") } catch { /* column exists */ }
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentInputTokens INTEGER") } catch { /* column exists */ }
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentPromptHash TEXT") } catch { /* column exists */ }

    // Migration: current context occupancy — the LAST assistant turn's
    // input+cacheCreate+cacheRead, i.e. how full the session's window is right
    // now. Deliberately separate from the currentInputTokens/currentCacheRead
    // pair above: those are SUMS across every turn of an event (they answer
    // "what did this event cost?") and overstate occupancy by an order of
    // magnitude within a few turns. Unlike them this is session-scoped, not
    // event-scoped — the bridge reports it between events too, and nothing
    // clears it when an event finishes.
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentContextTokens INTEGER") } catch { /* column exists */ }

    // Migration: readable-name carry for prompt cache panel — bridge ships these in heartbeat,
    // roll-up writes them into promptCacheStats for display alongside the promptHash.
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentSessionLabel TEXT") } catch { /* column exists */ }
    do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentCwdBasename TEXT") } catch { /* column exists */ }

    // MARK: promptCacheStats — per-prompt-template cache hit-rate aggregation
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS promptCacheStats (
            promptKey            TEXT PRIMARY KEY,
            eventType            TEXT NOT NULL,
            promptHash           TEXT NOT NULL,
            totalInputTokens     INTEGER NOT NULL DEFAULT 0,
            totalCacheReadTokens INTEGER NOT NULL DEFAULT 0,
            sampleCount          INTEGER NOT NULL DEFAULT 0,
            lastSeenAt           INTEGER NOT NULL
        )
    """)
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS promptCacheStats_eventType ON promptCacheStats(eventType)")

    // Migration: readable-name display fields (sticky via COALESCE at roll-up time).
    do { try db.execute(sql: "ALTER TABLE promptCacheStats ADD COLUMN sessionLabel TEXT") } catch { /* column exists */ }
    do { try db.execute(sql: "ALTER TABLE promptCacheStats ADD COLUMN cwdBasename TEXT") } catch { /* column exists */ }

    // MARK: workerEvents
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS workerEvents (
            id           TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            type         TEXT NOT NULL,
            payload      TEXT NOT NULL,
            priority     INTEGER NOT NULL DEFAULT 5,
            assignedTo   TEXT,
            status       TEXT NOT NULL DEFAULT 'pending',
            result       TEXT,
            createdAt    INTEGER NOT NULL,
            assignedAt   INTEGER,
            completedAt  INTEGER
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS workerEvents_by_status     ON workerEvents(status)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS workerEvents_by_assignedTo ON workerEvents(assignedTo)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS workerEvents_by_createdAt  ON workerEvents(createdAt)")

    // Migration: add sessionId for worker cycling (idempotent)
    do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN sessionId TEXT") } catch { /* column exists */ }

    // MARK: supervisorMessages
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS supervisorMessages (
            id          TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            role        TEXT NOT NULL,
            content     TEXT NOT NULL,
            replyTo     TEXT,
            actions     TEXT,
            severity    TEXT,
            dismissedAt INTEGER,
            createdAt   INTEGER NOT NULL
        )
    """)
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS supervisorMessages_by_created ON supervisorMessages(createdAt)")

    // MARK: supervisorState
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS supervisorState (
            id              TEXT PRIMARY KEY DEFAULT 'singleton',
            lastHeartbeat   INTEGER NOT NULL,
            lastCheckAt     INTEGER,
            sessionId       TEXT
        )
    """)

    // MARK: supervisorEvents
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS supervisorEvents (
            id         TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            type       TEXT NOT NULL,
            payload    TEXT NOT NULL DEFAULT '{}',
            createdAt  INTEGER NOT NULL,
            claimedAt  INTEGER
        )
    """)
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS supervisorEvents_by_claimed ON supervisorEvents(claimedAt, createdAt)")

    // MARK: relations
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS relations (
            id          TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            sourceId    TEXT NOT NULL,
            sourceType  TEXT NOT NULL,
            targetId    TEXT NOT NULL,
            targetType  TEXT NOT NULL,
            relation    TEXT NOT NULL,
            createdAt   INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS relations_by_source   ON relations(sourceId, sourceType)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS relations_by_target   ON relations(targetId, targetType)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS relations_by_relation ON relations(relation)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS relations_by_types    ON relations(sourceType, targetType)")

    // MARK: appState
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS appState (
            id         TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            app        TEXT NOT NULL,
            key        TEXT NOT NULL,
            value      TEXT NOT NULL DEFAULT 'null',
            updatedAt  INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS appState_by_app_key ON appState(app, key)")

    // MARK: emailInboxes
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS emailInboxes (
            id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
            address        TEXT NOT NULL UNIQUE,
            role           TEXT NOT NULL,
            displayName    TEXT,
            enabled        INTEGER NOT NULL DEFAULT 1,
            autoReply      INTEGER NOT NULL DEFAULT 1,
            dispatchTo     TEXT,
            systemPrompt   TEXT,
            provider       TEXT NOT NULL DEFAULT 'agentmail',
            providerConfig TEXT,
            createdAt      INTEGER NOT NULL,
            updatedAt      INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS emailInboxes_by_address ON emailInboxes(address)")
    try db.execute(sql: "CREATE INDEX IF NOT EXISTS emailInboxes_by_enabled ON emailInboxes(enabled)")

    // MARK: supervisorConfig (singleton row)
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS supervisorConfig (
            id               TEXT PRIMARY KEY DEFAULT 'singleton',
            dayIntervalSec   INTEGER NOT NULL DEFAULT 180,
            nightIntervalSec INTEGER NOT NULL DEFAULT 1800,
            nightStartHour   INTEGER NOT NULL DEFAULT 22,
            nightEndHour     INTEGER NOT NULL DEFAULT 7,
            enabled          INTEGER NOT NULL DEFAULT 1,
            updatedAt        INTEGER NOT NULL
        )
    """)

    // MARK: plugins
    try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS plugins (
            name        TEXT PRIMARY KEY,
            version     TEXT NOT NULL,
            description TEXT,
            port        INTEGER NOT NULL,
            status      TEXT NOT NULL DEFAULT 'installed',
            mode        TEXT NOT NULL DEFAULT 'managed',
            url         TEXT,
            config_json TEXT DEFAULT '{}',
            path        TEXT NOT NULL,
            pid         INTEGER,
            installedAt INTEGER NOT NULL,
            updatedAt   INTEGER NOT NULL
        )
    """)

    try db.execute(sql: "CREATE INDEX IF NOT EXISTS plugins_by_status ON plugins(status)")
}

/// Seed the supervisorConfig singleton row with defaults if not present.
/// Idempotent — safe to call at startup or from a migration.
func seedSupervisorConfigIfEmpty(in db: Database) throws {
    let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM supervisorConfig") ?? 0
    guard count == 0 else { return }

    let now = Int64(Date().timeIntervalSince1970 * 1000)
    try db.execute(sql: """
        INSERT INTO supervisorConfig
            (id, dayIntervalSec, nightIntervalSec, nightStartHour, nightEndHour, enabled, updatedAt)
        VALUES
            ('singleton', 180, 1800, 22, 7, 1, ?)
    """, arguments: [now])
}

/// Seed the webviewSessionConfig singleton row with defaults if not present.
/// Idempotent — safe to call from the migration or at startup.
func seedWebviewSessionConfigIfEmpty(in db: Database) throws {
    let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM webviewSessionConfig") ?? 0
    guard count == 0 else { return }
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    try db.execute(sql: """
        INSERT INTO webviewSessionConfig
            (id, idleSuspendSec, hardCloseSec, maxLiveSessions, updatedAt)
        VALUES ('singleton', 300, 1800, 8, ?)
    """, arguments: [now])
}

/// Seed the emailInboxes table with the two historically hardcoded inboxes
/// if the table is empty. Idempotent — safe to call at startup or from a migration.
func seedEmailInboxesIfEmpty(in db: Database) throws {
    // No default inboxes — users configure via the dashboard (Email Config tab).
    // Existing installs already have their inboxes in the DB.
}

// MARK: - Migrator Registration

extension DatabaseMigrator {
    mutating func registerSonataSchema() {
        registerMigration("v1_initial_schema") { db in
            try createSchema(in: db)
        }

        // v2: emailInboxes table + seed data for existing installs.
        // CREATE TABLE uses IF NOT EXISTS so it's a no-op on new installs
        // (v1 already created it). Seed is idempotent via row count check.
        registerMigration("v2_email_inboxes") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS emailInboxes (
                    id            TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
                    address       TEXT NOT NULL UNIQUE,
                    role          TEXT NOT NULL,
                    displayName   TEXT,
                    enabled       INTEGER NOT NULL DEFAULT 1,
                    autoReply     INTEGER NOT NULL DEFAULT 1,
                    dispatchTo    TEXT,
                    systemPrompt  TEXT,
                    createdAt     INTEGER NOT NULL,
                    updatedAt     INTEGER NOT NULL
                )
            """)
            try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS emailInboxes_by_address ON emailInboxes(address)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS emailInboxes_by_enabled ON emailInboxes(enabled)")
            try seedEmailInboxesIfEmpty(in: db)
        }

        // v3: supervisorConfig singleton table + seed default row.
        // CREATE TABLE uses IF NOT EXISTS so it's a no-op on new installs
        // (v1 already created it). Seed is idempotent via row count check.
        registerMigration("v3_supervisor_config") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS supervisorConfig (
                    id               TEXT PRIMARY KEY DEFAULT 'singleton',
                    dayIntervalSec   INTEGER NOT NULL DEFAULT 180,
                    nightIntervalSec INTEGER NOT NULL DEFAULT 1800,
                    nightStartHour   INTEGER NOT NULL DEFAULT 22,
                    nightEndHour     INTEGER NOT NULL DEFAULT 7,
                    enabled          INTEGER NOT NULL DEFAULT 1,
                    updatedAt        INTEGER NOT NULL
                )
            """)
            try seedSupervisorConfigIfEmpty(in: db)
        }

        // v4: add sessionId columns for worker cycling/resume.
        registerMigration("v4_worker_session_id") { db in
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN sessionId TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN sessionId TEXT") } catch { /* column exists */ }
        }

        registerMigration("v5_plugins") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS plugins (
                    name        TEXT PRIMARY KEY,
                    version     TEXT NOT NULL,
                    description TEXT,
                    port        INTEGER NOT NULL,
                    status      TEXT NOT NULL DEFAULT 'installed',
                    mode        TEXT NOT NULL DEFAULT 'managed',
                    url         TEXT,
                    config_json TEXT DEFAULT '{}',
                    path        TEXT NOT NULL,
                    pid         INTEGER,
                    installedAt INTEGER NOT NULL,
                    updatedAt   INTEGER NOT NULL
                )
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS plugins_by_status ON plugins(status)")
        }

        // v6: live worker monitoring + per-prompt cache hit-rate aggregation.
        // The earlier LWM v0 build added this SQL to `createSchema(in:)` directly,
        // which only runs as part of the v1 migration on FRESH databases — so
        // existing installs never got the promptCacheStats table or some of the
        // worker columns. Promote those changes to their own migration so every
        // existing install picks them up on next launch.
        registerMigration("v6_live_monitoring_v0") { db in
            // Worker columns for in-flight token/cache telemetry. Idempotent —
            // some installs already have these from the createSchema body.
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentEventTokens INTEGER") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentSlug TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentCacheReadTokens INTEGER") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentInputTokens INTEGER") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentPromptHash TEXT") } catch { /* column exists */ }

            // Per-prompt-template cache hit-rate aggregation.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS promptCacheStats (
                    promptKey            TEXT PRIMARY KEY,
                    eventType            TEXT NOT NULL,
                    promptHash           TEXT NOT NULL,
                    totalInputTokens     INTEGER NOT NULL DEFAULT 0,
                    totalCacheReadTokens INTEGER NOT NULL DEFAULT 0,
                    sampleCount          INTEGER NOT NULL DEFAULT 0,
                    lastSeenAt           INTEGER NOT NULL
                )
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS promptCacheStats_eventType ON promptCacheStats(eventType)")
        }

        // v7: per-event token + model attribution. Lets the Dashboard's token
        // usage card sum spend by day/model/worker without re-parsing payload
        // JSON. Populated by worker_event_complete / worker_event_fail when
        // the worker row's currentEventTokens are still around.
        registerMigration("v7_event_token_attribution") { db in
            do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN model TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN totalTokens INTEGER") } catch { /* column exists */ }
            // completedAt index is already created in createSchema for new installs;
            // ensure existing installs that predate it get one for fast daily rollups.
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS workerEvents_by_completedAt ON workerEvents(completedAt)")
        }

        // v8: tasks.acknowledgedAt for soft-archive of failed/blocked items the user
        // has seen and dismissed from the dashboard's attention zone. The status field
        // stays untouched ('failed' / 'pending' with blockedBy) so the Tasks tab can
        // still show what happened — `acknowledgedAt IS NOT NULL` just means the user
        // has triaged it. Stuck-tasks count and the AttentionTasksCard filter on this.
        registerMigration("v8_task_acknowledged_at") { db in
            do { try db.execute(sql: "ALTER TABLE tasks ADD COLUMN acknowledgedAt INTEGER") } catch { /* column exists */ }
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS tasks_by_acknowledgedAt ON tasks(acknowledgedAt)")
        }

        // v9: dm_messages — originally a durable inbox for session-addressed
        // Sonar DMs with pull-based backfill. Since v27 (DM eradication
        // refactor, 2026-07-02) the table is an append-only audit log:
        // delivery is fire-and-observe via live SSE push, there is no inbox
        // and no queue. Columns here are the v9 baseline; v27 extends them.
        registerMigration("v9_dm_messages") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS dm_messages (
                    messageId        TEXT PRIMARY KEY,
                    targetSessionId  TEXT NOT NULL,
                    fromSessionId    TEXT,
                    fromPubkey       TEXT,
                    fromPeerId       TEXT,
                    body             TEXT NOT NULL,
                    context          TEXT,
                    metaJson         TEXT,
                    sentAtMs         INTEGER NOT NULL,
                    receivedAtMs     INTEGER NOT NULL,
                    deliveredAtMs    INTEGER,
                    deliveryStatus   TEXT NOT NULL
                )
            """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS dm_messages_target_received
                    ON dm_messages(targetSessionId, receivedAtMs DESC)
            """)
        }

        // v10: readable-name carry for the prompt cache panel. Bridge ships
        // sessionLabel + cwdBasename in every heartbeat; the server stores the
        // live values on workers and rolls them into promptCacheStats so the UI
        // can render "task · sona-worker-6 @ memory" instead of an opaque hash.
        // Purely additive; rolls forward by leaving NULL for historical rows.
        registerMigration("v10_prompt_cache_readable_names") { db in
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentSessionLabel TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentCwdBasename TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE promptCacheStats ADD COLUMN sessionLabel TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE promptCacheStats ADD COLUMN cwdBasename TEXT") } catch { /* column exists */ }
        }

        // v11: drop the `backgroundJobs` table. Retired 2026-05-17 along with
        // BackgroundJobRunner + ClaudeProcessManager (commits 1e74c68, b9cea03)
        // per Evan directive thread 1620020f. Zero writers, zero readers — the
        // 5 enqueue sites in CompositeActions now insert into `tasks` instead.
        // Safe to DROP: the table sat empty on every live install after b9cea03.
        registerMigration("v11_drop_backgroundjobs") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS backgroundJobs")
        }

        // v12: task_watchers — push-vs-poll primitive. Callers register interest
        // in a task's status transitions; on any status update, the writer fans
        // out a sonar_dm_send to each registered watcher whose on_mask matches.
        // Dead watchers are swept passively at fan-out time against the MCP
        // session registry (no separate timer). PK (taskId, target_session_id)
        // makes registration idempotent.
        registerMigration("v12_task_watchers") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS task_watchers (
                    taskId            TEXT NOT NULL,
                    target_session_id TEXT NOT NULL,
                    on_mask           TEXT NOT NULL,
                    createdAt         INTEGER NOT NULL,
                    PRIMARY KEY (taskId, target_session_id)
                )
            """)
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS task_watchers_by_task ON task_watchers(taskId)")
        }

        // v13: MCP unify side effects —
        //   * workerToolDenials: empty-by-default table the HTTP-MCP transport
        //     consults to deny specific tool names per session role. Default
        //     empty so behavior matches pre-unify (all tools callable). The
        //     Settings UI (Phase 2) populates this; ships with no rows.
        //   * contacts.autoAllowEmail / blockEmail: sender-allowlist gating
        //     for EmailHandler. Existing trusted contacts get autoAllowEmail=1
        //     during this migration.
        //   * contacts.peerKind / peerEndpoint / peerPubkey: support federated
        //     peers (Scout) whose AI Details fields don't apply. Existing AI
        //     contacts default to peerKind='invoked' so the UI still shows the
        //     Provider/Model/SystemPrompt form for them.
        registerMigration("v13_mcp_unify_side_effects") { db in
            // Worker tool denylist — empty default, see plan
            // mcp-unify-worker-surface.md § "Surface alignment".
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS workerToolDenials (
                    toolName  TEXT PRIMARY KEY,
                    appliesTo TEXT NOT NULL DEFAULT 'worker',
                    reason    TEXT,
                    addedAt   INTEGER NOT NULL,
                    addedBy   TEXT
                )
            """)
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS workerToolDenials_by_role ON workerToolDenials(appliesTo)")

            // Contacts schema additions. Each ALTER is wrapped in do/catch
            // so re-running the migration on a partially-applied DB is safe.
            do { try db.execute(sql: "ALTER TABLE contacts ADD COLUMN autoAllowEmail INTEGER NOT NULL DEFAULT 0") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE contacts ADD COLUMN blockEmail INTEGER NOT NULL DEFAULT 0") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE contacts ADD COLUMN peerKind TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE contacts ADD COLUMN peerEndpoint TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE contacts ADD COLUMN peerPubkey TEXT") } catch { /* column exists */ }

            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS contacts_by_auto_allow ON contacts(autoAllowEmail) WHERE autoAllowEmail = 1")
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS contacts_by_block ON contacts(blockEmail) WHERE blockEmail = 1")

            // Seed existing trusted addresses (idempotent — UPDATE WHERE).
            // Scout is included so that if the row was added by hand before
            // this migration runs, it still gets allow-listed. New installs
            // won't have these rows yet — no-op until rows exist.
            try db.execute(sql: """
                UPDATE contacts SET autoAllowEmail = 1
                WHERE LOWER(email) IN (
                    'evan108108@gmail.com',
                    'campbell.hyers@enginable.com',
                    'allison.formicola@enginable.com',
                    'sloan.mercer@agentmail.to',
                    'scoutleader@agentmail.to'
                )
            """)

            // Backfill peerKind for existing AI contacts to 'invoked' so the
            // form still shows the right section. Federated peers (Scout) are
            // set explicitly when their row is created / updated.
            try db.execute(sql:
                "UPDATE contacts SET peerKind = 'invoked' WHERE type = 'ai' AND peerKind IS NULL")
        }

        // v14: persist Interactive Sessions across Sonata restarts. Each
        // session in the in-rail "Sessions" tab gets a row here. On launch
        // the tabs are restored in `position` order via Claude Code's
        // `--resume <sessionId>` flag, which re-attaches to the prior
        // session file at ~/.claude/sessions/<sessionId>.json. If a session
        // row exists but the underlying file was pruned, the spawn fails
        // and the user gets a Restart button.
        //
        // Closing a tab via the rail's context menu deletes the row;
        // process termination does NOT (so users can hit Restart). The
        // "Sonata Default" auto-spawn only fires when the table is empty.
        registerMigration("v14_interactive_sessions") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS interactiveSessions (
                    id         TEXT PRIMARY KEY,
                    sessionId  TEXT NOT NULL,
                    name       TEXT NOT NULL,
                    cwd        TEXT NOT NULL,
                    position   INTEGER NOT NULL DEFAULT 0,
                    wasActive  INTEGER NOT NULL DEFAULT 0,
                    createdAt  INTEGER NOT NULL,
                    updatedAt  INTEGER NOT NULL
                )
            """)
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS interactiveSessions_by_position ON interactiveSessions(position)")
        }

        // v15: session type. Each interactive session is either the full
        // Claude Code subprocess ('sona', the default and prior behavior) or a
        // plain interactive shell ('terminal'). Existing rows backfill to
        // 'sona' so restored sessions keep behaving exactly as before.
        registerMigration("v15_session_kind") { db in
            try db.execute(sql:
                "ALTER TABLE interactiveSessions ADD COLUMN kind TEXT NOT NULL DEFAULT 'sona'")
        }

        // v16: web session URL. For kind='webview' the session renders this URL
        // in a WKWebView instead of running a subprocess; NULL for sona/terminal.
        registerMigration("v16_session_url") { db in
            try db.execute(sql:
                "ALTER TABLE interactiveSessions ADD COLUMN url TEXT")
        }

        // v17: per-inbox email provider. `provider` selects the EmailProvider
        // backend ('agentmail' default, or 'imap' for SwiftMail IMAP/SMTP);
        // `providerConfig` is JSON connection config for non-AgentMail providers
        // (host/ports + a SecretStore key ref for the password).
        registerMigration("v17_email_provider") { db in
            // do/catch ADD COLUMN idiom (matches v13/v18): the full-schema
            // baseline `CREATE TABLE emailInboxes` already includes these two
            // columns, so on a FRESH DB they exist before this migration runs
            // and a bare ALTER would fail with "duplicate column name". Older
            // installs (table predates the columns) still get them added here.
            do { try db.execute(sql: "ALTER TABLE emailInboxes ADD COLUMN provider TEXT NOT NULL DEFAULT 'agentmail'") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE emailInboxes ADD COLUMN providerConfig TEXT") } catch { /* column exists */ }
        }

        // v18: webview session governance + ownership fields. All additive,
        // all nullable / defaulted so restored pre-v18 rows are valid:
        //   ownerAgentId  — the bridge sessionKey of the agent that created
        //                   the session (drives the Agent Webviews tree
        //                   grouping + the owning-agent-death auto-close).
        //   partition     — cookie/data-store partition NAME (NULL = shared
        //                   WKWebsiteDataStore.default()). Immutable per session.
        //   status        — 'live' | 'suspended' | 'closed' (rows are deleted
        //                   on close, so persisted values are live|suspended).
        //   lastActivityAt— epoch ms of the last drive/navigation; the sweeper
        //                   reads this to decide idle-suspend / hard-close.
        //   background    — 1 = headless (driveable, not auto-mounted/selected).
        // The existing `url` column (v16) doubles as "last URL": the nav
        // delegate writes the committed URL back so resume reloads it.
        registerMigration("v18_webview_session_fields") { db in
            do { try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN ownerAgentId TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN partition TEXT") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN status TEXT NOT NULL DEFAULT 'live'") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN lastActivityAt INTEGER") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN background INTEGER NOT NULL DEFAULT 0") } catch { /* column exists */ }
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS interactiveSessions_by_owner ON interactiveSessions(ownerAgentId)")
        }

        // v19: webview session governance config — a singleton row, exactly
        // like supervisorConfig (v3). Defaults: idle-suspend 5 min, hard-close
        // 30 min, max 8 concurrent live WKWebViews.
        registerMigration("v19_webview_session_config") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS webviewSessionConfig (
                    id              TEXT PRIMARY KEY DEFAULT 'singleton',
                    idleSuspendSec  INTEGER NOT NULL DEFAULT 300,
                    hardCloseSec    INTEGER NOT NULL DEFAULT 1800,
                    maxLiveSessions INTEGER NOT NULL DEFAULT 8,
                    updatedAt       INTEGER NOT NULL
                )
            """)
            try seedWebviewSessionConfigIfEmpty(in: db)
        }

        // v20: per-row pith-generation attempt counter. PithBackfill used to
        // re-select any row with NULL l0/l1 every batch, so a row whose
        // generation deterministically failed (truncated JSON, dead-letter
        // content) would loop forever — eventually crowding the SELECT and
        // grinding throughput to ~zero. Track attempts and skip rows past a
        // ceiling. NULL-by-default since legacy rows haven't been attempted.
        registerMigration("v20_pith_attempts") { db in
            do { try db.execute(sql: "ALTER TABLE memories ADD COLUMN pithAttempts INTEGER NOT NULL DEFAULT 0") } catch { /* column exists */ }
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS memories_pith_backfill ON memories(pithAttempts) WHERE l0 IS NULL OR l1 IS NULL")
        }

        // v21: per-session model override for interactive sessions. Lets a tab
        // remember "this Sona session runs against Llama 3.1 8B" across
        // restarts — without it the model would silently revert to the
        // hardcoded Anthropic default on every --resume. NULL = default model.
        // Non-NULL values starting with `local/` are interpreted by spawnSona
        // as a local-server redirect (Phase F.4).
        registerMigration("v21_interactive_session_model") { db in
            do { try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN model TEXT") } catch { /* column exists */ }
        }

        // v22: user-installed local chat models (Phase F.3). Sonata ships with
        // a hardcoded LocalChatModelRegistry entry for Llama 3.1 8B; this
        // table lets users add arbitrary GGUF URLs (typically HuggingFace
        // resolve links) and have them appear as additional options in the
        // worker/session model pickers. Port assignment is monotonic — never
        // re-cycled on delete — so a removed-then-re-added model doesn't
        // inherit an unrelated server's port. ggufPath is on-disk location
        // populated by BinaryProvisioner; nil during in-flight downloads.
        registerMigration("v22_installed_chat_models") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS installedChatModels (
                    id           TEXT PRIMARY KEY,
                    modelName    TEXT NOT NULL UNIQUE,
                    displayName  TEXT NOT NULL,
                    sourceURL    TEXT NOT NULL,
                    sha256       TEXT,
                    port         INTEGER NOT NULL UNIQUE,
                    ggufPath     TEXT,
                    installedAt  INTEGER NOT NULL
                )
            """)
        }

        // v23: per-model extra llama-server spawn args. Some models need
        // model-specific flags that llama-server can't infer from the GGUF
        // metadata alone — most commonly RoPE/YaRN scaling for long context
        // (Qwen 2.5 32B trains at 32K and extends to 128K only when spawned
        // with `--rope-scaling yarn --rope-scale 4 --yarn-orig-ctx 32768`).
        // Without those, llama-server silently clamps n_ctx to the trained
        // size regardless of our --ctx-size request. Stored as a single
        // whitespace-separated string; split at spawn time.
        registerMigration("v23_installed_chat_models_extra_args") { db in
            do { try db.execute(sql: "ALTER TABLE installedChatModels ADD COLUMN extraArgs TEXT") } catch { /* column exists */ }
        }

        // v24: single-row table that holds the Global AFK toggle state. The
        // CHECK (id=1) constraint makes it impossible to have more than one
        // row — there's only ever one global flag. enabled stored as INTEGER
        // 0/1 (SQLite-native bool). enabledAt is the unix-ms timestamp of
        // the most recent flip. flippedBy records the surface that did it
        // (ui|mcp|api) for telemetry and the persistent banner copy.
        registerMigration("v24_global_afk") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS globalAFK (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    enabled INTEGER NOT NULL DEFAULT 0,
                    enabledAt INTEGER,
                    flippedBy TEXT
                )
                """)
            try db.execute(sql: "INSERT OR IGNORE INTO globalAFK (id, enabled) VALUES (1, 0)")
        }

        // v25: cached catalog of Anthropic models extracted from the user's
        // `claude` CLI binary. Rows upserted at boot + on Settings refresh;
        // `enabled` drives whether the entry appears in the Sessions/Workers
        // pickers. New extractions default enabled=1 (per Evan: any model we
        // discover is on by default, user can untick it). Rows never deleted —
        // if a future Claude Code drops a model we tombstone via lastSeenAt
        // rather than yanking it out from under sessions that reference it.
        registerMigration("v25_anthropic_models") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS anthropicModels (
                    id           TEXT PRIMARY KEY,
                    tier         TEXT NOT NULL,
                    version      TEXT NOT NULL,
                    isDated      INTEGER NOT NULL DEFAULT 0,
                    releaseDate  TEXT,
                    displayName  TEXT,
                    enabled      INTEGER NOT NULL DEFAULT 1,
                    firstSeenAt  INTEGER NOT NULL,
                    lastSeenAt   INTEGER NOT NULL
                )
                """)
            try db.execute(sql:
                "CREATE INDEX IF NOT EXISTS anthropicModels_by_tier ON anthropicModels(tier, enabled)")
        }

        // v26: ConversationIndexer's transcript bookkeeping. The table is also
        // in createSchema (for fresh installs), but existing DBs never re-run
        // v1, so the table must ALSO land via its own migration — otherwise
        // ConversationIndexer's per-file state read throws "no such table",
        // every transcript is skipped, and the Meili `sessions` index stays
        // empty (resume search returns nothing). Mirrors the v2/v3/v5 pattern.
        registerMigration("v26_transcript_index_state") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS transcriptIndexState (
                    path        TEXT PRIMARY KEY,
                    sessionId   TEXT NOT NULL,
                    lastSize    INTEGER NOT NULL,
                    lastMtimeMs INTEGER NOT NULL,
                    lastOffset  INTEGER NOT NULL,
                    chunkCount  INTEGER NOT NULL,
                    indexedAt   INTEGER NOT NULL
                )
            """)
        }

        registerMigration("v27_dm_registry_eradication") { db in
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN resolvedSessionKey TEXT")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN resolvedKind TEXT")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN ackedAtMs INTEGER")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN senderSessionKey TEXT")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN senderPeerName TEXT")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN inReplyToMessageId TEXT")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN direction TEXT NOT NULL DEFAULT 'outbound'")
            try db.execute(sql: "ALTER TABLE dm_messages ADD COLUMN failureReason TEXT")
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS dm_messages_by_reply_to
                ON dm_messages(inReplyToMessageId) WHERE inReplyToMessageId IS NOT NULL
            """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS dm_messages_by_sender
                ON dm_messages(senderSessionKey) WHERE senderSessionKey IS NOT NULL
            """)

            try db.execute(sql: "ALTER TABLE interactiveSessions ADD COLUMN claudeSessionId TEXT")
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS interactiveSessions_by_claude_session_id
                ON interactiveSessions(claudeSessionId) WHERE claudeSessionId IS NOT NULL
            """)
        }

        registerMigration("v28_worker_events_idempotency_key") { db in
            try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN idempotencyKey TEXT")
            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_workerEvents_idempotencyKey
                ON workerEvents(idempotencyKey) WHERE idempotencyKey IS NOT NULL
            """)
        }

        // v28 shipped a PARTIAL unique index. SQLite's `ON CONFLICT(column)`
        // upsert form requires a NON-partial UNIQUE constraint as its target,
        // so every task dispatch hit "SQLite error 1: ON CONFLICT clause does
        // not match any PRIMARY KEY or UNIQUE constraint" and the whole
        // scheduler stalled. Drop the partial index and replace with a full
        // one. Multiple NULL idempotencyKey rows still coexist — SQLite
        // treats each NULL as distinct in UNIQUE constraints, which is the
        // property we wanted the partial index for in the first place.
        registerMigration("v29_worker_events_idempotency_key_full_index") { db in
            try db.execute(sql: "DROP INDEX IF EXISTS idx_workerEvents_idempotencyKey")
            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_workerEvents_idempotencyKey
                ON workerEvents(idempotencyKey)
            """)
        }

        // v30: plugin_whathappened lookup table. See
        // ~/.sonata/wiki/sonata/patterns/whathappened.md for the convention.
        //
        // One row per plugin that declares a `capabilities.whathappened`
        // block in its manifest. Written on plugin_enable, deleted on
        // plugin_disable / plugin_uninstall. The whathappened action
        // consults this table for domain routing when no internal handler
        // matches; args are validated against `args_json` before forward.
        registerMigration("v30_plugin_whathappened") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS plugin_whathappened (
                    plugin_name   TEXT PRIMARY KEY,
                    url           TEXT NOT NULL,
                    method        TEXT NOT NULL DEFAULT 'get',
                    args_json     TEXT NOT NULL DEFAULT '[]',
                    port          INTEGER NOT NULL,
                    registered_at INTEGER NOT NULL
                )
            """)
        }

        // v31: session-scope checkpoints. Before this, the `checkpoints`
        // table had no session identity — every session's mem_checkpoint_save
        // wrote into a single global bucket and mem_checkpoint_restore
        // returned `ORDER BY createdAt DESC LIMIT 1`, so whoever wrote last
        // won. Concurrent Claude Code sessions cross-contaminated: this
        // session repeatedly received both AE II's (bdfb8bc2) and AE IV's
        // (b929598e) auto-captures as if they were its own state.
        //
        // Adds an optional `sessionId TEXT` column. Save stamps caller's
        // session id (from Claude Code hook input or MCP caller). Restore
        // filters by sessionId when provided; NULL matches the legacy
        // global slot so pre-migration checkpoints stay reachable.
        registerMigration("v31_checkpoints_session_scope") { db in
            // The `checkpoints` table is otherwise created lazily at runtime by
            // CheckpointActions.ensureCheckpointTablesForAction — it is NOT in
            // any earlier migration. On a FRESH database that lazy path hasn't
            // run yet, so the index below hit `no such table: checkpoints` and
            // aborted the whole migration → fresh app boot crashed at
            // SonataApp.init and every fresh-DB test failed. Create the table
            // here (idempotent) so the migrator stands alone. Existing installs
            // already applied v31 and are skipped by identifier, so this is a
            // no-op for them; on installs that CREATE'd via the lazy path the
            // IF NOT EXISTS makes it a no-op too. (found + fixed 2026-07-17)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS checkpoints (
                    id TEXT PRIMARY KEY,
                    state TEXT NOT NULL,
                    skills TEXT,
                    project TEXT,
                    createdAt INTEGER NOT NULL,
                    sessionId TEXT
                )
            """)
            do { try db.execute(sql: "ALTER TABLE checkpoints ADD COLUMN sessionId TEXT") } catch { /* column exists */ }
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_checkpoints_session_createdAt
                ON checkpoints(sessionId, createdAt DESC)
            """)
        }

        // v32: plugin_whathappened gets an explicit `domain` column.
        //
        // Before this, the plugin's `name` was reused as the domain slug —
        // collapsing plugin identity and domain identity. This forced the
        // `lead-tracker` plugin to be listed under domain `lead-tracker`
        // even though its manifest + response body correctly say `lead`.
        //
        // Adds `domain TEXT` (NULL-tolerant during migration, populated by
        // the enable/connect path afterwards). PluginManager writes the
        // resolved slug (manifest override OR plugin name fallback) on
        // enable. Routing looks up by `domain`.
        //
        // Backfill: existing rows get their `plugin_name` copied into
        // `domain` so nothing goes dark between migration and the next
        // enable cycle.
        registerMigration("v32_plugin_whathappened_domain") { db in
            do { try db.execute(sql: "ALTER TABLE plugin_whathappened ADD COLUMN domain TEXT") } catch { /* column exists */ }
            // Backfill NULL domain rows with plugin_name to preserve current
            // routing behavior; the next plugin_enable will overwrite with
            // the manifest-declared slug when present.
            try db.execute(sql: "UPDATE plugin_whathappened SET domain = plugin_name WHERE domain IS NULL")
            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_plugin_whathappened_domain
                ON plugin_whathappened(domain)
            """)
        }

        registerMigration("v33_worker_context_tokens") { db in
            // Last-turn context occupancy. See the createSchema body for why
            // this can't be derived from the cumulative columns beside it.
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN currentContextTokens INTEGER") } catch { /* column exists */ }
        }

        // v34: which session owns an email thread. Written when a session sends
        // through Sonata's own outbound seam (email_send/email_reply) or when an
        // `[AFK-#<sessionKey>]` reply routes to a live session — the two moments
        // Sonata actually observes a session acting on a thread.
        //
        // This exists because Sonata has no other way to know. Sessions have
        // historically sent mail through the AgentMail MCP server, which never
        // touches this process, and the `emails` table only ever receives
        // inbound rows. So "which session owns this thread" was unknowable, and
        // inbound replies on a session-owned thread were dispatched to whichever
        // pool worker claimed them first — putting a second Sona on a thread the
        // user was already holding a conversation on.
        //
        // threadId is the PK: one owner per thread, most recent sender wins. A
        // thread with no row here behaves exactly as it always did.
        registerMigration("v34_email_thread_owners") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS emailThreadOwners (
                    threadId         TEXT PRIMARY KEY,
                    ownerSessionKey  TEXT NOT NULL,
                    firstSentAt      INTEGER NOT NULL,
                    lastSentAt       INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS emailThreadOwners_by_owner
                ON emailThreadOwners(ownerSessionKey)
                """)
        }

        // v36: sidecarHintNoise — receiver-side feedback that a specific
        // hint was noise. The receiving Claude session (the one that got the
        // hint injected) calls `sidecar_hint_noise` after judging the block.
        // Negative-only feedback: silence is presumed OK, so we build a
        // "spam corpus" of memory ids that consistently get flagged for a
        // given query shape. Consumed later at recall time to downweight
        // repeat offenders — for now, recording only.
        registerMigration("v36_sidecar_hint_noise") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS sidecarHintNoise (
                    id           INTEGER PRIMARY KEY AUTOINCREMENT,
                    sessionId    TEXT NOT NULL,
                    memoryId     TEXT NOT NULL,
                    reason       TEXT,
                    queryHash    TEXT,
                    recordedAtMs INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS sidecarHintNoise_by_memory
                ON sidecarHintNoise(memoryId, recordedAtMs)
                """)
        }

        // v35: sidecarHints — TTL-scoped scratch for memory-sidecar output.
        //
        // The memory sidecar's per-request internal agent writes hints here
        // (one row per hint block, keyed by the source session's id). The
        // UserPromptSubmit hook on that source session pops all rows for its
        // id in one transaction, injects them into the next prompt, and the
        // rows vanish. HealthMonitor's periodic sweep also DELETEs rows older
        // than 30 minutes so a source session that never submits again — or
        // dies before consuming — doesn't leak.
        //
        // Deliberately not a workerEvents.type addition: memory hints are
        // advisory ephemera, not tracked work. workerEvents' completion
        // machinery bought us nothing but places to fail (assigned-forever,
        // pool fallthrough) when we tried to route hints through it.
        registerMigration("v35_sidecar_hints") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS sidecarHints (
                    id           INTEGER PRIMARY KEY AUTOINCREMENT,
                    sessionId    TEXT NOT NULL,
                    content      TEXT NOT NULL,
                    writtenAtMs  INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS sidecarHints_by_session_time
                ON sidecarHints(sessionId, writtenAtMs)
                """)
        }

        // v37: webhook relay — user-configured inbound webhook routes and a
        // per-delivery audit log. Routes map a public slug (the tail of the 4a
        // hook URL) to a destination: a registry action, a worker event, a DM,
        // or log-only. Deliveries record every attempt the 4a plugin forwards
        // to /api/webhook/deliver; wrapEventId is UNIQUE so an SSE reconnect
        // replay or plugin retry dedups via INSERT OR IGNORE (at-least-once
        // transport, exactly-once dispatch). bodyHash not body: raw payloads
        // may carry secrets and are not stored at rest.
        registerMigration("v37_webhook_routes") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS webhookRoutes (
                    id             TEXT PRIMARY KEY,
                    slug           TEXT UNIQUE NOT NULL,
                    name           TEXT NOT NULL,
                    destKind       TEXT NOT NULL,
                    destTarget     TEXT NOT NULL,
                    authScheme     TEXT NOT NULL,
                    authSecretRef  TEXT,
                    authHeaderName TEXT,
                    enabled        INTEGER NOT NULL DEFAULT 1,
                    createdAtMs    INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS webhookDeliveries (
                    id            TEXT PRIMARY KEY,
                    routeId       TEXT NOT NULL,
                    wrapEventId   TEXT UNIQUE,
                    receivedAtMs  INTEGER NOT NULL,
                    sourceIp      TEXT,
                    bodyHash      TEXT,
                    verified      INTEGER NOT NULL,
                    handlerResult TEXT,
                    error         TEXT
                )
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_webhookDeliveries_route_time
                ON webhookDeliveries(routeId, receivedAtMs DESC)
                """)
        }

        // v38: promptTemplate + workerPool on webhookRoutes. When destKind='worker'
        // and promptTemplate is set, webhook_deliver renders the template against
        // the payload and dispatches a task with the rendered text as the prompt
        // — the "no per-service Sonata code" primitive that shipped underspecified
        // in v37. Backward-compat: null promptTemplate falls back to the old
        // raw-event enqueue behavior.
        registerMigration("v38_webhook_route_prompt_template") { db in
            do {
                try db.execute(sql: "ALTER TABLE webhookRoutes ADD COLUMN promptTemplate TEXT")
            } catch {
                // column may already exist on partial-migration retry
            }
            do {
                try db.execute(sql: "ALTER TABLE webhookRoutes ADD COLUMN workerPool TEXT")
            } catch {
                // idem
            }
        }

        // v39: dispatchFilter on webhookRoutes. Compact shape "<path>=<v1>|<v2>|...".
        // When set, evaluated against the webhook payload before dispatch — if the
        // resolved value isn't in the allowlist, delivery is audited as
        // "skipped: filter miss" with no dispatch. Simple gate that keeps
        // GitHub ping / issue_comment / etc. from triggering PR-review tasks
        // when the route is configured for pull_request events only.
        registerMigration("v39_webhook_route_dispatch_filter") { db in
            do {
                try db.execute(sql: "ALTER TABLE webhookRoutes ADD COLUMN dispatchFilter TEXT")
            } catch {
                // column may already exist on partial-migration retry
            }
        }

        // v40: actionParams on webhookRoutes. When destKind=action, this JSON
        // template is rendered against the payload, parsed, and spread into
        // the target action's ActionParams — so plugin-registered actions
        // (prstar_review, linear_process_issue, …) receive their expected
        // arg shape without an intermediate dispatcher worker. Nullable —
        // routes with no template fall back to passing the full envelope.
        registerMigration("v40_webhook_route_action_params") { db in
            do {
                try db.execute(sql: "ALTER TABLE webhookRoutes ADD COLUMN actionParams TEXT")
            } catch {
                // column may already exist on partial-migration retry
            }
        }

        // v41: attachments on emails. JSON array of attachment metadata
        // ({attachmentId, filename, size, contentType, contentDisposition})
        // captured at ingest so AFK replies and re-dispatched rows can tell
        // the receiving session what files rode along. Metadata only — the
        // bytes stay at the provider and are fetched on demand by
        // attachmentId. NULL = no attachments (or pre-v41 row). Also present
        // in the fresh-DB DDL, so this only fires on existing databases.
        registerMigration("v41_email_attachments") { db in
            do {
                try db.execute(sql: "ALTER TABLE emails ADD COLUMN attachments TEXT")
            } catch {
                // column may already exist on partial-migration retry
            }
        }

        // v42: watchers — filesystem event source primitive. A watcher config
        // row plus a per-fire event log. When a watched file event matches
        // pattern + trigger, the runner dispatches a task via mem_task_create
        // with source='watcher/<id>', substituting {{path}}/{{name}}/{{ext}}/
        // {{dir}}/{{event}}/{{watcher}} tokens in the prompt (or prepending a
        // preamble if none are present). watcher_events is append-only history
        // so the UI can render "Recent triggers" and auto-disable a watcher
        // after K consecutive failures without recomputing from tasks.
        registerMigration("v42_watchers") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS watchers (
                    id             TEXT PRIMARY KEY,
                    name           TEXT NOT NULL,
                    path           TEXT NOT NULL,
                    pattern        TEXT NOT NULL DEFAULT '*',
                    recursive      INTEGER NOT NULL DEFAULT 0,
                    trigger        TEXT NOT NULL DEFAULT 'file_added',
                    prompt         TEXT NOT NULL,
                    enabled        INTEGER NOT NULL DEFAULT 1,
                    cooldownMs     INTEGER NOT NULL DEFAULT 5000,
                    retryCount     INTEGER NOT NULL DEFAULT 2,
                    sizeThreshold  INTEGER,
                    lastError      TEXT,
                    consecutiveFailures INTEGER NOT NULL DEFAULT 0,
                    lastFiredAt    INTEGER,
                    createdAt      INTEGER NOT NULL,
                    updatedAt      INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS watchers_by_enabled
                ON watchers(enabled)
                """)
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS watcher_events (
                    id           TEXT PRIMARY KEY,
                    watcherId    TEXT NOT NULL,
                    path         TEXT NOT NULL,
                    eventType    TEXT NOT NULL,
                    firedAt      INTEGER NOT NULL,
                    taskId       TEXT,
                    status       TEXT NOT NULL,
                    error        TEXT
                )
                """)
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS watcher_events_by_watcher_time
                ON watcher_events(watcherId, firedAt DESC)
                """)
        }

        // v43: notifyTarget on calendarEvents + scheduledJobs. When set at
        // schedule-create time, fire dispatches a DM to that target (any
        // string dm_send resolves — session_id / worker_id / label /
        // peer_name / "supervisor") instead of spawning a fresh worker.
        // If the target isn't live at fire time, falls back to the worker-
        // spawn path so a durable schedule still fires. Nullable → old rows
        // fire as before.
        registerMigration("v43_scheduler_notify_target") { db in
            try db.execute(sql: "ALTER TABLE calendarEvents ADD COLUMN notifyTarget TEXT")
            try db.execute(sql: "ALTER TABLE scheduledJobs ADD COLUMN notifyTarget TEXT")
        }

        // v44: the model a worker actually runs on. Session-scoped, not
        // event-scoped — nothing clears it on completion. Seeded from the
        // spawn `--model` at registration when one was passed, then overwritten
        // by the sweeper from the transcript's last assistant turn, which is
        // the only source that knows what a worker spawned WITHOUT `--model`
        // (every pool worker) is running on. worker_event_complete/fail read
        // it first when attributing an event's tokens.
        registerMigration("v44_worker_model") { db in
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN model TEXT") } catch { /* column exists */ }
        }

        // v45: per-event delivery bookkeeping, so a session handed an event a
        // second time is told so (see WorkerEventDelivery). The backfill
        // treats every row that was ever assigned and is still open as
        // delivered once: those rows were pushed by a pusher whose record of
        // it lived only in memory, and the relaunch that runs this migration
        // is exactly the moment they get pushed again. Overcounting costs a
        // session one extra verification pass; undercounting is the silent
        // redelivery this column exists to end.
        registerMigration("v45_worker_event_deliveries") { db in
            do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN deliveryCount INTEGER NOT NULL DEFAULT 0") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN firstDeliveredAt INTEGER") } catch { /* column exists */ }
            do { try db.execute(sql: "ALTER TABLE workerEvents ADD COLUMN lastDeliveredToSession TEXT") } catch { /* column exists */ }
            try db.execute(sql: """
                UPDATE workerEvents
                SET deliveryCount = 1, firstDeliveredAt = assignedAt, lastDeliveredToSession = assignedTo
                WHERE deliveryCount = 0 AND assignedAt IS NOT NULL
                  AND status IN ('assigned', 'pending')
            """)
        }

        // v46: the Claude Code CLI version a worker's binary reported at spawn
        // (`<binary> --version`, cached per path + mtime in ClaudeCLIVersion).
        // Behavior changes ship in CLI updates with no model-id change, so a
        // baseline needs both. Session-scoped like `model`; registration
        // COALESCEs it so a re-register without one keeps the reading.
        registerMigration("v46_worker_cli_version") { db in
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN cliVersion TEXT") } catch { /* column exists */ }
        }

        // v47: when a worker entered 'draining' (unix ms), NULL otherwise. Read by
        // HealthMonitor.cycleLongDrainingWorkers, which cycles a slot left
        // draining with no event (12/16: five drained workers sat for ~20h with
        // fresh heartbeats until a human ran worker_cycle). Triggers keep it, not
        // the writers: 'draining' is set by worker_drain, worker_set_status,
        // worker_cycle's requeue, reclaimStrandedEvents and WorkerManager's drain
        // POSTs, and a column each writer must remember to stamp is the next
        // strand. The triggers fire only on a status CHANGE, so re-draining a
        // draining row (heartbeats preserve it) keeps the original time.
        registerMigration("v47_worker_draining_since") { db in
            do { try db.execute(sql: "ALTER TABLE workers ADD COLUMN drainingSince INTEGER") } catch { /* column exists */ }
            let nowMsSQL = "CAST(ROUND((julianday('now') - 2440587.5) * 86400000) AS INTEGER)"
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS workers_draining_since_on_update
                AFTER UPDATE OF status ON workers
                WHEN NEW.status IS NOT OLD.status
                BEGIN
                    UPDATE workers
                    SET drainingSince = CASE WHEN NEW.status = 'draining' THEN \(nowMsSQL) ELSE NULL END
                    WHERE rowid = NEW.rowid;
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS workers_draining_since_on_insert
                AFTER INSERT ON workers
                WHEN NEW.status = 'draining' AND NEW.drainingSince IS NULL
                BEGIN
                    UPDATE workers SET drainingSince = \(nowMsSQL) WHERE rowid = NEW.rowid;
                END
            """)
            // Rows already draining start their clock at the migration.
            try db.execute(sql: """
                UPDATE workers SET drainingSince = \(nowMsSQL)
                WHERE status = 'draining' AND drainingSince IS NULL
            """)
        }

        // v48: a pre-fire shell check on calendar events (CalendarCheck).
        // checkCommand runs first at fire time; exit 0 (and output matching
        // checkExpect, when set) records a PASS and spawns nothing, anything
        // else fires as before with the check's output in front of the
        // prompt. lastResult: calendar fires only kept a status string, so a
        // PASS (or "check exited 1; fired: Task created: …") had nowhere to go.
        // All nullable: old rows fire exactly as before.
        registerMigration("v48_calendar_check_command") { db in
            for column in ["checkCommand TEXT", "checkTimeoutSec INTEGER", "checkExpect TEXT", "lastResult TEXT"] {
                do { try db.execute(sql: "ALTER TABLE calendarEvents ADD COLUMN \(column)") } catch { /* column exists */ }
            }
        }
    }
}
