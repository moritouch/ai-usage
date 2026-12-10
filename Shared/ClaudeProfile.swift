import CryptoKit
import Foundation

/// Claude Codeの設定フォルダ1つ分。`CLAUDE_CONFIG_DIR` で分けたアカウントごとに1つある。
///
/// Claude Codeは `CLAUDE_CONFIG_DIR` が設定されていると、認証情報を既定とは別の
/// Keychain項目（`Claude Code-credentials-<フォルダのSHA-256先頭8桁>`）へ保存し、
/// ログイン記録（`.claude.json`）とrefresh lockもそのフォルダの中に置く。
/// 既定のアカウントと取り違えないよう、ここで置き場所をまとめて持つ。
struct ClaudeProfile: Sendable, Hashable {
    /// `CLAUDE_CONFIG_DIR` に渡されていた値。既定のアカウントではnil。
    /// Keychain項目名の計算に使うので、末尾の `/` も含めて利用者の書いたとおりに持つ。
    let configDirectory: String?
    let keychainService: String
    /// 設定フォルダ。refresh lockはこのフォルダ（とその `.lock`）に作られる。
    let configRoot: URL
    /// ログイン記録。既定は `~/.claude.json`、それ以外はフォルダ内の `.claude.json`。
    let accountFile: URL
    let agentID: String
    /// カードに添える呼び名（`.claude-work` なら `work`）。既定のアカウントではnil。
    let label: String?

    var isStandard: Bool { configDirectory == nil }

    var agentName: String {
        label.map { "Claude Code · \($0)" } ?? "Claude Code"
    }

    static let standardAgentID = "claude-code"
    static let baseService = "Claude Code-credentials"
    /// 2つ目以降のアカウントのid。表示や設定はこの接頭辞でClaude Codeとして扱う。
    static let additionalAgentIDPrefix = "claude-code-"

    /// `CLAUDE_CONFIG_DIR` を設定していない、従来どおりのアカウント。
    static let standard: ClaudeProfile = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ClaudeProfile(
            configDirectory: nil,
            keychainService: baseService,
            configRoot: home.appendingPathComponent(".claude", isDirectory: true),
            accountFile: home.appendingPathComponent(".claude.json"),
            agentID: standardAgentID,
            label: nil
        )
    }()

    /// `CLAUDE_CONFIG_DIR=<path>` で動かしたClaude Codeと同じ置き場所を指す。
    static func configured(directory path: String, label: String?) -> ClaudeProfile {
        let hash = directoryHash(path)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        return ClaudeProfile(
            configDirectory: path,
            keychainService: "\(baseService)-\(hash)",
            configRoot: root,
            accountFile: root.appendingPathComponent(".claude.json"),
            agentID: additionalAgentIDPrefix + hash,
            label: label
        )
    }

    /// `CLAUDE_CONFIG_DIR` の値のSHA-256を16進にした先頭8桁。Claude Codeが付ける項目名の接尾辞。
    /// 英数字以外のフォルダ名は入力経路で正規化が揺れるため、NFCに揃えてから計算する。
    static func directoryHash(_ path: String) -> String {
        let digest = SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(8))
    }

    /// `.claude-work` → `work`。`.claude` の後ろが何も無ければ呼び名を作れない。
    static func label(forDirectoryName name: String) -> String? {
        guard name.hasPrefix(".claude"), name != ".claude" else { return nil }
        let rest = name.dropFirst(".claude".count)
            .drop { $0 == "-" || $0 == "_" || $0 == "." }
        let cleaned = rest.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
        let text = String(String.UnicodeScalarView(cleaned))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return String(text.prefix(32))
    }

    /// 見つけるアカウントの上限。スナップショットとウィジェットの枠に収める。
    static let maximumAdditionalProfiles = 8

    /// Keychain項目の有無。確かめられなかった場合（Keychainがロック中、`security` の
    /// 時間切れなど）は `unknown` とし、無いとは扱わない。
    enum ItemPresence: Sendable {
        case present
        case absent
        case unknown
    }

    /// ホーム直下の `.claude*` フォルダのうち、Claude Codeが認証情報を保存しているもの。
    ///
    /// フォルダ名だけでは選ばない。`.claude-worktrees` のような別用途のフォルダや、
    /// デスクトップ版アプリが使う設定フォルダには、このKeychain項目が無い。
    /// 項目の有無だけを確かめ、中身（トークン）はここでは読まない。
    ///
    /// 有無を確かめられなかったフォルダは、前回見つけていればそのまま残す。
    /// 一時的な失敗でカードごと消すと、最後の値をStaleとして残すこともできなくなる。
    static func detect(
        home: URL,
        entries: [String],
        isDirectory: (URL) -> Bool,
        presence: (_ service: String) -> ItemPresence,
        previous: [ClaudeProfile] = []
    ) -> [ClaudeProfile] {
        var found: [ClaudeProfile] = []
        for name in entries.sorted() {
            guard found.count < maximumAdditionalProfiles,
                  let label = label(forDirectoryName: name)
            else { continue }
            let url = home.appendingPathComponent(name, isDirectory: true)
            guard isDirectory(url) else { continue }

            // 末尾の `/` の有無でハッシュが変わる。書き方の両方を確かめる。
            let path = url.path
            var uncertain = false
            var match: ClaudeProfile?
            for candidate in [path, path + "/"] {
                let profile = configured(directory: candidate, label: label)
                switch presence(profile.keychainService) {
                case .present: match = profile
                case .unknown: uncertain = true
                case .absent: break
                }
                if match != nil { break }
            }
            if match == nil, uncertain {
                match = previous.first { $0.configRoot.path == url.path }
            }
            if let match { found.append(match) }
        }
        return found
    }
}

/// 追加アカウントの検出結果を短時間だけ覚えておく。
/// 定期更新のたびに `security` を何度も起動しないようにする。
actor ClaudeProfileDetector {
    static let shared = ClaudeProfileDetector()

    private static let cacheInterval: TimeInterval = 5 * 60
    private var cached: (profiles: [ClaudeProfile], at: Date)?

    func additionalProfiles(force: Bool = false) -> [ClaudeProfile] {
        let now = Date()
        if !force, let cached {
            let age = now.timeIntervalSince(cached.at)
            if age.isFinite, age >= 0, age < Self.cacheInterval { return cached.profiles }
        }

        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let entries = (try? manager.contentsOfDirectory(atPath: home.path)) ?? []
        let profiles = ClaudeProfile.detect(
            home: home,
            entries: entries,
            isDirectory: { url in
                var isDirectory: ObjCBool = false
                return manager.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            },
            presence: { ClaudeKeychain.itemPresence(service: $0) },
            previous: cached?.profiles ?? []
        )
        cached = (profiles, now)
        return profiles
    }
}
