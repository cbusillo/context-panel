import CryptoKit
import Foundation

/// Where spare quota is, for whoever decides what to run. Advice only: the task and cyber access still decide the model.
public struct ProviderRoom: Encodable, Equatable, Sendable {
    public enum State: String, Encodable, Sendable {
        case spare, onPace, short, unknown
    }

    /// Why the outlook is unknown (#1241).
    public enum UnknownReason: String, Encodable, Sendable {
        /// No current reading to forecast from.
        case noForecast
        case paceUnmeasured
        /// Usage credits could extend the quota by an amount not measured yet.
        case creditSpendUnmeasured
        /// Some account lacks a current reading.
        case incomplete
    }

    public let provider: Provider
    public let state: State
    /// Set only when `state` is unknown.
    public let unknownReason: UnknownReason?
    /// Quota points that refill unused at the measured pace; null without a forecast.
    public let refillsUnusedPoints: Double?
    /// The first refill that arrives with quota still unused.
    public let roomExpiresAt: Date?
    /// When the provider runs dry at the measured pace; set only when it does so before quota refills.
    public let runsOutAt: Date?
    public let nextRefillAt: Date?
    /// The soonest banked reset expiry. Only the Director applies a banked reset, so it is never counted as room.
    public let bankedResetExpiresAt: Date?
    /// The provider's line in the full quota note.
    public let line: String

    /// Unused refill counts as spare from a quarter of the remaining quota, so an on-pace provider never reads as scarce.
    static let spareShareOfRemaining = 0.25
    static let minimumSparePoints = 5.0

    init(provider: Provider, forecast: ProviderPaceForecast?, bankedResetExpiresAt: Date?) {
        self.provider = provider
        let points = forecast.map { $0.refillsUnused.rounded() }
        refillsUnusedPoints = points
        roomExpiresAt = forecast?.roomExpiresAt
        nextRefillAt = forecast?.nextRefillAt
        self.bankedResetExpiresAt = bankedResetExpiresAt
        let coverage = forecast?.coverage
        // Credits of unmeasured length follow, so the outlook past plan quota stays unknown.
        let natural = coverage?.thenCredits == true ? nil : coverage?.natural
        runsOutAt = natural?.runsOutBeforeRefill == true ? natural?.until : nil
        state = if natural == nil { .unknown }
            else if natural?.runsOutBeforeRefill == true { .short }
            else if let points, points >= Self.minimumSparePoints,
                    points >= Self.spareShareOfRemaining * (forecast?.remainingQuotaPoints ?? .infinity) { .spare }
            else { .onPace }
        unknownReason = state != .unknown ? nil
            : forecast.map { $0.paceMeasured ? ($0.creditRunwayUnknown ? .creditSpendUnmeasured : .incomplete) : .paceUnmeasured }
                ?? .noForecast
        // A measured pace still says what happens before the next refill, even when the longer outlook is unknown.
        var nearTerm: String?
        if state == .unknown, let forecast, forecast.paceMeasured {
            if coverage?.thenCredits == true, let until = coverage?.natural.until, until < forecast.nextRefillAt ?? .distantPast {
                nearTerm = "At the current pace plan quota lasts until about \(Self.when(until)), then usage credits take over."
            } else if forecast.runsOutBeforeRefill {
                nearTerm = "At the current pace it runs out before its \(Self.when(forecast.nextRefillAt)) refill."
            } else if let points, points >= 1 {
                nearTerm = "At the current pace about \(Int(points)) points go unused at its \(Self.when(forecast.roomExpiresAt ?? forecast.nextRefillAt)) refill."
            }
        }
        line = Self.line(provider: provider, state: state, reason: unknownReason, points: points ?? 0, roomExpiresAt: roomExpiresAt,
                         runsOutAt: runsOutAt, nextRefillAt: nextRefillAt, banked: bankedResetExpiresAt, nearTerm: nearTerm)
    }

    /// Spare room that expires sooner first, then on pace, unknown, and running short last.
    static func ordered(_ rooms: [Self]) -> [Self] {
        let rank: [State: Int] = [.spare: 0, .onPace: 1, .unknown: 2, .short: 3]
        return rooms.sorted { lhs, rhs in
            if lhs.state != rhs.state { return rank[lhs.state, default: 9] < rank[rhs.state, default: 9] }
            return (lhs.roomExpiresAt ?? .distantFuture) < (rhs.roomExpiresAt ?? .distantFuture)
        }
    }

