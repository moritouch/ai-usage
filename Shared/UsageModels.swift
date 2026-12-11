import Foundation

/// 一つの制限ウィンドウ（例: Claude の 5 時間枠 / 週枠、Codex の週枠）。
struct UsageWindow: Codable, Hashable, Identifiable {
    var id: String            // "five_hour" / "seven_day" / "primary" ...
    var label: String         // 画面表示用の短いラベル
    var usedPercent: Double   // 0...100
    var resetsAt: Date?
    /// 窓の長さ（秒）。5 時間枠かどうかの判定と、消費ペースの計算に使う。
    var windowSeconds: TimeInterval?
    /// プラン全体ではない補助的な枠（例: Codexのモデル別上限）。
    /// 使っていなければ0%のままなので、見出しや要約がこれを拾うと余裕があると誤読させる。
    /// 一覧には出すが、代表値の選定からは外す。
    var isSupplementary: Bool

    init(id: String, label: String, usedPercent: Double, resetsAt: Date?,
         windowSeconds: TimeInterval?, isSupplementary: Bool = false) {
        self.id = id
        self.label = label
        self.usedPercent = Self.validPercent(usedPercent)
        self.resetsAt = Self.validDate(resetsAt)
        self.windowSeconds = Self.validWindowSeconds(windowSeconds)
        self.isSupplementary = isSupplementary
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, usedPercent, resetsAt, windowSeconds, isSupplementary
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        label = try values.decode(String.self, forKey: .label)

        let rawPercent = try values.decode(Double.self, forKey: .usedPercent)
        guard rawPercent.isFinite else {
            throw DecodingError.dataCorruptedError(
                forKey: .usedPercent, in: values, debugDescription: "Usage percent must be finite"
            )
        }
        usedPercent = Self.validPercent(rawPercent)

        resetsAt = Self.validDate(try values.decodeIfPresent(Date.self, forKey: .resetsAt))
        windowSeconds = Self.validWindowSeconds(
            try values.decodeIfPresent(TimeInterval.self, forKey: .windowSeconds)
        )
        // 旧snapshotにはこの項目が無い。既定はプラン枠扱い。
        isSupplementary = try values.decodeIfPresent(Bool.self, forKey: .isSupplementary) ?? false
    }

    private static func validPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(100, max(0, value))
    }

    private static func validDate(_ date: Date?) -> Date? {
        guard let date else { return nil }
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite,
              timestamp >= 946_684_800,
              timestamp <= 7_258_118_400
        else { return nil }
        return date
    }

    private static func validWindowSeconds(_ seconds: TimeInterval?) -> TimeInterval? {
        guard let seconds, seconds.isFinite, seconds > 0,
              seconds <= 10 * 365 * 86_400
        else { return nil }
        return seconds
    }

    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }

    /// 短い窓ほど「いま効いてくる」制限。5 時間枠を優先表示するための判定。
    var isShortWindow: Bool {
        guard let windowSeconds else { return false }
        return windowSeconds <= 6 * 3_600
    }

    /// 今から date までを "2d 3h" / "42m" のように表す。
    static func durationText(until date: Date) -> String {
        let interval = date.timeIntervalSinceNow
        guard interval.isFinite else { return "unknown" }
        guard interval <= 10 * 365 * 86_400 else { return "unknown" }
        if interval <= -60 { return "passed" }
        if interval < 60 { return "<1m" }
        let seconds = Int(interval.rounded(.down))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(minutes)m"
    }

    /// リセットまでの残り時間。
    var resetsInText: String? {
        resetsAt.map { UsageWindow.durationText(until: $0) }
    }
}

enum AgentStatus: String, Codable {
    case ok            // 新しい実測値がある
    case stale         // 値はあるが古い
    case unavailable   // インストール済みだがデータ未取得
    case notInstalled  // そもそも入っていない
}

struct AgentUsage: Codable, Hashable, Identifiable {
    static let maximumStaleRetention: TimeInterval = 30 * 86_400
    var id: String            // "claude-code" / "codex" ...
    var name: String
    var plan: String?
    var windows: [UsageWindow]
    var observedAt: Date?
    var source: String        // データの出どころ（UI のツールチップ用）
    var status: AgentStatus
    var note: String?         // 未取得時に何をすれば良いかの案内

