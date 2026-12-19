// LLMessengerTests/DesignSnapshotTests.swift
//
// Offscreen design fixtures. See docs/design/DESIGN.md for recording.

import XCTest
import SwiftUI
import AppKit
@testable import LLMessenger

@MainActor
final class DesignSnapshotTests: XCTestCase {

    private let suiteName = "DesignSnapshotTests-\(UUID().uuidString)"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - Fixture

    /// A founder's Tuesday morning: one urgent term-sheet thread, one ops
    /// heads-up, two FYIs. Shapes match PromptBuilder's summarizer schema.
    private static let fixtureBriefJSON = """
    {
      "total_messages": 53,
      "total_threads": 7,
      "total_people": 17,
      "cards": [
        {
          "id": "signal-ts-1",
          "service": "signal",
          "conversationId": "ts-1",
          "conversationTitle": "Meridian — Series B",
          "headline": "Anna needs the revised cap table before Thursday's partner meeting",
          "priority": "high",
          "counts": {"messages": 12, "threads": 1, "people": 3},
          "summary": "Anna confirmed the partner meeting moved up to Thursday 10:00. She asked for the cap table with the option-pool change and flagged that Marcus still hasn't received data-room access. Tone is positive — she called the metrics deck 'the strongest in this batch'.",
          "callback": "Last digest: you promised the updated deck by Friday — it shipped Thursday night.",
          "needsReply": true,
          "reason": "Deadline Wednesday EOD",
          "grounding": "context",
          "actionItems": ["Send revised cap table to Anna", "Grant Marcus data-room access"],
          "quotes": [
            {"messageId": "m101", "from": "Anna Keller", "time": "08:42", "text": "Partner meeting moved to Thu 10:00 — can you get me the updated cap table by Wed EOD?"},
            {"messageId": "m102", "from": "Anna Keller", "time": "08:44", "text": "Also Marcus says he still can't open the data room."}
          ],
          "sourceMessageIds": ["m101", "m102", "m103"]
        },
        {
          "id": "whatsapp-football-1",
          "service": "whatsapp",
          "conversationId": "football-1",
          "conversationTitle": "Saturday Football Parents",
          "headline": "Jonas asks if you can drive to the away game on the 21st",
          "priority": "med",
          "counts": {"messages": 6, "threads": 1, "people": 3},
          "summary": "Kick-off is 10:00 on pitch 3 this Saturday and Mia is bringing the oranges. For the away game on the 21st they are one car short, and Jonas asked you directly.",
          "callback": null,
          "needsReply": true,
          "reason": "Direct question about driving on the 21st",
          "grounding": "direct",
          "actionItems": ["Tell Jonas whether you can drive on the 21st"],
          "quotes": [
            {"messageId": "m501", "from": "Jonas", "time": "08:05", "text": "Can you drive to the away game on the 21st? We're one car short."}
          ],
          "sourceMessageIds": ["m501", "m502"]
        },
        {
          "id": "slack-ops-1",
          "service": "slack",
          "conversationId": "ops-1",
          "conversationTitle": "#launch-room",
          "headline": "Staging incident resolved — postmortem doc expected today",
          "priority": "med",
          "counts": {"messages": 23, "threads": 3, "people": 7},
          "summary": "The 40-minute staging outage traced to a misconfigured rate limit on the new ingest service. Priya rolled it back at 07:15 and owns the postmortem. No customer impact; launch timeline unaffected.",
          "callback": null,
          "needsReply": true,
          "reason": "Postmortem review expected today",
          "grounding": "direct",
          "actionItems": ["Review Priya's postmortem when it lands"],
          "quotes": [
            {"messageId": "m201", "from": "Priya Sharma", "time": "07:16", "text": "Rolled back. Root cause: rate limiter config, not the migration. Postmortem by EOD."}
          ],
          "sourceMessageIds": ["m201", "m202"]
        },
        {
          "id": "imessage-fam-1",
          "service": "imessage",
          "conversationId": "fam-1",
          "conversationTitle": "Dad",
          "headline": "Dad confirmed Sunday lunch, asks if 1pm works",
          "priority": "low",
          "counts": {"messages": 4, "threads": 1, "people": 2},
          "summary": "Sunday lunch is on. He suggested 1pm at the usual place and mentioned he fixed the boat trailer.",
          "callback": null,
          "needsReply": true,
          "reason": "Direct question about Sunday lunch",
          "grounding": "direct",
          "actionItems": ["Confirm whether 1pm works for Sunday lunch"],
          "quotes": [],
          "sourceMessageIds": ["m301"]
        },
        {
          "id": "telegram-club-1",
          "service": "telegram",
          "conversationId": "club-1",
          "conversationTitle": "Sailing Club",
          "headline": "Regatta moved to the 28th — no action needed",
          "priority": "low",
          "counts": {"messages": 8, "threads": 1, "people": 5},
          "summary": "Race committee moved the regatta a week out due to the harbour dredging schedule. Crew assignments unchanged.",
          "callback": null,
          "needsReply": false,
          "reason": "FYI announcement only",
          "grounding": "direct",
          "actionItems": [],
          "quotes": [],
          "sourceMessageIds": ["m401"]
        }
      ]
    }
    """

