// LLMessengerTests/KeychainStoreTests.swift
import Security
import XCTest
@testable import LLMessenger

final class KeychainStoreTests: XCTestCase {

    private var store: KeychainStore!
    // Keys used by tests — cleaned up in tearDown.
    let testKeys = ["_test_anthropic", "_test_openai", "_test_nonexistent"]

    override func setUp() {
        store = KeychainStore(service: "LLMessengerTests-\(UUID().uuidString)", account: "credentials")
    }

    override func tearDown() {
        for key in testKeys {
            try? store.delete(account: key)
        }
        store.deleteStore()
        store = nil
    }

    func testWriteAndReadKey() throws {
        try store.set(account: "_test_anthropic", value: "sk-ant-test-123")
        let read = try store.get(account: "_test_anthropic")
        XCTAssertEqual(read, "sk-ant-test-123")
    }

    func testOverwriteExistingKey() throws {
        try store.set(account: "_test_openai", value: "sk-old")
        try store.set(account: "_test_openai", value: "sk-new")
        XCTAssertEqual(try store.get(account: "_test_openai"), "sk-new")
    }

    func testDeleteKey() throws {
        try store.set(account: "_test_anthropic", value: "sk-ant-test")
        try store.delete(account: "_test_anthropic")
        XCTAssertThrowsError(try store.get(account: "_test_anthropic"))
    }

    func testGetMissingKeyThrows() {
        XCTAssertThrowsError(try store.get(account: "_test_nonexistent"))
    }
}

final class KeychainMigrationTests: XCTestCase {
    private final class FakeKeychain {
        enum Failure {
            case write
            case readBack
        }

        let legacyService = "LegacyMigrationTests"
        let destinationService = "MergedMigrationTests"
        let key = "test-key"
        let value = "legacy-secret"
        let failure: Failure?
        var legacyData: Data?
        var destinationData: Data?
        var verifiedBeforeDeletion = false

        init(failure: Failure? = nil) {
            self.failure = failure
            legacyData = Data(value.utf8)
        }

        private func isLegacy(_ query: CFDictionary) -> Bool {
            let attributes = query as NSDictionary
            return attributes[kSecAttrService as String] as? String == legacyService
        }

        func makeStore() -> KeychainStore {
            KeychainStore(service: destinationService, operations: .init(
                read: { query in
                    if self.isLegacy(query) { return self.legacyData }
                    guard self.failure != .readBack else { return nil }
                    if self.legacyData != nil, self.destinationData != nil {
                        self.verifiedBeforeDeletion = true
                    }
                    return self.destinationData
                },
                update: { _, _ in errSecItemNotFound },
                add: { query in
                    guard self.failure != .write else { return errSecInteractionNotAllowed }
                    self.destinationData = (query as NSDictionary)[kSecValueData as String] as? Data
                    return errSecSuccess
                },
                delete: { query in
                    if self.isLegacy(query) { self.legacyData = nil }
                    return errSecSuccess
                }
            ))
        }

        func migrate(using store: KeychainStore) {
            store.migrateIfNeeded(account: key, legacyService: legacyService)
        }
    }

    func testMigrationRetainsLegacyWhenWriteFails() {
        let fake = FakeKeychain(failure: .write)
        fake.migrate(using: fake.makeStore())

        XCTAssertNil(fake.destinationData)
        XCTAssertEqual(fake.legacyData, Data(fake.value.utf8))
    }

    func testMigrationRetainsLegacyWhenReadBackFails() {
        let fake = FakeKeychain(failure: .readBack)
        fake.migrate(using: fake.makeStore())

        XCTAssertNotNil(fake.destinationData)
        XCTAssertEqual(fake.legacyData, Data(fake.value.utf8))
    }

    func testMigrationRemovesLegacyAfterVerifiedWrite() throws {
        let fake = FakeKeychain()
        let store = fake.makeStore()
        fake.migrate(using: store)

        XCTAssertEqual(try store.get(account: fake.key), fake.value)
        XCTAssertNil(fake.legacyData)
        XCTAssertTrue(fake.verifiedBeforeDeletion)
    }
}
