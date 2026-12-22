import Foundation
import XCTest

/// `CLAUDE_CONFIG_DIR` で分けたアカウント。置き場所を取り違えると、別のアカウントの
/// 値を表示したり、別のアカウントのKeychain項目へtokenを書き戻したりする。
final class ClaudeProfileTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    private let work = ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")

    /// Claude Codeが付ける項目名と1文字でも違えば、ログイン済みでも見つからない。
    /// 期待値は `printf '%s' <path> | shasum -a 256` の先頭8桁。
    func testKeychainServiceMatchesClaudeCodeNaming() {
        let profile = ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")

        XCTAssertEqual(profile.keychainService, "Claude Code-credentials-dd1118a7")
        XCTAssertEqual(profile.agentID, "claude-code-dd1118a7")
        XCTAssertEqual(profile.accountFile.path, "/Users/example/.claude-work/.claude.json")
        XCTAssertEqual(profile.configRoot.path, "/Users/example/.claude-work")
        XCTAssertEqual(profile.agentName, "Claude Code · work")
        XCTAssertFalse(profile.isStandard)

        // 末尾の `/` だけで別の項目になる。
        XCTAssertEqual(ClaudeProfile.directoryHash("/Users/example/.claude-work/"), "16c171f6")
        XCTAssertEqual(ClaudeProfile.standard.keychainService, "Claude Code-credentials")
        XCTAssertEqual(ClaudeProfile.standard.agentID, "claude-code")
    }

    /// ログイン情報の無いフォルダとファイルは拾わない。
    /// 既定の `~/.claude` は既定のカードが受け持つので、ハッシュ付きの項目があっても重ねない。
    func testDetectsOnlySignedInClaudeFolders() {
        let directories: Set<String> = [".claude", ".claude-work", ".claude-worktrees", ".claude-desktop", "Documents"]
        var asked: [String] = []

        let logins = ClaudeProfile.detect(
            home: home,
            entries: [".claude.json", ".claude", "Documents", ".claude-worktrees", ".claude-work", ".claude-desktop"],
            isDirectory: { directories.contains($0.lastPathComponent) },
            state: { profile in
                asked.append(profile.keychainService)
                // ~/.claude-work/（末尾スラッシュ付きで指定）だけログイン済み。
                return profile.agentID == "claude-code-16c171f6" ? .signedIn(accountKey: "a") : .signedOut
            }
        )

        XCTAssertEqual(logins.map(\.profile.agentID), ["claude-code-16c171f6"])
        XCTAssertEqual(logins.first?.profile.configDirectory, "/Users/example/.claude-work/")
        XCTAssertEqual(logins.first?.profile.label, "work")
        XCTAssertFalse(asked.contains("Claude Code-credentials-402b469b"))
    }

    /// Keychainがロック中などで確かめられないときに、見つけていたアカウントを消さない。
    /// 一方で、一度もカードにしていないフォルダは、確かめられないまま増やさない。
    func testUncertainKeychainAnswerKeepsOnlyKnownLogins() {
        func detect(
            _ state: ClaudeLogin.State, previous: [ClaudeLogin] = [], registeredIDs: Set<String> = []
        ) -> [ClaudeLogin] {
            ClaudeProfile.detect(
                home: home, entries: [".claude-work"], isDirectory: { _ in true },
                state: { _ in state }, previous: previous, registeredIDs: registeredIDs
            )
        }
        let known = [ClaudeLogin(profile: work, accountKey: "a")]

        XCTAssertEqual(detect(.unknown, previous: known), known)
        XCTAssertEqual(detect(.accessDenied, previous: known).map(\.isAccessDenied), [true])
        XCTAssertEqual(
            detect(.unknown, registeredIDs: ["claude-code-dd1118a7"]).map(\.profile), [work]
        )
        XCTAssertTrue(detect(.unknown).isEmpty)
        // 「ログイン情報が無い」と分かったときは、ログアウトしたものとして外す。
        XCTAssertTrue(detect(.signedOut, previous: known, registeredIDs: ["claude-code-dd1118a7"]).isEmpty)
    }

    func testLabelComesFromTheFolderName() {
        XCTAssertEqual(ClaudeProfile.label(forDirectoryName: ".claude-work"), "work")
        XCTAssertEqual(ClaudeProfile.label(forDirectoryName: ".claude_personal"), "personal")
        XCTAssertEqual(ClaudeProfile.label(forDirectoryName: ".claude2"), "2")
        XCTAssertNil(ClaudeProfile.label(forDirectoryName: ".claude"))
        XCTAssertNil(ClaudeProfile.label(forDirectoryName: ".claude-"))
        XCTAssertNil(ClaudeProfile.label(forDirectoryName: "claude-work"))
    }

    /// 追加のアカウントで既定のアカウントのsession keyへ逃げると、
    /// 既定のアカウントの使用率を別のカードに出してしまう。
    func testAdditionalAccountNeverFallsBackToTheDefaultSessionKey() async {
        let profile = ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")
        let deps = ClaudeUsageAPI.Dependencies.live(for: profile)

        let reported = await deps.sessionKey(true)
        let silent = await deps.sessionKey(false)
        XCTAssertNil(reported)
        XCTAssertNil(silent)
    }

    /// 読めなかったときも、既定のアカウントのstatusLineの控えを流用しない。
    func testAdditionalAccountWithoutDataStaysEmptyUnderItsOwnCard() {
        let profile = ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")

        let agent = ClaudeCollector.agent(for: profile, response: .unavailable(.terminalSignInRequired))

        XCTAssertEqual(agent.id, "claude-code-dd1118a7")
        XCTAssertEqual(agent.name, "Claude Code · work")
        XCTAssertTrue(agent.windows.isEmpty)
        XCTAssertEqual(agent.status, .unavailable)
        XCTAssertNotNil(agent.note)
        XCTAssertTrue(agent.isClaudeCode)
    }

    func testAdditionalAccountResultKeepsItsOwnIdentity() {
        let profile = ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")
        let payload = ClaudeUsageAPI.Payload(
            five_hour: ClaudeUsageAPI.Window(utilization: 12, resets_at: nil),
            seven_day: ClaudeUsageAPI.Window(utilization: 34, resets_at: nil),
            seven_day_opus: nil,
            limits: nil
        )
        let result = ClaudeUsageAPI.FetchResult(
            payload: payload, observedAt: Date(), plan: "Max", isStale: false, failureReason: nil
        )

        let agent = ClaudeCollector.agent(for: profile, response: .result(result))

        XCTAssertEqual(agent.id, "claude-code-dd1118a7")
        XCTAssertEqual(agent.status, .ok)
        XCTAssertEqual(agent.windows.map(\.id), ["five_hour", "seven_day"])
    }
}
