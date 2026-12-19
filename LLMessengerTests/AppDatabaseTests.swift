import XCTest
import GRDB
@testable import LLMessenger

final class AppDatabaseTests: XCTestCase {

    func testV37MessageIdentityUpgradePreservesRowsAndDependencies() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator()
        try migrator.migrate(queue, upTo: "v37_demo_service_config_snapshot")

        func messageSchema(_ db: Database) throws -> [Row] {
            try Row.fetchAll(db, sql: """
                SELECT type, name, sql FROM sqlite_master
                WHERE tbl_name = 'messages' AND type IN ('table', 'index') ORDER BY name
                """)
        }

        func dependencies(_ db: Database) throws -> [Row] {
            try Row.fetchAll(db, sql: """
                SELECT type, name, sql FROM sqlite_master
                WHERE (tbl_name = 'messages' AND type IN ('trigger', 'index') AND sql IS NOT NULL)
                   OR name GLOB 'messages_fts*'
                   OR name IN ('briefs', 'briefCards', 'briefCardSources', 'briefJobs',
                               'briefJobMessages', 'briefProvenance')
                ORDER BY name
                """)
        }

        func contents(_ db: Database) throws -> [[Row]] {
            try [
                Row.fetchAll(db, sql: "SELECT rowid, * FROM messages ORDER BY id"),
                Row.fetchAll(db, sql: "SELECT * FROM briefCardSources"),
                Row.fetchAll(db, sql: "SELECT * FROM briefJobMessages"),
                Row.fetchAll(db, sql: "SELECT * FROM briefProvenance"),
                Row.fetchAll(db, sql: """
                    SELECT a.id, c.evidenceMessageId, m.id AS messageRowId
                    FROM agentActions a
                    JOIN commitments c ON c.id = a.commitmentId
                    JOIN messages m ON m.service = c.service AND m.conversationId = c.conversationId
                        AND m.messageId = c.evidenceMessageId
                    """),
                Row.fetchAll(db, sql: "SELECT rowid, text FROM messages_fts WHERE messages_fts MATCH 'fixture' ORDER BY rowid")
            ]
        }

        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO briefs(id, createdAt, services, notificationText)
                  VALUES (7, 0, '[]', 'fixture');
                INSERT INTO messages(id, briefId, service, conversationId, messageId, sender, text, timestamp)
                  VALUES (12, 7, 'telegram', 'one', '42', 'Alice', 'fixture telegram', 0),
                         (31, NULL, 'signal', 'two', '42', 'Bob', 'fixture signal', 0),
                         (76, NULL, 'imessage', 'three', '53', 'Carol', 'fixture imessage', 0),
                         (1000, NULL, 'signal', 'four', 'deleted', 'Dan', 'fixture deleted', 0);
                DELETE FROM messages WHERE id = 1000;
                INSERT INTO briefCards(id, briefId, service, conversationId, headline, priority,
                                       summary, actionItems, sourceMessageIds, createdAt)
                  VALUES ('card', 7, 'telegram', 'one', 'headline', 'low', 'summary', '[]', '["42"]', 0);
                INSERT INTO briefCardSources(briefCardId, messageRowId, service, messageId, sourceRole, createdAt)
                  VALUES ('card', 12, 'telegram', '42', 'quote', 0);
                INSERT INTO briefJobs(id, kind, status, createdAt, updatedAt)
                  VALUES (3, 'automatic', 'queued', 0, 0);
                INSERT INTO briefJobMessages(jobId, messageRowId) VALUES (3, 31);
                INSERT INTO briefProvenance(briefId, service, conversationId) VALUES (7, 'telegram', 'one');
                INSERT INTO commitments(id, direction, service, conversationId, conversationName,
                                        what, evidenceMessageId, createdAt)
                  VALUES (5, 'they_owe', 'telegram', 'one', 'One', 'Follow up', '42', 0);
                INSERT INTO agentActions(id, kind, service, conversationId, conversationName, title,
                                         payload, reasoning, createdAt, commitmentId)
                  VALUES (9, 'follow_up', 'telegram', 'one', 'One', 'Follow up', '{}', 'Fixture', 0, 5);
                """)
            // If the old key rejects a pair even across conversations, any two rows
            // that would collide on the new triple would already collide on that pair.
            XCTAssertThrowsError(try db.execute(sql: """
                INSERT INTO messages(service, conversationId, messageId, sender, text, timestamp)
                VALUES ('telegram', 'other', '42', 'Alice', 'fixture', 0)
                """))
            XCTAssertEqual(try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM (
                    SELECT service, conversationId, messageId FROM messages
                    GROUP BY service, conversationId, messageId HAVING COUNT(*) > 1
                )
                """), 0)
        }

        let before = try queue.read { try contents($0) }
        XCTAssertEqual(before.map(\.count), [3, 1, 1, 1, 1, 3])
        let oldDependencies = try queue.read { try dependencies($0) }
        XCTAssertEqual(oldDependencies.map { $0["name"] as String }.sorted(), [
            "briefCardSources", "briefCards", "briefJobMessages", "briefJobs", "briefProvenance", "briefs",
            "messages_ad", "messages_ai", "messages_au",
            "messages_fts", "messages_fts_config", "messages_fts_data", "messages_fts_docsize", "messages_fts_idx",
            "messages_on_briefId", "messages_on_briefId_isSent_service_timestamp",
            "messages_on_briefId_isSent_timestamp", "messages_on_isSent_timestamp",
            "messages_on_service_conversation", "messages_on_service_conversation_timestamp",
            "messages_on_service_timestamp", "messages_on_timestamp"
        ].sorted())

        try migrator.migrate(queue)
        let fresh = try AppDatabase(inMemory: true)
        let freshSchema = try fresh.dbQueue.read { try messageSchema($0) }
        try queue.write { db in
            XCTAssertEqual(try messageSchema(db), freshSchema)
            XCTAssertEqual(try dependencies(db), oldDependencies)
            XCTAssertEqual(try contents(db), before)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
            try db.execute(sql: "INSERT INTO messages_fts(messages_fts, rank) VALUES ('integrity-check', 1)")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            XCTAssertEqual(try Bool.fetchOne(db, sql: "PRAGMA foreign_keys"), true)

            let insert = """
                INSERT OR IGNORE INTO messages(service, conversationId, messageId, sender, text, timestamp)
                VALUES ('telegram', 'other', '42', 'Dora', 'fixture new', 0)
                """
            try db.execute(sql: insert)
            guard db.changesCount == 1 else {
                return XCTFail("v38 must accept the same native ID in a different dialog")
            }
            let insertedID = db.lastInsertedRowID
            XCTAssertGreaterThan(insertedID, 1000)
            try db.execute(sql: insert)
            XCTAssertEqual(db.changesCount, 0)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages"), 4)
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT rowid FROM messages_fts WHERE messages_fts MATCH 'new'"), insertedID)
            try db.execute(sql: "UPDATE messages SET text = 'updated' WHERE id = 12")
            XCTAssertEqual(try Int64.fetchOne(db, sql: "SELECT rowid FROM messages_fts WHERE messages_fts MATCH 'updated'"), 12)
            try db.execute(sql: "DELETE FROM messages WHERE id IN (12, 31)")
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messages_fts WHERE messages_fts MATCH 'updated'"), 0)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT messageRowId FROM briefCardSources"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM briefJobMessages"), 0)
            try db.execute(sql: "UPDATE messages SET briefId = 7 WHERE id = 76")
            try db.execute(sql: "DELETE FROM briefs WHERE id = 7")
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT briefId FROM messages WHERE id = 76"))
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM briefProvenance"), 0)
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }

    func testDatabaseCreatesTablesOnInit() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.read { db in
            XCTAssertTrue(try db.tableExists("briefs"))
            XCTAssertTrue(try db.tableExists("messages"))
            XCTAssertTrue(try db.tableExists("serviceConfig"))
            XCTAssertTrue(try db.tableExists("serviceHealth"))
            XCTAssertTrue(try db.tableExists("conversationState"))
            XCTAssertTrue(try db.tableExists("briefCards"))
            XCTAssertTrue(try db.tableExists("briefCardSources"))
            XCTAssertTrue(try db.tableExists("llmRuns"))
        }
    }

    func testMessageInsertAndFetch() throws {
        let db = try AppDatabase(inMemory: true)
        var message = Message(
            briefId: nil, service: "telegram",
            conversationId: "123", messageId: "msg_1",
            sender: "João", text: "hello", timestamp: Date(), isSent: false
        )
        try db.dbQueue.write { db in try message.insert(db) }

        let fetched = try db.dbQueue.read { db in
            try Message.fetchOne(db, key: message.id!)
        }
        XCTAssertEqual(fetched?.text, "hello")
    }

    func testMessageDeduplicatesByServiceConversationAndMessageID() throws {
        let db = try AppDatabase(inMemory: true)
        var msg = Message(briefId: nil, service: "telegram", conversationId: "123",
                          messageId: "msg_1", sender: "João", text: "hello",
                          timestamp: Date(), isSent: false)
        try db.dbQueue.write { db in
            try msg.insert(db)
            XCTAssertThrowsError(try msg.insert(db))
        }
    }

    func testServiceConfigDefault() throws {
        let config = ServiceConfig.default(for: "telegram")
        XCTAssertEqual(config.service, "telegram")
        XCTAssertTrue(config.enabled)
        XCTAssertEqual(config.pollIntervalMinutes, 30)
        XCTAssertEqual(config.fetchMode, "time")
        XCTAssertEqual(config.fetchLimit, 50)
        XCTAssertEqual(config.privacyMode, "on_demand")
    }

    func testBriefInsertAndFetch() throws {
        let db = try AppDatabase(inMemory: true)
        var brief = Brief(
            createdAt: Date(), status: "ready",
            services: "[\"telegram\"]",
            openingSummary: nil,
            notificationText: "3 new messages",
            episodicSummary: nil
        )
        try db.dbQueue.write { db in try brief.insert(db) }
        let fetched = try db.dbQueue.read { db in
            try Brief.fetchOne(db, key: brief.id!)
        }
        XCTAssertEqual(fetched?.notificationText, "3 new messages")
        XCTAssertNil(fetched?.openingSummary)
        XCTAssertEqual(fetched?.pinned, false, "Newly inserted brief without explicit pinned should default to false")
    }

    func testBriefsPinnedColumnExists() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.read { db in
            let columns = try db.columns(in: "briefs")
            XCTAssertTrue(columns.contains { $0.name == "pinned" },
                          "briefs table must have a 'pinned' column")
        }
    }

    func testMessagesFTSTableExists() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.read { db in
            let exists = try db.tableExists("messages_fts")
            XCTAssertTrue(exists, "messages_fts virtual table must exist after migration")
        }
    }

    func testBriefsFTSTableExists() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.read { db in
            let exists = try db.tableExists("briefs_fts")
            XCTAssertTrue(exists, "briefs_fts virtual table must exist after migration")
        }
    }

    func testMessagesFTSTriggerKeepsSync() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.write { db in
            var msg = Message(briefId: nil, service: "signal", conversationId: "c1",
                              messageId: "m1", sender: "Alice",
                              text: "Hello world from Alice",
                              timestamp: Date(), isSent: false)
            try msg.insert(db)
        }
        try db.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql:
                "SELECT rowid FROM messages_fts WHERE messages_fts MATCH 'world'")
            XCTAssertEqual(rows.count, 1)
        }
    }

    func testBriefsFTSTriggerKeepsSync() throws {
        let db = try AppDatabase(inMemory: true)
        try db.dbQueue.write { db in
            var brief = Brief(
                createdAt: Date(), status: "ready",
                services: "[\"telegram\"]",
                openingSummary: nil,
                notificationText: "Breaking news from the agency",
                episodicSummary: nil
            )
            try brief.insert(db)
        }
        try db.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql:
                "SELECT rowid FROM briefs_fts WHERE briefs_fts MATCH 'breaking'")
            XCTAssertEqual(rows.count, 1, "briefs_fts virtual table must be kept in sync with briefs table")
        }
    }
}