    /// Claude Codeのカードか。`CLAUDE_CONFIG_DIR` で分けたアカウントは
    /// `claude-code-<フォルダのハッシュ>` になるが、色や案内は同じものを使う。
    var isClaudeCode: Bool {
        id == "claude-code" || id.hasPrefix("claude-code-")
    }

    /// 代表値の候補。補助枠しか無い場合を除き、プラン枠だけを見る。
    var primaryWindows: [UsageWindow] {
        let planned = windows.filter { !$0.isSupplementary }
        return planned.isEmpty ? windows : planned
    }

    /// 一番逼迫しているウィンドウ。メニューバーの要約に使う。
    var tightestWindow: UsageWindow? {
        primaryWindows.max { $0.usedPercent < $1.usedPercent }
    }

    /// このエージェントを代表する窓。5 時間枠のような短い窓を優先する。
    var headlineWindow: UsageWindow? {
        let short = primaryWindows.filter(\.isShortWindow)
        if let pick = short.max(by: { $0.usedPercent < $1.usedPercent }) { return pick }
        return tightestWindow
    }

    /// 表示順。プラン枠を先に出し、その中では短い窓から並べる。
    var displayWindows: [UsageWindow] {
        windows.sorted { lhs, rhs in
            if lhs.isSupplementary != rhs.isSupplementary { return !lhs.isSupplementary }
            return (lhs.windowSeconds ?? .greatestFiniteMagnitude)
                < (rhs.windowSeconds ?? .greatestFiniteMagnitude)
        }
    }

    /// Collectorの状態と観測時刻を統合した表示用の鮮度。
    var displayStatus: AgentStatus {
        displayStatus(at: Date())
    }

    func displayStatus(at now: Date) -> AgentStatus {
        guard !windows.isEmpty else { return status }
        guard status == .ok else { return status }
        guard let observedAt else { return .stale }
        let age = now.timeIntervalSince(observedAt)
        guard age.isFinite else { return .stale }
        guard age >= -5 * 60 else { return .stale }
        return age > 6 * 3_600 ? .stale : .ok
    }

    /// A stale percentage stops being meaningful once its quota window has reset.
    /// Unknown reset dates get a bounded fallback so an abandoned local log cannot
    /// remain on screen forever.
    func expiringStaleData(at now: Date) -> AgentUsage {
        let observationIsStale = displayStatus(at: now) == .stale
        let age = observedAt.map { now.timeIntervalSince($0) }
        let retained = windows.filter { window in
            if let resetsAt = window.resetsAt { return resetsAt > now }
            guard observationIsStale else { return true }
            guard let age, age.isFinite else { return false }
            return age >= 0 && age <= Self.maximumStaleRetention
        }
        guard retained.count != windows.count else { return self }

        var copy = self
        copy.windows = retained
        if retained.isEmpty {
            copy.status = .unavailable
            // Collectorが掴んでいる具体的な理由のほうが行動につながる。
            // 一般論の「期限切れ」で上書きすると、実際に必要な操作が見えなくなる。
            copy.note = note ?? expiredDataNote
        }
        return copy
    }

    private var expiredDataNote: String {
        if isClaudeCode {
            return "Claude usage data expired; sign in to Claude Code again, then check again"
        }
        switch id {
        case "codex":
            return "Codex usage data expired; complete a Codex response, then check again"
        case "grok":
            return "Grok usage data expired; use Grok, then check again"
        default:
            return "Stored usage data expired; use the agent, then check again"
        }
    }

}

/// 利用者がカードに付けた名前。
///
/// 名前はウィジェットへ渡すスナップショットにも載る。制御文字や書式文字
/// （文字の向きを変えるものなど）が混じると保存時の検査で丸ごと弾かれ、
/// ウィジェットが更新されなくなるため、ここで落としてから使う。
enum AgentDisplayName {
    static let maximumLength = 40