    private func makeFixtureState() throws -> AppState {
        let db = try AppDatabase(inMemory: true)
        let state = AppState(
            database: db,
            llmClient: UnconfiguredLLMClient(),
            llmModel: "fixture",
            isLLMConfigured: true,
            basePrompt: "", defaults: defaults
        )

        let cal = Calendar.current
        let now = SnapshotClock.anchor
        func at(_ hour: Int, _ minute: Int, daysAgo: Int = 0) -> Date {
            let day = cal.date(byAdding: .day, value: -daysAgo, to: now)!
            return cal.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        }

        state.briefs = [
            Brief(id: 1, createdAt: at(9, 12), status: "open",
                  services: #"["signal","whatsapp","slack","imessage","telegram"]"#,
                  openingSummary: Self.fixtureBriefJSON,
                  notificationText: "1 action needed",
                  windowStart: at(7, 0)),
            Brief(id: 2, createdAt: at(8, 0), status: "open",
                  services: #"["signal","slack"]"#,
                  notificationText: "Nothing urgent"),
            Brief(id: 3, createdAt: at(21, 30, daysAgo: 1), status: "open",
                  services: #"["imessage"]"#,
                  notificationText: "2 digests"),
            Brief(id: 4, createdAt: at(17, 5, daysAgo: 1), status: "ready",
                  services: #"["slack","telegram"]"#,
                  notificationText: "Quiet afternoon"),
        ]
        state.selectedBriefID = 1
        state.serviceHealth = ["imessage": .ok, "signal": .ok, "telegram": .ok, "slack": .ok, "whatsapp": .ok]
        state.nextPollDate = Date().addingTimeInterval(23 * 60 + 14)

        // v2.0 Owed Replies fixture — people waiting on you, ranked by who matters.
        func ago(_ days: Int) -> Date { cal.date(byAdding: .day, value: -days, to: now)! }
        state.owedReplies = [
            OwedReply(service: "imessage", conversationId: "fam-mum", conversationName: "Mum",
                      triggerMessageId: "o1",
                      triggerText: "Can you pick up wine on the way Sunday? And is 1pm still good for you?",
                      triggeredAt: ago(3), reason: "unanswered question", priorityRank: 3),
            OwedReply(service: "telegram", conversationId: "bball-parents", conversationName: "Basketball Parents",
                      triggerMessageId: "o2",
                      triggerText: "Coach: training moved to Thursday 6pm this week — can your son make it?",
                      triggeredAt: ago(1), reason: "needs reply", priorityRank: 3),
            OwedReply(service: "whatsapp", conversationId: "football-1", conversationName: "Saturday Football Parents",
                      triggerMessageId: "o5",
                      triggerText: "Can you drive to the away game on the 21st? We're one car short.",
                      triggeredAt: ago(1), reason: "unanswered question", priorityRank: 2),
            OwedReply(service: "signal", conversationId: "ts-1", conversationName: "Anna — Meridian",
                      triggerMessageId: "o3",
                      triggerText: "Partner meeting moved to Thu 10:00 — can you get me the updated cap table by Wed EOD?",
                      triggeredAt: ago(1), reason: "unanswered question", priorityRank: 2),
            OwedReply(service: "slack", conversationId: "ops-1", conversationName: "#launch-room",
                      triggerMessageId: "o4",
                      triggerText: "Priya: postmortem is up — want you to sign off before we send to the team.",
                      triggeredAt: ago(2), reason: "needs reply", priorityRank: 1),
        ]
        state.owedCount = state.owedReplies.count

        // v2.1 "Act" fixture — the agent's prepared action queue.
        func reply(_ name: String, _ svc: String, _ conv: String, _ title: String,
                   _ draft: String, _ why: String, risk: String, conf: Double) -> AgentAction {
            AgentAction(
                id: nil, kind: AgentActionKind.reply.rawValue, service: svc,
                conversationId: conv, conversationName: name, title: title,
                payload: #"{"draftText":"\#(draft)"}"#,
                reasoning: why, confidence: conf, riskLevel: risk,
                status: AgentActionStatus.pending.rawValue, createdAt: now, resolvedAt: nil)
        }
        state.agentActions = [
            reply("Mum", "imessage", "fam-mum", "Reply — confirm Sunday + wine",
                  "yeah 1pm works! i'll grab the wine on the way 🙂", "You owe a reply; her question is unanswered.",
                  risk: "normal", conf: 0.74),
            reply("Basketball Parents", "telegram", "bball-parents", "Reply Coach — Thursday training",
                  "Thanks coach — he'll be there Thursday 6pm 👍", "Key sender (Coach); needs a yes/no.",
                  risk: "low", conf: 0.83),
            reply("#launch-room", "slack", "ops-1", "Acknowledge Priya's postmortem",
                  "Got it — reviewing now, will sign off shortly.", "Low-risk acknowledgement; you usually ack these fast.",
                  risk: "low", conf: 0.81),
            reply("Anna — Meridian", "signal", "ts-1", "Reply — cap table by Wed",
                  "On it — sending the updated cap table by Wednesday EOD.", "Owed reply; commitment due Wed.",
                  risk: "normal", conf: 0.69),
        ]
        // v2.2 — persistent to-do strip fixture: open commitments + tasks + one "maybe".
        state.commitments = [
            Commitment(id: 1, direction: CommitmentDirection.iOwe.rawValue, service: "signal",
                       conversationId: "ts-1", conversationName: "Anna — Meridian",
                       what: "send the revised cap table", dueAt: at(18, 0), evidenceMessageId: nil,
                       status: CommitmentStatus.open.rawValue, createdAt: at(8, 44)),
            Commitment(id: 2, direction: CommitmentDirection.theyOwe.rawValue, service: "slack",
                       conversationId: "ops-1", conversationName: "#launch-room",
                       what: "post the incident postmortem", dueAt: nil, evidenceMessageId: nil,
                       status: CommitmentStatus.open.rawValue, createdAt: at(7, 16)),
        ]
        state.commitmentsCount = state.commitments.count
        // Flip the lowest-confidence reply to a "maybe" so the strip's Maybe bucket renders.
        if let last = state.agentActions.indices.last {
            state.agentActions[last].isMaybe = true
        }
        state.actionsReadyCount = state.agentActions.filter { !$0.isMaybe }.count
        return state
    }

