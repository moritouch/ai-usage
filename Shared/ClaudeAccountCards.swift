import Foundation

/// 設定フォルダ1つにあるClaudeのログイン。
struct ClaudeLogin: Sendable, Equatable {
    /// フォルダのKeychain項目から分かること。
    enum State: Sendable, Equatable {
        /// Claudeのログイン情報がある。`accountKey` は誰のものか分からないときnil。
        case signedIn(accountKey: String?)
        /// 項目が無いか、Claudeのログイン情報を含まない。
        /// デスクトップ版アプリはコネクタ（MCP）の認証だけを同じ名前の項目へ書く。
        case signedOut
        /// Keychainの許可ダイアログで拒否された。
        case accessDenied
        /// ロック中や `security` の時間切れなどで確かめられなかった。
        case unknown
    }

    let profile: ClaudeProfile
    let accountKey: String?
    /// 拒否された項目は、利用者が再確認するまで読み直さない。
    var isAccessDenied = false
}

/// Claude Codeのカード1枚分。同じアカウントのログインをまとめて持つ。
///
/// 1つのアカウントに複数のフォルダからログインしていても、使用枠は1つしかない。
/// フォルダごとに出すと、同じ値のカードがログインのたびに増える。
struct ClaudeCard: Sendable, Equatable {
    let agentID: String
    let name: String
    /// 先頭から順に試す。
    let logins: [ClaudeLogin]

    /// ログインをアカウントごとにまとめる。
    ///
    /// カードのidはアカウントに結び付けて `registered` に覚える。フォルダを替えて
    /// ログインし直しても、付けた名前・並び順・非表示・ウィジェットの選択が同じカードに残り、
    /// 別のアカウントに移ることもない。
    static func grouping(
        standard: ClaudeLogin,
        additional: [ClaudeLogin],
        registered: [String: String]
    ) -> (cards: [ClaudeCard], registered: [String: String]) {
        var registered = registered
        var standardLogins = [standard]
        var groups: [(key: String?, logins: [ClaudeLogin])] = []

        for login in additional {
            if let key = login.accountKey {
                if key == standard.accountKey {
                    standardLogins.append(login)
                    continue
                }
                if let index = groups.firstIndex(where: { $0.key == key }) {
                    groups[index].logins.append(login)
                    continue
                }
            }
            groups.append((login.accountKey, [login]))
        }

        // 誰のものか分かるカードのidを先に決め、分からないものに横取りさせない。
        for group in groups {
            guard let key = group.key, registered[key] == nil else { continue }
            let folderID = group.logins[0].profile.agentID
            registered[key] = registered.values.contains(folderID)
                ? ClaudeProfile.additionalAgentIDPrefix + ClaudeProfile.directoryHash(key)
                : folderID
        }
        let identified = Set(groups.compactMap { $0.key.flatMap { registered[$0] } })

        let cards = groups.map { group -> ClaudeCard in
            let folder = group.logins[0].profile
            guard let key = group.key, let id = registered[key] else {
                let id = identified.contains(folder.agentID)
                    ? ClaudeProfile.additionalAgentIDPrefix
                        + ClaudeProfile.directoryHash(folder.keychainService)
                    : folder.agentID
                return ClaudeCard(agentID: id, name: folder.agentName, logins: group.logins)
            }
            // カードの元になったフォルダを先に使い、既定の表示名も変えない。
            let logins = group.logins.filter { $0.profile.agentID == id }
                + group.logins.filter { $0.profile.agentID != id }
            return ClaudeCard(agentID: id, name: logins[0].profile.agentName, logins: logins)
        }

        let standardCard = ClaudeCard(
            agentID: standard.profile.agentID,
            name: standard.profile.agentName,
            logins: standardLogins
        )
        return ([standardCard] + cards, registered)
    }
}

/// ログインの検出結果を短時間だけ覚えておく。
/// 定期更新のたびに `security` を何度も起動しないようにする。
actor ClaudeAccountDetector {
    static let shared = ClaudeAccountDetector()

    private static let cacheInterval: TimeInterval = 5 * 60
    private static let registeredKey = "claudeAccountCards"

    private var cached: (cards: [ClaudeCard], at: Date)?
    /// 前回のログイン。確かめられなかったときに引き継ぐ。
    private var standard = ClaudeLogin(profile: .standard, accountKey: nil)
    private var additional: [ClaudeLogin] = []
    private var deniedServices: Set<String> = []

    func cards(force: Bool = false) -> [ClaudeCard] {
        let now = Date()
        if !force, let cached {
            let age = now.timeIntervalSince(cached.at)
            if age.isFinite, age >= 0, age < Self.cacheInterval { return cached.cards }
        }
        if force { deniedServices = [] }

        let defaults = UserDefaults.standard
        let registered = defaults.dictionary(forKey: Self.registeredKey) as? [String: String] ?? [:]
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        additional = ClaudeProfile.detect(
            home: home,
            entries: (try? manager.contentsOfDirectory(atPath: home.path)) ?? [],
            isDirectory: { url in
                var isDirectory: ObjCBool = false
                return manager.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            },
            state: { self.state(of: $0) },
            previous: additional,
            registeredIDs: Set(registered.values)
        )

        // 既定のアカウントが誰かは、まとめる相手がいるときだけ調べる。
        if !additional.isEmpty {
            switch state(of: .standard) {
            case let .signedIn(key): standard = ClaudeLogin(profile: .standard, accountKey: key)
            case .signedOut: standard = ClaudeLogin(profile: .standard, accountKey: nil)
            case .accessDenied, .unknown: break
            }
        }

        let result = ClaudeCard.grouping(
            standard: standard, additional: additional, registered: registered
        )
        if result.registered != registered {
            defaults.set(result.registered, forKey: Self.registeredKey)
        }
        cached = (result.cards, now)
        return result.cards
    }

    private func state(of profile: ClaudeProfile) -> ClaudeLogin.State {
        guard !deniedServices.contains(profile.keychainService) else { return .accessDenied }
        let state = ClaudeKeychain.loginState(profile: profile)
        if state == .accessDenied { deniedServices.insert(profile.keychainService) }
        return state
    }
}
