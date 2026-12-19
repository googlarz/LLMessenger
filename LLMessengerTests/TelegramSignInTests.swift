import XCTest
import GRDB
@testable import LLMessenger

@MainActor
final class TelegramSignInTests: XCTestCase {
    private var directory: URL!
    private var script: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        script = directory.appendingPathComponent("helper.py")
        try """
        import json, pathlib, sys

        root = pathlib.Path(sys.argv[1])
        lock = root / "session.lock"
        try:
            lock.mkdir()
        except FileExistsError:
            (root / "overlap").touch()
            sys.exit(1)

        try:
            with (root / "launches").open("a") as launches:
                launches.write("launch\\n")
            for line in sys.stdin:
                req = json.loads(line)
                action = req["action"]
                if action == "init":
                    signed_in = sys.argv[2] == "signed-in" and req["config"]["api_id"] == "123"
                    response = {"success": True, "needs_auth": not signed_in}
                elif action == "auth_send_code":
                    response = {"success": True, "phone_code_hash": "hash"}
                elif action == "auth_sign_in":
                    response = {"success": False, "needs_2fa": True}
                elif action == "auth_check_password":
                    signed_in = True
                    response = {"success": True}
                elif action == "fetch" and signed_in:
                    (root / "fetched").touch()
                    response = {"conversations": [{"id": "test", "name": "Test", "type": "dm", "messages": []}]}
                else:
                    response = {"success": False, "error": "Unexpected action"}
                print(json.dumps({"id": req["id"], **response}), flush=True)
        finally:
            lock.rmdir()
        """.write(to: script, atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testSignInMakesRegisteredAdapterHealthyAndFetchable() async throws {
        let adapter = makeAdapter()
        defer {
            adapter.stop()
            assertNoOverlap()
        }
        try await adapter.start()
        XCTAssertEqual(adapter.healthStatus, .warning)

        let signIn = try await adapter.prepareTelegramSignIn(apiId: "123", apiHash: "hash")
        let code = try await signIn.authRoundTrip(["action": "auth_send_code", "phone": "+1234"])
        XCTAssertEqual(code.phoneCodeHash, "hash")
        let verification = try await signIn.authRoundTrip(["action": "auth_sign_in", "code": "12345"])
        XCTAssertTrue(verification.needs2FA)
        let password = try await signIn.authRoundTrip(["action": "auth_check_password", "password": "test"])
        XCTAssertTrue(password.success)

        try await assertPollingWorks(adapter)
        try assertLaunchCount(1)
    }

    func testDismissingAtCodeStepLeavesPollingHelperRunning() async throws {
        let adapter = makeAdapter(signedIn: true)
        defer {
            adapter.stop()
            assertNoOverlap()
        }
        try await adapter.start()
        try await assertPollingWorks(adapter)

        do {
            let signIn = try await adapter.prepareTelegramSignIn(apiId: "123", apiHash: "hash")
            let code = try await signIn.authRoundTrip(["action": "auth_send_code", "phone": "+1234"])
            XCTAssertEqual(code.phoneCodeHash, "hash")
            signIn.finishTelegramSignIn()
        }

        try await assertPollingWorks(adapter)
        try assertLaunchCount(1)
    }

    func testCancellingWithEditedCredentialsRestoresPolling() async throws {
        let adapter = makeAdapter(signedIn: true)
        defer {
            adapter.stop()
            assertNoOverlap()
        }
        try await adapter.start()
        try await assertPollingWorks(adapter)

        let signIn = try await adapter.prepareTelegramSignIn(apiId: "456", apiHash: "edited")
        XCTAssertEqual(adapter.healthStatus, .warning)
        let code = try await signIn.authRoundTrip(["action": "auth_send_code", "phone": "+1234"])
        XCTAssertEqual(code.phoneCodeHash, "hash")
        signIn.finishTelegramSignIn()

        // Polling may have already observed healthy status before dismissal.
        try await assertPollingWorks(adapter)
        try assertLaunchCount(3)
    }

    func testRetryReplacesLiveHelperWhenNoSignInIsActive() async throws {
        let adapter = makeAdapter(signedIn: true)
        defer {
            adapter.stop()
            assertNoOverlap()
        }
        try await adapter.start()
        XCTAssertTrue(adapter.stopUnlessSigningIn())
        XCTAssertEqual(adapter.healthStatus, .warning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session.lock").path))
        try await adapter.start()
        try await assertPollingWorks(adapter)
        try assertLaunchCount(2)
    }

    func testRetryLeavesSignInHelperRunningUntilSheetCloses() async throws {
        let adapter = makeAdapter(signedIn: true)
        defer {
            adapter.stop()
            assertNoOverlap()
        }
        let signIn = try await adapter.prepareTelegramSignIn(apiId: "123", apiHash: "hash")
        XCTAssertFalse(adapter.stopUnlessSigningIn())
        let code = try await signIn.authRoundTrip(["action": "auth_send_code", "phone": "+1234"])
        XCTAssertEqual(code.phoneCodeHash, "hash")
        try assertLaunchCount(1)

        signIn.finishTelegramSignIn()
        try await assertPollingWorks(adapter)
        XCTAssertTrue(adapter.stopUnlessSigningIn())
        try await adapter.start()
        try assertLaunchCount(2)
    }

    func testRealtimePollSkipsDisabledTelegramSignInHelper() async throws {
        let adapter = makeAdapter(signedIn: true)
        defer { adapter.stop() }
        _ = try await adapter.prepareTelegramSignIn(apiId: "123", apiHash: "hash")

        let db = try AppDatabase(inMemory: true)
        try await db.dbQueue.write { db in
            var config = ServiceConfig.default(for: "telegram")
            config.enabled = false
            try config.save(db)
        }
        let monitor = RealtimeMonitor(adapters: ["telegram": adapter], db: db,
                                      ingestionCoordinator: MessageIngestionCoordinator(database: db),
                                      notificationManager: NotificationManager(),
                                      llmClient: UnconfiguredLLMClient(), llmModel: "", rulesProvider: { [] })
        let config = FetchConfig(mode: .byCount(last: 1))
        let fetchLog = directory.appendingPathComponent("fetched").path
        await monitor.pollAdapter(serviceID: "telegram", adapter: adapter, config: config)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fetchLog))

        try await db.dbQueue.write { db in
            var config = ServiceConfig.default(for: "telegram")
            config.enabled = true
            try config.save(db)
        }
        await monitor.pollAdapter(serviceID: "telegram", adapter: adapter, config: config)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fetchLog))
    }

    private func makeAdapter(signedIn: Bool = false) -> SubprocessAdapter {
        SubprocessAdapter(serviceID: "telegram", adapterPath: "/usr/bin/python3",
                          adapterArgs: [script.path, directory.path, signedIn ? "signed-in" : "signed-out"],
                          config: ["api_id": "123", "api_hash": "hash"], requestTimeout: 2)
    }

    private func assertPollingWorks(_ adapter: SubprocessAdapter) async throws {
        let result = try await adapter.fetch(config: FetchConfig(mode: .byCount(last: 10)))
        XCTAssertEqual(result.conversations.map(\.id), ["test"])
        XCTAssertEqual(adapter.healthStatus, .ok)
    }

    private func assertNoOverlap() {
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("overlap").path),
            "A second helper tried to acquire the session lock"
        )
    }

    private func assertLaunchCount(_ expected: Int) throws {
        let launches = try String(contentsOf: directory.appendingPathComponent("launches"), encoding: .utf8)
        XCTAssertEqual(launches.split(separator: "\n").count, expected)
    }
}
