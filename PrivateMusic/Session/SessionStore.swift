import Foundation

@MainActor
@Observable
final class SessionStore {
    private(set) var session: Session?
    private(set) var profile: UserProfile?
    var errorMessage: String?
    private(set) var sessionRevision = 0
    /// Token rotation keeps this generation; logout/login never does.
    private(set) var accountRevision = 0
    @ObservationIgnored var onAccountChange: (() -> Void)?

    private let keychain: any KeychainStoring
    private let defaults: UserDefaults
    private let sessionAccount = "vk-session-v2"
    private let profileAccount = "vk-profile-v1"
    /// Set while logout is wiping credentials; the next launch resumes an
    /// interrupted wipe instead of silently signing the user back in.
    private static let pendingWipeKey = "session.pendingWipe"

    init(keychain: any KeychainStoring, defaults: UserDefaults = .standard) {
        self.keychain = keychain
        self.defaults = defaults
        if defaults.bool(forKey: Self.pendingWipeKey) {
            let deletionError = wipeSavedCredentials()
            errorMessage = deletionError?.localizedDescription
            AppLog.shared.info(.session, "Finished an interrupted logout wiped=\(deletionError == nil)")
            return
        }
        do {
            let saved = try keychain.load(Session.self, account: sessionAccount)
            let isUsable = saved?.isExpired == false
                || saved?.canRefresh == true
            var restored = isUsable ? saved : nil
            if let cachedProfile = try? keychain.load(
                    UserProfile.self,
                    account: profileAccount
               ), let candidate = restored,
               cachedProfile.id == candidate.userID
                    || candidate.userID == nil {
                profile = cachedProfile
                if candidate.userID == nil {
                    let upgraded = candidate.updatingUserID(cachedProfile.id)
                    try? keychain.save(upgraded, account: sessionAccount)
                    restored = upgraded
                }
            }
            session = restored
            AppLog.shared.info(
                .session,
                "Session restored userID=\(restored?.userID.map(String.init) ?? "nil") expired=\(restored?.isExpired ?? false) canRefresh=\(restored?.canRefresh ?? false)"
            )
        } catch {
            errorMessage = error.localizedDescription
            AppLog.shared.error(
                .session,
                "Session restore failed: \(AppLogRedaction.redact(error.localizedDescription))"
            )
        }
    }

    var accessToken: String? {
        session?.accessToken
    }

    var userAgent: String? {
        session?.userAgent
    }

    /// Single source of truth for the offline account: the session user ID
    /// wins, the restored profile is the fallback. Every offline store must
    /// be configured with this value so account keys never diverge.
    var resolvedOfflineAccountID: Int? {
        session?.userID ?? profile?.id
    }

    func connect(
        accessToken: String,
        userAgent: String?,
        expiresAt: Date? = nil,
        refreshCookie: String? = nil,
        webUserAgent: String? = nil,
        profile: UserProfile
    ) throws {
        let cleaned = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 16 else {
            throw APIError.unauthorized
        }
        let cleanedUserAgent = userAgent?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let value = Session(
            accessToken: cleaned,
            userAgent: cleanedUserAgent?.isEmpty == false
                ? cleanedUserAgent
                : nil,
            userID: profile.id,
            expiresAt: expiresAt,
            refreshCookie: refreshCookie,
            webUserAgent: webUserAgent
        )
        // An explicitly requested new login must not leave the previous
        // logout marker behind: otherwise the next launch wipes this login.
        // Finish the old wipe before writing either of the new credentials.
        if defaults.bool(forKey: Self.pendingWipeKey),
           let deletionError = wipeSavedCredentials() {
            throw deletionError
        }
        try keychain.save(value, account: sessionAccount)
        try? keychain.save(profile, account: profileAccount)
        let changesAccount = session == nil || resolvedOfflineAccountID != profile.id
        session = value
        self.profile = profile
        sessionRevision &+= 1
        if changesAccount { accountDidChange() }
        errorMessage = nil
        AppLog.shared.info(
            .session,
            "Session connected userID=\(profile.id) expiresAt=\(expiresAt?.description ?? "nil") canRefresh=\(value.canRefresh)"
        )
    }

    func updateWebSession(
        _ result: VKWebAuthResult,
        profile: UserProfile,
        expectedAccountID: Int? = nil
    ) throws {
        // The token response and the token-authenticated profile must agree.
        // A background refresh must additionally stay within its old account.
        guard (result.userID == nil || result.userID == profile.id),
              (expectedAccountID == nil || expectedAccountID == profile.id) else {
            throw APIError.unauthorized
        }
        try connect(
            accessToken: result.accessToken,
            userAgent: result.apiUserAgent,
            expiresAt: result.expiresAt,
            refreshCookie: result.refreshCookie,
            webUserAgent: result.webUserAgent,
            profile: profile
        )
    }

    @discardableResult
    func setProfile(
        _ profile: UserProfile,
        matchingAccessToken expectedAccessToken: String
    ) -> Bool {
        guard let currentSession = session,
              currentSession.accessToken == expectedAccessToken else {
            return false
        }
        let changesAccount = resolvedOfflineAccountID != profile.id
        // Persist an identity change first. If it fails, do not publish a
        // profile that disagrees with the account used by every offline store.
        if currentSession.userID != profile.id {
            let updated = currentSession.updatingUserID(profile.id)
            do {
                try keychain.save(updated, account: sessionAccount)
                session = updated
                sessionRevision &+= 1
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        var persistenceError: Error?
        do {
            try keychain.save(profile, account: profileAccount)
        } catch {
            persistenceError = error
        }
        self.profile = profile
        if changesAccount { accountDidChange() }
        errorMessage = persistenceError?.localizedDescription
        return true
    }

    func logout() {
        // Mark before deleting so termination between the two keychain
        // operations doesn't allow the next launch to restore a partial wipe.
        defaults.set(true, forKey: Self.pendingWipeKey)
        let deletionError = wipeSavedCredentials()
        session = nil
        profile = nil
        sessionRevision &+= 1
        accountDidChange()
        errorMessage = deletionError?.localizedDescription
        AppLog.shared.info(.session, "Session logged out")
    }

    private func wipeSavedCredentials() -> Error? {
        var firstError: Error?
        // Always attempt both deletes, even if the first fails.
        for account in [sessionAccount, profileAccount] {
            do {
                try keychain.delete(account: account)
            } catch {
                do {
                    try keychain.delete(account: account)
                } catch {
                    firstError = firstError ?? error
                }
            }
        }
        if firstError == nil {
            defaults.removeObject(forKey: Self.pendingWipeKey)
        }
        return firstError
    }

    private func accountDidChange() {
        accountRevision &+= 1
        onAccountChange?()
    }
}
