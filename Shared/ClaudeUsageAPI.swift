import Foundation

/// Claude Code の `/usage` が叩くのと同じ OAuth エンドポイント。
///
/// statusLine と違い、Claude Code が動いていなくても現在値を取れる。
/// ただし User-Agent が `claude-code/<version>` でないと厳しい 429 バケットに落ちるため、
/// ヘッダを揃えたうえで最短 180 秒間隔に制限する。
actor ClaudeUsageAPI {
    static let shared = ClaudeUsageAPI(profile: .standard)

    /// ログイン（設定フォルダ）ごとの窓口。間隔制御とキャッシュを混ぜない。
    static func instance(for profile: ClaudeProfile) -> ClaudeUsageAPI {
        profile.isStandard ? shared : registry.instance(for: profile)
    }

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var instances: [String: ClaudeUsageAPI] = [:]

        func instance(for profile: ClaudeProfile) -> ClaudeUsageAPI {
            lock.withLock {
                if let existing = instances[profile.keychainService] { return existing }
                let created = ClaudeUsageAPI(profile: profile)
                instances[profile.keychainService] = created
                return created
            }
        }
    }

    private static let registry = Registry()

    let profile: ClaudeProfile
    private let dependencies: Dependencies

    init(profile: ClaudeProfile, dependencies: Dependencies? = nil) {
        self.profile = profile
        self.dependencies = dependencies ?? .live(for: profile)
    }

    struct Window: Decodable, Sendable {
        let utilization: Double?
        let resets_at: String?

        var resetDate: Date? {
            guard let resets_at else { return nil }
            return ClaudeUsageAPI.parseISO8601(resets_at)
        }
    }

    /// 枠ひとつ。種類と残量だけを持つ汎用の形で、2026年10月時点の応答から増えた。
    ///
    /// 固定のキー（`five_hour` など）と違い、枠の増減がそのまま配列の増減で表れる。
    /// 5時間制限が外れたアカウントでは `session` が来なくなり、モデル別の週枠は
    /// `weekly_scoped` に `scope.model.display_name` 付きで来る。
    /// `is_active` は真偽値とも数値とも取れる形で来るため読まない。使うのは残量と時刻だけ。
    struct Limit: Decodable, Sendable {
        struct Scope: Decodable, Sendable {
            struct Model: Decodable, Sendable {
                let display_name: String?
            }
            let model: Model?
        }

        let kind: String?
        let group: String?
        let percent: Double?
        let resets_at: String?
        let scope: Scope?

        var resetDate: Date? {
            guard let resets_at else { return nil }
            return ClaudeUsageAPI.parseISO8601(resets_at)
        }
    }

    struct Payload: Decodable, Sendable {
        let five_hour: Window?
        let seven_day: Window?
        let seven_day_opus: Window?
        let limits: [Limit]?
    }

    struct FetchResult: Sendable {
        let payload: Payload
        let observedAt: Date
        let plan: String?
        /// 最後の通信が失敗した、または実測から 6 時間以上経っている。
        let isStale: Bool
        /// キャッシュをStale表示している場合の直近失敗理由。
        let failureReason: FailureReason?
    }

    enum FailureReason: Sendable {
        case credentialUnavailable
        case credentialExpired
        /// Claudeにはログイン済みだが、CLIのOAuthトークンがKeychainに無い。
        /// デスクトップ版だけを使っている場合はこの状態のまま変わらない。
        case terminalSignInRequired
        /// 設定済みのsession keyが claude.ai に拒否された。
        case sessionKeyRejected
        case unauthorized
        case rateLimited
        case networkOrServer

        /// ログインし直すまで直らない失敗か。通信や混雑による失敗は含めない。
        var isSignInProblem: Bool {
            switch self {
            case .credentialUnavailable, .credentialExpired, .terminalSignInRequired,
                 .sessionKeyRejected, .unauthorized:
                return true
            case .rateLimited, .networkOrServer:
                return false
            }
        }
    }

    enum FetchResponse: Sendable {
        case result(FetchResult)
        case unavailable(FailureReason)

        var needsSignIn: Bool {
            switch self {
            case let .result(result): return result.failureReason?.isSignInProblem ?? false
            case let .unavailable(reason): return reason.isSignInProblem
            }
        }
    }

    private static func parseISO8601(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// 180 秒 TTL。60 秒ごとのリフレッシュから呼ばれても実際の通信は 3 分に 1 回。
    private static let minimumInterval: TimeInterval = 180
    private static let staleInterval: TimeInterval = 6 * 3_600
    private static let maximumBackoff: TimeInterval = 30 * 60
    private static let busyRetryInterval: TimeInterval = 30
    private static let maximumResponseBytes = 1 * 1_024 * 1_024

    private struct Cache {
        let payload: Payload
        let at: Date
        let plan: String?
    }

    enum AttemptOutcome: Sendable {
        case success(Payload, plan: String?)
        /// 別のプロセス（ターミナル版など）が更新中で、lockを取れなかった。
        /// 通信の失敗ではないので失敗として数えず、少し後で取り直す。
        case refreshBusy
        case rateLimited(retryAt: Date?)
        case credentialUnavailable
        /// Keychainの許可ダイアログで拒否された、または応答が無かった。
        case keychainAccessDenied
        case credentialExpired
        case terminalSignInRequired
        case unauthorized
        case forbidden
        case failed
        /// 設定したsession keyが拒否された。貼り直しが要る。
        case sessionKeyRejected
    }

    private var cached: Cache?
    private var nextAttemptAt: Date?
    private var consecutiveFailures = 0
    private var lastFailure: FailureReason?
    private var inFlight: (id: UUID, task: Task<AttemptOutcome, Never>)?
    private var accountKey: String?

    /// 直近の取得結果。通信できなければキャッシュ、無ければ失敗理由を返す。
    func fetch(force: Bool = false, accountKey: String? = nil) async -> FetchResponse {
        let now = Date()
        adopt(accountKey)

        // Actor は await 中に再入されるため、進行中の通信を明示的に共有する。
        if let inFlight {
            return await completeAttempt(id: inFlight.id, task: inFlight.task)
        }

        if !force, let cached {
            let age = now.timeIntervalSince(cached.at)
            if age.isFinite, age >= 0, age < Self.minimumInterval {
                return cachedResponse(now: now, forceStale: lastFailure != nil)
            }
        }
        let providerBackoffMustBeHonored: Bool
        if case .rateLimited? = lastFailure { providerBackoffMustBeHonored = true }
        else { providerBackoffMustBeHonored = false }
        if let nextAttemptAt, now < nextAttemptAt,
           !force || providerBackoffMustBeHonored {
            return cachedResponse(now: now, forceStale: true)
        }

        let id = UUID()
        let deps = dependencies
        let task = Task {
            await Self.prepareCredentialAndPerform(using: deps)
        }
        inFlight = (id, task)
        return await completeAttempt(id: id, task: task)
    }

    /// 同じフォルダに別のアカウントでログインし直したら、前に取った値を捨てる。
    /// 残すと、前のアカウントの使用率が新しいアカウントのカードに出る。
    private func adopt(_ key: String?) {
        guard accountKey != key else { return }
        cached = nil
        // 進行中の通信は止めずに、結果だけを捨てる。更新したtokenの書き戻しを途中で切らないため。
        inFlight = nil
        // 誰のものか分からないときは同じアカウントかもしれないので、待ち時間は守る。
        if accountKey != nil, key != nil {
            nextAttemptAt = nil
            consecutiveFailures = 0
            lastFailure = nil
        }
        accountKey = key
    }

    private func completeAttempt(id: UUID, task: Task<AttemptOutcome, Never>) async -> FetchResponse {
        let outcome = await task.value
        let now = Date()

        // 同じ Task を待った複数 caller のうち、最初に Actor へ戻ったものだけが反映する。
        if inFlight?.id == id {
            inFlight = nil
            apply(outcome, now: now)
        }
        return cachedResponse(now: now, forceStale: lastFailure != nil)
    }

    private func apply(_ outcome: AttemptOutcome, now: Date) {
        switch outcome {
        case let .success(payload, plan):
            cached = Cache(payload: payload, at: now, plan: plan)
            consecutiveFailures = 0
            nextAttemptAt = nil
            lastFailure = nil

        case .refreshBusy:
            // 失敗の回数と理由は変えない。lockはすぐ空くので次の定期更新で取り直す。
            nextAttemptAt = now.addingTimeInterval(Self.busyRetryInterval)

        case let .rateLimited(retryAt):
            consecutiveFailures += 1
            let floor = now.addingTimeInterval(Self.minimumInterval)
            nextAttemptAt = max(retryAt ?? now.addingTimeInterval(600), floor)
            lastFailure = .rateLimited

        case .credentialUnavailable:
            recordFailure(now: now, reason: .credentialUnavailable)

        case .keychainAccessDenied:
            // 定期更新のたびに聞き直すと、断ったダイアログが出続ける。
            // 次に聞くのは再確認など利用者の操作（force）があったときだけ。
            consecutiveFailures += 1
            nextAttemptAt = .distantFuture
            lastFailure = .credentialUnavailable

        case .credentialExpired:
            recordFailure(now: now, reason: .credentialExpired)

        case .terminalSignInRequired:
            recordFailure(now: now, reason: .terminalSignInRequired)

        case .sessionKeyRejected:
            recordFailure(now: now, reason: .sessionKeyRejected)

        case .unauthorized:
            consecutiveFailures += 1
            nextAttemptAt = now.addingTimeInterval(15 * 60)
            lastFailure = .unauthorized

        case .forbidden:
            consecutiveFailures += 1
            nextAttemptAt = now.addingTimeInterval(15 * 60)
            lastFailure = .unauthorized

        case .failed:
            recordFailure(now: now, reason: .networkOrServer)
        }
    }

    private func recordFailure(now: Date, reason: FailureReason) {
        consecutiveFailures += 1
        let exponent = min(max(consecutiveFailures - 1, 0), 4)
        let delay = min(
            Self.maximumBackoff,
            Self.minimumInterval * pow(2, Double(exponent))
        )
        nextAttemptAt = now.addingTimeInterval(delay)
        lastFailure = reason
    }

    private func cachedResponse(now: Date, forceStale: Bool) -> FetchResponse {
        guard let cached else {
            return .unavailable(lastFailure ?? .networkOrServer)
        }
        let age = now.timeIntervalSince(cached.at)
        return .result(FetchResult(
            payload: cached.payload,
            observedAt: cached.at,
            plan: cached.plan,
            isStale: forceStale || !age.isFinite || age < 0 || age > Self.staleInterval,
            failureReason: forceStale ? lastFailure : nil
        ))
    }

    /// 取得の手順のうち、Keychainと通信に触れる部分。テストでは差し替える。
    struct Dependencies: Sendable {
        var credentialState: @Sendable () -> ClaudeKeychain.CredentialState
        var refresh: @Sendable (
            _ credential: ClaudeKeychain.OAuthCredential, _ force: Bool
        ) async -> ClaudeOAuthRefresher.Outcome
        var sessionKey: @Sendable (_ reportingFailure: Bool) async -> AttemptOutcome?
        var hasSignedInAccount: @Sendable () -> Bool
        var performUsage: @Sendable (ClaudeKeychain.OAuthCredential) async -> AttemptOutcome

        /// 実際のKeychainと通信を使う手順。`profile` のアカウントの置き場所だけを見る。
        ///
        /// claude.ai のsession keyは既定のアカウント用の予備経路。別のアカウントのカードで
        /// 使うと、既定のアカウントの使用率を別のアカウントの値として出してしまう。
        static func live(for profile: ClaudeProfile) -> Dependencies {
            Dependencies(
                credentialState: { ClaudeKeychain.credentialState(profile: profile) },
                refresh: { await ClaudeOAuthRefresher.refresh($0, force: $1, profile: profile) },
                sessionKey: { reportingFailure in
                    guard profile.isStandard else { return nil }
                    return await ClaudeUsageAPI.sessionKeyOutcome(reportingFailure: reportingFailure)
                },
                hasSignedInAccount: { ClaudeKeychain.hasSignedInAccount(profile: profile) },
                performUsage: { await ClaudeUsageAPI.performUsage(for: $0, profile: profile) }
            )
        }
    }

    static func prepareCredentialAndPerform(
        using deps: Dependencies
    ) async -> AttemptOutcome {
        let credential: ClaudeKeychain.OAuthCredential
        switch deps.credentialState() {
        case let .valid(current):
            credential = current

        case let .refreshable(expired):
            // ターミナル版が入っていても、ここで更新する。読み書きはClaude Codeと同じ
            // /usr/bin/securityを通すので互いを締め出さず、更新はClaude Codeと同じlockと
            // 書込み前の照合で行うので、ターミナル版の別プロセスが更新するのと変わらない。
            // ターミナル版に任せると、使わない日は期限切れのまま止まってしまう。
            let refresh = await deps.refresh(expired, false)
            guard case let .credential(refreshed) = refresh else {
                return await outcome(ofFailedRefresh: refresh, using: deps)
            }
            credential = refreshed

        case let .unavailable(failure):
            // OAuth資格情報が無い環境（デスクトップ版アプリのみなど）向けの任意経路。
            // 設定されている場合だけ使い、Claude CodeのKeychain項目には触れない。
            // ここはOAuth側に手が無い。失敗理由もsession key側のものをそのまま伝える。
            if let outcome = await deps.sessionKey(true) { return outcome }
            switch failure {
            case .expired:
                return .credentialExpired
            case .notLinked:
                return .terminalSignInRequired
            case .notFound:
                // Claudeにログイン済みなら、足りないのはターミナル版CLIのログインだけ。
                return deps.hasSignedInAccount()
                    ? .terminalSignInRequired
                    : .credentialUnavailable
            case .accessDenied:
                return .keychainAccessDenied
            case .malformed:
                return .credentialUnavailable
            }
        }

        let first = await deps.performUsage(credential)
        guard case .unauthorized = first, credential.refreshToken != nil else {
            return first
        }

        // 401時はKeychainを再読込し、兄弟更新がなければ強制refreshして1回だけ再試行する。
        let refresh = await deps.refresh(credential, true)
        guard case let .credential(refreshed) = refresh else {
            return await outcome(ofFailedRefresh: refresh, using: deps)
        }
        return await deps.performUsage(refreshed)
    }

    /// 更新できなかったときの扱い。期限切れ時と401時で同じにする。
    /// 拒否やKeychainへ書けない場合は、設定済みのsession keyを先に試す。
    private static func outcome(
        ofFailedRefresh refresh: ClaudeOAuthRefresher.Outcome,
        using deps: Dependencies
    ) async -> AttemptOutcome {
        switch refresh {
        case .credential:
            // 成功は呼び出し側で扱う。ここへは来ない。
            return .failed
        case let .rateLimited(retryAt):
            return .rateLimited(retryAt: retryAt)
        case .unauthorized:
            return await deps.sessionKey(false) ?? .credentialExpired
        case .keychainUnavailable:
            return await deps.sessionKey(false) ?? .credentialUnavailable
        case .temporarilyUnavailable:
            return .refreshBusy
        case .networkOrServer:
            return .failed
        }
    }

    /// 資格情報で使用量を読む。プラン名はログイン記録とあわせて決める。
    private static func performUsage(
        for credential: ClaudeKeychain.OAuthCredential,
        profile: ClaudeProfile
    ) async -> AttemptOutcome {
        await perform(
            usageRequest(for: credential),
            plan: ClaudeWebUsageAPI.plan(
                subscriptionType: credential.subscriptionType,
                rateLimitTier: credential.rateLimitTier,
                recordedAccount: ClaudeWebUsageAPI.recordedAccount(at: profile.accountFile)
            )
        )
    }

    /// 設定済みのsession keyで読む。未設定ならnil。
    ///
    /// OAuth側にまだ打つ手がある場面（Claude Codeへ再ログインすれば直る、など）では、失敗しても
    /// nilを返してOAuth側の案内を優先する。鍵が拒否されたことを伝えるべきなのは、
    /// OAuth側に手が無く、この経路が唯一の頼りだった場合だけ。
    private static func sessionKeyOutcome(
        reportingFailure: Bool = false
    ) async -> AttemptOutcome? {
        guard let key = ClaudeSessionKey.load() else { return nil }
        switch await ClaudeWebUsageAPI.fetch(sessionKey: key) {
        case let .success(payload):
            return .success(payload, plan: ClaudeWebUsageAPI.localPlan())
        case let .failure(reason):
            guard reportingFailure else { return nil }
            switch reason {
            case .unauthorized:
                return .sessionKeyRejected
            case let .rateLimited(retryAt):
                return .rateLimited(retryAt: retryAt)
            case .challenged, .organizationUnknown, .networkOrServer:
                return .failed
            }
        }
    }

    private static func usageRequest(
        for credential: ClaudeKeychain.OAuthCredential
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue(
            "claude-code/\(ClaudeKeychain.installedVersion())",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15
        return request
    }

    private static func perform(_ request: URLRequest, plan: String?) async -> AttemptOutcome {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed }
            let status = http.statusCode

            if status == 429 {
                return .rateLimited(retryAt: retryDate(from: http, now: Date()))
            }
            if status == 401 { return .unauthorized }
            if status == 403 { return .forbidden }
            guard status == 200, data.count <= maximumResponseBytes else { return .failed }

            let decoded = try JSONDecoder().decode(Payload.self, from: data)
            guard let payload = validated(decoded, now: Date()) else { return .failed }
            return .success(payload, plan: plan)
        } catch {
            return .failed
        }
    }

    static func validated(_ payload: Payload, now: Date) -> Payload? {
        func validWindow(_ window: Window?) -> Window? {
            guard let window,
                  let utilization = window.utilization,
                  utilization.isFinite,
                  (0...100).contains(utilization)
            else { return nil }

            if window.resets_at != nil {
                guard let date = window.resetDate else { return nil }
                let distance = date.timeIntervalSince(now)
                guard distance.isFinite, abs(distance) <= 10 * 365 * 86_400 else { return nil }
            }
            return window
        }

        func validLimit(_ limit: Limit) -> Limit? {
            guard let percent = limit.percent,
                  percent.isFinite,
                  (0...100).contains(percent)
            else { return nil }

            if limit.resets_at != nil {
                guard let date = limit.resetDate else { return nil }
                let distance = date.timeIntervalSince(now)
                guard distance.isFinite, abs(distance) <= 10 * 365 * 86_400 else { return nil }
            }
            return limit
        }

        let limits = (payload.limits ?? []).compactMap(validLimit)
        let result = Payload(
            five_hour: validWindow(payload.five_hour),
            seven_day: validWindow(payload.seven_day),
            seven_day_opus: validWindow(payload.seven_day_opus),
            limits: limits.isEmpty ? nil : limits
        )
        // 固定キーが空でも、枠の一覧さえ取れていれば表示できる。
        guard result.five_hour != nil || result.seven_day != nil
                || result.seven_day_opus != nil || result.limits != nil
        else { return nil }
        return result
    }

    private static func retryDate(from response: HTTPURLResponse, now: Date) -> Date? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }

        if let seconds = TimeInterval(raw), seconds.isFinite, seconds >= 0 {
            return now.addingTimeInterval(min(seconds, 7 * 86_400))
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        guard let parsed = formatter.date(from: raw) else { return nil }
        return min(max(parsed, now), now.addingTimeInterval(7 * 86_400))
    }
}
