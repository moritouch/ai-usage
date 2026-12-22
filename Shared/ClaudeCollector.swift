import Foundation

/// Claude Code の残量。
///
/// 取得経路は 2 つあり、上から順に試す。
///  1. OAuth usage エンドポイント（`/usage` と同じ）。Claude Code が動いていなくても
///     現在値が取れるので、定期更新できるのはこちらだけ。
///  2. statusLine フックが書いた claude.json。ターミナル版でしか発火しないが、
///     通信も Keychain も使わない予備経路。
///
/// `CLAUDE_CONFIG_DIR` で分けたログインは、アカウントごとに1枚のカードにまとめる。
/// 予備経路（statusLine、claude.ai のsession key）は既定のアカウントのものなので、
/// 追加のアカウントでは使わない。
enum ClaudeCollector {
    /// 既定のアカウントと、見つかった追加のアカウント。既定のカードは常に先頭に置く。
    static func collectAll(force: Bool = false) async -> [AgentUsage] {
        var agents: [AgentUsage] = []
        for card in await ClaudeAccountDetector.shared.cards(force: force) {
            agents.append(await collect(card) { login in
                // 許可を断られた項目を続けて読むと、同じダイアログがもう一度出る。
                guard !login.isAccessDenied else { return .unavailable(.credentialUnavailable) }
                return await ClaudeUsageAPI.instance(for: login.profile).fetch(force: force)
            })
        }
        return agents
    }

    /// 先頭のログインが切れていても、同じアカウントの別のログインが生きていればそちらで読む。
    /// 通信や混雑による失敗では、同じアカウントへ重ねて問い合わせない。
    static func collect(
        _ card: ClaudeCard,
        fetch: (ClaudeLogin) async -> ClaudeUsageAPI.FetchResponse
    ) async -> AgentUsage {
        var first: AgentUsage?
        for login in card.logins {
            let response = await fetch(login)
            var agent = agent(for: login.profile, response: response)
            agent.id = card.agentID
            agent.name = card.name
            // 2つ目以降は、値が取れたときだけ採る。取れなければ先頭の案内を残す。
            if !response.needsSignIn, first == nil || !agent.windows.isEmpty { return agent }
            first = first ?? agent
        }
        return first ?? agent(for: .standard, response: .unavailable(.credentialUnavailable))
    }

    static func agent(for profile: ClaudeProfile, response: ClaudeUsageAPI.FetchResponse) -> AgentUsage {
        switch response {
        case let .result(live):
            return fromAPI(live, profile: profile)
        case let .unavailable(reason):
            return fallback(for: profile, apiFailure: reason)
        }
    }

    // MARK: - 1) OAuth API

    /// `limits` から枠を作る。種類の分からないものは出さない。
    static func windows(from limits: [ClaudeUsageAPI.Limit]) -> [UsageWindow] {
        limits.compactMap { limit in
            guard let used = limit.percent, used.isFinite, (0...100).contains(used) else { return nil }
            switch limit.kind {
            case "session":
                return UsageWindow(id: "five_hour", label: "5h", usedPercent: used,
                                   resetsAt: limit.resetDate, windowSeconds: 5 * 3_600)
            case "weekly_all":
                return UsageWindow(id: "seven_day", label: "7d", usedPercent: used,
                                   resetsAt: limit.resetDate, windowSeconds: 7 * 86_400)
            case "weekly_scoped":
                // モデル別の枠。使っていないモデルは0%のままなので、代表値には使わない。
                let model = limit.scope?.model?.display_name
                var window = UsageWindow(
                    id: "seven_day_" + (model.map(slug) ?? "scoped"),
                    label: model.map { "\($0) 7d" } ?? "7d",
                    usedPercent: used,
                    resetsAt: limit.resetDate,
                    windowSeconds: 7 * 86_400
                )
                window.isSupplementary = true
                return window
            default:
                return nil
            }
        }
    }

    /// `limits` を返さない応答向け。従来の固定キーから作る。
    private static func legacyWindows(from payload: ClaudeUsageAPI.Payload) -> [UsageWindow] {
        var windows: [UsageWindow] = []
        if let five = payload.five_hour, let used = five.utilization {
            windows.append(UsageWindow(id: "five_hour", label: "5h", usedPercent: used,
                                       resetsAt: five.resetDate, windowSeconds: 5 * 3_600))
        }
        if let week = payload.seven_day, let used = week.utilization {
            windows.append(UsageWindow(id: "seven_day", label: "7d", usedPercent: used,
                                       resetsAt: week.resetDate, windowSeconds: 7 * 86_400))
        }
        if let opus = payload.seven_day_opus, let used = opus.utilization {
            windows.append(UsageWindow(id: "seven_day_opus", label: "7d Opus", usedPercent: used,
                                       resetsAt: opus.resetDate, windowSeconds: 7 * 86_400))
        }
        return windows
    }

    /// 枠のidに使う。表示名が変わってもidが崩れないよう英数字だけに落とす。
    private static func slug(_ name: String) -> String {
        let cleaned = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(String(cleaned).prefix(32))
    }


