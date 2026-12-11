import Foundation

enum UsageCollector {
    static func collectAll(order: [String] = [], force: Bool = false) async -> UsageSnapshot {
        var agents = await ClaudeCollector.collectAll(force: force)
        agents += [
            CodexCollector.collect(force: force),
            GrokCollector.collect(),
            await GrokBotCollector.collect(),
            await CursorCollector.collect(),
        ]

        // 利用者が並べ替えた順に整える。未登録のものの置き場所は `ordered(by:)` が決める。
        agents = agents.ordered(by: order)

        // 自動順ではpinせず、短い窓→逼迫度の判定に任せる。
        // 利用者が並べ替えた時だけ、先頭の実データ持ちを見出しにする。
        let headliner = order.isEmpty ? nil : agents.first { !$0.windows.isEmpty }?.id

        return UsageSnapshot(updatedAt: Date(), agents: agents,
                             preferredAgentID: headliner)
    }

}
