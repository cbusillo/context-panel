import Foundation

public extension AccountOverview {
    struct WidgetPick: Equatable, Sendable {
        public let provider: Provider
        public let account: Account?
        public let isRecommendation: Bool
    }

    struct WidgetObservation: Equatable, Sendable {
        public let date: Date
        public let isCurrent: Bool
    }

    /// Saved readings remain glanceable without becoming live recommendations.
    /// Fallbacks keep the person's saved order and never restore hidden/paused accounts.
    var widgetPicks: [WidgetPick] {
        Provider.allCases.compactMap { provider in
            let members = accounts.filter { $0.metadata.provider == provider }
            guard !members.isEmpty else { return nil }
            if let account = useNext(provider: provider) {
                return WidgetPick(provider: provider, account: account, isRecommendation: true)
            }
            // A saved sibling must not mask a known current provider limit or cushion hold.
            let hasCurrent = members.contains { [.available, .closeToLimit, .limited].contains($0.state) }
            let saved = hasCurrent ? nil : members.first {
                [.stale, .unavailable, .refreshing].contains($0.state) && $0.longWindow?.remainingFraction != nil
            }
            let grok = provider == .grok ? members.first { $0.state != .off } : nil
            return WidgetPick(provider: provider, account: saved ?? grok, isRecommendation: false)
        }
    }

    /// Accounts in the person's saved order. When they do not all fit, paused accounts go first,
    /// then the provider with the most rows gives up its last account, never its pick, so every provider in use stays visible.
    func widgetRows(maximumCount: Int) -> [Account] {
        let kept = Set(widgetPicks.compactMap { pick in
            (pick.account ?? accounts.first { $0.metadata.provider == pick.provider && $0.state != .off })?.id
        })
        var rows = accounts
        while rows.count > maximumCount {
            let counts = Dictionary(grouping: rows, by: \.metadata.provider).mapValues(\.count)
            let spare = rows.indices.filter { !kept.contains(rows[$0].id) }
            func dropOrder(_ index: Int) -> (Int, Int, Int) {
                (rows[index].state == .off ? 1 : 0, counts[rows[index].metadata.provider] ?? 0, index)
            }
            guard let drop = spare.max(by: { dropOrder($0) < dropOrder($1) }) else { break }
            rows.remove(at: drop)
        }
        return Array(rows.prefix(maximumCount))
    }

    /// Current observations lead mixed data; all-saved data uses its oldest represented reading.
    func widgetObservation(in displayedAccounts: [Account]? = nil) -> WidgetObservation? {
        let represented = (displayedAccounts ?? accounts).filter { $0.longWindow?.remainingFraction != nil }
        if let current = represented.compactMap({ account -> Date? in
            let horizon = account.horizon(now: rankedAt)
            return horizon.isCurrent ? horizon.window?.observedAt : nil
        }).max() {
            return WidgetObservation(date: current, isCurrent: true)
        }
        return represented
            .filter { [.stale, .unavailable, .refreshing].contains($0.state) }
            .compactMap(\.observedAt).min()
            .map { WidgetObservation(date: $0, isCurrent: false) }
    }

    var widgetShowsOnlySavedUsage: Bool {
        let represented = accounts.filter {
            ![.off, .notConnected].contains($0.state)
                && ($0.remainingFraction != nil || $0.longWindow?.remainingFraction != nil)
        }
        return !represented.isEmpty && represented.allSatisfy { [.stale, .unavailable].contains($0.state) }
    }

    var widgetTapAccount: Account? {
        let shown = widgetPicks.compactMap(\.account)
        if let closest, let selected = shown.first(where: { $0.id == closest.id }) { return selected }
        return shown.first
    }
}
