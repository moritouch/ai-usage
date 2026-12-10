import Foundation
import XCTest

/// `CLAUDE_CONFIG_DIR` で分けたアカウント。置き場所を取り違えると、別のアカウントの
/// 値を表示したり、別のアカウントのKeychain項目へtokenを書き戻したりする。
final class ClaudeProfileTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)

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

    /// 認証情報の無いフォルダ（別用途、デスクトップ版の設定）とファイルは拾わない。
    /// 既定の `~/.claude` は既定のカードが受け持つので、ハッシュ付きの項目があっても重ねない。
    func testDetectsOnlyClaudeFoldersThatHoldCredentials() {
        let directories: Set<String> = [".claude", ".claude-work", ".claude-worktrees", ".claude-desktop", "Documents"]
        let existing: Set<String> = [
            "Claude Code-credentials-16c171f6",  // ~/.claude-work/（末尾スラッシュ付きで指定）
            "Claude Code-credentials-402b469b",  // ~/.claude を明示指定した名残
        ]
        var asked: [String] = []

        let profiles = ClaudeProfile.detect(
            home: home,
            entries: [".claude.json", ".claude", "Documents", ".claude-worktrees", ".claude-work", ".claude-desktop"],
            isDirectory: { directories.contains($0.lastPathComponent) },
            presence: { service in
                asked.append(service)
                return existing.contains(service) ? .present : .absent
            }
        )

        XCTAssertEqual(profiles.map(\.agentID), ["claude-code-16c171f6"])
        XCTAssertEqual(profiles.first?.configDirectory, "/Users/example/.claude-work/")
        XCTAssertEqual(profiles.first?.label, "work")
        XCTAssertFalse(asked.contains("Claude Code-credentials-402b469b"))
    }

    /// Keychainがロック中などで有無を確かめられないときに、見つけていたアカウントを消さない。
    /// 消すとカードもウィジェットの枠も消え、最後の値をStaleとして残すこともできない。
    func testUncertainKeychainAnswerKeepsThePreviouslyFoundAccount() {
        let previous = [ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")]

        let kept = ClaudeProfile.detect(
            home: home,
            entries: [".claude-work"],
            isDirectory: { _ in true },
            presence: { _ in .unknown },
            previous: previous
        )
        XCTAssertEqual(kept.map(\.agentID), ["claude-code-dd1118a7"])

        // 「項目が無い」とはっきり答えたときは、ログアウトしたものとして外す。
        let removed = ClaudeProfile.detect(
            home: home,
            entries: [".claude-work"],
            isDirectory: { _ in true },
            presence: { _ in .absent },
            previous: previous
        )
        XCTAssertTrue(removed.isEmpty)
    }

    func testLabelComesFromTheFolderName() {
        XCTAssertEqual(ClaudeProfile.label(forDirectoryName: ".claude-work"), "work")
        XCTAssertEqual(ClaudeProfile.label(forDirectoryName: ".claude_personal"), "personal")
        XCTAssertEqual(ClaudeProfile.label(forDirectoryName: ".claude2"), "2")
        XCTAssertNil(ClaudeProfile.label(forDirectoryName: ".claude"))
        XCTAssertNil(ClaudeProfile.label(forDirectoryName: ".claude-"))
        XCTAssertNil(ClaudeProfile.label(forDirectoryName: "claude-work"))
    }

    /// 存在確認で `-w` を付けると、値（token）が出力に載る。
    func testExistenceCheckNeverAsksForTheSecret() {
        let invocation = KeychainTool.existsInvocation(
            service: "Claude Code-credentials-dd1118a7", account: "fixture-user"
        )
        XCTAssertEqual(
            invocation.arguments,
            ["find-generic-password", "-a", "fixture-user", "-s", "Claude Code-credentials-dd1118a7"]
        )
        XCTAssertNil(invocation.standardInput)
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
