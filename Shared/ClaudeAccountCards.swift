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
        /// Keychainの許可ダイアログで拒否された。ロック中や応答待ちの時間切れも含む。
        case accessDenied
        /// そのほかの理由で確かめられなかった。
        case unknown
    }

    let profile: ClaudeProfile
    let accountKey: String?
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

    /// 利用者がカードに付けた設定。まとめるときに、使っているカードの方を残すために見る。
    struct Preferences: Sendable, Equatable {
        var hidden: Set<String> = []
        var named: Set<String> = []
        var ordered: Set<String> = []

        /// 表示しているもの、名前を付けたもの、並べ替えたものの順に優先する。小さいほど先。
        fileprivate func rank(_ id: String) -> Int {
            (hidden.contains(id) ? 4 : 0) + (named.contains(id) ? 0 : 2) + (ordered.contains(id) ? 0 : 1)
        }
    }

    /// ログインをアカウントごとにまとめる。
    ///
    /// カードのidはアカウントに結び付けて `registered` に覚える。フォルダを替えて
    /// ログインし直しても、付けた名前・並び順・非表示・ウィジェットの選択が同じカードに残り、
    /// 別のアカウントに移ることもない。既定のカードにまとめている間も、元のidを空けない。
    ///
    /// `merged` は既定のカードにまとめているアカウント。
    static func grouping(
        standard: ClaudeLogin,
        additional: [ClaudeLogin],
        registered previous: [String: String],
        merged previouslyMerged: String? = nil,
        preferences: Preferences = Preferences()
    ) -> (cards: [ClaudeCard], registered: [String: String], merged: String?) {
        let standardID = standard.profile.agentID
        var registered = previous
        // まとめる相手が一時的に見えないだけなら、まとめたことを忘れない。
        var merged = previouslyMerged == standard.accountKey ? previouslyMerged : nil
        var groups: [(key: String?, logins: [ClaudeLogin])] = []
        for login in additional {
            if let key = login.accountKey, let index = groups.firstIndex(where: { $0.key == key }) {
                groups[index].logins.append(login)
            } else {
                groups.append((login.accountKey, [login]))
            }
        }

        /// ほかのアカウントが使っていないフォルダのidから、利用者が使っているものを選ぶ。
        func unusedFolderID(_ logins: [ClaudeLogin]) -> String? {
            let used = Set(registered.values)
            return logins.map(\.profile.agentID).filter { !used.contains($0) }
                .min { preferences.rank($0) < preferences.rank($1) }
        }

        var standardLogins = [standard]
        if let key = standard.accountKey, let index = groups.firstIndex(where: { $0.key == key }) {
            // 既定のカードを隠して追加のカードで見ている人の分をまとめると、アカウントごと見えなくなる。
            // まとめたあとに既定のカードを隠したのなら、別のカードで出し直さない。
            let ownID = registered[key] ?? unusedFolderID(groups[index].logins)
            let isShownSeparately = merged != key && preferences.hidden.contains(standardID)
                && ownID.map { !preferences.hidden.contains($0) } ?? false
            if !isShownSeparately {
                standardLogins += groups.remove(at: index).logins
                merged = key
            }
        }

        // 誰のものか分かるカードのidを先に決め、分からないものに横取りさせない。
        for group in groups {
            guard let key = group.key, registered[key] == nil else { continue }
            registered[key] = unusedFolderID(group.logins)
                ?? ClaudeProfile.additionalAgentIDPrefix + ClaudeProfile.directoryHash(key)
        }
        let identified = Set(groups.compactMap { $0.key.flatMap { registered[$0] } })

        let cards = groups.map { group -> ClaudeCard in
            let folder = group.logins[0].profile
            guard let key = group.key, let id = registered[key] else {
                // 契約を変えた直後などは、同じアカウントでも誰のものか一時的に分からなくなる。
                // カードを増やさないよう、同時に出ているカードと重なるときだけidを変える。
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
            agentID: standardID,
            name: standard.profile.agentName,
            logins: standardLogins
        )
        return ([standardCard] + cards, registered, merged)
    }
}

