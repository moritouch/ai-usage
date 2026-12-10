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
