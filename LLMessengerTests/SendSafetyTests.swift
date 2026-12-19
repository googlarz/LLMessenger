import GRDB
import XCTest
@testable import LLMessenger

@MainActor
final class SendSafetyTests: XCTestCase {
    private func makeState(_ database: AppDatabase) -> AppState {
        AppState(database: database, llmClient: UnconfiguredLLMClient(), llmModel: "test",
                 isLLMConfigured: false, basePrompt: "",
                 defaults: UserDefaults(suiteName: "SendSafetyTests-\(UUID().uuidString)")!)
    }

    private func action(_ state: AppState, kind: AgentActionKind = .ack) throws -> AgentAction {
        let payload = kind == .rsvp
            ? AgentAction.encodeCalendarPayload(.init(title: "Sync", startISO: "", endISO: "",
                                                       notes: nil, replyText: "Count me in."))
            : AgentAction.encodeReplyPayload("Got it.")
        let id = try XCTUnwrap(state.repository.insertAgentAction(AgentAction(
            id: nil, kind: kind.rawValue, service: "signal", conversationId: "c1",
            conversationName: "Coach", title: "Send", payload: payload, reasoning: "test",
            confidence: 1, riskLevel: "low", status: "pending", createdAt: Date(), resolvedAt: nil)))
        return try XCTUnwrap(state.repository.fetchAgentAction(id: id))
    }

    private func delegate(_ state: AppState) throws -> ConversationContext {
        var context = ConversationContext(service: "signal", conversationId: "c1",
                                          label: "", priorityHint: "auto", updatedAt: Date())
        context.delegationKinds = ["ack"]
        try state.repository.upsertConversationContext(context)
        try state.database.dbQueue.write { db in
            var message = Message(id: nil, briefId: nil, service: "signal", conversationId: "c1",
                                  conversationName: "Coach", messageId: "prior", sender: "Coach",
                                  text: "Thanks", timestamp: Date(), isSent: false)
            try message.insert(db)
        }
        return context
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<100 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Expected send or queue transition did not occur")
    }

