import ContextPanelCore
import ContextPanelCloudKitSync
@preconcurrency import AppKit
import Darwin
import Foundation
import WidgetKit

@main
struct ContextPanelRefreshAgent {
    static func main() async {
        let arguments = ProcessInfo.processInfo.arguments
        let utilityArguments = Array(arguments.dropFirst())
        let recognizedUtilityArguments = utilityArguments.filter {
            [
                "--clear-provider-credentials",
                "--clear-webhook-credentials",
                "--provider-credentials-present",
                "--webhook-credentials-present",
                "--bookmark-access-summary",
                GoogleAntigravityUsageBridge.ingestArgument,
            ].contains($0)
        }
        if !recognizedUtilityArguments.isEmpty {
            guard utilityArguments.count == 1, let utilityArgument = recognizedUtilityArguments.first else {
                fputs("ContextPanelRefreshAgent: invalid utility arguments\n", stderr)
                Foundation.exit(64)
            }
            switch utilityArgument {
            case "--clear-provider-credentials":
                clearProviderCredentials()
            case "--clear-webhook-credentials":
                clearWebhookCredentials()
            case "--provider-credentials-present":
                checkProviderCredentials()
            case "--webhook-credentials-present":
                checkWebhookCredentials()
            case "--bookmark-access-summary":
                printBookmarkAccessSummary()
            case GoogleAntigravityUsageBridge.ingestArgument:
                await ingestAntigravityUsage()
                Foundation.exit(0)
            default:
                Foundation.exit(64)
            }
        }

        guard utilityArguments.isEmpty || utilityArguments == ["--refresh-once"] else {
            fputs("ContextPanelRefreshAgent: invalid arguments\n", stderr)
            Foundation.exit(64)
        }
        let runner = SnapshotRefreshRunner(service: .appDefault(
            companionRemoteStore: CompanionCloudKitSyncStoreFactory.make(),
            renewsStaleBookmarks: false,
            authFileAccessRenewal: { [renewal = SignInFileAccessRenewal()] unreadable in
                await renewal.renew(unreadableAccountIDs: unreadable)
            },
            snapshotDidChange: {
                WidgetCenter.shared.reloadTimelines(ofKind: ContextPanelWidgetIdentity.kind)
                notifyContextPanelWidgetSnapshotUpdated()
            }
        ))
        let warningService = LimitWarningNotificationService.appDefault(refreshService: runner.service)
        let diagnosticsStore = RefreshDiagnosticsStateStore(
            stateURL: ContextPanelLocations.refreshDiagnosticsStateURL(appGroupID: ContextPanelLocations.appGroupID)
        )
        let settingsStore = BackgroundRefreshSettingsStore(
            settingsURL: ContextPanelLocations.backgroundRefreshSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
        )
        let agentBundleVersion = Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String
        if arguments.contains("--refresh-once") {
            let startedAt = Date()
            let runID = recordRefreshStarted(
                diagnosticsStore,
                source: .refreshAgent,
                startedAt: startedAt,
                agentBundleVersion: agentBundleVersion
            )
            do {
                let decision = try await runner.refresh()
                recordRefreshFinished(diagnosticsStore, runID: runID, decision: decision, finishedAt: Date())
                if decision.wasRefreshed {
                    await warningService.notifyIfNeeded(decision: decision)
                }
            } catch {
                recordRefreshFailed(diagnosticsStore, runID: runID, finishedAt: Date(), error: error)
                fputs("ContextPanelRefreshAgent: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            }
            Foundation.exit(0)
        }

        let installationWatch = RefreshAgentInstallationWatch.appDefault(executablePath: Bundle.main.executablePath)
        while !Task.isCancelled {
            let wallStartedAt = Date()
            let settings = settingsStore.load()
            guard settings.isEnabled else { return }
            let runID = recordRefreshStarted(
                diagnosticsStore,
                source: .refreshAgent,
                startedAt: wallStartedAt,
                intervalSeconds: settings.intervalSeconds,
                agentBundleVersion: agentBundleVersion
            )

            do {
                let decision = try await runner.refreshIfNeeded()
                recordRefreshFinished(diagnosticsStore, runID: runID, decision: decision, finishedAt: Date())
                if decision.wasRefreshed {
                    await warningService.notifyIfNeeded(decision: decision)
                }
            } catch {
                recordRefreshFailed(diagnosticsStore, runID: runID, finishedAt: Date(), error: error)
                fputs("ContextPanelRefreshAgent: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            }

            do {
                let sleepInterval = SnapshotRefreshRunner.nextRefreshCheckInterval(
                    normalInterval: TimeInterval(settings.intervalSeconds),
                    nextCheckDate: runner.nextRefreshCheckDate(now: Date()),
                    startedAt: wallStartedAt,
                    finishedAt: Date()
                )
                if try await installationWatch.sleepUntilNextRefresh(seconds: sleepInterval) {
                    fputs("ContextPanelRefreshAgent: app was updated; exiting so launchd starts the installed helper\n", stderr)
                    Foundation.exit(RefreshAgentInstallationWatch.replacedInstallationExitCode)
                }
            } catch {
                return
            }
        }
    }

    private static func printBookmarkAccessSummary() {
        let summary = SecureFileBookmarkStore(
            storeURL: ContextPanelLocations.bookmarkStoreURL(),
            renewsStaleBookmarks: false
        ).accessSummary()
        let storeState = summary.storeExists
            ? (summary.storeReadable ? "readable" : "invalid")
            : "absent"
        print(
            "bookmarks store=\(storeState) total=\(summary.total) current=\(summary.current) " +
                "legacy=\(summary.legacyAppScoped) document-scoped=\(summary.documentScoped) " +
                "invalid=\(summary.invalid) resolvable=\(summary.resolvable)"
        )
        Foundation.exit(summary.storeReadable && summary.invalid == 0 ? 0 : 2)
    }

    private static func recordRefreshStarted(
        _ store: RefreshDiagnosticsStateStore,
        source: RefreshDiagnosticsSource,
        startedAt: Date,
        intervalSeconds: Int? = nil,
        agentBundleVersion: String? = nil
    ) -> String {
        let runID = UUID().uuidString
        try? store.update { state in
            state.recordRunStarted(
                id: runID,
                source: source,
                at: startedAt,
                intervalSeconds: intervalSeconds,
                agentBundleVersion: agentBundleVersion
            )
        }
        return runID
    }

    private static func ingestAntigravityUsage() async {
        defer { print("{}") }
        guard let snapshotURL = ContextPanelLocations.googleAntigravityUsageSnapshotURL() else {
            fputs("ContextPanelRefreshAgent: Google storage is unavailable\n", stderr)
            return
        }
        var readingWasSaved = false
        do {
            let data = try boundedStandardInput(maximumBytes: GoogleAntigravityUsageBridge.maximumInputBytes, timeout: 40)
            let result = try GoogleAntigravityUsageBridge.ingest(
                data: data,
                store: GoogleAntigravityUsageSnapshotStore(snapshotURL: snapshotURL)
            )
            if case .saved(let snapshot) = result {
                readingWasSaved = true
                let accountStore = AccountConfigurationStore(
                    configurationURL: ContextPanelLocations.accountConfigurationURL(),
                    fallbackConfigurationURL: ContextPanelLocations.legacyAccountConfigurationURL()
                )
                guard FileManager.default.fileExists(atPath: accountStore.configurationURL.path)
                    || accountStore.fallbackConfigurationURL.map({ FileManager.default.fileExists(atPath: $0.path) }) == true
                else { return }
                let configuration = accountStore.load(now: snapshot.observedAt)
                guard configuration.status == .healthy else { throw GoogleAntigravityUsageBridgeError.publicationUnavailable }
                let runner = SnapshotRefreshRunner(service: .appDefault(
                    companionRemoteStore: CompanionCloudKitSyncStoreFactory.make(),
                    renewsStaleBookmarks: false,
                    snapshotDidChange: {
                        WidgetCenter.shared.reloadTimelines(ofKind: ContextPanelWidgetIdentity.kind)
                        notifyContextPanelWidgetSnapshotUpdated()
                    }
                ))
                if let decision = try await GoogleAntigravityUsageBridge.publish(
                    store: GoogleAntigravityUsageSnapshotStore(snapshotURL: snapshotURL),
                    configuration: configuration.document,
                    runner: runner
                ) {
                    await LimitWarningNotificationService.appDefault(refreshService: runner.service).notifyIfNeeded(decision: decision)
                }
            }
        } catch {
            let message = readingWasSaved
                ? "ContextPanelRefreshAgent: Google reading saved; publication did not finish\n"
                : "ContextPanelRefreshAgent: Google usage could not be imported; the last saved reading is preserved\n"
            fputs(message, stderr)
        }
    }

    private static func boundedStandardInput(
        maximumBytes: Int,
        timeout: TimeInterval = 2
    ) throws -> Data {
        let descriptor = STDIN_FILENO
        let originalFlags = fcntl(descriptor, F_GETFL)
        guard originalFlags >= 0,
              fcntl(descriptor, F_SETFL, originalFlags | O_NONBLOCK) == 0
        else {
            throw POSIXError(.EIO)
        }
        defer { _ = fcntl(descriptor, F_SETFL, originalFlags) }

        let deadline = Date().addingTimeInterval(timeout)
        var data = Data()
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let remainingMilliseconds = max(Int(deadline.timeIntervalSinceNow * 1_000), 0)
            guard remainingMilliseconds > 0 else {
                throw POSIXError(.ETIMEDOUT)
            }
            let pollResult = Darwin.poll(&pollDescriptor, 1, Int32(min(remainingMilliseconds, Int(Int32.max))))
            if pollResult == 0 {
                throw POSIXError(.ETIMEDOUT)
            }
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }

            var buffer = [UInt8](repeating: 0, count: min(8_192, remaining))
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 {
                return data
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        throw GoogleAntigravityUsageBridgeError.oversizedInput
    }

    private static func notifyContextPanelWidgetSnapshotUpdated() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(ContextPanelWidgetRefreshWakeup.distributedNotificationName),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private static func recordRefreshFinished(
        _ store: RefreshDiagnosticsStateStore,
        runID: String,
        decision: SnapshotRefreshRunDecision,
        finishedAt: Date
    ) {
        try? store.update { state in
            state.recordRunFinished(
                id: runID,
                decision: decision.diagnosticsDecision,
                finishedAt: finishedAt,
                reportCount: decision.diagnosticsReportCount,
                failureCount: decision.diagnosticsFailureCount,
                limitCount: decision.diagnosticsLimitCount,
                savedSnapshotAt: decision.diagnosticsSavedSnapshotAt
            )
        }
    }

    private static func recordRefreshFailed(
        _ store: RefreshDiagnosticsStateStore,
        runID: String,
        finishedAt: Date,
        error: Error
    ) {
        try? store.update { state in
            state.recordRunFinished(
                id: runID,
                decision: .failed,
                finishedAt: finishedAt,
                errorMessage: error.localizedDescription
            )
        }
    }

    private static func clearProviderCredentials() -> Never {
        do {
            try ProviderCredentialStore().deleteAll()
            print("Context Panel provider credentials cleared")
            Foundation.exit(0)
        } catch {
            fputs("ContextPanelRefreshAgent: provider credential cleanup failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func checkProviderCredentials() -> Never {
        do {
            if try ProviderCredentialStore().containsAny() {
                print("Context Panel provider credentials are present")
                Foundation.exit(10)
            }
            print("Context Panel provider credentials are absent")
            Foundation.exit(0)
        } catch {
            fputs("ContextPanelRefreshAgent: provider credential check failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func clearWebhookCredentials() -> Never {
        do {
            try LimitWarningWebhookSecretStore().deleteWebhookURL()
            print("Context Panel webhook credentials cleared")
            Foundation.exit(0)
        } catch {
            fputs("ContextPanelRefreshAgent: webhook credential cleanup failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func checkWebhookCredentials() -> Never {
        do {
            if try LimitWarningWebhookSecretStore().loadWebhookURL() != nil {
                print("Context Panel webhook credentials are present")
                Foundation.exit(10)
            }
            print("Context Panel webhook credentials are absent")
            Foundation.exit(0)
        } catch {
            fputs("ContextPanelRefreshAgent: webhook credential check failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            Foundation.exit(1)
        }
    }

}

private struct LimitWarningNotificationService {
    let settingsStore: LimitWarningSettingsStore
    let stateStore: LimitWarningStateStore
    let pendingNotificationStore: LimitWarningPendingNotificationStore
    let webhookService: LimitWarningWebhookDeliveryService
    let diagnosticsStore: RefreshDiagnosticsStateStore
    /// Reads saved inputs for banked-reset advice (#1079); nil sends limit warnings only.
    let refreshService: SnapshotRefreshService?

    static func appDefault(refreshService: SnapshotRefreshService? = nil) -> LimitWarningNotificationService {
        LimitWarningNotificationService(
            settingsStore: LimitWarningSettingsStore(
                settingsURL: ContextPanelLocations.limitWarningSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
            ),
            stateStore: LimitWarningStateStore(
                stateURL: ContextPanelLocations.limitWarningStateURL(appGroupID: ContextPanelLocations.appGroupID)
            ),
            pendingNotificationStore: LimitWarningPendingNotificationStore(
                queueURL: ContextPanelLocations.limitWarningPendingNotificationsURL(appGroupID: ContextPanelLocations.appGroupID)
            ),
            webhookService: .appDefault(),
            diagnosticsStore: RefreshDiagnosticsStateStore(
                stateURL: ContextPanelLocations.refreshDiagnosticsStateURL(appGroupID: ContextPanelLocations.appGroupID)
            ),
            refreshService: refreshService
        )
    }

    func notifyIfNeeded(decision: SnapshotRefreshRunDecision) async {
        let webhookResults = await webhookService.deliverIfNeeded(decision: decision)
        recordWebhookDiagnostics(webhookResults, attemptedAt: Date())
        guard case let .refreshed(outcome) = decision else { return }
        let settings = settingsStore.load()
        let state = stateStore.load()
        let warningSnapshot = LimitWarningSnapshotResolver.effectiveSnapshot(
            transientSnapshot: outcome.refreshResult.snapshot,
            persistedSnapshot: loadPersistedSnapshot()
        )
        let presentationSnapshot = warningSnapshot.presented(at: outcome.savedAt)
        let resetNotices = refreshService?.savedResetNotices(now: outcome.savedAt) ?? []
        prunePendingNotifications(keeping: LimitWarningEvaluator.laneIDs(snapshot: presentationSnapshot, resetNotices: resetNotices))
        let result = LimitWarningEvaluator.evaluate(
            settings: settings,
            state: state,
            snapshot: presentationSnapshot,
            now: outcome.savedAt,
            resetNotices: resetNotices
        )
        recordAlertEvaluation(at: outcome.savedAt, eventCount: result.events.count)
        let commitPlan = LimitWarningNotificationCommitPlan(
            currentState: state,
            targetState: result.state,
            snapshot: presentationSnapshot,
            settings: settings,
            resetNotices: resetNotices
        )
        guard commitPlan.hasPendingChanges else {
            return
        }
        if commitPlan.hasPersistedStateChanges {
            do {
                try stateStore.save(commitPlan.persistedState)
            } catch {
                fputs("ContextPanelRefreshAgent: limit warning state save failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
            }
        }
        if result.events.isEmpty {
            return
        }

        do {
            let notifications = result.events.map { event in
                LimitWarningPendingNotification(event: event, queuedAt: outcome.savedAt, playsSound: settings.playsSound)
            }
            try pendingNotificationStore.append(notifications)
            recordLocalNotificationDiagnostics(
                attemptedAt: outcome.savedAt,
                succeededAt: nil,
                eventCount: notifications.count,
                errorMessage: nil
            )
            await wakeMainAppForPendingNotifications()
        } catch {
            recordLocalNotificationDiagnostics(
                attemptedAt: outcome.savedAt,
                succeededAt: nil,
                eventCount: result.events.count,
                errorMessage: error.localizedDescription
            )
            fputs("ContextPanelRefreshAgent: limit warning queue failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
        }
    }

    private func recordAlertEvaluation(at evaluatedAt: Date, eventCount: Int) {
        try? diagnosticsStore.update { state in
            state.recordAlertEvaluation(at: evaluatedAt, eventCount: eventCount)
        }
    }

    private func prunePendingNotifications(keeping laneIDs: Set<String>) {
        do {
            var queue = pendingNotificationStore.load()
            let previousCount = queue.notifications.count
            queue.removeNotifications(forMissing: laneIDs)
            guard queue.notifications.count != previousCount else { return }
            try pendingNotificationStore.save(queue)
        } catch {
            fputs("ContextPanelRefreshAgent: limit warning queue pruning failed: \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
        }
    }

    private func recordWebhookDiagnostics(_ results: [LimitWarningWebhookDeliveryResult], attemptedAt: Date) {
        guard let summary = LimitWarningWebhookDeliverySummary(results: results) else { return }
        try? diagnosticsStore.update { state in
            state.recordAlert(RefreshDiagnosticsAlertRecord(
                channel: .webhook,
                attemptedAt: attemptedAt,
                succeededAt: summary.succeeded ? attemptedAt : nil,
                eventCount: summary.eventCount,
                lastHTTPStatus: summary.lastHTTPStatus,
                errorMessage: summary.errorMessage
            ))
        }
    }

    private func recordLocalNotificationDiagnostics(
        attemptedAt: Date,
        succeededAt: Date?,
        eventCount: Int,
        errorMessage: String?
    ) {
        try? diagnosticsStore.update { state in
            state.recordAlert(RefreshDiagnosticsAlertRecord(
                channel: .localNotification,
                attemptedAt: attemptedAt,
                succeededAt: succeededAt,
                eventCount: eventCount,
                errorMessage: errorMessage
            ))
        }
    }

    private func wakeMainAppForPendingNotifications() async {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(LimitWarningNotificationWakeup.distributedNotificationName),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        await ContextPanelMainApp.launchHidden(purpose: "pending limit warnings")
    }

    private func loadPersistedSnapshot() -> StoredUsageSnapshot? {
        JSONSnapshotStore(
            rootDirectory: ContextPanelLocations.snapshotDirectory(appGroupID: ContextPanelLocations.appGroupID)
        ).loadCurrent().snapshot
    }
}

private extension SnapshotRefreshRunDecision {
    var wasRefreshed: Bool {
        if case .refreshed = self { return true }
        return false
    }
}

/// The agent cannot re-save a bookmark once Codex replaces a renewed `auth.json` (#1214); the app can. Before a
/// refresh reads usage, ask the app to renew access to the files that failed, so the renewal is used at once.
/// A set that already failed after a wake is not retried, so a broken setup does not relaunch a quit app each run.
private actor SignInFileAccessRenewal {
    private var lastUnrecovered: Set<String> = []

    func renew(unreadableAccountIDs: Set<String>) async -> Bool {
        defer { lastUnrecovered = unreadableAccountIDs }
        guard !unreadableAccountIDs.isEmpty, unreadableAccountIDs != lastUnrecovered else { return false }
        if ContextPanelMainApp.isRunning {
            // The app renews sign-in file access whenever the snapshot-updated notification arrives.
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name(ContextPanelWidgetRefreshWakeup.distributedNotificationName),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        } else {
            // The app renews sign-in file access at launch.
            await ContextPanelMainApp.launchHidden(purpose: "renewed sign-in files")
        }
        return true
    }
}

private enum ContextPanelMainApp {
    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: ContextPanelLocations.appBundleID).isEmpty
    }

    static func launchHidden(purpose: String) async {
        guard let appURL = containingMainAppURL() ?? canonicalInstalledMainAppURL() else {
            fputs("ContextPanelRefreshAgent: Context Panel app could not be located for \(purpose)\n", stderr)
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
                if let error {
                    fputs("ContextPanelRefreshAgent: Context Panel app launch failed for \(purpose): \(ConnectorRedactor.safeErrorDescription(error))\n", stderr)
                }
                continuation.resume()
            }
        }
    }

    private static func containingMainAppURL() -> URL? {
        let appURL = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return isContextPanelApp(at: appURL) ? appURL : nil
    }

    private static func canonicalInstalledMainAppURL() -> URL? {
        let appURL = URL(fileURLWithPath: "/Applications/Context Panel.app", isDirectory: true)
        return isContextPanelApp(at: appURL) ? appURL : nil
    }

    private static func isContextPanelApp(at url: URL) -> Bool {
        guard url.lastPathComponent == "Context Panel.app" else { return false }
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return Bundle(url: url)?.bundleIdentifier == ContextPanelLocations.appBundleID
    }
}
