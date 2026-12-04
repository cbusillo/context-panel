import ContextPanelCore
import ContextPanelValidationFixtures
import Foundation

public enum WatchValidationAppState: String, CaseIterable, Identifiable, Sendable {
    case healthy
    case setupNeeded
    case stale
    case loading
    case failure
    case providerAccess
    case denseAccounts
    case fitFallback

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .healthy: "Healthy"
        case .setupNeeded: "Setup needed"
        case .stale: "Saved stale"
        case .loading: "Refreshing"
        case .failure: "Refresh failed"
        case .providerAccess: "Provider access"
        case .denseAccounts: "Dense accounts"
        case .fitFallback: "Fit fallback"
        }
    }
}

public enum WatchValidationComplicationState: String, CaseIterable, Identifiable, Sendable {
    case available
    case close
    case unknown
    case providerAccess

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .available: "Available"
        case .close: "Close to limit"
        case .unknown: "Unknown"
        case .providerAccess: "Provider access"
        }
    }
}

public enum WatchValidationComplicationFamily: String, CaseIterable, Identifiable, Sendable {
    case circular
    case rectangular
    case inline
    case corner

    public var id: String { rawValue }
}

public enum WatchValidationSurface: String, Sendable {
    case app = "watchos.app"
    case complication = "watchos.complication"
}

public enum WatchValidationLaunchRequest: Equatable, Sendable {
    case normal
    case galleryIndex
    case app(state: WatchValidationAppState)
    case complication(
        state: WatchValidationComplicationState,
        family: WatchValidationComplicationFamily
    )
    case invalid

    public static let galleryArgument = "--context-panel-validation-gallery"
    public static let surfaceArgument = "--context-panel-validation-surface"
    public static let fixtureArgument = "--context-panel-validation-fixture"
    public static let familyArgument = "--context-panel-validation-family"

    public init(arguments: [String]) {
        self = Self.parse(arguments: arguments)
    }

    public static func parse(arguments: [String]) -> Self {
        let tokens = arguments.dropFirst(arguments.first.map { !$0.hasPrefix("-") } == true ? 1 : 0)
        let hasValidationArgument = tokens.contains {
            $0 == galleryArgument || $0.hasPrefix("--context-panel-validation-")
        }
        guard hasValidationArgument else { return .normal }
        guard tokens.filter({ $0 == galleryArgument }).count == 1 else { return .invalid }

        var values: [String: String] = [:]
        let argumentTokens = Array(tokens)
        var index = 0
        while index < argumentTokens.count {
            let token = argumentTokens[index]
            if token == galleryArgument {
                index += 1
                continue
            }
            guard token.hasPrefix("--context-panel-validation-") else {
                index += 1
                continue
            }

            guard token == surfaceArgument || token == fixtureArgument || token == familyArgument,
                  index + 1 < argumentTokens.count
            else {
                return .invalid
            }

            let value = argumentTokens[index + 1]
            guard !value.isEmpty,
                  !value.hasPrefix("-"),
                  values[token] == nil
            else {
                return .invalid
            }
            values[token] = value
            index += 2
        }

        guard let rawSurface = values[surfaceArgument] else {
            return values.isEmpty ? .galleryIndex : .invalid
        }
        guard let surface = WatchValidationSurface(rawValue: rawSurface),
              let fixture = values[fixtureArgument]
        else {
            return .invalid
        }

        switch surface {
        case .app:
            guard values[familyArgument] == nil else { return .invalid }
            return switch fixture {
            case "healthy": .app(state: .healthy)
            case "dense-accounts": .app(state: .denseAccounts)
            default: .invalid
            }

        case .complication:
            guard let family = values[familyArgument] else { return .invalid }
            return switch (fixture, family) {
            case ("healthy", "circular"):
                .complication(state: .available, family: .circular)
            case ("reset-visible", "rectangular"):
                .complication(state: .close, family: .rectangular)
            default:
                .invalid
            }
        }
    }
}

public struct WatchValidationFixtureContext: Sendable {
    public let snapshot: WidgetSnapshot
    public let result: CompanionSyncLoadResult
    public let displayPreferences: WidgetDisplayPreferences
    public let presentationDate: Date

    public init(
        snapshot: WidgetSnapshot,
        result: CompanionSyncLoadResult,
        displayPreferences: WidgetDisplayPreferences,
        presentationDate: Date
    ) {
        self.snapshot = snapshot
        self.result = result
        self.displayPreferences = displayPreferences
        self.presentationDate = presentationDate
    }
}

public struct WatchValidationFixtureAdapter: Sendable {
    private let adapter = ValidationGalleryFixtureAdapter()