    private func assertAuditFailureDoesNotFailSend(kind: AgentActionKind, delegated: Bool) async throws {
        let state = makeState(try AppDatabase(inMemory: true))
        let spy = SendTestSpyAdapter(serviceID: "signal")
        state.adapters = ["signal": spy]
        if delegated { _ = try delegate(state) }
        let row = try action(state, kind: kind)
        let id = try XCTUnwrap(row.id)
        try await state.database.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_audit BEFORE INSERT ON actionAudit
                BEGIN SELECT RAISE(ABORT, 'test audit failure'); END
                """)
        }
        XCTAssertTrue(try state.repository.armAgentActionForAutoSend(
            id: id, scheduledAt: Date(), kind: delegated ? .delegated : .manual))
        state.trackedSendIDs.insert(id)
        if delegated {
            await state.fireDelegatedSend(actionID: id)
        } else {
            await state.fireManualApprovedSend(actionID: id)
        }
        try await waitUntil { state.userReceipt != nil }
        XCTAssertEqual(spy.sentMessages.map(\.text), [kind == .rsvp ? "Count me in." : "Got it."])
        XCTAssertEqual(try state.repository.fetchAgentAction(id: id)?.statusEnum, .done)
        XCTAssertTrue(try state.repository.fetchRecentFailedSends().isEmpty)
        XCTAssertEqual(state.userReceipt?.text, "Sent to Coach · Signal")
        XCTAssertNil(state.lastError)
    }

    func testDelegatedDeliverySurvivesAuditInsertFailure() async throws {
        try await assertAuditFailureDoesNotFailSend(kind: .ack, delegated: true)
    }

    func testManualReplyDeliverySurvivesAuditInsertFailure() async throws {
        try await assertAuditFailureDoesNotFailSend(kind: .reply, delegated: false)
    }

    func testManualRSVPDeliverySurvivesAuditInsertFailure() async throws {
        try await assertAuditFailureDoesNotFailSend(kind: .rsvp, delegated: false)
    }

    func testAcknowledgedSendStaysNonRetryableWhenDoneWriteFails() async throws {
        let state = makeState(try AppDatabase(inMemory: true))
        let spy = SendTestSpyAdapter(serviceID: "signal")
        state.adapters = ["signal": spy]
        let row = try action(state, kind: .reply)
        let id = try XCTUnwrap(row.id)
        try await state.database.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_done BEFORE UPDATE OF status ON agentActions
                WHEN NEW.status = 'done'
                BEGIN SELECT RAISE(ABORT, 'test done failure'); END
                """)
        }
        XCTAssertTrue(try state.repository.armAgentActionForAutoSend(id: id, scheduledAt: Date(), kind: .manual))
        state.trackedSendIDs.insert(id)
        await state.fireManualApprovedSend(actionID: id)
        try await waitUntil { state.userReceipt != nil }

        XCTAssertEqual(state.userReceipt?.text, "Sent to Coach · Signal")
        XCTAssertTrue(try state.repository.fetchRecentFailedSends().isEmpty)
        state.retryFailedSend(row)
        if try state.repository.fetchAgentAction(id: id)?.statusEnum == .scheduled {
            // Drive an erroneously scheduled retry through the same timer path.
            state.armedTimers[id]?.cancel()
            await state.fireManualApprovedSend(actionID: id)
            try await waitUntil { spy.sentMessages.count == 2 }
        }
        XCTAssertEqual(spy.sentMessages.map(\.text), ["Got it."])
    }

    func testUndoReloadDoesNotRearmEvenInFreshAppState() async throws {
        let database = try AppDatabase(inMemory: true)
        let state = makeState(database)
        let spy = SendTestSpyAdapter(serviceID: "signal")
        state.adapters = ["signal": spy]
        _ = try delegate(state)
        let row = try action(state)
        let id = try XCTUnwrap(row.id)
        state.agentActions = [row]
        state.evaluateDelegation()
        let scheduled = try XCTUnwrap(state.repository.fetchAgentAction(id: id))
        XCTAssertEqual(scheduled.statusEnum, .scheduled)
        XCTAssertNotNil(state.armedTimers[id])

        state.undoAutoSend(scheduled)
        try await waitUntil { state.agentActions.contains { $0.id == id && $0.statusEnum == .pending } }
        XCTAssertNil(state.armedTimers[id])
        XCTAssertEqual(try state.repository.fetchAgentAction(id: id)?.statusEnum, .pending)
        state.armedTimers[id]?.cancel()
        await state.fireDelegatedSend(actionID: id)
        XCTAssertTrue(spy.sentMessages.isEmpty)

        let restarted = makeState(database)
        restarted.adapters = ["signal": spy]
        restarted.reloadAgentActions()
        try await waitUntil { restarted.agentActions.contains { $0.id == id } }
        XCTAssertNil(restarted.armedTimers[id])
        XCTAssertEqual(try restarted.repository.fetchAgentAction(id: id)?.statusEnum, .pending)
        restarted.armedTimers[id]?.cancel()
        restarted.stageManualApprove(row)
        XCTAssertEqual(try restarted.repository.fetchAgentAction(id: id)?.scheduledKindEnum, .manual)
        restarted.armedTimers[id]?.cancel()
        await restarted.fireManualApprovedSend(actionID: id)
        try await waitUntil { try restarted.repository.fetchAgentAction(id: id)?.statusEnum == .done }
        XCTAssertEqual(spy.sentMessages.map(\.text), ["Got it."])
    }

    func testDelegatedFireIgnoresStalePermissionAfterRevocation() async throws {
        let state = makeState(try AppDatabase(inMemory: true))
        let spy = SendTestSpyAdapter(serviceID: "signal")
        state.adapters = ["signal": spy]
        let allowed = try delegate(state)
        let id = try XCTUnwrap(action(state).id)
        XCTAssertTrue(try state.repository.armAgentActionForAutoSend(id: id, scheduledAt: Date()))
        var revoked = allowed
        revoked.delegationKinds = []
        try state.repository.upsertConversationContext(revoked)
        state.mergeConversationContexts([allowed])

        await state.fireDelegatedSend(actionID: id)

        XCTAssertTrue(spy.sentMessages.isEmpty)
        XCTAssertEqual(try state.repository.fetchAgentAction(id: id)?.statusEnum, .pending)
    }

    func testDelegatedFireFailsClosedWhenPolicyReadThrows() async throws {
        let state = makeState(try AppDatabase(inMemory: true))
        let spy = SendTestSpyAdapter(serviceID: "signal")
        state.adapters = ["signal": spy]
        let allowed = try delegate(state)
        let id = try XCTUnwrap(action(state).id)
        XCTAssertTrue(try state.repository.armAgentActionForAutoSend(id: id, scheduledAt: Date()))
        state.mergeConversationContexts([allowed])
        try await state.database.dbQueue.write { db in
            try db.execute(sql: "DROP TABLE conversationContexts")
        }

        await state.fireDelegatedSend(actionID: id)

        XCTAssertTrue(spy.sentMessages.isEmpty)
        XCTAssertEqual(try state.repository.fetchAgentAction(id: id)?.statusEnum, .pending)
    }

    func testStaleBounceLeavesClaimAndDraftIntact() throws {
        let state = makeState(try AppDatabase(inMemory: true))
        let snapshot = try action(state, kind: .reply)
        let id = try XCTUnwrap(snapshot.id)
        state.trackedSendIDs.insert(id)
        state.userStagedSendIDs.insert(id)
        XCTAssertTrue(try state.repository.armAgentActionForAutoSend(id: id, scheduledAt: Date(), kind: .manual))
        XCTAssertTrue(try state.repository.claimScheduledActionForExecution(id: id))
        let currentPayload = AgentAction.encodeReplyPayload("New text")
        try state.repository.updateAgentActionPayload(id: id, payload: currentPayload)

        state.noteBouncedSends([snapshot])

        let live = try XCTUnwrap(state.repository.fetchAgentAction(id: id))
        XCTAssertEqual(live.statusEnum, .executing)
        XCTAssertEqual(live.payload, currentPayload)
        XCTAssertTrue(state.trackedSendIDs.contains(id))
        XCTAssertNil(state.userReceipt)
        XCTAssertFalse(try state.repository.requeueFailedAgentAction(id: id))
    }

    func testDuplicateSettlementDoesNotRepeatReceipt() throws {
        let state = makeState(try AppDatabase(inMemory: true))
        let id = try XCTUnwrap(action(state, kind: .reply).id)
        try state.repository.updateAgentActionStatus(id: id, status: .done, resolvedAt: Date())
        let done = try XCTUnwrap(state.repository.fetchAgentAction(id: id))
        state.trackedSendIDs.insert(id)

        state.noteSettledSends([done])
        XCTAssertEqual(state.userReceipt?.text, "Sent to Coach · Signal")
        state.clearReceipt()
        state.noteSettledSends([done])
        XCTAssertNil(state.userReceipt)
    }
}
