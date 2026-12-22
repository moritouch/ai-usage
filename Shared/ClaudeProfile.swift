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

    /// ホーム直下の `.claude*` フォルダのうち、ターミナル版Claude Codeでログイン済みのもの。
    ///
    /// フォルダ名やKeychain項目の有無だけでは選ばない。デスクトップ版アプリの設定フォルダにも、
    /// コネクタ（MCP）の認証だけが入った同じ名前の項目ができる。
    ///
    /// 確かめられなかったフォルダは、前回見つけたか、以前カードにしたものだけ残す。
    /// 一時的な失敗でカードごと消すと、最後の値をStaleとして残すこともできなくなる。
    static func detect(
        home: URL,
        entries: [String],
        isDirectory: (URL) -> Bool,
        state: (ClaudeProfile) -> ClaudeLogin.State,
        previous: [ClaudeLogin] = [],
        registeredIDs: Set<String> = []
    ) -> [ClaudeLogin] {
        var found: [ClaudeLogin] = []
        for name in entries.sorted() {
            guard found.count < maximumAdditionalProfiles,
                  let label = label(forDirectoryName: name)
            else { continue }
            let url = home.appendingPathComponent(name, isDirectory: true)
            guard isDirectory(url) else { continue }

            // 末尾の `/` の有無でハッシュが変わる。書き方の両方を確かめる。
            var match: ClaudeLogin?
            var kept: ClaudeLogin?
            for candidate in [url.path, url.path + "/"] {
                let profile = configured(directory: candidate, label: label)
                switch state(profile) {
                case let .signedIn(accountKey):
                    match = ClaudeLogin(profile: profile, accountKey: accountKey)
                case .signedOut:
                    break
                case let failure:
                    let known = previous.first { $0.profile == profile }
                    if kept == nil, known != nil || registeredIDs.contains(profile.agentID) {
                        kept = ClaudeLogin(
                            profile: profile,
                            accountKey: known?.accountKey,
                            isAccessDenied: failure == .accessDenied
                        )
                    }
                }
                if match != nil { break }
            }
            if let login = match ?? kept { found.append(login) }
        }
        return found
    }
}