    public init() {}

    public func appContext(
        state: WatchValidationAppState,
        presentationDate: Date = ValidationFixtureCatalog.referencePresentationDate
    ) -> WatchValidationFixtureContext {
        let snapshot = switch state {
        case .providerAccess:
            adapter.providerAccessSnapshot(presentationDate: presentationDate)
        default:
            adapter.snapshot(
                fixtureID: fixtureID(for: state),
                presentationDate: presentationDate
            )
        }
        return context(snapshot: accountSnapshot(snapshot, now: presentationDate, showsProviderRunOut: state == .denseAccounts),
                       presentationDate: presentationDate)
    }

    public func complicationContext(
        state: WatchValidationComplicationState,
        presentationDate: Date = ValidationFixtureCatalog.referencePresentationDate
    ) -> WatchValidationFixtureContext {
        let snapshot = switch state {
        case .available:
            adapter.snapshot(fixtureID: .healthy, presentationDate: presentationDate)
        case .close:
            adapter.snapshot(fixtureID: .resetVisible, presentationDate: presentationDate)
        case .unknown:
            adapter.snapshot(fixtureID: .missing, presentationDate: presentationDate)
        case .providerAccess:
            adapter.providerAccessSnapshot(presentationDate: presentationDate)
        }
        return context(snapshot: accountSnapshot(snapshot, now: presentationDate), presentationDate: presentationDate)
    }

    /// Watch previews exercise the account path with the existing synthetic fixture identities.
    /// The catalog stays unchanged; older publishers without metadata still have a live fallback.
    private func accountSnapshot(_ snapshot: WidgetSnapshot, now: Date, showsProviderRunOut: Bool = false) -> WidgetSnapshot {
        let accounts = snapshot.accountOverview(now: now).accounts
        guard !accounts.isEmpty, !snapshot.limits.isEmpty else { return snapshot }
        var accountBurnRates = snapshot.accountBurnRates ?? [:]
        if showsProviderRunOut, let weekly = snapshot.limits.first(where: {
            $0.provider == .anthropic && $0.windowLabel == MainLimitWindow.weekly.displayName
        }) {
            accountBurnRates[weekly.accountID, default: [:]][weekly.id] = ObservedBurnRate(
                limitID: weekly.id, unitsPerHour: 2, observedDurationHours: 12, sampleCount: 4)
        }
        return WidgetSnapshot(
            state: snapshot.state, generatedAt: snapshot.generatedAt,
            limits: snapshot.limits, reports: snapshot.reports,
            promptCacheObservations: snapshot.promptCacheObservations,
            promptCacheWidgetState: snapshot.promptCacheWidgetState,
            observedBurnRates: snapshot.observedBurnRates,
            fastModeForecastSettings: snapshot.fastModeForecastSettings,
            status: snapshot.status, message: snapshot.message,
            refreshAttentionSummary: snapshot.refreshAttentionSummary,
            syncErrorMessage: snapshot.syncErrorMessage,
            accountDisplayMetadata: accounts.map(\.metadata),
            accountBurnRates: accountBurnRates
        )
    }

    private func context(
        snapshot: WidgetSnapshot,
        presentationDate: Date
    ) -> WatchValidationFixtureContext {
        let storedSnapshot = StoredUsageSnapshot(
            savedAt: snapshot.generatedAt,
            snapshot: snapshot.usageSnapshot,
            reports: snapshot.reports,
            promptCacheObservations: snapshot.promptCacheObservations
        )
        let document: CompanionSyncDocument? = switch snapshot.state {
        case .setupNeeded:
            nil
        case .ready, .stale, .failure:
            CompanionSyncDocument(
                storedSnapshot: storedSnapshot,
                publishedAt: presentationDate,
                widgetDisplayPreferences: adapter.displayPreferences,
                observedBurnRates: snapshot.observedBurnRates,
                fastModeForecastSettings: snapshot.fastModeForecastSettings
            )
        }
        return WatchValidationFixtureContext(
            snapshot: snapshot,
            result: CompanionSyncLoadResult(
                document: document,
                status: snapshot.status,
                errorMessage: snapshot.syncErrorMessage
            ),
            displayPreferences: adapter.displayPreferences,
            presentationDate: presentationDate
        )
    }

    private func fixtureID(for state: WatchValidationAppState) -> ValidationFixtureID {
        switch state {
        case .healthy: .healthy
        case .setupNeeded: .missing
        case .stale: .stale
        case .loading: .loading
        case .failure: .failed
        case .providerAccess: .healthy
        case .denseAccounts: .denseAccounts
        case .fitFallback: .fitFallback
        }
    }

}
