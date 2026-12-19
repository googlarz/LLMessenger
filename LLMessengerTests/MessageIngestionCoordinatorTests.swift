import XCTest
import GRDB
@testable import LLMessenger

private final class IngestionTestAdapter: MessengerAdapter, @unchecked Sendable {
    let serviceID: String
    var healthStatus: AdapterHealthResult.Status = .ok
    var fetchCallCount = 0
    var fetchConfigs: [FetchConfig] = []
    var delayNanoseconds: UInt64 = 0
    var result: AdapterFetchResult

    init(serviceID: String = "shared", messageID: String = "m1") {
        self.serviceID = serviceID
        self.result = AdapterFetchResult(conversations: [
            AdapterConversation(
                id: "c1",
                name: "Alice",
                type: .dm,
                messages: [
                    AdapterMessage(
                        id: messageID,
                        sender: "Alice",
                        text: "Hello",
                        timestamp: Date()
                    )
                ]
            )
        ])
    }

    func start() async throws {}
    func stop() {}
    func fetch(config: FetchConfig) async throws -> AdapterFetchResult {
        fetchCallCount += 1
        fetchConfigs.append(config)
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return result
    }
    func send(conversationID: String, text: String) async throws {}
    func healthCheck() async -> AdapterHealthResult {
        AdapterHealthResult(status: .ok, reason: nil, retryAfter: nil)
    }
    func listContacts() async -> [Contact] { [] }
}

private actor IngestedMessageCapture {
    private(set) var batches: [[Message]] = []

    func append(_ messages: [Message]) {
        batches.append(messages)
    }
}

final class MessageIngestionCoordinatorTests: XCTestCase {
    private func makeDB() throws -> AppDatabase { try AppDatabase(inMemory: true) }