/// ログインの検出結果を短時間だけ覚えておく。
/// 定期更新のたびに `security` を何度も起動しないようにする。
actor ClaudeAccountDetector {
    /// 起動をまたいで覚えること。アカウントはハッシュだけを持つ。
    struct Memory: Sendable, Equatable {
        /// アカウントとカードのidの対応。
        var cardIDs: [String: String] = [:]
        /// 既定のアカウント。起動直後に読めなくても、同じアカウントのカードを増やさないために使う。
        var standardAccount: String?
        /// 既定のカードにまとめているアカウント。まとめたカードを隠しても、別のカードで出し直さない。
        var mergedAccount: String?
    }

    /// 端末に触れる部分。テストでは差し替える。
    struct Environment: Sendable {
        var home: URL
        var entries: @Sendable () -> [String]
        var isDirectory: @Sendable (URL) -> Bool
        var state: @Sendable (ClaudeProfile) -> ClaudeLogin.State
        /// ログイン記録にあるアカウント。Keychainは読まない。
        var recordedAccount: @Sendable (ClaudeProfile) -> String?
        var preferences: @Sendable () -> ClaudeCard.Preferences
        var load: @Sendable () -> Memory
        var save: @Sendable (Memory) -> Void

        static let live: Environment = {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let cardsKey = "claudeAccountCards"
            let standardKey = "claudeStandardAccount"
            let mergedKey = "claudeMergedAccount"
            return Environment(
                home: home,
                entries: { (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [] },
                isDirectory: { url in
                    var isDirectory: ObjCBool = false
                    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                        && isDirectory.boolValue
                },
                state: { ClaudeKeychain.loginState(profile: $0) },
                recordedAccount: { ClaudeKeychain.recordedAccountKey(profile: $0) },
                preferences: {
                    let defaults = UserDefaults.standard
                    return ClaudeCard.Preferences(
                        hidden: Set(defaults.stringArray(forKey: "hiddenAgentIDs") ?? []),
                        named: Set((defaults.dictionary(forKey: "agentDisplayNames") ?? [:]).keys),
                        ordered: Set(defaults.stringArray(forKey: "agentOrder") ?? [])
                    )
                },
                load: {
                    let defaults = UserDefaults.standard
                    return Memory(
                        cardIDs: defaults.dictionary(forKey: cardsKey) as? [String: String] ?? [:],
                        standardAccount: defaults.string(forKey: standardKey),
                        mergedAccount: defaults.string(forKey: mergedKey)
                    )
                },
                save: { memory in
                    UserDefaults.standard.set(memory.cardIDs, forKey: cardsKey)
                    UserDefaults.standard.set(memory.standardAccount, forKey: standardKey)
                    UserDefaults.standard.set(memory.mergedAccount, forKey: mergedKey)
                }
            )
        }()
    }

    static let shared = ClaudeAccountDetector(environment: .live)

    private static let cacheInterval: TimeInterval = 5 * 60

    private let environment: Environment
    private var cached: (cards: [ClaudeCard], recorded: [String?], at: Date)?
    /// 前回のログイン。確かめられなかったときに引き継ぐ。
    private var additional: [ClaudeLogin] = []

    init(environment: Environment) {
        self.environment = environment
    }

    func cards(force: Bool = false, now: Date = Date()) -> [ClaudeCard] {
        if !force, let cached {
            let age = now.timeIntervalSince(cached.at)
            // 別のアカウントでログインし直したら、期限を待たずに調べ直す。
            // 待つと、その間は新しいアカウントの値が前のアカウントのカードに出る。
            if age.isFinite, age >= 0, age < Self.cacheInterval,
               cached.recorded == recordedAccounts() {
                return cached.cards
            }
        }

        let loaded = environment.load()
        var memory = loaded
        additional = ClaudeProfile.detect(
            home: environment.home,
            entries: environment.entries(),
            isDirectory: environment.isDirectory,
            state: environment.state,
            previous: additional,
            knownIDs: Set(memory.cardIDs.values)
        )

        // 既定のアカウントが誰かは、まとめる相手がいるときだけ調べる。
        if !additional.isEmpty {
            switch environment.state(.standard) {
            case let .signedIn(key?): memory.standardAccount = key
            case .signedOut: memory.standardAccount = nil
            // 確かめられない間は前回のアカウントとみなす。まとめていたカードを増やさないため。
            case .signedIn(nil), .accessDenied, .unknown: break
            }
        }

        let result = ClaudeCard.grouping(
            standard: ClaudeLogin(profile: .standard, accountKey: memory.standardAccount),
            additional: additional,
            registered: memory.cardIDs,
            merged: memory.mergedAccount,
            preferences: environment.preferences()
        )
        memory.cardIDs = result.registered
        memory.mergedAccount = result.merged
        if memory != loaded { environment.save(memory) }
        cached = (result.cards, recordedAccounts(), now)
        return result.cards
    }

    private func recordedAccounts() -> [String?] {
        guard !additional.isEmpty else { return [] }
        return ([.standard] + additional.map(\.profile)).map(environment.recordedAccount)
    }
}
