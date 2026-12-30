import XCTest
@testable import PrivateMusic

@MainActor
final class AccountIsolationTests: XCTestCase {
    private func store() -> SessionStore {
        SessionStore(keychain: MemoryKeychainStore())
    }

    private func connect(_ store: SessionStore, user: Int, token: String) throws {
        try store.connect(
            accessToken: token,
            userAgent: nil,
            profile: UserProfile(id: user, firstName: "Test", lastName: "", photoURL: nil)
        )
    }

    func testSessionRestoresFromInjectedStorageAndLogoutRemovesIt() throws {
        let storage = MemoryKeychainStore()
        let session = SessionStore(keychain: storage)
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")

        let restored = SessionStore(keychain: storage)
        XCTAssertEqual(restored.accessToken, "aaaaaaaaaaaaaaaa")
        XCTAssertEqual(restored.resolvedOfflineAccountID, 1)
        restored.logout()

        let afterLogout = SessionStore(keychain: storage)
        XCTAssertNil(afterLogout.session)
        XCTAssertNil(afterLogout.profile)
    }

    func testTokenRotationKeepsAccountGenerationButLogoutDoesNot() throws {
        let session = store()
        defer { session.logout() }
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")
        let first = session.accountRevision
        try connect(session, user: 1, token: "bbbbbbbbbbbbbbbb")
        XCTAssertEqual(session.accountRevision, first)
        session.logout()
        try connect(session, user: 1, token: "cccccccccccccccc")
        XCTAssertNotEqual(session.accountRevision, first)
    }

    func testRejectedOldAccountOperationIsNeverRetriedForNewAccount() async throws {
        let session = store()
        defer { session.logout() }
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")
        var attempted: [String] = []
        do {
            let _: String = try await session.withAuthorizedToken(recoverSession: {
                XCTFail("Account switch must not start recovery")
                throw APIError.unauthorized
            }) { token in
                attempted.append(token)
                try self.connect(session, user: 2, token: "bbbbbbbbbbbbbbbb")
                throw APIError.unauthorized
            }
            XCTFail("Old operation must be cancelled")
        } catch is CancellationError {
            XCTAssertEqual(attempted, ["aaaaaaaaaaaaaaaa"])
        }
    }

    func testSuccessfulOldAccountResponseIsDiscarded() async throws {
        let session = store()
        defer { session.logout() }
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")
        do {
            let _: String = try await session.withAuthorizedToken(recoverSession: {
                throw APIError.unauthorized
            }) { _ in
                session.logout()
                // Even the same user logging in again is a new session boundary.
                try self.connect(session, user: 1, token: "bbbbbbbbbbbbbbbb")
                return "stale library"
            }
            XCTFail("Result from before logout must not be applied")
        } catch is CancellationError {}
    }

    func testRejectedTokenCanRetryAfterRotationWithinTheSameAccount() async throws {
        let session = store()
        defer { session.logout() }
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")
        var attempted: [String] = []
        let result = try await session.withAuthorizedToken(recoverSession: {
            XCTFail("The latest token already exists")
            throw APIError.unauthorized
        }) { token in
            attempted.append(token)
            if attempted.count == 1 {
                try self.connect(session, user: 1, token: "bbbbbbbbbbbbbbbb")
                throw APIError.unauthorized
            }
            return "fresh"
        }
        XCTAssertEqual(result, "fresh")
        XCTAssertEqual(attempted, ["aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"])
    }

    func testAccountChangeNotifiesAfterTheNewIdentityIsVisible() throws {
        let session = store()
        defer { session.logout() }
        var accounts: [Int?] = []
        session.onAccountChange = { accounts.append(session.resolvedOfflineAccountID) }
        defer { session.onAccountChange = nil }
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")
        try connect(session, user: 1, token: "bbbbbbbbbbbbbbbb")
        try connect(session, user: 2, token: "cccccccccccccccc")
        session.logout()
        XCTAssertEqual(accounts, [1, 2, nil])
    }

    func testFailedRecoveryAfterAccountChangeIsCancellation() async throws {
        let session = store()
        defer { session.logout() }
        try connect(session, user: 1, token: "aaaaaaaaaaaaaaaa")
        do {
            let _: String = try await session.withAuthorizedToken(recoverSession: {
                try self.connect(session, user: 2, token: "bbbbbbbbbbbbbbbb")
                throw APIError.timedOut
            }) { _ in
                throw APIError.unauthorized
            }
            XCTFail("Recovery for an old account must not finish in the new one")
        } catch is CancellationError {}
    }

    func testPendingWipeAttemptsBothRecordsAndNewLoginSurvivesRestart() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = MemoryKeychainStore()
        let store = SessionStore(keychain: storage, defaults: defaults)
        try connect(store, user: 1, token: "aaaaaaaaaaaaaaaa")
        storage.failedDeletes = ["vk-session-v2", "vk-profile-v1"]
        store.logout()
        XCTAssertNil(store.session)
        XCTAssertTrue(defaults.bool(forKey: "session.pendingWipe"))

