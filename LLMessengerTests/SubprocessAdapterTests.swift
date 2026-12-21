import XCTest
@testable import LLMessenger

@MainActor
final class SubprocessAdapterTests: XCTestCase {

    var scriptURL: URL!

    override func setUp() async throws {
        let script = """
        #!/usr/bin/env python3
        import sys, json

        for line in sys.stdin:
            req = json.loads(line.strip())
            action = req.get("action")
            if action == "init":
                print(json.dumps({"success": True}), flush=True)
            elif action == "fetch":
                print(json.dumps({"conversations": [
                    {"id": "c1", "name": "Test", "type": "dm", "messages": [
                        {"id": "m1", "sender": "Alice", "text": "hi",
                         "timestamp": "2026-05-05T20:00:00Z"}
                    ]}
                ]}), flush=True)
            elif action == "send":
                print(json.dumps({"success": True}), flush=True)
            elif action == "health":
                print(json.dumps({"status": "ok"}), flush=True)
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mock_adapter-\(UUID().uuidString).py")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
        scriptURL = url
    }

    override func tearDown() async throws {
        if let scriptURL {
            try? FileManager.default.removeItem(at: scriptURL)
            for suffix in ["started", "initialized"] {
                let marker = scriptURL.appendingPathExtension(suffix)
                guard FileManager.default.fileExists(atPath: marker.path) else { continue }
                do {
                    try FileManager.default.removeItem(at: marker)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // A test may finish without creating this marker.
                }
            }
        }
    }

    func testStartAndFetch() async throws {
        let adapter = SubprocessAdapter(
            serviceID: "test",
            adapterPath: "/usr/bin/python3",
            adapterArgs: [scriptURL.path],
            config: [:]
        )
        defer { adapter.stop() }
        try await adapter.start()

        let result = try await adapter.fetch(
            config: FetchConfig(mode: .byCount(last: 10))
        )
        XCTAssertEqual(result.conversations.count, 1)
        XCTAssertEqual(result.conversations[0].messages[0].text, "hi")
    }

    func testSend() async throws {
        let adapter = SubprocessAdapter(
            serviceID: "test",
            adapterPath: "/usr/bin/python3",
            adapterArgs: [scriptURL.path],
            config: [:]
        )
        defer { adapter.stop() }
        try await adapter.start()
        try await adapter.send(conversationID: "c1", text: "hello back")
    }

    func testHealthCheck() async throws {
        let adapter = SubprocessAdapter(
            serviceID: "test",
            adapterPath: "/usr/bin/python3",
            adapterArgs: [scriptURL.path],
            config: [:]
        )
        defer { adapter.stop() }
        try await adapter.start()
        let health = await adapter.healthCheck()
        XCTAssertEqual(health.status, .ok)
        XCTAssertEqual(adapter.healthStatus, .ok)
    }

    func testFetchByTime() async throws {
        let adapter = SubprocessAdapter(
            serviceID: "test",
            adapterPath: "/usr/bin/python3",
            adapterArgs: [scriptURL.path],
            config: [:]
        )
        defer { adapter.stop() }
        try await adapter.start()
        let since = Date(timeIntervalSinceReferenceDate: 0)
        let result = try await adapter.fetch(
            config: FetchConfig(mode: .byTime(since: since))
        )
        XCTAssertEqual(result.conversations.count, 1)
    }

    private func scriptedAdapter(_ script: String, timeout: TimeInterval = 1) throws -> SubprocessAdapter {
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        return SubprocessAdapter(serviceID: "telegram", adapterPath: "/usr/bin/python3",
                                 adapterArgs: [scriptURL.path], config: [:], requestTimeout: timeout)
    }

    func testIgnoresMismatchedResponseIDs() async throws {
        let adapter = try scriptedAdapter("""
        import json, sys

        for line in sys.stdin:
            req = json.loads(line)
            if req["action"] == "init":
                print(json.dumps({"success": True}), flush=True)
            else:
                print(json.dumps({"id": "stale-1", "success": False, "error": "stale"}))
                print(json.dumps({"id": "stale-2", "success": False, "error": "stale"}))
                print(json.dumps({"id": req.get("id"), "success": isinstance(req.get("id"), str)}), flush=True)
        """)
        defer { adapter.stop() }
        try await adapter.start()
        try await adapter.send(conversationID: "c1", text: "hello")
    }

    func testTimedOutLegacySendRestartsBeforeNextSend() async throws {
        let adapter = try legacyAdapter()
        defer { adapter.stop() }
        try await adapter.start()
        do {
            try await adapter.send(conversationID: "c1", text: "slow")
            XCTFail("Expected the first send to time out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("confirm delivery"))
        }
        try await assertHelperRestartsOnNextSend(adapter)
    }

    func testCancelledLegacySendRestartsBeforeNextSend() async throws {
        let adapter = try legacyAdapter(timeout: 8)
        let marker = scriptURL.appendingPathExtension("started")
        defer { adapter.stop() }
        try await adapter.start()
        let send = Task { try await adapter.send(conversationID: "c1", text: "slow") }
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let didStart = FileManager.default.fileExists(atPath: marker.path)
        send.cancel()
        XCTAssertTrue(didStart, "Expected the helper to start processing the first send")
        do {
            try await send.value
            XCTFail("Expected the first send to be cancelled")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("confirm delivery"))
        }
        try await assertHelperRestartsOnNextSend(adapter)
    }

    private func assertHelperRestartsOnNextSend(_ adapter: SubprocessAdapter) async throws {
        let marker = scriptURL.appendingPathExtension("initialized")
        // The adapter restarts lazily, when the next request reaches its I/O queue.
        let nextSend = Task { try await assertNextSendFails(adapter) }
        defer { nextSend.cancel() }
        let deadline = ContinuousClock.now + .seconds(15)
        var initialized = false
        repeat {
            initialized = (try? Data(contentsOf: marker).count) == 2
            if initialized { break }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        XCTAssertTrue(initialized, "Expected a second helper initialization before the deadline")
        try await nextSend.value
    }

    // The timeout also bounds the restarted helper's init, so it has to leave
    // room for a Python start on a busy machine; the helper outlasts it.
    private func legacyAdapter(timeout: TimeInterval = 3) throws -> SubprocessAdapter {
        try scriptedAdapter("""
        import json, pathlib, sys, time

        for line in sys.stdin:
            req = json.loads(line)
            if req["action"] == "init":
                with pathlib.Path(__file__ + ".initialized").open("ab") as marker:
                    marker.write(b"1")
                result = {"success": True}
            elif req["text"] == "slow":
                pathlib.Path(__file__ + ".started").touch()
                time.sleep(12)
                result = {"success": True}
            else:
                result = {"success": False, "error": "second send rejected"}
            print(json.dumps(result), flush=True)
        """, timeout: timeout)
    }

    private func assertNextSendFails(_ adapter: SubprocessAdapter) async throws {
        do {
            try await adapter.send(conversationID: "c2", text: "different message")
            XCTFail("A stale success must never confirm the second send")
        } catch AdapterError.sendFailed(let reason) {
            XCTAssertEqual(reason, "second send rejected")
        }
    }

    func testFetchAndSendRequireSignInUntilAuthSucceeds() async throws {
        for action in ["auth_sign_in", "auth_check_password"] {
            try await assertSignInRequired(until: action)
        }
    }

    private func assertSignInRequired(until action: String) async throws {
        let adapter = try scriptedAdapter("""
        import json, sys

        authorized = False
        rejected_requests = 0
        for line in sys.stdin:
            req = json.loads(line)
            action = req["action"]
            if action == "init":
                result = {"success": True, "needs_auth": True}
            elif action == "auth_send_code":
                result = {"success": True, "phone_code_hash": "fake"}
            elif action in ("auth_sign_in", "auth_check_password"):
                authorized = req.get("attempt") == "correct"
                result = {"success": authorized}
            elif not authorized:
                rejected_requests += 1
                result = {"success": False, "conversations": [], "error": "unexpected command"}
            elif action == "fetch":
                result = {"conversations": []}
            else:
                result = {"success": rejected_requests == 0}
            print(json.dumps(result), flush=True)
        """)
        defer { adapter.stop() }
        try await adapter.start()
        XCTAssertEqual(adapter.healthStatus, .warning)
        let health = await adapter.healthCheck()
        XCTAssertEqual(health.status, .warning)
        XCTAssertEqual(health.reason, "Telegram needs sign-in. Open Settings → Services → Telegram.")
        let config = FetchConfig(mode: .byCount(last: 1))
        await assertSignInRequired { _ = try await adapter.fetch(config: config) }
        let code = try await adapter.authRoundTrip(["action": "auth_send_code"])
        XCTAssertTrue(code.success)
        let failed = try await adapter.authRoundTrip(["action": action, "attempt": "wrong"])
        XCTAssertFalse(failed.success)
        await assertSignInRequired { try await adapter.send(conversationID: "c1", text: "hello") }
        let signedIn = try await adapter.authRoundTrip(["action": action, "attempt": "correct"])
        XCTAssertTrue(signedIn.success)
        XCTAssertEqual(adapter.healthStatus, .ok)
        _ = try await adapter.fetch(config: config)
        try await adapter.send(conversationID: "c1", text: "hello")
    }

    private func assertSignInRequired(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected a sign-in error")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           "Telegram needs sign-in. Open Settings → Services → Telegram.")
        }
    }

    func testStopLetsHelperCleanUpAfterEOF() async throws {
        let adapter = try scriptedAdapter("""
        import json, pathlib, sys, time

        for line in sys.stdin:
            print(json.dumps({"success": True}), flush=True)

        time.sleep(0.1)
        pathlib.Path(__file__ + ".clean").write_text("disconnected")
        """)
        let marker = scriptURL.appendingPathExtension("clean")
        defer {
            adapter.stop()
            try? FileManager.default.removeItem(at: marker)
        }
        try await adapter.start()
        adapter.stop()
        XCTAssertEqual(try? String(contentsOf: marker, encoding: .utf8), "disconnected")
    }

    func testLateCorrelatedReplyIsDiscardedWithoutRestart() async throws {
        let adapter = try scriptedAdapter("""
        import json, sys, time

        warmed = False
        for line in sys.stdin:
            req = json.loads(line)
            action = req["action"]
            if action == "init":
                print(json.dumps({"success": True}), flush=True)
                continue
            if action == "health":
                warmed = True
                result = {"status": "ok"}
            elif req["text"] == "slow":
                time.sleep(0.35)
                result = {"success": True}
            else:
                reason = "second send rejected" if warmed else "helper restarted"
                result = {"success": False, "error": reason}
            result["id"] = req.get("id")
            print(json.dumps(result), flush=True)
        """, timeout: 0.25)
        defer { adapter.stop() }
        try await adapter.start()
        let health = await adapter.healthCheck()
        XCTAssertEqual(health.status, .ok)
        do {
            try await adapter.send(conversationID: "c1", text: "slow")
            XCTFail("Expected the first send to time out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("confirm delivery"))
        }
        try await assertNextSendFails(adapter)
    }
}
