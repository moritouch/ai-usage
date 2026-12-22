import Foundation
import XCTest

/// Claude Codeのカードは、フォルダの数ではなくアカウントの数だけ出す。
final class ClaudeAccountCardsTests: XCTestCase {
    private let own = ClaudeProfile.configured(directory: "/Users/example/.claude-own", label: "own")
    private let cli = ClaudeProfile.configured(directory: "/Users/example/.claude-own-cli", label: "own-cli")
    private let team = ClaudeLogin(profile: .standard, accountKey: "team")

    // MARK: - ログインしているか、誰のものか

    private func payload(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    /// デスクトップ版アプリでコネクタを認証すると、同じ名前の項目に `mcpOAuth` だけが入る。
    /// これをアカウントと数えると、使えないカードが増える。
    func testItemWithOnlyConnectorCredentialsIsNotAnAccount() throws {
        let record: [String: Any] = [
            "accountUuid": "00000000-0000-0000-0000-000000000001",
            "organizationUuid": "00000000-0000-0000-0000-00000000000a",
            "organizationType": "claude_max",
        ]
        let state = ClaudeKeychain.loginState(
            payload: try payload(["mcpOAuth": ["fixture": ["accessToken": "x"]]]),
            recordedAccount: record
        )
        XCTAssertEqual(state, .signedOut)
    }

    func testAccountComesFromTheCredentialThenTheMatchingRecord() throws {
        let first = "00000000-0000-0000-0000-000000000001"
        let second = "00000000-0000-0000-0000-000000000002"
        let organization = "00000000-0000-0000-0000-00000000000a"
        let other = "00000000-0000-0000-0000-00000000000b"
        func key(_ oauth: [String: Any], _ record: [String: Any]?) throws -> String? {
            var oauth = oauth
            oauth["accessToken"] = "fixture-token"
            guard case let .signedIn(key) = ClaudeKeychain.loginState(
                payload: try payload(["claudeAiOauth": oauth]), recordedAccount: record
            ) else {
                XCTFail("ログイン済みと判定されていない")
                return nil
            }
            return key
        }
        let record = [
            "accountUuid": first, "organizationUuid": organization, "organizationType": "claude_max",
        ]

        let recorded = try XCTUnwrap(try key(["subscriptionType": "max"], record))
        XCTAssertEqual(
            try key(["accountUuid": first, "organizationUuid": organization], nil), recorded
        )
        XCTAssertFalse(recorded.contains(first))

        // 資格情報自身のIDが、ログイン記録より優先される。
        XCTAssertNotEqual(
            try key(["accountUuid": second, "organizationUuid": organization, "subscriptionType": "max"], record),
            recorded
        )
        // 同じ人でも組織が違えば使用枠は別。
        XCTAssertNotEqual(
            try key(["accountUuid": first, "organizationUuid": other], nil), recorded
        )
        // 記録が別の契約のものなら、誰のものか分からないとする。
        XCTAssertNil(try key(["subscriptionType": "team"], record))
    }

    // MARK: - アカウントごとにまとめる

    func testLoginsOfTheSameAccountShareOneCard() {
        let logins = [
            ClaudeLogin(profile: own, accountKey: "personal"),
            ClaudeLogin(profile: cli, accountKey: "personal"),
        ]
        let result = ClaudeCard.grouping(standard: team, additional: logins, registered: [:])

        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code", own.agentID])
        XCTAssertEqual(result.cards.last?.logins.map(\.profile), [own, cli])
    }

    /// 別のフォルダでログインし直しても、名前や並び順の付いたカードを使い続ける。
    func testNewFolderOfAKnownAccountKeepsTheExistingCard() {
        let before = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: cli, accountKey: "personal")], registered: [:]
        )
        let both = ClaudeCard.grouping(
            standard: team,
            additional: [
                ClaudeLogin(profile: own, accountKey: "personal"),
                ClaudeLogin(profile: cli, accountKey: "personal"),
            ],
            registered: before.registered
        )
        XCTAssertEqual(both.cards.map(\.agentID), ["claude-code", cli.agentID])
        XCTAssertEqual(both.cards.last?.name, "Claude Code · own-cli")

        let moved = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: own, accountKey: "personal")],
            registered: before.registered
        )
        XCTAssertEqual(moved.cards.last?.agentID, cli.agentID)
    }

    /// フォルダに別のアカウントでログインし直したら、前のアカウントのカードを引き継がない。
    func testAnotherAccountInTheSameFolderGetsItsOwnCard() throws {
        let before = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: cli, accountKey: "personal")], registered: [:]
        )
        let after = ClaudeCard.grouping(
            standard: team,
            additional: [
                ClaudeLogin(profile: own, accountKey: "personal"),
                ClaudeLogin(profile: cli, accountKey: "client"),
            ],
            registered: before.registered
        )
        let ids = after.cards.map(\.agentID)
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(ids[1], cli.agentID)
        XCTAssertEqual(after.cards[1].logins.map(\.profile), [own])
        XCTAssertTrue(ids[2].hasPrefix("claude-code-"))
    }

    func testAccountAlreadyShownByTheDefaultCardIsNotRepeated() {
        let result = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: cli, accountKey: "team")], registered: [:]
        )
        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code"])
        XCTAssertEqual(result.cards.first?.name, "Claude Code")
    }

    /// 誰のものか分からないログイン同士をまとめると、別のアカウントを隠してしまう。
    func testUnidentifiedLoginsAreNeverMerged() {
        let result = ClaudeCard.grouping(
            standard: ClaudeLogin(profile: .standard, accountKey: nil),
            additional: [
                ClaudeLogin(profile: own, accountKey: nil), ClaudeLogin(profile: cli, accountKey: nil),
            ],
            registered: [:]
        )
        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code", own.agentID, cli.agentID])
        XCTAssertTrue(result.registered.isEmpty)
    }

    // MARK: - まとめたカードの読み取り

    private func live(_ percent: Double) -> ClaudeUsageAPI.FetchResponse {
        .result(ClaudeUsageAPI.FetchResult(
            payload: ClaudeUsageAPI.Payload(
                five_hour: nil,
                seven_day: ClaudeUsageAPI.Window(utilization: percent, resets_at: nil),
                seven_day_opus: nil, limits: nil
            ),
            observedAt: Date(), plan: nil, isStale: false, failureReason: nil
        ))
    }

    func testExpiredLoginFallsBackToAnotherLoginOfTheSameAccount() async {
        let card = ClaudeCard(agentID: cli.agentID, name: "Claude Code · own-cli", logins: [
            ClaudeLogin(profile: cli, accountKey: "personal"),
            ClaudeLogin(profile: own, accountKey: "personal"),
        ])
        let response = live(17)
        let agent = await ClaudeCollector.collect(card) { login in
            login.profile == self.cli ? .unavailable(.credentialExpired) : response
        }
        XCTAssertEqual(agent.id, cli.agentID)
        XCTAssertEqual(agent.name, "Claude Code · own-cli")
        XCTAssertEqual(agent.windows.map(\.usedPercent), [17])
    }

    /// 混雑中に別のログインで聞き直すと、同じアカウントの制限をさらに悪くする。
    func testRateLimitDoesNotTryAnotherLogin() async {
        let card = ClaudeCard(agentID: cli.agentID, name: "Claude Code · own-cli", logins: [
            ClaudeLogin(profile: cli, accountKey: "personal"),
            ClaudeLogin(profile: own, accountKey: "personal"),
        ])
        var asked: [ClaudeProfile] = []
        _ = await ClaudeCollector.collect(card) { login in
            asked.append(login.profile)
            return .unavailable(.rateLimited)
        }
        XCTAssertEqual(asked, [cli])
    }
}
