import Foundation
import XCTest

final class CursorCollectorTests: XCTestCase {
    private func usage(_ raw: [String: Any]) throws -> CursorCollector.Usage {
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try JSONDecoder().decode(CursorCollector.Usage.self, from: data)
    }

    /// 実際の応答をそのまま通し、画面に出る値まで組み上がることを固定する。
    func testPlanUsageBecomesAPeriodWindow() throws {
        let agent = CursorCollector.agent(from: try usage([
            "billingCycleStart": "1788332436608",
            "billingCycleEnd": "1790924436608",
            "planUsage": ["totalPercentUsed": 42, "autoPercentUsed": 10, "apiPercentUsed": 5],
        ]))

        XCTAssertEqual(agent.id, "cursor")
        XCTAssertEqual(agent.status, .ok)

        let window = try XCTUnwrap(agent.windows.first)
        XCTAssertEqual(window.usedPercent, 42, accuracy: 0.0001)
        XCTAssertEqual(window.label, "Period")
        XCTAssertEqual(window.resetsAt, Date(timeIntervalSince1970: 1_790_924_436.608))
    }

    func testMissingPlanUsageProducesNoWindow() throws {
        let agent = CursorCollector.agent(from: try usage(["billingCycleEnd": "1790924436608"]))
        XCTAssertTrue(agent.windows.isEmpty)
        XCTAssertEqual(agent.status, .unavailable)
    }

    /// ログインが切れると、401ではなく200でログイン画面が返る。使用量の応答と取り違えない。
    func testSignInPageCountsAsRejectedSession() {
        let page = Data("<!doctype html><title>Signing in to Cursor</title>".utf8)
        XCTAssertEqual(
            CursorAPI.outcome(statusCode: 200, mimeType: "text/html", data: page), .unauthorized
        )
        let json = Data("{}".utf8)
        XCTAssertEqual(
            CursorAPI.outcome(statusCode: 200, mimeType: "application/json", data: json), .body(json)
        )
        XCTAssertEqual(CursorAPI.outcome(statusCode: 200, mimeType: nil, data: json), .body(json))
        XCTAssertEqual(
            CursorAPI.outcome(
                statusCode: 200, mimeType: "application/json", data: Data(count: 256 * 1_024 + 1)
            ),
            .unavailable
        )
    }

    /// 相手側の障害まで、ログインし直すよう案内しない。
    func testServerErrorsAreNotReportedAsRejectedSession() {
        let page = Data("<!doctype html>".utf8)
        for code in [404, 429, 500, 503] {
            XCTAssertEqual(
                CursorAPI.outcome(statusCode: code, mimeType: "text/html", data: page), .unavailable
            )
        }
        for code in [401, 403] {
            XCTAssertEqual(
                CursorAPI.outcome(statusCode: code, mimeType: nil, data: Data()), .unauthorized
            )
        }
    }

    /// ミリ秒を秒として読むと数万年先の日付になる。桁の取り違えを弾く。
    func testEpochMillisecondsAreRejectedWhenOutOfRange() {
        XCTAssertEqual(
            CursorAPI.parseEpochMilliseconds("1790924436608"),
            Date(timeIntervalSince1970: 1_790_924_436.608)
        )
        XCTAssertNil(CursorAPI.parseEpochMilliseconds("1790924436608000"))
        XCTAssertNil(CursorAPI.parseEpochMilliseconds("not-a-number"))
        XCTAssertNil(CursorAPI.parseEpochMilliseconds(nil))
    }
}
