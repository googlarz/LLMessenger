// LLMessengerTests/DatabaseIntegrityTests.swift
// Tests DB schema, migrations, constraints, and graceful handling of corrupt data.
// These guard against the two highest-severity silent failures:
//   1. A migration that corrupts or loses user data on app upgrade
//   2. A corrupt DB row that crashes the UI on startup
import XCTest
import GRDB
@testable import LLMessenger

final class DatabaseIntegrityTests: XCTestCase {

    private func makeDB() throws -> AppDatabase { try AppDatabase(inMemory: true) }

    // MARK: - Schema completeness

    // If a migration adds a column in code but forgets to add it to the SQL,
    // GRDB will throw at runtime when that column is first accessed.
    // These tests verify the full schema is present after migration.

    func testAllExpectedTablesExistAfterMigration() throws {
        let db = try makeDB()
        let tables = try db.dbQueue.read { d in try d.tableExists("briefs") &&
            d.tableExists("messages") &&
            d.tableExists("briefCards") &&
            d.tableExists("conversationState") &&
            d.tableExists("serviceConfig") &&
            d.tableExists("serviceHealth") &&
            d.tableExists("briefCardSources") &&
            d.tableExists("llmRuns") &&
            d.tableExists("briefJobs") &&
            d.tableExists("briefJobMessages")
        }
        XCTAssertTrue(tables, "All expected tables must exist after AppDatabase migration")
    }

    func testBriefsTableHasFailedServicesColumn() throws {
        // v5_failed_services adds this column — if that migration is removed or broken,
        // BriefEngine crashes when trying to write failedServices
        let db = try makeDB()
        try db.dbQueue.read { d in
            let columns = try d.columns(in: "briefs").map(\.name)
            XCTAssertTrue(columns.contains("failedServices"),
                          "briefs.failedServices must exist — added in v5_failed_services migration")
        }
    }

    func testMessagesTableHasConversationNameColumn() throws {
        // v3_conversation_name adds this column — critical for displaying thread names in UI
        let db = try makeDB()
        try db.dbQueue.read { d in
            let columns = try d.columns(in: "messages").map(\.name)
            XCTAssertTrue(columns.contains("conversationName"),
                          "messages.conversationName must exist — added in v3_conversation_name migration")
        }
    }

    func testBriefCardsTableHasSourceMessageIdsColumn() throws {
        let db = try makeDB()
        try db.dbQueue.read { d in
            let columns = try d.columns(in: "briefCards").map(\.name)
            XCTAssertTrue(columns.contains("sourceMessageIds"),
                          "briefCards.sourceMessageIds must exist — used by BriefEngine validation")
        }
    }

    func testConversationStateTableHasPrimaryKey() throws {
        // (service, conversationId) is the composite PK — if missing, upsert would produce duplicates
        let db = try makeDB()
        try db.dbQueue.write { d in
            let state = ConversationState(service: "signal", conversationId: "c1",
                                          lastSeenMessageId: nil, lastSummarizedMessageId: nil,
                                          rollingSummary: "First", participants: nil,
                                          knownEntities: nil, unresolvedActions: nil,
                                          lastBriefCardId: nil, prioritySignals: nil,
                                          sourceMessageIds: nil, updatedAt: Date())
            try state.save(d)
            // Saving again with same PK must update, not insert
            var updated = state
            updated.rollingSummary = "Second"
            try updated.save(d)

            let count = try ConversationState
                .filter(Column("service") == "signal")
                .filter(Column("conversationId") == "c1")
                .fetchCount(d)
            XCTAssertEqual(count, 1,
                           "ConversationState upsert must update existing row — composite PK (service, conversationId) must be enforced")
        }
    }