    func testPersistsAndReturnsOnlyNewMessages() async throws {
        let db = try makeDB()
        let coordinator = MessageIngestionCoordinator(database: db)
        let adapter = IngestionTestAdapter()
        let config = FetchConfig(mode: .byTime(since: Date().addingTimeInterval(-60)))

        let first = try await coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: config
        )
        let second = try await coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: config
        )

        XCTAssertEqual(first.newMessages.map(\.messageId), ["m1"])
        XCTAssertTrue(second.newMessages.isEmpty)
        XCTAssertEqual(first.pendingMessageWatermark, second.pendingMessageWatermark)
        let count = try await db.dbQueue.read { try Message.fetchCount($0) }
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testTelegramDialogsWithSameNativeIDKeepTheirOwnBriefSources() async throws {
        let db = try makeDB()
        let coordinator = MessageIngestionCoordinator(database: db)
        let repository = BriefRepository(database: db)
        let adapter = IngestionTestAdapter(serviceID: "telegram")
        let dialogs = ["channel-one", "channel-two"]
        let timestamp = Date()
        adapter.result = AdapterFetchResult(conversations: dialogs.map { dialog in
            AdapterConversation(id: dialog, name: dialog, type: .group, messages: [
                AdapterMessage(id: "42", sender: "Alice", text: "Text from \(dialog)", timestamp: timestamp)
            ])
        })
        let config = FetchConfig(mode: .byTime(since: timestamp.addingTimeInterval(-60)))
        let first = try await coordinator.ingest(service: "telegram", adapter: adapter, config: config)
        XCTAssertEqual(first.newMessages.map(\.conversationId).sorted(), dialogs)
        let replay = try await coordinator.ingest(service: "telegram", adapter: adapter, config: config)
        XCTAssertTrue(replay.newMessages.isEmpty)
        let count = try await db.dbQueue.read { try Message.fetchCount($0) }
        XCTAssertEqual(count, 2)

        let existing = try repository.storeMessages(from: adapter.result, service: "telegram")
        XCTAssertEqual(existing.map(\.conversationId).sorted(), dialogs)
        XCTAssertEqual(Set(existing.compactMap(\.id)), Set(first.newMessages.compactMap(\.id)))

        let cards = dialogs.map { dialog in
            """
            {"id":"\(dialog)","service":"telegram","conversationId":"\(dialog)",
             "conversationTitle":"\(dialog)","headline":"Update","priority":"low",
             "counts":{"messages":1,"threads":1,"people":1},"summary":"New message.",
             "actionItems":[],"quotes":[],"sourceMessageIds":["42"]}
            """
        }.joined(separator: ",")
        let client = MockLLMClient()
        client.response = LLMResponse(
            text: """
                {"total_messages":2,"total_threads":2,"total_people":1,"cards":[\(cards)]}
                """, inputTokens: 10, outputTokens: 10
        )
        let engine = BriefEngine(database: db, client: client, model: "test", basePrompt: "BASE")
        let result = try await engine.processNewMessages()
        let briefID = try XCTUnwrap(result)
        for dialog in dialogs {
            let sources = try repository.fetchSourcesWithMessages(
                briefID: briefID, service: "telegram", conversationID: dialog, sourceMessageIds: ["42"]
            )
            XCTAssertEqual(sources.count, 1)
            XCTAssertEqual(sources.first?.message?.conversationId, dialog)
            XCTAssertEqual(sources.first?.message?.text, "Text from \(dialog)")
            XCTAssertEqual(sources.first?.source.messageRowId, first.newMessages.first { $0.conversationId == dialog }?.id)
        }
    }

    func testConcurrentMatchingRequestsShareOneFetchAndOnePublication() async throws {
        let db = try makeDB()
        let coordinator = MessageIngestionCoordinator(database: db)
        let adapter = IngestionTestAdapter()
        adapter.delayNanoseconds = 50_000_000
        let capture = IngestedMessageCapture()
        await coordinator.setNewMessagesHandler { messages in
            await capture.append(messages)
        }
        let config = FetchConfig(mode: .byTime(since: Date().addingTimeInterval(-60)))

        async let first = coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: config
        )
        async let second = coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: config
        )
        _ = try await (first, second)

        XCTAssertEqual(adapter.fetchCallCount, 1)
        let batches = await capture.batches
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first?.map(\.messageId), ["m1"])
    }

    func testBroaderRequestRunsCatchUpAfterNarrowInFlightFetch() async throws {
        let db = try makeDB()
        let coordinator = MessageIngestionCoordinator(database: db)
        let adapter = IngestionTestAdapter()
        adapter.delayNanoseconds = 50_000_000
        let narrow = FetchConfig(mode: .byTime(since: Date().addingTimeInterval(-60)))
        let broad = FetchConfig(mode: .byTime(since: Date().addingTimeInterval(-48 * 3600)))

        async let first = coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: narrow
        )
        try await Task.sleep(nanoseconds: 5_000_000)
        async let second = coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: broad
        )
        _ = try await (first, second)

        XCTAssertEqual(adapter.fetchCallCount, 2)
        guard case .byTime(let secondSince) = adapter.fetchConfigs[1].mode else {
            return XCTFail("Expected broad catch-up fetch")
        }
        XCTAssertLessThan(secondSince, Date().addingTimeInterval(-47 * 3600))
    }

    @MainActor
    func testPollObservesMessagesPreviouslyInsertedByRealtimeIngestionOnce() async throws {
        let db = try makeDB()
        let coordinator = MessageIngestionCoordinator(database: db)
        let adapter = IngestionTestAdapter()
        let realtimeConfig = FetchConfig(mode: .byTime(since: Date().addingTimeInterval(-60)))
        _ = try await coordinator.ingest(
            service: adapter.serviceID,
            adapter: adapter,
            config: realtimeConfig
        )

        let engine = PollEngine(database: db, ingestionCoordinator: coordinator)
        var config = ServiceConfig.default(for: adapter.serviceID)
        config.privacyMode = PrivacyMode.eager.rawValue
        engine.register(adapter: adapter, config: config)
        var callbackCount = 0
        engine.onPollSucceeded = { callbackCount += 1 }

        try await engine.pollNow(serviceID: adapter.serviceID)
        try await engine.pollNow(serviceID: adapter.serviceID)

        XCTAssertEqual(callbackCount, 1)
    }
}
