import Foundation
import GRDB
import XCTest
@testable import LLMessenger

final class iMessageAdapterTests: XCTestCase {
    func testExtractTextFromLegacyAttributedBodyTypedstream() throws {
        let selector = NSSelectorFromString("archivedDataWithRootObject:")
        let archiver = try XCTUnwrap(NSClassFromString("NSArchiver") as? NSObject.Type)
        let attributedText = NSAttributedString(string: "  Legacy iMessage body  ")
        let data = try XCTUnwrap(
            archiver.perform(selector, with: attributedText)?.takeUnretainedValue() as? Data
        )

        XCTAssertEqual(
            iMessageAdapter.extractTextFromAttributedBody(data),
            "Legacy iMessage body"
        )
    }

    private let handle = "+15555550123"

    private func makeChatDB() throws -> DatabaseQueue {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("imessage-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("chat.db").path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE chat (guid TEXT, style INTEGER, service_name TEXT, display_name TEXT);
                CREATE TABLE handle (id TEXT, service TEXT);
                CREATE TABLE message (text TEXT, date INTEGER, handle_id INTEGER, is_from_me INTEGER,
                                      attributedBody BLOB);
                CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
                CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
                """)
        }
        return queue
    }

    private func addChat(_ id: Int, service: String, to queue: DatabaseQueue,
                         chatService: String? = nil, isGroup: Bool = false) throws {
        let guid = "\(chatService ?? service);\(isGroup ? "+" : "-");\(handle)"
        try queue.write { db in
            try db.execute(sql: "INSERT INTO chat (rowid, guid, style, service_name) VALUES (?, ?, ?, ?)",
                           arguments: [id, guid, isGroup ? 43 : 45, chatService ?? service])
            try db.execute(sql: "INSERT INTO handle (rowid, id, service) VALUES (?, ?, ?)",
                           arguments: [id, handle, service])
            try db.execute(sql: "INSERT INTO chat_handle_join VALUES (?, ?)", arguments: [id, id])
        }
    }

    private func addMessage(_ id: Int, chat: Int, text: String?, to queue: DatabaseQueue,
                            fromMe: Bool = false, blob: Data? = nil, date: Int64? = nil) throws {
        let nowNs = Int64(Date().timeIntervalSinceReferenceDate) * 1_000_000_000
        try queue.write { db in
            try db.execute(sql: "INSERT INTO message (rowid, text, date, handle_id, is_from_me, attributedBody) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [id, text, date ?? nowNs + Int64(id), chat, fromMe, blob])
            try db.execute(sql: "INSERT INTO chat_message_join VALUES (?, ?)", arguments: [chat, id])
        }
    }

    func testSentDMKeepsItsChatRecipientWhenMessageHandleAppears() async throws {
        let chatDB = try makeChatDB()
        try addChat(1, service: "iMessage", to: chatDB)
        try addMessage(1, chat: 1, text: "Sent message", to: chatDB, fromMe: true)
        try await chatDB.write { db in
            try db.execute(sql: "UPDATE message SET handle_id = NULL WHERE rowid = 1")
        }

        let adapter = iMessageAdapter(database: chatDB)
        let store = try AppDatabase(inMemory: true)
        let ingestion = MessageIngestionCoordinator(database: store)
        let since = Date().addingTimeInterval(-3600)
        let first = try await ingestion.ingest(
            service: adapter.serviceID, adapter: adapter, config: FetchConfig(mode: .byTime(since: since))
        )

        XCTAssertEqual(first.newMessages.map(\.conversationId), [handle])

        try await chatDB.write { db in
            try db.execute(sql: "INSERT INTO handle (rowid, id, service) VALUES (2, 'alias@example.test', 'iMessage')")
            try db.execute(sql: "UPDATE message SET handle_id = 2 WHERE rowid = 1")
        }
        let replay = try await ingestion.ingest(
            service: adapter.serviceID, adapter: adapter, config: FetchConfig(mode: .byCount(last: 10))
        )

        XCTAssertEqual(replay.messageCount, 1)

        let conversationIDs = try await store.dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT conversationId FROM messages WHERE messageId = 'imsg-1' ORDER BY id")
        }
        XCTAssertEqual(conversationIDs, [handle])
    }

    func testMergedDMKeepsItsIDAndRepliesUsingLatestIncomingService() async throws {
        let db = try makeChatDB()
        try addChat(1, service: "iMessage", to: db)
        try addChat(2, service: "SMS", to: db)
        try addMessage(1, chat: 1, text: "Older iMessage", to: db)
        try addMessage(2, chat: 2, text: "Latest incoming SMS", to: db)
        try addMessage(3, chat: 1, text: "Later outgoing iMessage", to: db, fromMe: true)
        let adapter = iMessageAdapter(database: db)

        let result = try await adapter.fetch(config: FetchConfig(mode: .byTime(since: Date().addingTimeInterval(-3600))))
        XCTAssertEqual(result.conversations.map(\.id), [handle])
        XCTAssertEqual(result.conversations.first?.messages.count, 3)
        let sms = try await adapter.sendArguments(conversationID: handle, text: "reply")
        XCTAssertTrue(sms[1].contains("service type = SMS"))
        XCTAssertFalse(sms[1].contains("service type = iMessage"))
        XCTAssertEqual(Array(sms.suffix(2)), [handle, "reply"])

        try addMessage(4, chat: 1, text: "New incoming iMessage", to: db)
        let imessage = try await adapter.sendArguments(conversationID: handle, text: "reply")
        XCTAssertTrue(imessage[1].contains("service type = iMessage"))
        XCTAssertFalse(imessage[1].contains("service type = SMS"))
    }

    func testRCSHandleAndSMSOnlyChatUseSMSService() async throws {
        for (service, chatService) in [("RCS", "any"), ("SMS", "SMS")] {
            let db = try makeChatDB()
            try addChat(1, service: service, to: db, chatService: chatService)
            try addMessage(1, chat: 1, text: "message", to: db)
            let adapter = iMessageAdapter(database: db)
            let args = try await adapter.sendArguments(conversationID: handle, text: "reply")
            XCTAssertTrue(args[1].contains("service type = SMS"), service)
            XCTAssertFalse(args[1].contains("service type = iMessage"), service)
        }
    }

    func testSMSGroupTargetsItsExactChat() async throws {
        let db = try makeChatDB()
        try addChat(1, service: "SMS", to: db, isGroup: true)
        let adapter = iMessageAdapter(database: db)
        let guid = "SMS;+;\(handle)"
        let args = try await adapter.sendArguments(conversationID: guid, text: "group reply")
        XCTAssertTrue(args[1].contains("every chat of targetService whose id is chatID"))
        XCTAssertFalse(args[1].contains("buddy"))
        XCTAssertEqual(Array(args.suffix(2)), [guid, "group reply"])
    }
    func testByCountWalksNewestFirstAndSkipsUnusableRows() async throws {
        let db = try makeChatDB()
        try addChat(1, service: "iMessage", to: db)
        let date = Int64(Date().timeIntervalSinceReferenceDate) * 1_000_000_000
        for id in 1...8 {
            try addMessage(id, chat: 1, text: "m\(id)", to: db, date: date + Int64(id / 2))
        }
        try addMessage(9, chat: 1, text: nil, to: db, date: date + 5)
        try await db.write { db in
            try db.execute(sql: "UPDATE message SET handle_id = NULL, is_from_me = 1, text = 'orphan' WHERE rowid = 9")
            try db.execute(sql: "UPDATE chat SET guid = 'iMessage;legacy;555' WHERE rowid = 1")
        }

        nonisolated(unsafe) var statements: [String] = []
        try await db.read { db in db.trace { statements.append(String(describing: $0)) } }
        let adapter = iMessageAdapter(database: db)
        let result = try await adapter.fetch(config: FetchConfig(mode: .byCount(last: 3)))
        XCTAssertEqual(result.conversations.first?.messages.map(\.text), ["m6", "m7", "m8"])
        XCTAssertTrue(statements.contains { $0.contains("ORDER BY m.date DESC") })
        let empty = try await adapter.fetch(config: FetchConfig(mode: .byCount(last: 0)))
        XCTAssertTrue(empty.conversations.isEmpty)
    }

}