    func testBriefPromptHotPathIndexesExist() throws {
        let db = try makeDB()
        let indexes = try db.dbQueue.read { database in
            Set(try String.fetchAll(
                database,
                sql: "SELECT name FROM sqlite_master WHERE type = 'index'"
            ))
        }

        XCTAssertTrue(indexes.contains("messages_on_briefId_isSent_service_timestamp"))
        XCTAssertTrue(indexes.contains("briefCards_on_service_conversation_createdAt"))
    }

    func testTriageEventsHaveDurableMessageIdentity() throws {
        let db = try makeDB()
        try db.dbQueue.read { database in
            let columns = try database.columns(in: "triageEvents").map(\.name)
            XCTAssertTrue(columns.contains("messageId"))

            let indexes = Set(try String.fetchAll(
                database,
                sql: "SELECT name FROM sqlite_master WHERE type = 'index'"
            ))
            XCTAssertTrue(indexes.contains("triageEvents_on_service_conversation_messageId"))
        }
    }

    func testLLMRunsHavePerformanceTelemetryColumns() throws {
        let db = try makeDB()
        try db.dbQueue.read { database in
            let columns = Set(try database.columns(in: "llmRuns").map(\.name))
            XCTAssertTrue(columns.isSuperset(of: [
                "purpose", "durationMs", "requestedMaxTokens", "wasTruncated"
            ]))
        }
    }

    // MARK: - Duplicate message constraint

    func testDuplicateMessageIdentityIsRejectedByUniqueConstraint() throws {
        // messages has UNIQUE(service, conversationId, messageId) — duplicate inserts with .ignore don't double-store
        let db = try makeDB()
        try db.dbQueue.write { d in
            var m1 = Message(briefId: nil, service: "signal", conversationId: "c1",
                             conversationName: nil, messageId: "msg-dup",
                             sender: "Alice", text: "First", timestamp: Date(), isSent: false)
            try m1.insert(d)

            var m2 = Message(briefId: nil, service: "signal", conversationId: "c1",
                             conversationName: nil, messageId: "msg-dup",
                             sender: "Alice", text: "Second attempt", timestamp: Date(), isSent: false)
            try m2.insert(d, onConflict: .ignore)

            let count = try Message.filter(Column("messageId") == "msg-dup").fetchCount(d)
            XCTAssertEqual(count, 1, "Duplicate (service, conversationId, messageId) must not be stored — UNIQUE constraint + INSERT OR IGNORE")

            let stored = try Message.filter(Column("messageId") == "msg-dup").fetchOne(d)
            XCTAssertEqual(stored?.text, "First", "Original message must be preserved on conflict")
        }
    }

    func testSameMessageIdOnDifferentServicesIsAllowed() throws {
        // The unique constraint is on (service, messageId), not just messageId
        let db = try makeDB()
        try db.dbQueue.write { d in
            var m1 = Message(briefId: nil, service: "signal", conversationId: "c1",
                             conversationName: nil, messageId: "shared-id",
                             sender: "Alice", text: "Signal msg", timestamp: Date(), isSent: false)
            try m1.insert(d)

            var m2 = Message(briefId: nil, service: "telegram", conversationId: "c2",
                             conversationName: nil, messageId: "shared-id",
                             sender: "Bob", text: "Telegram msg", timestamp: Date(), isSent: false)
            try m2.insert(d)  // must not throw — different service

            let count = try Message.filter(Column("messageId") == "shared-id").fetchCount(d)
            XCTAssertEqual(count, 2, "Same messageId on different services must both be stored — constraint is on (service, messageId)")
        }
    }

    // MARK: - Cascade deletion