    // MARK: - Renderer

    private func render<V: View>(_ view: V, size: NSSize, name: String,
                                 appearance: NSAppearance.Name = .darkAqua) throws {
        let previousReduceMotion = Theme.forceReduceMotion
        Theme.forceReduceMotion = true
        defer { Theme.forceReduceMotion = previousReduceMotion }
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(contentRect: hosting.frame,
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false)
        window.appearance = NSAppearance(named: appearance)
        hosting.appearance = NSAppearance(named: appearance)
        window.colorSpace = .sRGB
        window.contentView = hosting

        hosting.layoutSubtreeIfNeeded()
        // Let SwiftUI commit async layout/animation passes before capture.
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return XCTFail("Could not create bitmap rep for \(name)")
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        try SnapshotArtifacts.shared.write(rep, expectedSize: size, name: name)
    }

    // MARK: - Tests

    func testSnapshotRecordingRequiresExplicitOptIn() {
        let temporaryDirectory = FileManager.default.temporaryDirectory
        let normal = SnapshotArtifacts(environment: ["SNAPSHOT_TAG": "current"],
                                       temporaryDirectory: temporaryDirectory)
        XCTAssertEqual(normal.directory.deletingLastPathComponent().path, temporaryDirectory.path)
        let recording = SnapshotArtifacts(environment: ["LLMESSENGER_RECORD_SNAPSHOTS": "1"],
                                          temporaryDirectory: temporaryDirectory)
        XCTAssertTrue(recording.directory.path.hasSuffix("/docs/design/snapshots/current"))
    }

