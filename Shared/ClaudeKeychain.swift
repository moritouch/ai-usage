import CryptoKit
import Foundation
import Security

/// Claude Code が Keychain に保存している OAuth トークンを読む。
///
/// 読むのは利用者本人のトークンで、送り先は Anthropic の usage エンドポイントのみ。
/// Claude Code の `/usage` と同じことをアプリ側から行うための入口。
/// 読み書きは Claude Code と同じく `/usr/bin/security` を通す（理由は `KeychainTool`）。
enum ClaudeKeychain {
    struct OAuthCredential: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?
        let scopes: [String]
        let subscriptionType: String?
        /// 契約の等級（例: `default_claude_max_20x`）。倍率はここにしか入っていない。
        let rateLimitTier: String?
        let clientID: String?
    }

    enum ReadFailure: Sendable {
        case notFound
        case accessDenied
        case malformed
        case expired
        /// 項目はあるが `claudeAiOauth` が無い。デスクトップ版Claudeだけを使うと
        /// 同じ項目へ `mcpOAuth` しか書かれず、この状態になる。
        case notLinked
    }

    enum CredentialState: Sendable {
        case valid(OAuthCredential)
        case refreshable(OAuthCredential)
        case unavailable(ReadFailure)
    }

    enum SaveResult: Sendable {
        case saved
        case changed(CredentialState)
        case failed
    }

    private struct Credentials: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let refreshToken: String?
            let expiresAt: Double?
            let scopes: [String]?
            let subscriptionType: String?
            let rateLimitTier: String?
            let clientId: String?
        }
        let claudeAiOauth: OAuth?
    }

    private struct KeychainItem {
        let data: Data
    }

    /// Keychain項目の中身の種類。
    ///
    /// 同じ項目をターミナル版CLI（`claudeAiOauth`）とデスクトップ版のMCP OAuth
    /// （`mcpOAuth`）が共有するため、「壊れている」と「CLIがまだ書いていない」を
    /// 取り違えると案内が的外れになる。読み取り前にここで分ける。
    enum PayloadShape: Sendable, Equatable {
        case usable
        case notLinked
        case malformed
    }

    static func payloadShape(_ data: Data) -> PayloadShape {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .malformed }
        guard let oauth = root["claudeAiOauth"] else { return .notLinked }
        return oauth is [String: Any] ? .usable : .malformed
    }

    /// ログイン記録（既定は `~/.claude.json`）に `oauthAccount` があれば、どこかでClaudeへログイン済み。
    /// CLIトークンが無い理由が「未ログイン」なのか「CLIを一度も使っていない」なのかを
    /// 切り分けて、案内先をターミナルログインに寄せるために使う。
    static func hasSignedInAccount(profile: ClaudeProfile = .standard) -> Bool {
        guard let data = readBoundedFile(at: profile.accountFile, maximumBytes: accountFileMaximumBytes),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return root["oauthAccount"] is [String: Any]
    }

    /// 契約プラン名（"max" など）。無い版もあるので任意項目として扱う。
    static func subscriptionType() -> String? {
        switch credentialState() {
        case let .valid(credential), let .refreshable(credential):
            return credential.subscriptionType
        case .unavailable:
            return nil
        }
    }

    static func accessToken() -> String? {
        credential()?.accessToken
    }

    /// 有効なaccess tokenだけを返す互換API。
    static func credential() -> OAuthCredential? {
        guard case let .valid(credential) = credentialState() else { return nil }
        return credential
    }

    /// Keychainの読取失敗と、更新可能な期限切れを区別する。
    /// Claude Codeと同様に期限の5分前からrefresh対象にする。
    static func credentialState(
        profile: ClaudeProfile = .standard,
        now: Date = Date(), refreshSkew: TimeInterval = 5 * 60
    ) -> CredentialState {
        let (status, item) = readRawItem(profile)
        guard status == errSecSuccess, let item else {
            switch status {
            case errSecItemNotFound:
                return .unavailable(.notFound)
            case errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled:
                return .unavailable(.accessDenied)
            default:
                return .unavailable(.malformed)
            }
        }

        switch payloadShape(item.data) {
        case .malformed: return .unavailable(.malformed)
        case .notLinked: return .unavailable(.notLinked)
        case .usable: break
        }

        guard let oauth = try? JSONDecoder().decode(Credentials.self, from: item.data).claudeAiOauth,
              let credential = validatedCredential(oauth)
        else { return .unavailable(.malformed) }

        if let expiresAt = credential.expiresAt,
           expiresAt <= now.addingTimeInterval(max(0, refreshSkew)) {
            return credential.refreshToken == nil
                ? .unavailable(.expired)
                : .refreshable(credential)
        }
        return .valid(credential)
    }

    /// refresh tokenを回転させる前に、同じKeychain itemへ安全に書き戻せることを確認する。
    /// 同じdataを書くだけなので、失敗時はOAuth refreshを開始しない。
    static func prepareForRefresh(
        _ expected: OAuthCredential, profile: ClaudeProfile = .standard
    ) -> Bool {
        let (status, item) = readRawItem(profile)
        guard status == errSecSuccess, let item,
              rawCredentialMatches(item.data, expected: expected)
        else { return false }

        return writeRawItem(item.data, profile: profile) == errSecSuccess
    }

    /// Claude Codeのrefresh tokenは回転するため、access/refresh両方が読取時と一致する場合だけ
    /// 未知fieldを残したままKeychainへ書き戻す。競合時は新しい兄弟書込みを採用する。
    static func saveRefreshedCredential(
        expected: OAuthCredential,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        scopes: [String]? = nil,
        profile: ClaudeProfile = .standard
    ) -> SaveResult {
        for attempt in 0..<3 {
            let (status, item) = readRawItem(profile)
            guard status == errSecSuccess else {
                if attempt < 2, shouldRetryReadFailure(status) {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                return .failed
            }
            guard let item else { return .failed }

            guard rawCredentialMatches(item.data, expected: expected) else {
                return .changed(credentialState(profile: profile))
            }
            guard let updated = updatedCredentialData(
                item.data,
                expectedAccessToken: expected.accessToken,
                expectedRefreshToken: expected.refreshToken,
                accessToken: accessToken,
                refreshToken: refreshToken,
                expiresAt: expiresAt,
                scopes: scopes
            ) else { return .failed }

            let updateStatus = writeRawItem(updated, profile: profile)
            if updateStatus == errSecSuccess { return .saved }
            if [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled]
                .contains(updateStatus) {
                return .failed
            }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.05) }
        }
        return .failed
    }

    /// 明示的な拒否・キャンセルや項目削除は再試行せず、確認dialogの連続表示を避ける。
    static func shouldRetryReadFailure(_ status: OSStatus) -> Bool {
        ![
            errSecItemNotFound,
            errSecAuthFailed,
            errSecInteractionNotAllowed,
            errSecUserCanceled,
        ].contains(status)
    }

    /// JSON mergeの純粋部分。Keychainのsibling keysと将来fieldを消さない。
    static func updatedCredentialData(
        _ data: Data,
        expectedAccessToken: String,
        expectedRefreshToken: String?,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        scopes: [String]? = nil
    ) -> Data? {
        guard isSafeToken(accessToken), isSafeToken(refreshToken),
              expiresAt.timeIntervalSince1970.isFinite,
              expiresAt > Date(timeIntervalSince1970: 0),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any],
              oauth["accessToken"] as? String == expectedAccessToken,
              oauth["refreshToken"] as? String == expectedRefreshToken
        else { return nil }

        oauth["accessToken"] = accessToken
        oauth["refreshToken"] = refreshToken
        oauth["expiresAt"] = expiresAt.timeIntervalSince1970 * 1_000
        if let scopes {
            oauth["scopes"] = scopes
        }
        root["claudeAiOauth"] = oauth
        guard JSONSerialization.isValidJSONObject(root) else { return nil }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private static func rawCredentialMatches(
        _ data: Data, expected: OAuthCredential
    ) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any]
        else { return false }
        return oauth["accessToken"] as? String == expected.accessToken
            && oauth["refreshToken"] as? String == expected.refreshToken
            && oauth["clientId"] as? String == expected.clientID
    }

    private static func validatedCredential(_ oauth: Credentials.OAuth) -> OAuthCredential? {
        guard isSafeToken(oauth.accessToken) else { return nil }

        let refreshToken: String?
        if let raw = oauth.refreshToken {
            guard isSafeToken(raw) else { return nil }
            refreshToken = raw
        } else {
            refreshToken = nil
        }

        let expiresAt: Date?
        if let raw = oauth.expiresAt {
            guard raw.isFinite else { return nil }
            let parsed = Date(timeIntervalSince1970: raw / 1_000)
            guard parsed.timeIntervalSince1970.isFinite else { return nil }
            expiresAt = parsed
        } else {
            expiresAt = nil
        }

        let scopes = (oauth.scopes ?? []).compactMap(sanitizedMetadata)
        let subscription = oauth.subscriptionType.flatMap(sanitizedMetadata)
        let tier = oauth.rateLimitTier.flatMap(sanitizedMetadata)
        let clientID: String?
        if let raw = oauth.clientId {
            guard isSafeClientID(raw) else { return nil }
            clientID = raw
        } else {
            clientID = nil
        }
        return OAuthCredential(
            accessToken: oauth.accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            scopes: scopes,
            subscriptionType: subscription,
            rateLimitTier: tier,
            clientID: clientID
        )
    }

    /// 既定のアカウントの項目名。`CLAUDE_CONFIG_DIR` で分けたアカウントは `ClaudeProfile` が持つ。
    static let service = ClaudeProfile.baseService

    /// フォルダにClaudeのログイン情報があるか、あれば誰のものか。
    /// 「無い」と分かったときだけ `signedOut` にし、確かめられない失敗と分ける。
    static func loginState(profile: ClaudeProfile) -> ClaudeLogin.State {
        let (status, item) = readRawItem(profile)
        switch status {
        case errSecSuccess:
            guard let item else { return .unknown }
            return loginState(
                payload: item.data,
                recordedAccount: ClaudeWebUsageAPI.recordedAccount(at: profile.accountFile)
            )
        case errSecItemNotFound:
            return .signedOut
        case errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled:
            return .accessDenied
        default:
            return .unknown
        }
    }

    /// `loginState(profile:)` の純粋部分。
    static func loginState(
        payload: Data, recordedAccount: [String: Any]?
    ) -> ClaudeLogin.State {
        switch payloadShape(payload) {
        case .notLinked: return .signedOut
        case .malformed: return .unknown
        case .usable: break
        }
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return .signedOut }

        // 資格情報自身が持つIDを優先する。古い版が書いた項目には無いので、
        // 同じ契約のものと分かる場合だけ、同じフォルダのログイン記録で補う。
        if let key = accountKey(oauth) { return .signedIn(accountKey: key) }
        guard let recordedAccount,
              PlanLabel.sameAnthropicPlan(
                  recordedAccount["organizationType"] as? String,
                  oauth["subscriptionType"] as? String
              )
        else { return .signedIn(accountKey: nil) }
        return .signedIn(accountKey: accountKey(recordedAccount))
    }

    /// ログイン記録にあるアカウント。ログインし直したことに気付くために使い、Keychainは読まない。
    static func recordedAccountKey(profile: ClaudeProfile) -> String? {
        ClaudeWebUsageAPI.recordedAccount(at: profile.accountFile).flatMap(accountKey)
    }

    /// アカウントと組織の組。使用枠は組織ごとに別なので、同じ人でも契約が違えば分ける。
    /// 設定に残す値なので、IDそのものではなくハッシュにする。
    private static func accountKey(_ fields: [String: Any]) -> String? {
        guard let account = fields["accountUuid"] as? String,
              let organization = fields["organizationUuid"] as? String,
              ClaudeWebUsageAPI.isSafeIdentifier(account),
              ClaudeWebUsageAPI.isSafeIdentifier(organization)
        else { return nil }
        let text = "\(account)|\(organization)".lowercased()
        return SHA256.hash(data: Data(text.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func readRawItem(_ profile: ClaudeProfile) -> (OSStatus, KeychainItem?) {
        let (status, data) = KeychainDenials.shared.read(service: profile.keychainService) {
            KeychainTool.read(service: profile.keychainService, account: NSUserName())
        }
        guard status == errSecSuccess, let data else { return (status, nil) }
        return (status, KeychainItem(data: data))
    }

    /// Claude Codeと同じ `add-generic-password -U` で上書きする。
    /// serviceとmacOS usernameで項目を1件に固定するのもClaude Codeと同じ。
    private static func writeRawItem(_ data: Data, profile: ClaudeProfile) -> OSStatus {
        KeychainTool.write(data, service: profile.keychainService, account: NSUserName())
    }

    /// User-Agent 用。`claude-code/<version>` でないと厳しい 429 バケットに落ちるため、
    /// 実際にこのマシンで動いている Claude Code のバージョンを転写する。
    static func installedVersion() -> String {
        let projects = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects", isDirectory: true)
        guard let walker = FileManager.default.enumerator(
            at: projects, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return fallbackVersion }

        var newest: (url: URL, modified: Date)?
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if newest == nil || modified > newest!.modified { newest = (url, modified) }
        }

        guard let file = newest?.url,
              let data = readTail(of: file, maximumBytes: versionTailBytes)
        else { return fallbackVersion }

        for rawLine in data.split(separator: 0x0A).reversed().prefix(100) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(rawLine)) as? [String: Any],
                  let version = object["version"] as? String,
                  isSafeVersion(version)
            else { continue }
            return version
        }
        return fallbackVersion
    }

    /// 先頭から上限バイトまで読む。上限を超えるファイルは扱わない。
    private static func readBoundedFile(at url: URL, maximumBytes: Int) -> Data? {
        guard maximumBytes >= 0, maximumBytes < Int.max,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        guard let data = try? handle.read(upToCount: maximumBytes + 1),
              data.count <= maximumBytes
        else { return nil }
        return data
    }

    /// オフセットが UTF-8 の途中に入っても、最初の不完全な行を捨てて行境界から返す。
    private static func readTail(of url: URL, maximumBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd() else { return nil }
        let count = min(UInt64(maximumBytes), size)
        let offset = size - count
        do {
            try handle.seek(toOffset: offset)
            guard var data = try handle.read(upToCount: Int(count)) else { return nil }
            if offset > 0 {
                guard let newline = data.firstIndex(of: 0x0A) else { return nil }
                let start = data.index(after: newline)
                data = start < data.endIndex ? Data(data[start...]) : Data()
            }
            return data
        } catch {
            return nil
        }
    }

    private static func isSafeVersion(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                return true
            case 0x2B, 0x2D, 0x2E, 0x5F: // + - . _
                return true
            default:
                return false
            }
        }
    }

    private static func isSafeToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 16_384 else { return false }
        return value.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
    }

    private static func isSafeClientID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 256 else { return false }
        return value.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
    }

    private static func sanitizedMetadata(_ value: String) -> String? {
        let scalars = value.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(128))
    }

    private static let versionTailBytes = 256 * 1_024
    private static let accountFileMaximumBytes = 4 * 1_024 * 1_024
    private static let fallbackVersion = "2.1.221"
}
