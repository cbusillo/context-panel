import ContextPanelCore
import Foundation

public struct CompanionSyncPresentation: Equatable, Sendable {
    public let title: String
    public let detail: String
    public let symbol: String
    public let usageSummary: String?
    public let usageUpdatedAt: Date?

    public init(result: CompanionSyncLoadResult, now: Date? = nil) {
        usageUpdatedAt = result.document?.latestUsageObservationAt
        let status = now.flatMap { date in
            result.document?.companionStatus(now: date, maximumAge: SnapshotFreshness.companionProviderMaximumAge)
        } ?? result.status
        let syncFailed = result.errorMessage != nil || result.transportStatuses.contains { !$0.succeeded }
        if syncFailed {
            if result.document != nil {
                usageSummary = Self.usageSummary(for: result.document)
                title = "Showing saved usage"
                detail = "Couldn't get the latest usage from your Mac."
                symbol = "clock.badge.exclamationmark"
            } else {
                usageSummary = nil
                title = "Couldn't update"
                detail = "Couldn't load usage from your Mac."
                symbol = "icloud.slash"
            }
            return
        }

        switch result.status == .stale ? .stale : status {
        case .healthy, .close, .limited:
            usageSummary = Self.usageSummary(for: result.document)
            title = "Synced from Mac"
            detail = ""
            symbol = Self.syncedSymbol(for: result)
        case .stale:
            usageSummary = Self.usageSummary(for: result.document)
            title = "Usage is out of date"
            detail = "Open Context Panel on your Mac to update your usage."
            symbol = "clock.badge.exclamationmark"
        case .failure:
            if result.document != nil {
                usageSummary = Self.usageSummary(for: result.document)
                title = "Synced from Mac"
                detail = ""
                symbol = Self.syncedSymbol(for: result)
            } else {
                usageSummary = nil
                title = "Couldn't update"
                detail = "Couldn't load usage from your Mac."
                symbol = "icloud.slash"
            }
        case .loading:
            usageSummary = nil
            title = "Checking for updates"
            detail = ""
            symbol = "arrow.clockwise.icloud"
        case .unknown:
            usageSummary = nil
            title = "Waiting for your Mac"
            detail = "Open Context Panel on your Mac to share usage here."
            symbol = "icloud.and.arrow.down"
        }
    }

    private static func syncedSymbol(for result: CompanionSyncLoadResult) -> String {
        switch result.transportMetadata?.source {
        case .appGroup:
            "checkmark.circle"
        default:
            "checkmark.icloud"
        }
    }

    private static func usageSummary(for document: CompanionSyncDocument?) -> String? {
        guard let document else { return nil }
        let snapshot = document.snapshot
        let providersWithLimits = Set(snapshot.limits.map(\.provider))

        let failedCount = snapshot.providerStatuses.filter {
            $0.status == .failure && !providersWithLimits.contains($0.provider)
        }.count
        if failedCount == 1 { return "Couldn't update one provider." }
        if failedCount > 1 { return "Couldn't update \(failedCount) providers." }

        return nil
    }
}
