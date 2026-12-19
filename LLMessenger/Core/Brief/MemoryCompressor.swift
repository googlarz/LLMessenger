// LLMessenger/Core/Brief/MemoryCompressor.swift
import Foundation

struct MemoryCompressor: Sendable {
    let client: LLMClient
    let model: String
    let basePrompt: String

    func compress(briefID: Int64, repository: BriefRepository) async throws {
        guard let brief = try repository.fetchBrief(id: briefID),
              brief.episodicSummary == nil else {
            return
        }

        let messages = try repository.fetchMessages(forBriefID: briefID)
        guard !messages.isEmpty else { return }

        let client = self.client.bindingProvider()
        let clientIsCloud = client.isCloud
        let keys = Set(messages.map { BriefConversationKey(service: $0.service, conversationID: $0.conversationId) })
        let contexts = try repository.fetchConversationContexts(for: Array(keys))
        guard keys.allSatisfy({
            !BriefPromptAssembler.isExcludedByPrivacy(context: contexts[$0], clientIsCloud: clientIsCloud)
        }) else {
            // Let other briefs be compressed while this one waits for a retry.
            try repository.markCompressionFailed(briefID: briefID)
            return
        }

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "EEE, d MMM HH:mm"

        let byConversation = Dictionary(grouping: messages, by: { $0.conversationId })
        let blocks = byConversation.sorted { $0.key < $1.key }.map { convId, msgs -> String in
            let convMsgs = msgs.sorted { $0.timestamp < $1.timestamp }
            let lines = convMsgs.map { "[\(dateFormatter.string(from: $0.timestamp))] \($0.sender): \($0.text)" }
            return "=== \(convId) ===\n" + lines.joined(separator: "\n")
        }
        let threadText = blocks.joined(separator: "\n\n")

        let systemPrompt = PromptBuilder.build(
            mode: .compressor,
            basePrompt: basePrompt,
            services: [],
            episodicSummaries: [],
            now: Date()
        )

        let llmMessages: [LLMMessage] = [
            LLMMessage(role: .system, content: systemPrompt),
            LLMMessage(role: .user,   content: threadText)
        ]

        let response = try await client.complete(
            model: model,
            messages: llmMessages,
            maxTokens: 350,
            purpose: .memoryCompression,
            briefId: brief.id
        )

        let beforeCompression = try repository.fetchBriefProvenance(briefID: briefID)
        let summary = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        try await repository.database.dbQueue.write { db in
            var updated = brief
            updated.episodicSummary = summary
            try updated.update(db)
            // Future prompts must also check every source of this summary.
            try BriefRepository.insertBriefProvenance(
                BriefProvenance(conversations: keys, incomplete: beforeCompression.conversations.isEmpty),
                briefID: briefID, db: db
            )
        }
    }
}