    /// 表示できる形に整える。何も残らなければnil（元の名前に戻す）。
    static func sanitized(_ raw: String) -> String? {
        let kept = raw.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                return " "
            default:
                return scalar
            }
        }.filter { scalar in
            switch scalar.properties.generalCategory {
            case .format, .surrogate, .privateUse, .unassigned: return false
            default: return true
            }
        }
        let collapsed = String(String.UnicodeScalarView(kept))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        // 切り詰めた位置が空白の直後だと、末尾に空白が残る。
        let shortened = String(collapsed.prefix(maximumLength))
            .trimmingCharacters(in: .whitespaces)
        return shortened.isEmpty ? nil : shortened
    }
}

extension Array where Element == AgentUsage {
    /// 利用者が並べ替えた順に整える。保存した順に無いものは、元の順のまま後ろに置く。
    ///
    /// 後から見つかったClaude Codeのアカウントだけは、保存した順の中で最後の
    /// Claude Codeの直後に置く。末尾に回すと、同じClaude Codeのカードが離れてしまう。
    func ordered(by ids: [String]) -> [AgentUsage] {
        guard !ids.isEmpty else { return self }
        let lastClaude = ids.lastIndex { $0 == "claude-code" || $0.hasPrefix("claude-code-") }
        func key(_ offset: Int, _ agent: AgentUsage) -> Double {
            if let index = ids.firstIndex(of: agent.id) { return Double(index) }
            if agent.isClaudeCode, let lastClaude {
                return Double(lastClaude) + 0.5 + Double(offset) / 1_000
            }
            return Double(ids.count + offset)
        }
        return enumerated()
            .sorted { key($0.offset, $0.element) < key($1.offset, $1.element) }
            .map(\.element)
    }

    /// 利用者が付けた名前に差し替える。保存値が壊れていれば元の名前のまま。
    func applyingDisplayNames(_ names: [String: String]) -> [AgentUsage] {
        guard !names.isEmpty else { return self }
        return map { agent in
            guard let raw = names[agent.id], let name = AgentDisplayName.sanitized(raw) else {
                return agent
            }
            var copy = agent
            copy.name = name
            return copy
        }
    }
}

struct UsageSnapshot: Codable, Hashable {
    var updatedAt: Date
    var agents: [AgentUsage]
    /// 利用者が優先表示に指定したエージェント。未指定なら自動判定。
    var preferredAgentID: String?

    static let empty = UsageSnapshot(updatedAt: .distantPast, agents: [])

    func expiringStaleData(at now: Date = Date()) -> UsageSnapshot {
        UsageSnapshot(
            updatedAt: updatedAt,
            agents: agents.map { $0.expiringStaleData(at: now) },
            preferredAgentID: preferredAgentID
        )
    }

    /// 見出しに出す 1 件。決め方は 3 段階。
    ///  1. 利用者が優先指定したエージェント
    ///  2. 5 時間枠のように短い窓（真っ先に効いてくるため）
    ///  3. 全体で最も逼迫している窓
    var headline: (agent: AgentUsage, window: UsageWindow)? {
        let actionable = agents.filter {
            ($0.displayStatus == .ok || $0.displayStatus == .stale) && !$0.windows.isEmpty
        }

        if let preferredAgentID,
           let pinned = actionable.first(where: { $0.id == preferredAgentID }),
           let window = pinned.headlineWindow {
            return (agent: pinned, window: window)
        }

        let current = actionable.filter { $0.displayStatus == .ok }
        if let pick = automaticHeadline(in: current) { return pick }
        return automaticHeadline(in: actionable.filter { $0.displayStatus == .stale })
    }

    private func automaticHeadline(
        in candidates: [AgentUsage]
    ) -> (agent: AgentUsage, window: UsageWindow)? {
        let shortWindows = candidates.flatMap { agent in
            agent.windows.filter(\.isShortWindow).map { (agent: agent, window: $0) }
        }
        if let pick = shortWindows.max(by: { $0.window.usedPercent < $1.window.usedPercent }) {
            return pick
        }

        let all = candidates.flatMap { agent in
            agent.windows.map { (agent: agent, window: $0) }
        }
        return all.max { $0.window.usedPercent < $1.window.usedPercent }
    }

    /// 見出しと同じエージェントの、見出し以外の窓（7d など）。
    var headlineSecondary: UsageWindow? {
        guard let headline else { return nil }
        return headline.agent.windows.first { $0.id != headline.window.id }
    }
}
