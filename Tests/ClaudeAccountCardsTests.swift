import Foundation
import XCTest

/// Claude Codeのカードは、フォルダの数ではなくアカウントの数だけ出す。
final class ClaudeAccountCardsTests: XCTestCase {
    private let home = ClaudeProfile.configured(directory: "/Users/example/.claude-home", label: "home")
    private let work = ClaudeProfile.configured(directory: "/Users/example/.claude-work", label: "work")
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
            ClaudeLogin(profile: home, accountKey: "personal"),
            ClaudeLogin(profile: work, accountKey: "personal"),
        ]
        let result = ClaudeCard.grouping(standard: team, additional: logins, registered: [:])

        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code", home.agentID])
        XCTAssertEqual(result.cards.last?.logins.map(\.profile), [home, work])
    }

    /// 別のフォルダでログインし直しても、名前や並び順の付いたカードを使い続ける。
    func testNewFolderOfAKnownAccountKeepsTheExistingCard() {
        let before = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: work, accountKey: "personal")], registered: [:]
        )
        let both = ClaudeCard.grouping(
            standard: team,
            additional: [
                ClaudeLogin(profile: home, accountKey: "personal"),
                ClaudeLogin(profile: work, accountKey: "personal"),
            ],
            registered: before.registered
        )
        XCTAssertEqual(both.cards.map(\.agentID), ["claude-code", work.agentID])
        XCTAssertEqual(both.cards.last?.name, "Claude Code · work")

        let moved = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: home, accountKey: "personal")],
            registered: before.registered
        )
        XCTAssertEqual(moved.cards.last?.agentID, work.agentID)
    }

    /// フォルダに別のアカウントでログインし直したら、前のアカウントのカードを引き継がない。
    func testAnotherAccountInTheSameFolderGetsItsOwnCard() throws {
        let before = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: work, accountKey: "personal")], registered: [:]
        )
        let after = ClaudeCard.grouping(
            standard: team,
            additional: [
                ClaudeLogin(profile: home, accountKey: "personal"),
                ClaudeLogin(profile: work, accountKey: "client"),
            ],
            registered: before.registered
        )
        let ids = after.cards.map(\.agentID)
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(ids[1], work.agentID)
        XCTAssertEqual(after.cards[1].logins.map(\.profile), [home])
        XCTAssertTrue(ids[2].hasPrefix("claude-code-"))
    }

    func testAccountAlreadyShownByTheDefaultCardIsNotRepeated() {
        let result = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: work, accountKey: "team")], registered: [:]
        )
        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code"])
        XCTAssertEqual(result.cards.first?.name, "Claude Code")
    }

    /// 誰のものか分からないログイン同士をまとめると、別のアカウントを隠してしまう。
    func testUnidentifiedLoginsAreNeverMerged() {
        let result = ClaudeCard.grouping(
            standard: ClaudeLogin(profile: .standard, accountKey: nil),
            additional: [
                ClaudeLogin(profile: home, accountKey: nil), ClaudeLogin(profile: work, accountKey: nil),
            ],
            registered: [:]
        )
        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code", home.agentID, work.agentID])
        XCTAssertTrue(result.registered.isEmpty)
    }

    /// あるアカウントのカードの元になったフォルダへ、誰のものか分からないログインが入っても、
    /// idは重ならない。重なると、片方の名前や非表示がもう片方にも効いてしまう。
    func testUnidentifiedLoginNeverSharesAnIdentifiedCardID() {
        let result = ClaudeCard.grouping(
            standard: team,
            additional: [
                ClaudeLogin(profile: home, accountKey: "personal"), ClaudeLogin(profile: work, accountKey: nil),
            ],
            registered: ["personal": work.agentID]
        )
        let ids = result.cards.map(\.agentID)
        XCTAssertEqual(ids[1], work.agentID)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertTrue(ids[2].hasPrefix("claude-code-"))
    }

    /// 契約を変えた直後などに誰のものか分からなくなっても、別のカードを増やさない。
    func testAccountThatBecomesUnidentifiedKeepsItsCard() {
        let result = ClaudeCard.grouping(
            standard: team, additional: [ClaudeLogin(profile: work, accountKey: nil)],
            registered: ["personal": work.agentID]
        )
        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code", work.agentID])
    }

    // MARK: - フォルダごとのカードから上げたとき

    private var bothPersonal: [ClaudeLogin] {
        [ClaudeLogin(profile: home, accountKey: "personal"), ClaudeLogin(profile: work, accountKey: "personal")]
    }

    /// 重複したカードの片方を隠していた人から、表示していた方を消さない。
    func testUpgradeKeepsTheVisibleCard() {
        let result = ClaudeCard.grouping(
            standard: team, additional: bothPersonal, registered: [:],
            preferences: ClaudeCard.Preferences(hidden: [home.agentID])
        )
        XCTAssertEqual(result.cards.map(\.agentID), ["claude-code", work.agentID])
        XCTAssertEqual(result.cards.last?.logins.map(\.profile), [work, home])
    }

    func testUpgradeKeepsTheNamedOrReorderedCard() {
        for preferences in [
            ClaudeCard.Preferences(named: [work.agentID]),
            ClaudeCard.Preferences(ordered: [work.agentID]),
            ClaudeCard.Preferences(named: [work.agentID], ordered: [home.agentID]),
        ] {
            let result = ClaudeCard.grouping(
                standard: team, additional: bothPersonal, registered: [:], preferences: preferences
            )
            XCTAssertEqual(result.cards.last?.agentID, work.agentID)
        }
    }

    /// 既定のカードを隠して追加のカードで見ている人から、アカウントごと消さない。
    func testAccountShownOnlyByItsOwnCardStaysVisible() {
        let same = [ClaudeLogin(profile: work, accountKey: "team")]
        let hidden = ClaudeCard.Preferences(hidden: ["claude-code"])

        let upgraded = ClaudeCard.grouping(
            standard: team, additional: same, registered: [:], preferences: hidden
        )
        XCTAssertEqual(upgraded.cards.map(\.agentID), ["claude-code", work.agentID])
        let next = ClaudeCard.grouping(
            standard: team, additional: same, registered: upgraded.registered, preferences: hidden
        )
        XCTAssertEqual(next.cards.map(\.agentID), ["claude-code", work.agentID])
    }

    /// まとめたカードを隠したら、以前の別のカードで出し直さない。
    /// 既定のアカウントを替えて再び分かれたときは、元のカードに戻す。
    func testHidingTheMergedCardDoesNotBringBackTheOldOne() {
        let login = [ClaudeLogin(profile: work, accountKey: "personal")]
        let personal = ClaudeLogin(profile: .standard, accountKey: "personal")
        let separate = ClaudeCard.grouping(standard: team, additional: login, registered: [:])
        XCTAssertEqual(separate.cards.last?.agentID, work.agentID)

        let merged = ClaudeCard.grouping(
            standard: personal, additional: login, registered: separate.registered
        )
        XCTAssertEqual(merged.cards.map(\.agentID), ["claude-code"])
        let hidden = ClaudeCard.grouping(
            standard: personal, additional: login, registered: merged.registered, merged: merged.merged,
            preferences: ClaudeCard.Preferences(hidden: ["claude-code"])
        )
        XCTAssertEqual(hidden.cards.map(\.agentID), ["claude-code"])

        let splitAgain = ClaudeCard.grouping(
            standard: team, additional: login, registered: hidden.registered, merged: hidden.merged
        )
        XCTAssertEqual(splitAgain.cards.map(\.agentID), ["claude-code", work.agentID])
    }

    /// まとめている間に、元のフォルダへ別のアカウントでログインし直しても、
    /// 前のアカウントに付けた名前や非表示を引き継がない。
    func testMergedAccountKeepsItsCardIDReserved() {
        let personal = ClaudeLogin(profile: .standard, accountKey: "personal")
        let merged = ClaudeCard.grouping(
            standard: personal, additional: [ClaudeLogin(profile: work, accountKey: "personal")],
            registered: ["personal": work.agentID]
        )
        let after = ClaudeCard.grouping(
            standard: personal, additional: [ClaudeLogin(profile: work, accountKey: "client")],
            registered: merged.registered, merged: merged.merged
        )
        XCTAssertEqual(after.cards.count, 2)
        XCTAssertNotEqual(after.cards[1].agentID, work.agentID)
    }

    /// まとめたことは再起動しても覚えている。
    func testMergedAccountStaysMergedAfterRestart() async {
        let machine = Machine()
        machine.memory.cardIDs = ["personal": work.agentID]
        machine.states = [
            "claude-code": .signedIn(accountKey: "personal"), work.agentID: .signedIn(accountKey: "personal"),
        ]
        _ = await machine.detector(folders: [".claude-work"]).cards()
        machine.preferences.hidden = ["claude-code"]
        let restarted = await machine.detector(folders: [".claude-work"]).cards()
        XCTAssertEqual(restarted.map(\.agentID), ["claude-code"])
    }

    // MARK: - 検出の持ち越し

    /// 検出器の差し替え先。Keychain・ホーム・設定の代わりをする。
    private final class Machine: @unchecked Sendable {
        var states: [String: ClaudeLogin.State] = [:]
        var recorded: [String: String] = [:]
        var memory = ClaudeAccountDetector.Memory()
        var preferences = ClaudeCard.Preferences()
        var reads = 0

        func detector(folders: [String]) -> ClaudeAccountDetector {
            ClaudeAccountDetector(environment: .init(
                home: URL(fileURLWithPath: "/Users/example", isDirectory: true),
                entries: { folders },
                isDirectory: { _ in true },
                state: { profile in
                    self.reads += 1
                    return self.states[profile.agentID] ?? .signedOut
                },
                recordedAccount: { self.recorded[$0.agentID] },
                preferences: { self.preferences },
                load: { self.memory },
                save: { self.memory = $0 }
            ))
        }
    }

    /// 起動直後に既定の項目だけ読めなくても、既定と同じアカウントのカードを増やさない。
    func testUnreadableDefaultLoginAfterRestartDoesNotAddACard() async {
        let machine = Machine()
        machine.states = ["claude-code": .signedIn(accountKey: "team"), work.agentID: .signedIn(accountKey: "team")]
        let before = await machine.detector(folders: [".claude-work"]).cards()
        XCTAssertEqual(before.map(\.agentID), ["claude-code"])

        for failure in [ClaudeLogin.State.unknown, .accessDenied, .signedIn(accountKey: nil)] {
            machine.states["claude-code"] = failure
            let restarted = await machine.detector(folders: [".claude-work"]).cards()
            XCTAssertEqual(restarted.map(\.agentID), ["claude-code"])
        }
    }

    /// コネクタの認証だけのフォルダは、並べ替えや名前付けをしたことがあっても、
    /// Keychainを読めない間にカードとして戻さない。ログイン済みと確かめたフォルダは残す。
    func testUnreadableKeychainDoesNotBringBackAConnectorOnlyCard() async {
        let machine = Machine()
        machine.states = ["claude-code": .signedIn(accountKey: "team"), work.agentID: .signedIn(accountKey: "personal")]
        machine.preferences = ClaudeCard.Preferences(
            named: [home.agentID], ordered: ["claude-code", home.agentID, work.agentID]
        )
        let folders = [".claude-home", ".claude-work"]
        let before = await machine.detector(folders: folders).cards()
        XCTAssertEqual(before.map(\.agentID), ["claude-code", work.agentID])

        machine.states = ["claude-code": .accessDenied, home.agentID: .accessDenied, work.agentID: .accessDenied]
        let restarted = await machine.detector(folders: folders).cards()
        XCTAssertEqual(restarted.map(\.agentID), ["claude-code", work.agentID])
    }

    /// 期限内は `security` を起動しない。別のアカウントでログインし直したら、待たずに調べ直す。
    func testSigningInWithAnotherAccountIsNoticedBeforeTheCacheExpires() async {
        let machine = Machine()
        machine.states = ["claude-code": .signedIn(accountKey: "team"), work.agentID: .signedIn(accountKey: "a")]
        machine.recorded = ["claude-code": "team", work.agentID: "a"]
        let detector = machine.detector(folders: [".claude-work"])
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        _ = await detector.cards(now: start)
        let reads = machine.reads
        _ = await detector.cards(now: start.addingTimeInterval(60))
        XCTAssertEqual(machine.reads, reads)

        machine.states[work.agentID] = .signedIn(accountKey: "b")
        machine.recorded[work.agentID] = "b"
        let cards = await detector.cards(now: start.addingTimeInterval(120))
        XCTAssertEqual(cards.last?.logins.map(\.accountKey), ["b"])
        XCTAssertNotEqual(cards.last?.agentID, work.agentID)
    }

    /// 検出で断った項目を取得が読み直すと、同じダイアログが続けて出る。
    func testDeniedItemIsNotReadAgainUntilTheUserRechecks() {
        let denials = KeychainDenials()
        var asked = 0
        func read(_ status: OSStatus) -> OSStatus {
            denials.read(service: "fixture") { asked += 1; return (status, nil) }.status
        }

        XCTAssertEqual(read(errSecNotAvailable), errSecNotAvailable)
        XCTAssertEqual(read(errSecAuthFailed), errSecAuthFailed)
        XCTAssertEqual(read(errSecSuccess), errSecAuthFailed)
        XCTAssertEqual(asked, 2)

        denials.reset()
        XCTAssertEqual(read(errSecSuccess), errSecSuccess)
        XCTAssertEqual(asked, 3)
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
        let card = ClaudeCard(agentID: work.agentID, name: "Claude Code · work", logins: [
            ClaudeLogin(profile: work, accountKey: "personal"),
            ClaudeLogin(profile: home, accountKey: "personal"),
        ])
        let response = live(17)
        let agent = await ClaudeCollector.collect(card) { login in
            login.profile == self.work ? .unavailable(.credentialExpired) : response
        }
        XCTAssertEqual(agent.id, work.agentID)
        XCTAssertEqual(agent.name, "Claude Code · work")
        XCTAssertEqual(agent.windows.map(\.usedPercent), [17])
    }

    /// 混雑中に別のログインで聞き直すと、同じアカウントの制限をさらに悪くする。
    func testRateLimitDoesNotTryAnotherLogin() async {
        let card = ClaudeCard(agentID: work.agentID, name: "Claude Code · work", logins: [
            ClaudeLogin(profile: work, accountKey: "personal"),
            ClaudeLogin(profile: home, accountKey: "personal"),
        ])
        var asked: [ClaudeProfile] = []
        _ = await ClaudeCollector.collect(card) { login in
            asked.append(login.profile)
            return .unavailable(.rateLimited)
        }
        XCTAssertEqual(asked, [work])
    }

    /// どのログインでも取れないときは、先頭の最後の値と案内を残す。
    func testLastKnownValueStaysWhenEveryLoginFails() async {
        let card = ClaudeCard(agentID: work.agentID, name: "Claude Code · work", logins: [
            ClaudeLogin(profile: work, accountKey: "personal"),
            ClaudeLogin(profile: home, accountKey: "personal"),
        ])
        guard case let .result(fresh) = live(42) else { return XCTFail("値が無い") }
        let stale = ClaudeUsageAPI.FetchResponse.result(ClaudeUsageAPI.FetchResult(
            payload: fresh.payload, observedAt: fresh.observedAt, plan: nil,
            isStale: true, failureReason: .credentialExpired
        ))
        let agent = await ClaudeCollector.collect(card) { login in
            login.profile == self.work ? stale : .unavailable(.networkOrServer)
        }
        XCTAssertEqual(agent.windows.map(\.usedPercent), [42])
        XCTAssertEqual(agent.status, .stale)
    }

    private final class Server: @unchecked Sendable {
        var outcomes: [ClaudeUsageAPI.AttemptOutcome]
        init(_ outcomes: [ClaudeUsageAPI.AttemptOutcome]) { self.outcomes = outcomes }
    }

    private func api(_ server: Server) -> ClaudeUsageAPI {
        ClaudeUsageAPI(profile: work, dependencies: .init(
            credentialState: {
                .valid(ClaudeKeychain.OAuthCredential(
                    accessToken: "fixture-token", refreshToken: nil, expiresAt: nil, scopes: [],
                    subscriptionType: nil, rateLimitTier: nil, clientID: nil
                ))
            },
            refresh: { _, _ in .networkOrServer },
            sessionKey: { _ in nil },
            hasSignedInAccount: { true },
            performUsage: { _ in server.outcomes.removeFirst() }
        ))
    }

    /// 前のアカウントで取った値を、ログインし直したあとのアカウントの値として出さない。
    func testUsageOfThePreviousAccountIsForgotten() async {
        guard case let .result(first) = live(80) else { return XCTFail("値が無い") }
        let server = Server([.success(first.payload, plan: nil), .failed])
        let api = api(server)

        _ = await api.fetch(accountKey: "a")
        guard case let .result(same) = await api.fetch(accountKey: "a") else { return XCTFail("値が消えた") }
        XCTAssertEqual(same.payload.seven_day?.utilization, 80)
        XCTAssertEqual(server.outcomes.count, 1)

        guard case .unavailable = await api.fetch(accountKey: "b") else {
            return XCTFail("前のアカウントの値が残っている")
        }
        XCTAssertTrue(server.outcomes.isEmpty)
    }

    /// 混雑中に誰のものか分からなくなっても、同じアカウントかもしれないので待ち時間を守る。
    /// 別のアカウントと分かったときは、前のアカウントの待ち時間を引き継がない。
    func testRateLimitIsHonoredUntilAnotherAccountIsConfirmed() async {
        let server = Server([.rateLimited(retryAt: nil), .failed])
        let api = api(server)

        _ = await api.fetch(accountKey: "a")
        _ = await api.fetch(accountKey: nil)
        _ = await api.fetch(accountKey: "a")
        XCTAssertEqual(server.outcomes.count, 1)

        _ = await api.fetch(accountKey: "b")
        XCTAssertTrue(server.outcomes.isEmpty)
    }
}