    func testDeletingBriefCascadesToBriefCards() async throws {
        // briefCards has ON DELETE CASCADE referencing briefs
        let db = try makeDB()
        let briefId: Int64 = try await db.dbQueue.write { d in
            var b = Brief(createdAt: Date(), status: "ready", services: "[\"signal\"]",
                          openingSummary: nil, notificationText: "x", episodicSummary: nil)
            try b.insert(d)
            let id = b.id!
            let card = BriefCardRecord(id: "signal-c1-1", briefId: id,
                                       service: "signal", conversationId: "c1",
                                       conversationTitle: nil, headline: "H",
                                       priority: "medium", summary: "S",
                                       actionItems: "[]", callbackText: nil,
                                       sourceMessageIds: "[\"m1\"]", createdAt: Date())
            try card.insert(d)
            return id
        }

        // Verify card exists
        let cardsBefore = try await db.dbQueue.read { d in
            try BriefCardRecord.filter(Column("briefId") == briefId).fetchCount(d)
        }
        XCTAssertEqual(cardsBefore, 1)

        // Delete the brief
        _ = try await db.dbQueue.write { d in
            try Brief.deleteOne(d, key: briefId)
        }

        // Card must be gone too
        let cardsAfter = try await db.dbQueue.read { d in
            try BriefCardRecord.filter(Column("briefId") == briefId).fetchCount(d)
        }
        XCTAssertEqual(cardsAfter, 0, "Deleting a Brief must cascade-delete its BriefCards")
    }

    // MARK: - Corrupt data graceful handling

    @MainActor
    func testBriefWithCorruptServicesJSONDoesNotCrashAppState() async throws {
        // If a DB row has malformed JSON in services, AppState.refreshBriefs must not crash.
        // This can happen after a failed write, manual DB edit, or future schema change.
        let db = try makeDB()
        try await db.dbQueue.write { d in
            // Insert a brief with invalid JSON in services field
            try d.execute(
                sql: "INSERT INTO briefs (createdAt, status, services, notificationText) VALUES (?, ?, ?, ?)",
                arguments: [Date(), "ready", "NOT_VALID_JSON", "x"]
            )
        }

        let mock = MockLLMClient()
        let appState = AppState(database: db, llmClient: mock, llmModel: "test", basePrompt: "B")

        // Must not crash — it reads all briefs including the corrupt one
        await appState.refreshBriefs().value

        // The corrupt brief is still in the list (it loads as-is, services decode gracefully)
        XCTAssertGreaterThanOrEqual(appState.briefs.count, 1,
                                    "AppState must load briefs even when services JSON is malformed")
    }

    @MainActor
    func testBriefWithNullFailedServicesLoadsWithoutCrash() async throws {
        // failedServices is nullable — nil must not cause any issue
        let db = try makeDB()
        try await db.dbQueue.write { d in
            var b = Brief(createdAt: Date(), status: "ready", services: "[\"signal\"]",
                          openingSummary: nil, notificationText: "x", episodicSummary: nil)
            try b.insert(d)
        }

        let mock = MockLLMClient()
        let appState = AppState(database: db, llmClient: mock, llmModel: "test", basePrompt: "B")
        await appState.refreshBriefs().value

        XCTAssertEqual(appState.briefs.count, 1)
        XCTAssertNil(appState.briefs.first?.failedServices,
                     "Brief with null failedServices must load correctly — failedServices is optional")
    }

    // MARK: - Migration idempotence

    func testOpeningAlreadyMigratedDatabaseDoesNotFail() throws {
        // Running AppDatabase.init on an already-migrated DB must not throw
        // (GRDB's migrator tracks applied migrations and skips them)
        let db1 = try makeDB()
        // AppDatabase(inMemory:) creates a fresh in-memory DB each time,
        // so we can't test real re-migration without a file. Instead verify
        // that migrator ran all migrations exactly once.
        let migrationCount = try db1.dbQueue.read { d in
            try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM grdb_migrations") ?? 0
        }
        // A second fresh open must record the identical set — and the count
        // must cover at least the migrations known when this test was last
        // touched (don't hardcode the exact number; it rots on every new one).
        XCTAssertGreaterThanOrEqual(migrationCount, 17,
                                    "Fresh DB must run every registered migration")
        let db2 = try makeDB()
        let secondCount = try db2.dbQueue.read { d in
            try Int.fetchOne(d, sql: "SELECT COUNT(*) FROM grdb_migrations") ?? 0
        }
        XCTAssertEqual(migrationCount, secondCount,
                       "Migration set must be deterministic across opens")
    }

