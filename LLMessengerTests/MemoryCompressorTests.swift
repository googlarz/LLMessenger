// LLMessengerTests/MemoryCompressorTests.swift
import XCTest
@testable import LLMessenger

final class MockLLMClient: LLMClient, @unchecked Sendable {
    var calls: [(model: String, messages: [LLMMessage], maxTokens: Int)] = []
    var response: LLMResponse = LLMResponse(text: "compressed summary", inputTokens: 10, outputTokens: 5)
    var error: Error?

    func complete(model: String, messages: [LLMMessage], maxTokens: Int) async throws -> LLMResponse {
        calls.append((model, messages, maxTokens))
        if let error { throw error }
        return response
    }
}

@MainActor
final class MemoryCompressorTests: XCTestCase {

    func testCompressFillsEpisodicSummary() async throws {
        let db = try AppDatabase(inMemory: true)
        let briefId = try await db.dbQueue.write { db in
            var b = Brief(createdAt: Date(), status: "idle", services: "[]",
                          openingSummary: "Today", notificationText: "x",
                          episodicSummary: nil)
            try b.insert(db)
            let briefId = b.id!
            var msg = Message(briefId: briefId, service: "telegram",
                              conversationId: "c1", messageId: "m1",
                              sender: "Alice", text: "Hello",
                              timestamp: Date(), isSent: false)
            try msg.insert(db)
            return briefId
        }

        let mock = MockLLMClient()
        mock.response = LLMResponse(text: "Alice said hello.", inputTokens: 5, outputTokens: 3)
        let repo = BriefRepository(database: db)
        let compressor = MemoryCompressor(client: mock, model: "test-model", basePrompt: "BASE")

        try await compressor.compress(briefID: briefId, repository: repo)

        let updated = try repo.fetchBrief(id: briefId)
        XCTAssertEqual(updated?.episodicSummary, "Alice said hello.")
        XCTAssertEqual(mock.calls.count, 1)
    }

    func testCloudCompressionSkipsBriefContainingLocalOnlyMessages() async throws {
        let db = try AppDatabase(inMemory: true)
        let briefId = try await db.dbQueue.write { db in
            var brief = Brief(createdAt: Date(), status: "ready", services: #"["signal"]"#,
                              openingSummary: nil, notificationText: "n", episodicSummary: nil)
            try brief.insert(db)
            let id = try XCTUnwrap(brief.id)
            var message = Message(briefId: id, service: "signal", conversationId: "secret",
                                  messageId: "m1", sender: "Alice", text: "PRIVATE-MESSAGE",
                                  timestamp: Date(), isSent: false)
            try message.insert(db)
            return id
        }
        let repo = BriefRepository(database: db)
        var context = ConversationContext(service: "signal", conversationId: "secret", label: "",
                                          priorityHint: "auto", updatedAt: Date())
        context.privacyOverride = "local_only"
        try repo.upsertConversationContext(context)
        let cloud = MockLLMClient()
        let compressor = MemoryCompressor(client: cloud, model: "test", basePrompt: "")

        try await compressor.compress(briefID: briefId, repository: repo)

        XCTAssertTrue(cloud.calls.isEmpty)
        XCTAssertNil(try repo.fetchBrief(id: briefId)?.episodicSummary)
    }

    func testCompressSkipsBriefWithExistingSummary() async throws {
        let db = try AppDatabase(inMemory: true)
        let briefId = try await db.dbQueue.write { db in
            var b = Brief(createdAt: Date(), status: "idle", services: "[]",
                          openingSummary: nil, notificationText: "x",
                          episodicSummary: "already done")
            try b.insert(db)
            return b.id!
        }

        let mock = MockLLMClient()
        let repo = BriefRepository(database: db)
        let compressor = MemoryCompressor(client: mock, model: "test-model", basePrompt: "BASE")

        try await compressor.compress(briefID: briefId, repository: repo)

        XCTAssertEqual(mock.calls.count, 0)
    }
}