    func testSnapshotRejectsWrongSizeBlankImageAndDuplicateName() throws {
        let output = SnapshotArtifacts(environment: [:], temporaryDirectory: FileManager.default.temporaryDirectory)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let pointSize = NSSize(width: 2, height: 2)
        func image() throws -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            rep.size = pointSize
            return rep
        }
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let blank = try image()
        XCTAssertThrowsError(try output.write(blank, expectedSize: NSSize(width: 4, height: 4), name: "fixture")) {
            XCTAssertEqual($0 as? SnapshotArtifacts.ValidationError,
                           .wrongSize("fixture", expected: NSSize(width: 4, height: 4), actual: pointSize))
        }
        XCTAssertThrowsError(try output.write(blank, expectedSize: pointSize, name: "fixture")) {
            XCTAssertEqual($0 as? SnapshotArtifacts.ValidationError, .blank("fixture"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.directory.path))

        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 3, y: 3, width: 1, height: 1))
        let colored = try image()
        defer { try? FileManager.default.removeItem(at: output.directory) }
        try output.write(colored, expectedSize: pointSize, name: "fixture")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.directory.path), ["fixture.png"])
        XCTAssertThrowsError(try output.write(colored, expectedSize: pointSize, name: "fixture")) {
            XCTAssertEqual($0 as? SnapshotArtifacts.ValidationError, .duplicateName("fixture"))
        }
    }

    func testSnapshotMainWindow() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 1180, height: 780)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 1180, height: 780), name: "main-window")
    }

    func testSnapshotDefaultWindow() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let size = NSSize(width: 1040, height: 700)
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: size.width, height: size.height)
            .background(Theme.bg)
        try render(view, size: size, name: "default-window")
    }

    func testSnapshotCompactWindow() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let size = NSSize(width: 860, height: 520)
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: size.width, height: size.height)
            .background(Theme.bg)
        try render(view, size: size, name: "compact-window")
    }

    /// Digests section: rail + archive (middle column) + selected digest (detail
    /// column) — the three-column layout from the navigation rebuild.
    func testSnapshotDigestsSection() throws {
        defaults.set(AppSection.digests.rawValue, forKey: "selectedSection")
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 1180, height: 780)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 1180, height: 780), name: "digests-section")
    }

    /// DoD gate: no clipping at 860x520, including the three-column Digests layout
    /// where the sidebar rail should auto-collapse to leave archive + detail.
    func testSnapshotCompactDigests() throws {
        defaults.set(AppSection.digests.rawValue, forKey: "selectedSection")
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let size = NSSize(width: 860, height: 520)
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: size.width, height: size.height)
            .background(Theme.bg)
        try render(view, size: size, name: "compact-digests")
    }

    func testSnapshotSidebar() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let view = BriefListView()
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 260, height: 700)
            .background(Theme.sidebar)
        try render(view, size: NSSize(width: 260, height: 700), name: "sidebar")
    }

    /// End-to-end: renders the window from a DemoSeeder-seeded database via
    /// the real read path (fetchAllBriefs → JSON decode → needs-reply join),
    /// exactly what a first-time user sees after "Explore the demo desk".
    func testSnapshotDemoMode() async throws {
        let db = try AppDatabase(inMemory: true)
        try DemoSeeder.seed(into: db, defaults: defaults, now: SnapshotClock.anchor)

        let state = AppState(database: db, llmClient: UnconfiguredLLMClient(),
                             llmModel: "demo", isLLMConfigured: false, basePrompt: "", defaults: defaults)
        await state.refreshBriefs().value
        state.selectedBriefID = try BriefRepository(database: db).latestBriefID()
        state.serviceHealth = [:]
        // refreshBriefs() returns before the owed-reply / agent-action / task
        // reloads it kicks off finish (they run detached), so without waiting the
        // window rendered an empty Act. The real app has those results by the
        // time anyone looks; wait for them here so the snapshot shows the same.
        state.refreshTasks()
        for _ in 0..<60 where state.attentionProjection.actItems.isEmpty && state.attentionProjection.tasks.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        let chat = state.makeChatViewModel()
        let main = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 1180, height: 780)
            .background(Theme.bg)
        try render(main, size: NSSize(width: 1180, height: 780), name: "demo-mode")

        let sidebar = BriefListView()
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 260, height: 700)
            .background(Theme.sidebar)
        try render(sidebar, size: NSSize(width: 260, height: 700), name: "demo-sidebar")
    }

    func testSnapshotEmptyState() throws {
        let state = try makeFixtureState()
        state.selectedBriefID = nil
        state.briefs = []
        let chat = state.makeChatViewModel()
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 1180, height: 780)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 1180, height: 780), name: "empty-state")
    }

    /// v2.1 headline: the Act surface — the agent's prepared action queue,
    /// now full-width per the navigation rebuild (no longer squeezed beside
    /// an unrelated digest reader).
    func testSnapshotAct() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let view = ActWorkspaceView()
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 760, height: 300)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 760, height: 300), name: "act")
    }

    /// v2.0 headline: the Owed Replies surface — "who's waiting on you?", ranked
    /// by who matters.
    func testSnapshotOwed() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let view = ActWorkspaceView()
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 760, height: 560)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 760, height: 560), name: "owed")
    }

    func testSnapshotActivity() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let size = NSSize(width: 360, height: 700)
        let view = ActivityView()
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: size.width, height: size.height)
            .background(Theme.bg)
        try render(view, size: size, name: "activity")
    }

    /// The persistent navigation rail — content-free, drives the main content
    /// area via selection (see ContentView.sectionContent).
    func testSnapshotNavRail() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let size = NSSize(width: 190, height: 700)
        let view = DeskView(selectedTab: .constant(.digests))
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: size.width, height: size.height)
            .background(Theme.sidebar)
        try render(view, size: size, name: "nav-rail")
    }

    /// Launch-film frame renderer — NOT part of the normal suite (env-gated).
    /// Renders the approve → "SENDING IN 5s" countdown → UNDO sequence as real
    /// product frames: each render samples the actual clock against a fixed
    /// scheduledAt, so the countdown text and progress bar genuinely drain
    /// across frames. All data is the synthetic fixture — no real messages.
    /// Run: SNAPSHOT_TAG=film RENDER_LAUNCH_FILM=1 (via TEST_RUNNER_ env).
    func testRenderLaunchFilmFrames() throws {
        guard ProcessInfo.processInfo.environment["RENDER_LAUNCH_FILM"] == "1" else {
            throw XCTSkip("Set RENDER_LAUNCH_FILM=1 to render launch film frames")
        }
        let size = NSSize(width: 820, height: 760)
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        func actWorkspace() -> some View {
            ActWorkspaceView()
                .environmentObject(state)
                .environmentObject(chat)
                .frame(width: size.width, height: size.height)
                .background(Theme.bg)
        }

        // Beat 1 — the queue, pending. (Two takes; assembly holds the shot.)
        try render(actWorkspace(), size: size, name: "film-01-queue")

        // Beat 2 — the Coach reply is approved: staged with a 5s undo window.
        // Fixed scheduledAt + advancing wall clock = real draining frames.
        state.agentActions[1].status = AgentActionStatus.scheduled.rawValue
        state.agentActions[1].scheduledKind = "manual"
        state.agentActions[1].scheduledWindow = 5
        state.agentActions[1].scheduledAt = Date().addingTimeInterval(5.4)
        for i in 0..<8 {
            try render(actWorkspace(), size: size, name: String(format: "film-02-countdown-%02d", i))
        }

        // Beat 3 — UNDO: back to pending, nothing sent.
        state.agentActions[1].status = AgentActionStatus.pending.rawValue
        state.agentActions[1].scheduledAt = nil
        state.agentActions[1].scheduledKind = nil
        state.agentActions[1].scheduledWindow = nil
        try render(actWorkspace(), size: size, name: "film-03-undone")
    }

    /// About tab incl. the in-app "What's new" release notes section.
    func testSnapshotAbout() throws {
        let view = AboutSettingsTab()
            .frame(width: 640, height: 640)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 640, height: 640), name: "about")
    }

    /// Source-grounding proof for README: rendered from DemoSeeder data, showing
    /// validated source messages without touching the user's real message stores.
    func testSnapshotSources() throws {
        let db = try AppDatabase(inMemory: true)
        try DemoSeeder.seed(into: db, defaults: defaults, now: SnapshotClock.anchor)
        let repo = BriefRepository(database: db)
        let briefID = try XCTUnwrap(repo.latestBriefID())
        let brief = try XCTUnwrap(repo.fetchBrief(id: briefID))
        let json = try XCTUnwrap(BriefJSON.decodeLenient(from: brief.openingSummary))
        let card = try XCTUnwrap(json.cards.first)

        let view = VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                WireLabel("Sources")
                Text(card.headline)
                    .font(Theme.display(18, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("This card is backed by \(card.sourceMessageIds.count) local messages. Quotes below are linked to stored message rows.")
                    .font(Theme.sans(12.5))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            BriefCardEvidenceView(card: card, briefID: briefID, repository: repo)
        }
        .padding(24)
        .frame(width: 720, height: 340, alignment: .topLeading)
        .background(Theme.bg)

        try render(view, size: NSSize(width: 720, height: 340), name: "sources")
    }

    /// Light mode (new since the last screenshots) — same reading surface.
    func testSnapshotLightMode() throws {
        let state = try makeFixtureState()
        let chat = state.makeChatViewModel()
        let view = ContentView()
            .defaultAppStorage(defaults)
            .environmentObject(state)
            .environmentObject(chat)
            .frame(width: 1180, height: 780)
            .background(Theme.bg)
        try render(view, size: NSSize(width: 1180, height: 780),
                   name: "light-mode", appearance: .aqua)
    }
}

