import Foundation

public extension AccountOverview.Account {
    func grokKeyNotice(now: Date, compact: Bool = false) -> String? {
        if needsGrokKeyReplacement { return AccountTerms.replaceGrokKey }
        guard let expiry = grokKeyExpiresAt, expiry.timeIntervalSince(now) <= 14 * 86_400 else { return nil }
        let date = compact ? expiry.formatted(.dateTime.month(.abbreviated).day())
            : expiry.formatted(date: .abbreviated, time: .omitted)
        let subject = compact ? "Key" : "Grok key"
        return subject + (expiry <= now ? " expired " : " expires ") + date
    }

    var grokExtraUsageText: String? {
        grokExtraUsageCredits.map { "Extra Usage Credits · " + $0.formatted(.currency(code: "USD")) }
    }
}

public extension Provider {
    var accountDisplayName: String { self == .anthropic ? "Claude" : displayName }
}

public extension AccountOverview {
    func providerHeadline(compact: Bool = false) -> String {
        let short = providersRunningShort
        if !short.isEmpty {
            if compact, let first = short.first { return first.accountDisplayName + " runs out early." }
            let names = ListFormatter.localizedString(byJoining: short.map(\.accountDisplayName))
            return names + (short.count == 1 ? " runs" : " run") + " out before refill."
        }
        let providers = Set(accounts.map(\.metadata.provider))
        if providers.isEmpty { return AccountTerms.addFirstAccount }
        let assessed = providers.filter { paceForecast(provider: $0)?.coverage != nil }
        if assessed.isEmpty { return "Coverage unknown." }
        if assessed.count < providers.count { return compact ? "Some coverage unknown." : "No early run-outs in measured coverage." }
        let spare = providerRooms(now: rankedAt).filter { $0.state == .spare }.map(\.provider.accountDisplayName)
        if spare.isEmpty, let provider = Provider.allCases.first(where: { providers.contains($0) && needsCreditsBeforeRefill($0) }) {
            return provider.accountDisplayName + (compact ? " may need credits." : " may need usage credits before its refill.")
        }
        guard !spare.isEmpty else { return compact ? "Covered to refill." : "Providers are covered to their next refill." }
        return (compact ? "Room on " : "Spare quota on ") + ListFormatter.localizedString(byJoining: spare) + "."
    }

    private func needsCreditsBeforeRefill(_ provider: Provider) -> Bool {
        guard let forecast = paceForecast(provider: provider), let coverage = forecast.coverage, coverage.thenCredits == true else { return false }
        return forecast.nextRefillAt.map { coverage.natural.until < $0 } ?? true
    }
}

public extension AccountTerms {
    static func coverageOutlook(_ forecast: ProviderPaceForecast?, now: Date) -> (line: String, compact: String, banked: String?, tone: AccountColorToken) {
        guard let forecast, let coverage = forecast.coverage else { return ("Coverage unknown", "Coverage unknown", nil, .secondary) }
        let natural = coverage.natural
        if coverage.thenCredits == true {
            guard natural.until > now else { return ("On usage credits; how long they last isn't measured yet", "On credits", nil, .secondary) }
            let until = "Covered to " + AccountPaceText.approximately(natural.until, now: now) + ", then "
            return (until + "usage credits for a time that isn't measured yet", until + "credits", nil, .secondary)
        }
        let points = Int(forecast.refillsUnused.rounded())
        let spare = points == 0 ? "No quota refills unused" : "~\(points) quota point\(points == 1 ? "" : "s") refill unused"
        let line = runway(natural, now: now) + " · " + spare
        let compact = runway(natural, now: now, compact: true) + " · " + (points == 0 ? "0" : "~\(points)") + " pts unused"
        let banked = coverage.withBankedResets.map { "If you apply banked resets, " + runway($0, now: now).lowercased() }
        return (line, compact, banked, natural.runsOutBeforeRefill ? .critical : .available)
    }

    private static func runway(_ runway: ProviderCoverage.Runway, now: Date, compact: Bool = false) -> String {
        if runway.until <= now { return "Out of quota now" }
        let duration = AccountPaceText.span(runway.until.timeIntervalSince(now))
        if runway.runsOutBeforeRefill { return (compact ? "Out in ~" : "Runs out in ~") + duration }
        if runway.reachesLookahead { return compact ? "Doesn't run out" : "Doesn't run out at this pace" }
        return (compact ? "Covered " : "Covered for ~") + duration
    }
}

public extension AccountCapacityState {
    var displayText: String {
        switch self {
        case .available: "Available"
        case .closeToLimit: "Close to limit"
        case .limited: "Limited"
        case .stale, .unavailable: "Saved"
        case .notConnected: "Not connected"
        case .off: "Paused"
        case .refreshing: "Updating"
        case .unknown: "Unknown"
        }
    }
}

public extension AccountOverview.Account {
    var remainingText: String {
        guard remainingFraction != nil else { return AccountTerms.unknown }
        let approximate = windows.contains { $0.assumption != nil } ? "≈ " : ""
        return approximate + AccountNumbers.percentWithSign(remainingFraction)
    }
    var resetDisplayText: String {
        if [.stale, .unavailable].contains(state) {
            return observedAt.map { "Saved " + ContextPanelDateFormatting.accountReset($0, compact: true) } ?? "Saved time unknown"
        }
        guard let window = limitingWindow, let date = window.naturalResetAt else { return "Reset unknown" }
        return (window.assumption == nil ? "" : "Assumed · ") + ContextPanelDateFormatting.accountReset(date, compact: true)
    }
    var accessibilityText: String {
        var text = "\(metadata.provider.accountDisplayName), \(metadata.label), \(stateText), \(remainingText) left"
        if let date = limitingWindow?.naturalResetAt {
            text += ", \(limitingWindow?.assumption == nil ? "reset" : "assumed after reset") \(ContextPanelDateFormatting.accountReset(date))"
        }
        if [.stale, .unavailable].contains(state), let observedAt {
            text += ", last observed \(ContextPanelDateFormatting.accountReset(observedAt))"
        }
        if let bankedResets {
            text += ", \(bankedState == .available ? "" : "last seen ")\(bankedResets.availableCount) banked resets"
            if (unknownExpiryCount ?? 0) > 0 { text += ", some expiry dates unknown" }
        }
        return text
    }
}