    private static func fromAPI(_ result: ClaudeUsageAPI.FetchResult, profile: ClaudeProfile) -> AgentUsage {
        let payload = result.payload
        // 枠が増減しても追えるよう、まとめて来る `limits` を優先する。
        // 固定キーだけを見ていると、5時間制限が外れた環境や、モデル別の週枠が
        // `weekly_scoped` へ移ったあとの値を取りこぼす。
        var windows = windows(from: payload.limits ?? [])
        if windows.isEmpty { windows = legacyWindows(from: payload) }

        guard !windows.isEmpty else { return fallback(for: profile, apiFailure: .networkOrServer) }

        return AgentUsage(
            id: profile.agentID, name: profile.agentName, plan: PlanLabel.normalize(result.plan),
            windows: windows, observedAt: result.observedAt,
            source: "usage API", status: result.isStale ? .stale : .ok,
            note: result.isStale
                ? failureNote(result.failureReason)
                : nil
        )
    }

    /// APIから読めなかったとき。statusLineの控えは既定のアカウントのものなので、
    /// 追加のアカウントでは読まずに理由だけを出す。
    private static func fallback(for profile: ClaudeProfile, apiFailure: ClaudeUsageAPI.FailureReason) -> AgentUsage {
        guard profile.isStandard else {
            return AgentUsage(
                id: profile.agentID, name: profile.agentName, plan: nil, windows: [],
                observedAt: nil, source: "usage API", status: .unavailable,
                note: failureNote(apiFailure)
            )
        }
        return fromStatusLine(apiFailure: apiFailure)
    }

    // MARK: - 2) statusLine の書き出し

    private struct StatusLinePayload: Decodable {
        struct Window: Decodable {
            let used_percentage: Double?
            let resets_at: Double?
        }
        let five_hour: Window?
        let seven_day: Window?
        let observed_at: Double?
    }

    private static func fromStatusLine(apiFailure: ClaudeUsageAPI.FailureReason) -> AgentUsage {
        let installed = FileManager.default.fileExists(atPath: "\(NSHomeDirectory())/.claude")

        guard let data = readSmallFile(at: SnapshotStore.claudeURL, maximumBytes: 256 * 1_024),
              let payload = try? JSONDecoder().decode(StatusLinePayload.self, from: data)
        else {
            return AgentUsage(
                id: "claude-code", name: "Claude Code", plan: nil, windows: [],
                observedAt: nil, source: "-",
                status: installed ? .unavailable : .notInstalled,
                note: installed ? failureNote(apiFailure) : nil
            )
        }

        var windows: [UsageWindow] = []
        if let five = payload.five_hour, let used = validPercent(five.used_percentage) {
            windows.append(UsageWindow(id: "five_hour", label: "5h", usedPercent: used,
                                       resetsAt: validEpoch(five.resets_at, maximumPast: 30 * 86_400,
                                                            maximumFuture: 370 * 86_400),
                                       windowSeconds: 5 * 3_600))
        }
        if let week = payload.seven_day, let used = validPercent(week.used_percentage) {
            windows.append(UsageWindow(id: "seven_day", label: "7d", usedPercent: used,
                                       resetsAt: validEpoch(week.resets_at, maximumPast: 30 * 86_400,
                                                            maximumFuture: 370 * 86_400),
                                       windowSeconds: 7 * 86_400))
        }

        let observedAt = validEpoch(payload.observed_at, maximumPast: 10 * 365 * 86_400,
                                    maximumFuture: 5 * 60)
        let isStale = observedAt.map { Date().timeIntervalSince($0) > 6 * 3_600 } ?? true

        // statusLineの控えが残っていても、API側が落ちている理由は伝え続ける。
        // ここでnilにすると、値が古くなった後で「なぜ更新されないか」が画面から消える。
        return AgentUsage(
            id: "claude-code", name: "Claude Code", plan: nil,
            windows: windows, observedAt: observedAt,
            source: "statusLine hook",
            status: windows.isEmpty ? .unavailable : (isStale ? .stale : .ok),
            note: (windows.isEmpty || isStale) ? failureNote(apiFailure) : nil
        )
    }

    private static func failureNote(_ reason: ClaudeUsageAPI.FailureReason?) -> String {
        switch reason {
        case nil:
            return "Showing the last successful API response"
        case .credentialUnavailable:
            return "Claude credentials are unavailable; sign in to Claude Code or allow Keychain access"
        case .credentialExpired:
            return "Claude sign-in expired and could not be refreshed; sign in to Claude Code again, then check again"
        case .terminalSignInRequired:
            return "Claude usage needs a terminal Claude Code sign-in; run claude in Terminal, then check again"
        case .sessionKeyRejected:
            return "The saved claude.ai session key was rejected; sign in at claude.ai and paste a new one in Settings"
        case .unauthorized:
            return "Claude credentials were rejected; sign in to Claude Code again"
        case .rateLimited:
            return "Claude usage API is rate-limited; try again later"
        case .networkOrServer:
            return "Claude usage API could not be reached"
        }
    }

    private static func validPercent(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (0...100).contains(value) else { return nil }
        return value
    }

    private static func validEpoch(
        _ value: Double?,
        maximumPast: TimeInterval,
        maximumFuture: TimeInterval
    ) -> Date? {
        guard let value, value.isFinite else { return nil }
        let date = Date(timeIntervalSince1970: value)
        let distance = date.timeIntervalSinceNow
        guard distance.isFinite,
              distance >= -maximumPast,
              distance <= maximumFuture
        else { return nil }
        return date
    }

    private static func readSmallFile(at url: URL, maximumBytes: Int) -> Data? {
        guard maximumBytes >= 0, maximumBytes < Int.max,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        do {
            let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
            guard data.count <= maximumBytes else { return nil }
            return data
        } catch {
            return nil
        }
    }
}