/// Shared by the snapshot suites so a duplicate name cannot overwrite another
/// suite's image. The recording directory may already contain committed images.
@MainActor
final class SnapshotArtifacts {
    static let shared = SnapshotArtifacts(
        environment: ProcessInfo.processInfo.environment,
        temporaryDirectory: FileManager.default.temporaryDirectory
    )

    let directory: URL
    private var writtenNames: Set<String> = []

    init(environment: [String: String], temporaryDirectory: URL) {
        if environment["LLMESSENGER_RECORD_SNAPSHOTS"] == "1" {
            let tag = environment["SNAPSHOT_TAG"] ?? "current"
            directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("docs/design/snapshots/\(tag)")
        } else {
            directory = temporaryDirectory.appendingPathComponent("LLMessengerSnapshots-\(UUID().uuidString)")
        }
    }

    enum ValidationError: Error, Equatable {
        case wrongSize(String, expected: NSSize, actual: NSSize)
        case blank(String)
        case duplicateName(String)
        case encodingFailed(String)
    }

    func write(_ image: NSBitmapImageRep, expectedSize: NSSize, name: String) throws {
        guard image.size == expectedSize else {
            throw ValidationError.wrongSize(name, expected: expectedSize, actual: image.size)
        }
        guard !writtenNames.contains(name) else { throw ValidationError.duplicateName(name) }
        guard let bitmap = image.cgImage, Self.hasDistinctPixels(bitmap) else {
            throw ValidationError.blank(name)
        }
        guard let png = image.representation(using: .png, properties: [:]) else {
            throw ValidationError.encodingFailed(name)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent("\(name).png"))
        writtenNames.insert(name)
    }

    private static func hasDistinctPixels(_ bitmap: CGImage) -> Bool {
        // Normalize to premultiplied RGBA. Invisible RGB values and row padding
        // cannot turn a visually blank image into a pass.
        guard let context = CGContext(data: nil, width: bitmap.width, height: bitmap.height,
                                      bitsPerComponent: 8, bytesPerRow: bitmap.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return false }
        context.setBlendMode(.copy)
        context.draw(bitmap, in: CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
        let pixels = data.assumingMemoryBound(to: UInt32.self)
        let first = pixels[0]
        return (1..<(bitmap.width * bitmap.height)).contains { pixels[$0] != first }
    }
}