    func testReopeningDatabaseDoesNotReMigrate() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reopen_test_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try AppDatabase(path: url.path)
        // Re-opening should succeed without error
        let db2 = try AppDatabase(path: url.path)
        XCTAssertNotNil(db2)
    }

    func testEveryHistoricalMigrationBoundaryUpgradesToCurrentSchema() throws {
        let current = try makeDB()
        let identifiers = try current.dbQueue.read { database in
            try String.fetchAll(
                database,
                sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"
            )
        }
        XCTAssertFalse(identifiers.isEmpty)

        for identifier in identifiers {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("migration-\(identifier)-\(UUID().uuidString).db")
            defer { removeDatabaseFiles(at: url) }

            var historical: DatabaseQueue? = try DatabaseQueue(path: url.path)
            try AppDatabase.makeMigrator().migrate(
                try XCTUnwrap(historical),
                upTo: identifier
            )
            historical = nil

            let upgraded = try AppDatabase(path: url.path)
            try upgraded.integrityCheck()
            let applied = try upgraded.dbQueue.read { database in
                try String.fetchAll(
                    database,
                    sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"
                )
            }
            XCTAssertEqual(applied, identifiers, "Upgrade failed from \(identifier)")
        }
    }

    func testV1DataSurvivesUpgradeToCurrentSchema() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-v1-data-\(UUID().uuidString).db")
        defer { removeDatabaseFiles(at: url) }

        var historical: DatabaseQueue? = try DatabaseQueue(path: url.path)
        try AppDatabase.makeMigrator().migrate(try XCTUnwrap(historical), upTo: "v1_schema")
        try historical?.write { database in
            try database.execute(
                sql: """
                    INSERT INTO messages
                        (service, conversationId, messageId, sender, text, timestamp, isSent)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: ["signal", "legacy-conversation", "legacy-message", "Alice", "Keep me", Date(), false]
            )
            try database.execute(
                sql: """
                    INSERT INTO serviceConfig
                        (service, enabled, pollIntervalMinutes, fetchMode, fetchLimit, privacyMode)
                    VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: ["signal", true, 30, "time", 50, "eager"]
            )
        }
        historical = nil

        let upgraded = try AppDatabase(path: url.path)
        let message = try upgraded.dbQueue.read { database in
            try Message.filter(Column("messageId") == "legacy-message").fetchOne(database)
        }
        XCTAssertEqual(message?.text, "Keep me")
        let config = try upgraded.dbQueue.read { database in
            try ServiceConfig.fetchOne(database, key: "signal")
        }
        XCTAssertEqual(config?.pollIntervalSeconds, 900)
        XCTAssertEqual(config?.privacyMode, "eager")
    }

    private func removeDatabaseFiles(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    func testCascadedDeleteRemovesSources() throws {
        // briefCards → briefs (onDelete: .cascade)
        // briefCardSources → briefCards (onDelete: .cascade)
        // Deleting a brief must remove its cards and their sources.
        let db = try makeDB()
        try db.dbQueue.write { d in
            var b = Brief(createdAt: Date(), status: "ready", services: "[\"signal\"]",
                          openingSummary: nil, notificationText: "x", episodicSummary: nil)
            try b.insert(d)
            let briefId = b.id!

            let card = BriefCardRecord(id: "card-cascade-1", briefId: briefId,
                                       service: "signal", conversationId: "c1",
                                       conversationTitle: nil, headline: "H",
                                       priority: "medium", summary: "S",
                                       actionItems: "[]", callbackText: nil,
                                       sourceMessageIds: "[\"m1\"]", createdAt: Date())
            try card.insert(d)

            var source = BriefCardSource(id: nil,
                                         briefCardId: "card-cascade-1",
                                         messageRowId: nil,
                                         service: "signal",
                                         messageId: "m1",
                                         sourceRole: "primary",
                                         quoteText: nil,
                                         createdAt: Date())
            try source.insert(d)

            // Verify source exists before deletion
            let sourcesBefore = try BriefCardSource
                .filter(Column("briefCardId") == "card-cascade-1")
                .fetchCount(d)
            XCTAssertEqual(sourcesBefore, 1)

            // Delete brief — cascades to cards, which cascades to sources
            try Brief.deleteOne(d, key: briefId)

            let sourcesAfter = try BriefCardSource
                .filter(Column("briefCardId") == "card-cascade-1")
                .fetchCount(d)
            XCTAssertEqual(sourcesAfter, 0,
                           "Deleting a Brief must cascade through BriefCards to remove BriefCardSources")
        }
    }

    // MARK: - Store recovery only on real corruption

    func testOnlyCorruptionErrorsCountAsCorruption() {
        XCTAssertTrue(AppDatabase.isCorruption(DatabaseError(resultCode: .SQLITE_CORRUPT)))
        XCTAssertTrue(AppDatabase.isCorruption(DatabaseError(resultCode: .SQLITE_NOTADB)))
        // A lock held by another process, a full disk or a permissions problem must
        // never make the app move the user's database aside.
        XCTAssertFalse(AppDatabase.isCorruption(DatabaseError(resultCode: .SQLITE_BUSY)))
        XCTAssertFalse(AppDatabase.isCorruption(DatabaseError(resultCode: .SQLITE_LOCKED)))
        XCTAssertFalse(AppDatabase.isCorruption(DatabaseError(resultCode: .SQLITE_FULL)))
        XCTAssertFalse(AppDatabase.isCorruption(DatabaseError(resultCode: .SQLITE_CANTOPEN)))
        XCTAssertFalse(AppDatabase.isCorruption(CocoaError(.fileReadNoPermission)))
    }

    func testGarbageFileIsRecognisedAsCorruption() throws {
        let path = NSTemporaryDirectory() + "llm-garbage-\(UUID().uuidString).db"
        try Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertThrowsError(try AppDatabase(path: path)) { error in
            XCTAssertTrue(AppDatabase.isCorruption(error), "got \(error)")
        }
    }

    // MARK: - Moving the store aside

    func testMoveStoreAsideRenamesStoreAndSiblingsOnly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("llm-aside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("llmessenger.db").path
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try Data(Array(suffix.utf8) + [0x1]).write(to: URL(fileURLWithPath: db + suffix))
        }
        try Data("unrelated".utf8).write(to: dir.appendingPathComponent("other.txt"))

        let moved = try AppDatabase.moveStoreAside(at: db, stamp: 1234)

        XCTAssertEqual(moved.map { URL(fileURLWithPath: $0).lastPathComponent },
                       ["llmessenger.db.corrupt-1234", "llmessenger.db.corrupt-1234-wal",
                        "llmessenger.db.corrupt-1234-shm", "llmessenger.db.corrupt-1234-journal"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(),
                       ["llmessenger.db.corrupt-1234", "llmessenger.db.corrupt-1234-journal",
                        "llmessenger.db.corrupt-1234-shm", "llmessenger.db.corrupt-1234-wal", "other.txt"])
        // Contents are preserved, not deleted.
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: db + ".corrupt-1234-wal")), Data(Array("-wal".utf8) + [0x1]))
    }

    func testMoveStoreAsideSkipsMissingSiblingsAndMissingStore() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("llm-aside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("llmessenger.db").path
        XCTAssertTrue(try AppDatabase.moveStoreAside(at: db, stamp: 1).isEmpty)

        try Data("x".utf8).write(to: URL(fileURLWithPath: db))
        let moved = try AppDatabase.moveStoreAside(at: db, stamp: 2)
        XCTAssertEqual(moved, [db + ".corrupt-2"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: db))
    }
}
