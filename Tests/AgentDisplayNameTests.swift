import Foundation
import XCTest

/// カードに付けた名前はウィジェット向けのスナップショットにも載る。
/// 制御文字や書式文字が残ると保存時の検査で丸ごと弾かれ、ウィジェットが止まる。
final class AgentDisplayNameTests: XCTestCase {
    func testPastedNameKeepsOnlyCharactersTheSnapshotAccepts() throws {
        // 右から左への上書き（書式文字）、改行、タブ、前後の空白を含む貼り付け。
        let name = try XCTUnwrap(AgentDisplayName.sanitized("  仕事\u{202E}用\nアカウント\t "))

        XCTAssertEqual(name, "仕事用 アカウント")
        XCTAssertFalse(name.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        })
    }

    func testEmptyOrInvisibleNameMeansTheOriginalName() {
        XCTAssertNil(AgentDisplayName.sanitized(""))
        XCTAssertNil(AgentDisplayName.sanitized("   \n"))
        XCTAssertNil(AgentDisplayName.sanitized("\u{200B}\u{202E}"))
    }

    func testLongNameIsShortened() {
        let name = AgentDisplayName.sanitized(String(repeating: "あ", count: 100))
        XCTAssertEqual(name?.count, AgentDisplayName.maximumLength)

        // 切り詰めた位置が空白の直後でも、末尾に空白を残さない。
        let cut = AgentDisplayName.sanitized(String(repeating: "a", count: 39) + " tail")
        XCTAssertEqual(cut, String(repeating: "a", count: 39))
    }

    /// 並べ替えを保存した後で見つかったClaude Codeのアカウントは、末尾ではなく
    /// Claude Codeのカードの隣に並べる。ほかの新しいカードは従来どおり末尾。
    func testNewClaudeAccountIsPlacedNextToTheSavedClaudeCard() {
        func agent(_ id: String) -> AgentUsage {
            AgentUsage(id: id, name: id, plan: nil, windows: [], observedAt: nil,
                       source: "-", status: .ok, note: nil)
        }
        let collected = ["claude-code", "claude-code-dd1118a7", "codex", "grok", "grok-bot", "cursor"].map(agent)

        let ordered = collected.ordered(by: ["codex", "claude-code", "grok", "grok-bot"])
        XCTAssertEqual(
            ordered.map(\.id),
            ["codex", "claude-code", "claude-code-dd1118a7", "grok", "grok-bot", "cursor"]
        )

        // 利用者が置いた場所は尊重する。
        let pinned = collected.ordered(by: ["claude-code-dd1118a7", "codex", "claude-code"])
        XCTAssertEqual(pinned.prefix(3).map(\.id), ["claude-code-dd1118a7", "codex", "claude-code"])

        XCTAssertEqual(collected.ordered(by: []).map(\.id), collected.map(\.id))
    }

    func testOnlyTheNamedAgentIsRenamedAndBrokenValuesAreIgnored() {
        let agents = [
            AgentUsage(id: "claude-code", name: "Claude Code", plan: nil, windows: [],
                       observedAt: nil, source: "usage API", status: .ok, note: nil),
            AgentUsage(id: "claude-code-dd1118a7", name: "Claude Code · work", plan: nil, windows: [],
                       observedAt: nil, source: "usage API", status: .ok, note: nil),
            AgentUsage(id: "codex", name: "Codex", plan: nil, windows: [],
                       observedAt: nil, source: "session log", status: .ok, note: nil),
        ]

        let renamed = agents.applyingDisplayNames([
            "claude-code-dd1118a7": "個人",
            "codex": "\n",
            "missing-agent": "使われない",
        ])

        XCTAssertEqual(renamed.map(\.name), ["Claude Code", "個人", "Codex"])
        XCTAssertEqual(renamed.map(\.id), agents.map(\.id))
    }
}