    private static func when(_ date: Date?) -> String {
        date.map { ContextPanelDateFormatting.accountReset($0, compact: true) } ?? "its next"
    }

    private static func line(provider: Provider, state: State, reason: UnknownReason?, points: Double, roomExpiresAt: Date?,
                             runsOutAt: Date?, nextRefillAt: Date?, banked: Date?, nearTerm: String?) -> String {
        let name = provider.accountDisplayName
        var text = switch state {
        case .spare:
            "\(name) has spare quota: about \(Int(points)) points go unused at its \(when(roomExpiresAt ?? nextRefillAt)) refill, and unused quota is lost then."
        case .onPace:
            "\(name) is on pace to use what it has by its \(when(nextRefillAt)) refill: no spare and no shortage. Work as usual."
        case .short:
            "\(name) runs out around \(when(runsOutAt)), before more quota refills. Keep it for work only it can do; move flexible work elsewhere."
        case .unknown:
            switch reason {
            case .creditSpendUnmeasured: "\(name): longer quota outlook unknown because its usage-credit spend isn't measured yet."
            case .incomplete: "\(name): quota outlook unknown until every account has a current reading."
            case .noForecast: "\(name): quota outlook unknown without a current reading."
            case .paceUnmeasured, nil: "\(name): quota outlook unknown until its pace is measured."
            }
        }
        if let nearTerm { text += " " + nearTerm }
        if let banked {
            text += " Banked reset expires \(when(banked)) (only the Director applies it; don't count on it)."
        }
        return text
    }
}

/// The quota note for whoever decides what to run: the full note when something changed, the brief line otherwise.
public struct QuotaNote: Encodable, Equatable, Sendable {
    /// Changes only when a provider's state changes or a banked reset appears or expires.
    public let signature: String
    public let full: String
    /// Self-contained: enough to act on after compaction or in a subagent that never saw the full note.
    public let brief: String

    static let guardLine = "Quota guide (the task still picks the model; never invent work to spend quota):"
    static let spareGuidance = "Where there is spare quota, pull forward work worth doing anyway, such as research ahead, "
        + "earlier checks or second-model reviews. If nothing worth doing is ready, prepare options for the Director to "
        + "choose from (research, a draft of the next milestone) and say there is room."

    init(rooms: [ProviderRoom]) {
        let anySpare = rooms.contains { $0.state == .spare }
        full = ([Self.guardLine] + rooms.map { "- " + $0.line } + (anySpare ? [Self.spareGuidance] : []))
            .joined(separator: "\n")
        let states = rooms.map { room -> String in
            let name = room.provider.accountDisplayName
            let day = { (date: Date?) in date.map { $0.formatted(.dateTime.weekday(.abbreviated)) } ?? "refill" }
            return switch room.state {
            case .spare: "\(name) spare until \(day(room.roomExpiresAt ?? room.nextRefillAt))"
            case .onPace: "\(name) on pace"
            case .short: "\(name) runs out \(day(room.runsOutAt))"
            case .unknown: "\(name) unknown"
            }
        }
        brief = ListFormatter.localizedString(byJoining: states) + "."
            + (anySpare ? " Pull worthwhile work forward onto spare quota;" : "")
            + " the task still picks the model; never invent work to spend quota."
        let identity = rooms.map { "\($0.provider.rawValue):\($0.state.rawValue):\($0.bankedResetExpiresAt?.timeIntervalSince1970 ?? 0)" }
            .joined(separator: ",")
        signature = SHA256.hash(data: Data(identity.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

public extension AccountOverview {
    func providerRooms(now: Date) -> [ProviderRoom] {
        let providers = Provider.allCases.filter { provider in accounts.contains { $0.metadata.provider == provider } }
        return ProviderRoom.ordered(providers.map { provider in
            ProviderRoom(provider: provider, forecast: paceForecast(provider: provider),
                         bankedResetExpiresAt: accounts.filter { $0.metadata.provider == provider }
                            .compactMap { $0.soonestBankedExpiry(after: now) }.min())
        })
    }

    func quotaNote(now: Date) -> QuotaNote { QuotaNote(rooms: providerRooms(now: now)) }
}