        // Simulate the app restarting with only the session item still locked.
        storage.failedDeletes = ["vk-session-v2"]
        storage.deleteAttempts.removeAll()
        let restored = SessionStore(keychain: storage, defaults: defaults)
        XCTAssertNil(restored.session)
        XCTAssertTrue(storage.deleteAttempts.contains("vk-profile-v1"))
        XCTAssertNil(try storage.load(UserProfile.self, account: "vk-profile-v1"))
        XCTAssertTrue(defaults.bool(forKey: "session.pendingWipe"))

        XCTAssertThrowsError(try connect(restored, user: 2, token: "bbbbbbbbbbbbbbbb"))
        XCTAssertNil(restored.session)
        storage.failedDeletes.removeAll()
        try connect(restored, user: 2, token: "bbbbbbbbbbbbbbbb")
        XCTAssertFalse(defaults.bool(forKey: "session.pendingWipe"))
        let relaunched = SessionStore(keychain: storage, defaults: defaults)
        XCTAssertEqual(relaunched.accessToken, "bbbbbbbbbbbbbbbb")
        XCTAssertEqual(relaunched.resolvedOfflineAccountID, 2)
    }

    func testFailedIdentityPersistenceDoesNotPublishConflictingProfile() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = MemoryKeychainStore()
        let store = SessionStore(keychain: storage, defaults: defaults)
        try connect(store, user: 1, token: "aaaaaaaaaaaaaaaa")
        let revision = store.accountRevision
        storage.failedSaves = ["vk-session-v2"]
        let differentProfile = UserProfile(id: 2, firstName: "Other", lastName: "", photoURL: nil)
        XCTAssertFalse(store.setProfile(differentProfile, matchingAccessToken: "aaaaaaaaaaaaaaaa"))
        XCTAssertEqual(store.profile?.id, 1)
        XCTAssertEqual(store.resolvedOfflineAccountID, 1)
        XCTAssertEqual(store.accountRevision, revision)
        XCTAssertEqual(try storage.load(UserProfile.self, account: "vk-profile-v1")?.id, 1)
        XCTAssertNotNil(store.errorMessage)
    }

    func testWebSessionRejectsMismatchedTokenIdentity() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(keychain: MemoryKeychainStore(), defaults: defaults)
        let result = webResult(user: 1)
        let differentProfile = UserProfile(id: 2, firstName: "Other", lastName: "", photoURL: nil)
        XCTAssertThrowsError(try store.updateWebSession(result, profile: differentProfile)) {
            XCTAssertEqual($0 as? APIError, .unauthorized)
        }
        XCTAssertNil(store.session)
    }

    func testWebRecoveryMustNotSwitchAccountButExplicitLoginMay() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(keychain: MemoryKeychainStore(), defaults: defaults)
        try connect(store, user: 1, token: "aaaaaaaaaaaaaaaa")
        let result = webResult(user: 2)
        let profile = UserProfile(id: 2, firstName: "Other", lastName: "", photoURL: nil)
        XCTAssertThrowsError(try store.updateWebSession(result, profile: profile, expectedAccountID: 1)) {
            XCTAssertEqual($0 as? APIError, .unauthorized)
        }
        XCTAssertEqual(store.accessToken, "aaaaaaaaaaaaaaaa")
        XCTAssertEqual(store.resolvedOfflineAccountID, 1)

        try store.updateWebSession(result, profile: profile)
        XCTAssertEqual(store.resolvedOfflineAccountID, 2)
    }

    private func webResult(user: Int) -> VKWebAuthResult {
        VKWebAuthResult(accessToken: "bbbbbbbbbbbbbbbb", userID: user, expiresAt: nil,
            apiUserAgent: "test-agent", refreshCookie: "test-cookie", webUserAgent: "test-web-agent")
    }

    func testMusicContextNeverReturnsAnotherTokensOwner() async {
        let context = VKMusicContext(userID: 1, accessToken: "A")
        let first = await context.userID(for: "A")
        let second = await context.userID(for: "B")
        XCTAssertEqual(first, 1)
        XCTAssertNil(second)
        await context.setUserID(2, accessToken: "B")
        // A late profile response must not resolve B as user 1.
        await context.setUserID(1, accessToken: "A")
        let afterLateResponse = await context.userID(for: "B")
        XCTAssertNil(afterLateResponse)
    }
}

/// Each test owns its storage; unsigned simulator tests never touch Keychain.
private final class MemoryKeychainStore: KeychainStoring {
    private var values: [String: Data] = [:]
    var failedDeletes = Set<String>()
    var failedSaves = Set<String>()
    var deleteAttempts: [String] = []

    private enum Failure: Error { case inaccessible }

    func save<Value: Codable>(_ value: Value, account: String) throws {
        guard !failedSaves.contains(account) else { throw Failure.inaccessible }
        values[account] = try JSONEncoder().encode(value)
    }

    func load<Value: Codable>(_ type: Value.Type, account: String) throws -> Value? {
        guard let data = values[account] else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    func delete(account: String) throws {
        deleteAttempts.append(account)
        guard !failedDeletes.contains(account) else { throw Failure.inaccessible }
        values.removeValue(forKey: account)
    }
}
