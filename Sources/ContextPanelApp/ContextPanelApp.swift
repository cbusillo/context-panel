import ContextPanelCore
import ContextPanelCloudKitSync
import ContextPanelSettingsUI
import ContextPanelWidgetUI
import ContextPanelValidationGalleryUI
import AppKit
import CloudKit
import Combine
import os
import ServiceManagement
import SwiftUI
@preconcurrency import UserNotifications
import WidgetKit

private let contextPanelLogger = Logger(subsystem: "com.shinycomputers.contextpanel", category: "app")

private func reloadContextPanelWidgetTimeline() {
    WidgetCenter.shared.reloadTimelines(ofKind: ContextPanelWidgetIdentity.kind)
}

public enum ContextPanelEntryPoint {
    @MainActor
    public static func main() {
        if let result = accountSnapshotResult(arguments: Array(CommandLine.arguments.dropFirst())) {
            FileHandle.standardOutput.write(result.standardOutput)
            FileHandle.standardError.write(result.standardError)
            exit(result.exitCode)
        }
        if let result = recordLaunchResult(arguments: Array(CommandLine.arguments.dropFirst()), input: {
            try LaunchReceiptCommand.readInput()
        }) {
            FileHandle.standardOutput.write(result.standardOutput)
            FileHandle.standardError.write(result.standardError)
            exit(result.exitCode)
        }
        if CommandLine.arguments.dropFirst().first == "--refresh-now" {
            Task {
                guard let result = await refreshNowResult(arguments: Array(CommandLine.arguments.dropFirst())) else {
                    exit(64)
                }
                FileHandle.standardOutput.write(result.standardOutput)
                FileHandle.standardError.write(result.standardError)
                exit(result.exitCode)
            }
            dispatchMain()
        }
        if CommandLine.arguments.dropFirst().first == "--claude-profile-shape" {
            Task {
                guard let result = await profileShapeResult(arguments: Array(CommandLine.arguments.dropFirst())) else { exit(64) }
                FileHandle.standardOutput.write(result.standardOutput)
                FileHandle.standardError.write(result.standardError)
                exit(result.exitCode)
            }
            dispatchMain()
        }
        ContextPanelApp.main()
    }

    /// Dispatch before SwiftUI constructs the delegate, model, or any services.
    static func accountSnapshotResult(arguments: [String], now: Date = Date()) -> AgentAccountSnapshotCommand.Result? {
        guard arguments.first == "--account-snapshot" else { return nil }
        return AgentAccountSnapshotCommand.run(arguments: Array(arguments.dropFirst()), now: now)
    }

    /// Writes into the App Group store only; it takes no storage-root override.
    static func recordLaunchResult(arguments: [String], input: () throws -> Data, now: Date = Date(),
                                   rootDirectory: URL = AgentAccountSnapshotCommand.defaultStorageRoot()) -> LaunchReceiptCommand.Result? {
        guard arguments.first == "--record-launch" else { return nil }
        return LaunchReceiptCommand.run(arguments: Array(arguments.dropFirst()), input: input,
            rootDirectory: rootDirectory, now: now)
    }

    static func profileShapeResult(arguments: [String]) async -> ClaudeOAuthProfileQualificationCommand.Result? {
        guard arguments.first == "--claude-profile-shape" else { return nil }
        return await ClaudeOAuthProfileQualificationCommand.run(arguments: Array(arguments.dropFirst()))
    }

    static func refreshNowResult(arguments: [String]) async -> AgentRefreshCommand.Result? {
        guard arguments.first == "--refresh-now" else { return nil }
        return await AgentRefreshCommand.run(arguments: Array(arguments.dropFirst()), refresh: { now in
            let runner = SnapshotRefreshRunner(service: .appDefault(
                companionRemoteStore: CompanionCloudKitSyncStoreFactory.make(),
                renewsStaleBookmarks: false,
                snapshotDidChange: {
                    reloadContextPanelWidgetTimeline()
                    DistributedNotificationCenter.default().postNotificationName(
                        Notification.Name(ContextPanelWidgetRefreshWakeup.distributedNotificationName),
                        object: nil, userInfo: nil, deliverImmediately: true
                    )
                }
            ))
            return try await runner.refresh(now: now)
        })
    }
}

struct ContextPanelApp: App {
    @NSApplicationDelegateAdaptor(ContextPanelAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Context Panel", id: "main") {
            AppRoot(model: appDelegate.model)
                .frame(minWidth: 1080, idealWidth: 1080, minHeight: 720, idealHeight: 720)
                .onOpenURL { url in
                    appDelegate.handleExternalURL(url, source: "SwiftUI")
                }
                .handlesExternalEvents(preferring: ["overview", "reconnect"], allowing: ["overview", "reconnect"])
        }
        .defaultSize(width: 1080, height: 720)
        .handlesExternalEvents(matching: ["overview", "reconnect"])
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appDelegate.presentSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

struct SettingsNavigationRequest: Equatable {
    enum Destination: Equatable {
        case accounts
        case cacheStats
        case validationGallery(ValidationGalleryRoute)
    }

    let id = UUID()
    let destination: Destination?
}

@MainActor
final class SettingsNavigationModel: ObservableObject {
    @Published private(set) var request: SettingsNavigationRequest?

    func focus(_ destination: SettingsNavigationRequest.Destination) {
        request = SettingsNavigationRequest(destination: destination)
    }

    func clear() {
        request = SettingsNavigationRequest(destination: nil)
    }

    func clearIfIdle() {
        guard request == nil else { return }
        clear()
    }

    func consumeRequest() -> SettingsNavigationRequest? {
        defer { request = nil }
        return request
    }
}

@MainActor
final class ContextPanelAppDelegate: NSObject, NSApplicationDelegate {
    private static let widgetTimelineRecoveryThrottle: TimeInterval = 30

    let model = ContextPanelAppModel()
    let settingsNavigation = SettingsNavigationModel()
    private var settingsWindow: NSWindow?
    private var pendingLimitWarningObserver: NSObjectProtocol?
    private var widgetSnapshotUpdateObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screensDidWakeObserver: NSObjectProtocol?
    private var becomeActiveObserver: NSObjectProtocol?
    private var refreshAgentHealthTimer: Timer?
    private var lastWidgetTimelineRecoveryAt: Date?
    private let backgroundRefreshSettingsStore = BackgroundRefreshSettingsStore(
        settingsURL: ContextPanelLocations.backgroundRefreshSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        if handleCommandLineUtilityMode() {
            return
        }
        registerOpenURLAppleEventHandler()
        registerPendingLimitWarningObserver()
        registerWidgetSnapshotUpdateObserver()
        model.renewSignInFileAccess()
        registerWidgetTimelineRecoveryObservers()
        reconcileRefreshAgentRegistration()
        let healthTimer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                RefreshAgentRegistration.checkHealth(settingsStore: self.backgroundRefreshSettingsStore) { [weak self] diagnostic in
                    self?.model.updateBackgroundRefreshDiagnostic(diagnostic)
                }
            }
        }
        RunLoop.main.add(healthTimer, forMode: .common)
        refreshAgentHealthTimer = healthTimer
        model.loadSnapshot()
        Task { await model.deliverPendingLimitWarnings() }
        reloadContextPanelWidgetTimeline()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let pendingLimitWarningObserver {
            DistributedNotificationCenter.default().removeObserver(pendingLimitWarningObserver)
        }
        if let widgetSnapshotUpdateObserver {
            DistributedNotificationCenter.default().removeObserver(widgetSnapshotUpdateObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let screensDidWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(screensDidWakeObserver)
        }
        if let becomeActiveObserver {
            NotificationCenter.default.removeObserver(becomeActiveObserver)
        }
        RefreshAgentRegistration.cancelPendingRepair()
        refreshAgentHealthTimer?.invalidate()
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    private func registerOpenURLAppleEventHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleOpenURLAppleEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleOpenURLAppleEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: urlString)
        else {
            contextPanelLogger.error("open URL AppleEvent ignored because URL was missing or invalid")
            return
        }

        handleExternalURL(url, source: "AppleEvent")
    }

    private func registerPendingLimitWarningObserver() {
        pendingLimitWarningObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(LimitWarningNotificationWakeup.distributedNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.model.deliverPendingLimitWarnings() }
        }
    }

    private func registerWidgetSnapshotUpdateObserver() {
        widgetSnapshotUpdateObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(ContextPanelWidgetRefreshWakeup.distributedNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.model.renewSignInFileAccess()
                self?.model.loadSnapshot(reloadWidgetTimelines: false)
            }
        }
    }

    private func registerWidgetTimelineRecoveryObservers() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recoverWidgetTimelineAfterWakeOrActivation()
            }
        }
        screensDidWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recoverWidgetTimelineAfterWakeOrActivation()
            }
        }
        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recoverWidgetTimelineAfterWakeOrActivation()
            }
        }
    }

    private func recoverWidgetTimelineAfterWakeOrActivation() {
        let now = Date()
        if let lastWidgetTimelineRecoveryAt,
           now.timeIntervalSince(lastWidgetTimelineRecoveryAt) < Self.widgetTimelineRecoveryThrottle {
            return
        }
        lastWidgetTimelineRecoveryAt = now
        model.loadSnapshot(reloadWidgetTimelines: false)
        reloadContextPanelWidgetTimeline()
    }

    private func handleCommandLineUtilityMode() -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--refresh-local-connectors") {
            Task {
                await model.refreshLocalConnectors()
                await MainActor.run {
                    NSApp.terminate(nil)
                }
            }
            return true
        }
        guard arguments.contains("--unregister-refresh-agent") else { return false }

        let service = SMAppService.loginItem(identifier: ContextPanelLocations.refreshAgentBundleID)
        do {
            try service.unregister()
            RefreshAgentRegistration.clearPersistedState()
        } catch {
            model.setError("Background refresh could not be disabled: \(error.localizedDescription)")
        }
        NSApp.terminate(nil)
        return true
    }

    private func reconcileRefreshAgentRegistration() {
        let settings = backgroundRefreshSettingsStore.load()
        do {
            try RefreshAgentRegistration.reconcile(settings: settings)
        } catch {
            model.setError("Background refresh could not be updated: \(error.localizedDescription)")
        }
        RefreshAgentRegistration.repairIfEnabledAgentDoesNotLaunch(
            settingsStore: backgroundRefreshSettingsStore
        ) { [weak self] diagnostic in
            self?.model.updateBackgroundRefreshDiagnostic(diagnostic)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let window = Self.mainWindow(), flag {
            presentMainWindow(window)
            return false
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            handleExternalURL(url, source: "NSApplication")
        }
    }

    func handleExternalURL(_ url: URL, source: String) {
        contextPanelLogger.info(
            "open URL received source=\(source, privacy: .public) scheme=\(url.scheme ?? "none", privacy: .public) path=\(url.path, privacy: .public)"
        )
        model.handleOpenURL(url)
        presentWindow(for: url)
    }

    func presentMainWindowWhenAvailable(retriesRemaining: Int = 40) {
        if let window = Self.mainWindow() {
            presentMainWindow(window)
            return
        }

        guard retriesRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.presentMainWindowWhenAvailable(retriesRemaining: retriesRemaining - 1)
        }
    }

    private func presentMainWindow(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func presentSettingsWindow(destination: SettingsNavigationRequest.Destination? = nil) {
        NSApp.activate(ignoringOtherApps: true)

        if let destination {
            settingsNavigation.focus(destination)
        } else {
            settingsNavigation.clearIfIdle()
        }

        if let window = settingsWindow {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingController = NSHostingController(
            rootView: SettingsPane(appModel: model, navigation: settingsNavigation)
                .frame(minWidth: 720, minHeight: 600)
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Context Panel Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = NSSize(width: 720, height: 600)
        window.setContentSize(NSSize(width: 720, height: 700))
        window.isReleasedWhenClosed = false
        window.center()
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    static func mainWindow() -> NSWindow? {
        NSApp.windows.first { window in
            window.title == "Context Panel" && window.isVisible && !window.isMiniaturized
        } ?? NSApp.windows.first { window in
            window.title == "Context Panel" && !window.isMiniaturized
        } ?? NSApp.windows.first { window in
            window.title == "Context Panel"
        }
    }

    func presentWindow(for url: URL) {
        if url.host?.lowercased() == "settings" || ValidationGalleryRoute(url: url) != nil {
            presentSettingsWindow(destination: settingsDestination(for: url))
        } else {
            presentMainWindowWhenAvailable()
        }
    }

    private func settingsDestination(for url: URL) -> SettingsNavigationRequest.Destination? {
        if let galleryRoute = ValidationGalleryRoute(url: url) {
            return .validationGallery(galleryRoute)
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        if path == "cache-stats" {
            return .cacheStats
        }
        return nil
    }
}

enum AppNavigationSelection: Hashable {
    case overview
    case deadlines
    case reconnect
    case provider(Provider)
    case providerAccount(Provider, String)
    case mainLimit(MainLimitSummary.ID)

    func retainingAvailableLimit(in snapshot: UsageSnapshot) -> Self {
        guard case .mainLimit(let id) = self else { return self }
        return snapshot.mainLimitSummaries.contains(where: { $0.id == id }) ? self : .overview
    }

    func sidebarSelection(in snapshot: UsageSnapshot) -> Self {
        guard case .mainLimit(let id) = self else { return self }
        return snapshot.mainLimitSummaries.first(where: { $0.id == id }).map { .provider($0.provider) } ?? .overview
    }
}

struct AppRoot: View {
    @ObservedObject var model: ContextPanelAppModel
    @State private var selection: AppNavigationSelection? = .overview

    private var snapshot: UsageSnapshot {
        model.currentSnapshot
    }

    var body: some View {
        AppLayout(model: model, snapshot: snapshot, selection: $selection) {
            MainContent(model: model, snapshot: snapshot, selection: selection ?? .overview, openLimit: { selection = .mainLimit($0) })
                .frame(minWidth: 760)
        }
        .onReceive(model.$navigationRequest.compactMap { $0 }) { request in
            selection = request
            model.clearNavigationRequest()
        }
        .onChange(of: snapshot.mainLimitSummaries.map(\.id)) { _, _ in
            selection = selection?.retainingAvailableLimit(in: snapshot)
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            model.invalidateSharedAccounts()
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            model.loadSnapshot(reloadWidgetTimelines: false)
        }
    }
}

private struct AppLayout<Detail: View>: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    @Binding var selection: AppNavigationSelection?
    var fixedPresentationDate: Date? = nil
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HStack(spacing: 0) {
            AccountsSidebar(model: model, snapshot: snapshot, selection: $selection,
                fixedPresentationDate: fixedPresentationDate)
                .frame(width: 240)
            Divider()
            detail()
        }
        .tint(CPTheme.accent)
    }
}

private enum SettingsTab: CaseIterable, Identifiable {
    case accounts, updates, alerts, display
    var id: Self { self }
    var title: String {
        switch self {
        case .accounts: AccountTerms.accounts
        case .updates: AccountTerms.updates
        case .alerts: AccountTerms.alerts
        case .display: AccountTerms.display
        }
    }
}
private enum SettingsNameField: Hashable {
    case account(String)
    case alias(String, String)
}

private extension SettingsPane {
    /// The day each provider's usage credits expire, entered once because the provider doesn't report it (#1099).
    @ViewBuilder var usageCreditExpirySection: some View {
        let providers = Provider.allCases.filter { provider in
            provider != .grok && (appModel.storedSnapshot?.reports.contains { $0.provider == provider && $0.usageCredits?.balance != nil } ?? false)
        }
        if !providers.isEmpty { Section("Usage credits") {
            ForEach(providers) { provider in
                let entered = model.usageCreditExpiries[provider]
                HStack {
                    Toggle("\(provider.accountDisplayName) usage credits expire", isOn: Binding(
                        get: { entered != nil },
                        set: { model.setUsageCreditExpiry(provider, $0 ? Date() : nil); appModel.loadSnapshot(reloadWidgetTimelines: false) }
                    ))
                    .toggleStyle(.checkbox)
                    if let entered {
                        DatePicker("Expiry day", selection: Binding(
                            get: { entered },
                            set: { model.setUsageCreditExpiry(provider, $0); appModel.loadSnapshot(reloadWidgetTimelines: false) }
                        ), displayedComponents: .date)
                        .labelsHidden()
                    }
                }
            }
            Text("OpenAI doesn't say when these credits expire. Enter the date if you know it.")
                .font(.caption).foregroundStyle(CPTheme.secondaryText)
        } }
    }
}

struct SettingsPane: View {
    @ObservedObject var appModel: ContextPanelAppModel
    @ObservedObject var navigation: SettingsNavigationModel
    @StateObject private var model = SettingsPaneModel()
    @State private var focusedDestination: SettingsNavigationRequest.Destination?
    @State private var galleryRoute: ValidationGalleryRoute?
    @State private var authPathDrafts: [String: String] = [:]
    @State private var tab: SettingsTab = .accounts
    @State private var nameDrafts: [SettingsNameField: String] = [:]
    @FocusState private var focusedName: SettingsNameField?
    @State private var nameInputError: String?
    @State private var showsAddAccount = false
    @State private var grokKeyAccount: LocalProviderAccountConfiguration?
    @State private var pendingRemovalID: String?
    @State private var widgetPreviewSnapshot: WidgetSnapshot?
    @State private var widgetPreviewTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            Picker(AccountTerms.settings, selection: $tab) {
                ForEach(SettingsTab.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).padding(16)
            Form {
            if tab == .display && focusedDestination == .cacheStats {
                cacheStatsSetupSection
            }

            if tab == .accounts {
            if let nameInputError { Text(nameInputError).foregroundStyle(.red) }
            Section(AccountTerms.accounts) {
                ForEach(model.settingsAccounts) { account in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            ProviderBadge(provider: account.provider)
                            TextField(account.provider == .anthropic ? "Uses your Claude login" : "Local account name", text: nameBinding(.account(account.id)))
                                .labelsHidden().accessibilityLabel("Local account name")
                                .focused($focusedName, equals: .account(account.id))
                                .onSubmit { commitName(.account(account.id)) }
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 160, maxWidth: .infinity)
                            HStack(spacing: 6) {
                                Button { model.moveAccount(account.id, offset: -1); appModel.loadSnapshot(reloadWidgetTimelines: false) } label: {
                                    Image(systemName: "arrow.up")
                                }
                                .accessibilityLabel("Move account up")
                                .help("Move account up")
                                .disabled(model.settingsAccounts.first?.id == account.id)
                                Button { model.moveAccount(account.id, offset: 1); appModel.loadSnapshot(reloadWidgetTimelines: false) } label: {
                                    Image(systemName: "arrow.down")
                                }
                                .accessibilityLabel("Move account down")
                                .help("Move account down")
                                .disabled(model.settingsAccounts.last?.id == account.id)
                                Button(AccountTerms.removeAccount, role: .destructive) {
                                    pendingRemovalID = account.id
                                }
                            }
                            .buttonStyle(.bordered)
                            .fixedSize()
                        }
                        Text("Removes it from all your devices.")
                            .font(.caption)
                            .foregroundStyle(CPTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        HStack(alignment: .top, spacing: 20) {
                            VStack(alignment: .leading, spacing: 3) {
                                Toggle(AccountTerms.showInWidgets, isOn: Binding(
                                    get: { account.showInWidgets ?? account.isEnabled },
                                    set: { model.setWidgetAccountVisibility(account.id, isVisible: $0); appModel.loadSnapshot(reloadWidgetTimelines: false) }
                                ))
                                .toggleStyle(.checkbox)
                                .fixedSize()
                                Text("Hiding an account only affects widgets.")
                                    .font(.caption)
                                    .foregroundStyle(CPTheme.secondaryText)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Picker(AccountTerms.forAgents, selection: Binding(
                                    get: { account.agentUse ?? .normal },
                                    set: { model.setAgentUse(account.id, $0, reports: appModel.storedSnapshot?.reports ?? []); appModel.loadSnapshot(reloadWidgetTimelines: false) }
                                )) {
                                    ForEach(AgentUse.allCases, id: \.self) { Text(AccountTerms.agentUse($0)).tag($0) }
                                }
                                .pickerStyle(.segmented)
                                .fixedSize()
                                Text(AccountTerms.useLastExplanation)
                                    .font(.caption)
                                    .foregroundStyle(CPTheme.secondaryText)
                            }
                            Spacer(minLength: 0)
                        }
                        if let notice = model.agentUseNotice, notice.accountID == account.id {
                            Text(notice.text)
                                .font(.system(size: 11))
                                .foregroundStyle(CPTheme.tertiaryText)
                        }
                        HStack(spacing: 10) {
                            if account.connectorKind == .codexRateLimits {
                                Button(model.hasSavedAuthorization(account) ? AccountTerms.changeCodexHome : AccountTerms.connectCodexHome) {
                                    model.authorizeCodexHome(for: account) { refreshAfterAuthorization() }
                                }
                                .buttonStyle(.borderedProminent)
                                .fixedSize()
                            }
                            if !account.isEnabled {
                                Text("Paused")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(CPTheme.tertiaryText)
                                Button(AccountTerms.resumeUpdates) { model.setAccount(account.id, isEnabled: true); refreshAfterAuthorization() }
                            } else if account.connectorKind == .grokWeeklyUsage {
                                let summary = model.authorizationSummary(for: account, storedSnapshot: appModel.storedSnapshot)
                                Text(summary.text).font(.caption).foregroundStyle(CPTheme.statusColor(summary.status))
                                let keyAction = summary.status == .failure ? AccountTerms.replaceGrokKey
                                    : model.hasSavedAuthorization(account) ? "Change Grok key" : "Add Grok key"
                                Button(keyAction) {
                                    grokKeyAccount = account
                                }
                            } else if account.connectorKind == .googleAntigravityQuota {
                                let authorizationSummary = model.authorizationSummary(
                                    for: account,
                                    storedSnapshot: appModel.storedSnapshot
                                )
                                HStack(spacing: 8) {
                                    Text(authorizationSummary.text)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(CPTheme.statusColor(authorizationSummary.status))
                                    Button("Copy Setup") { model.copyAntigravityBridgeSetupCommand() }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.regular)
                                    Button("Copy Remove") { model.copyAntigravityBridgeRemovalCommand() }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                    if model.hasSavedAuthorization(account) {
                                        Button("Forget", role: .destructive) {
                                            model.forgetAntigravityBridgeData()
                                            refreshAfterAuthorization()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                    }
                                }
                            } else if model.hasSavedAuthorization(account) {
                                let authorizationSummary = model.authorizationSummary(
                                    for: account,
                                    storedSnapshot: appModel.storedSnapshot
                                )
                                HStack(spacing: 8) {
                                    Text(authorizationSummary.text)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(CPTheme.statusColor(authorizationSummary.status))
                                    if account.connectorKind != .codexRateLimits && model.canAuthorizeAuthFile(for: account) {
                                        Button("Change") { authorizeAuthFile(for: account) }
                                            .buttonStyle(.bordered)
                                            .controlSize(.regular)
                                    } else if model.canManageOAuth(for: account) {
                                        Button("Reconnect") { reconnectOAuth(for: account) }
                                            .buttonStyle(.bordered)
                                            .controlSize(.regular)
                                        Button("Disconnect", role: .destructive) { disconnectOAuth(for: account) }
                                            .buttonStyle(.bordered)
                                            .controlSize(.regular)
                                    }
                                }
                            } else if model.hasLegacyAuthorization(account) {
                                HStack(spacing: 8) {
                                    Text("File access needs update")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(CPTheme.statusColor(.stale))
                                    Button("Update") {
                                        if account.connectorKind == .codexRateLimits { model.authorizeCodexHome(for: account) { refreshAfterAuthorization() } }
                                        else { authorizeAuthFile(for: account) }
                                    }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                }
                            } else if model.needsAuthorization(account) {
                                if model.canAuthorizeAuthFile(for: account) {
                                    Text("Connect this account’s Codex home.").foregroundStyle(.secondary)
                                } else if account.connectorKind == .claudeOAuthUsage {
                                    Button("Connect") { model.authorizeClaudeOAuth(for: account) }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.regular)
                                }
                            } else {
                                Text(account.isEnabled ? "Enabled" : "Disabled")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(account.isEnabled ? CPTheme.statusColor(.healthy) : CPTheme.tertiaryText)
                            }
                        }
                        if account.connectorKind == .codexRateLimits {
                            let sourceWarning = model.codexSourceWarning(for: account, snapshot: appModel.storedSnapshot)
                            if let warning = sourceWarning {
                                Text(warning).font(.caption).foregroundStyle(CPTheme.statusColor(.stale))
                            }
                            DisclosureGroup(AccountTerms.advanced) {
                            HStack {
                                Button(account.codexQuotaPath == nil ? "Select Codex Sessions" : "Change Sessions Folder") {
                                    model.authorizeCodexQuota(for: account) {
                                        refreshAfterAuthorization()
                                    }
                                }
                                if account.codexQuotaPath != nil {
                                    Button("Use auth file") { model.useCodexAuthFile(account.id) }
                                }
                            }
                            if account.codexQuotaPath != nil {
                                Text("Sessions folder · " + ConnectorRedactor.redactedPath(account.codexQuotaPath ?? ""))
                                    .font(.caption).foregroundStyle(CPTheme.secondaryText)
                                Text("Choose a sessions folder that only this account uses.")
                                    .font(.caption).foregroundStyle(CPTheme.secondaryText)
                                Text("Choose “Use auth file” for shared sessions or to see banked resets.")
                                    .font(.caption).foregroundStyle(CPTheme.secondaryText)
                            } else {
                            HStack {
                                TextField("Existing auth file path", text: Binding(
                                    get: { authPathDrafts[account.id] ?? account.authPath ?? "" },
                                    set: { authPathDrafts[account.id] = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                Button("Select auth file") { authorizeAuthFile(for: account) }
                                Button("Apply path") {
                                    guard let path = authPathDrafts[account.id] else { return }
                                    model.setAuthPath(account.id, path: path)
                                }
                                .disabled((authPathDrafts[account.id] ?? account.authPath ?? "") == (account.authPath ?? ""))
                            }
                            Text("Changing the path disconnects this sign-in. Use Select auth file to give Context Panel access to the new file.")
                                .font(.caption).foregroundStyle(CPTheme.secondaryText)
                            }
                            ForEach(Array(Set((appModel.storedSnapshot?.reports ?? [])
                                .filter { account.matchesProviderReport($0) }.map(\.accountID))).sorted(), id: \.self) { id in
                                TextField("Local name for account \(id.suffix(6))", text: nameBinding(.alias(account.id, id)))
                                .focused($focusedName, equals: .alias(account.id, id))
                                .onSubmit { commitName(.alias(account.id, id)) }
                                .textFieldStyle(.roundedBorder)
                            }
                        if sourceWarning == nil {
                            Text(model.detailText(for: account))
                                .font(.system(size: 11))
                                .foregroundStyle(CPTheme.secondaryText)
                                .lineLimit(2)
                        }
                        if let promptCacheText = model.promptCacheUsageDetailText(for: account) {
                            HStack(spacing: 8) {
                                Text(promptCacheText)
                                    .font(.system(size: 11))
                                    .foregroundStyle(CPTheme.secondaryText)
                                    .lineLimit(2)
                                Spacer(minLength: 8)
                                if model.hasSavedPromptCacheUsageAuthorization(account) {
                                    Text("Cache stats on")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(CPTheme.statusColor(.healthy))
                                    Button("Change") { authorizePromptCacheUsage(for: account) }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                } else if model.needsPromptCacheUsageAuthorization(account) {
                                    Button("Enable Cache Stats") { authorizePromptCacheUsage(for: account) }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                }
                            }
                        }
                        }
                        }
                        if account.connectorKind != .codexRateLimits {
                            Text(model.detailText(for: account)).font(.system(size: 11))
                                .foregroundStyle(CPTheme.secondaryText).lineLimit(2)
                        }
                        if let refreshSummary = model.refreshSummary(for: account, storedSnapshot: appModel.storedSnapshot) {
                            Text(refreshSummary.text)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(CPTheme.statusColor(refreshSummary.status))
                                .lineLimit(2)
                        }
                    }
                    .controlSize(.regular)
                    .padding(.vertical, 6)
                }
                ForEach(model.retiredSettingsAccounts) { account in
                    HStack {
                        Text("\(account.presentedName(reports: appModel.storedSnapshot?.reports ?? [])) · No longer supported")
                            .font(.caption).foregroundStyle(CPTheme.secondaryText)
                        Spacer()
                        Button(AccountTerms.removeAccount, role: .destructive) {
                            pendingRemovalID = account.id
                        }
                        .controlSize(.regular)
                    }
                }
                Button(AccountTerms.addAccount) { showsAddAccount = true }.buttonStyle(.borderedProminent)
            }
            .disabled(model.isRemovingAccount)
            usageCreditExpirySection

            }
            if tab == .updates {
            Section("Diagnostics") {
                DetailRow(label: "Status", value: model.status.previewStatusText)
                DetailRow(label: "Last refresh", value: appModel.lastRefreshText)
                ForEach(model.refreshDiagnosticRows(now: Date())) { row in
                    DetailRow(label: row.label, value: row.value)
                }
                if let successfulRefreshText = appModel.lastSuccessfulProviderRefreshText {
                    DetailRow(label: "Last successful refresh", value: successfulRefreshText)
                }
                ForEach(appModel.diagnosticProviderReports) { report in
                    VStack(alignment: .leading, spacing: 4) {
                        DetailRow(label: report.title, value: report.summary)
                        if let detail = report.detail {
                            Text(detail)
                                .font(.system(size: 11))
                                .foregroundStyle(CPTheme.tertiaryText)
                                .textSelection(.enabled)
                        }
                    }
                }
                if let errorMessage = model.errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(CPTheme.statusColor(.failure))
                        .textSelection(.enabled)
                }
                if let noticeMessage = model.noticeMessage {
                    Text(noticeMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(CPTheme.statusColor(.healthy))
                        .textSelection(.enabled)
                }

            }

            Section("Background Refresh") {
                Toggle(isOn: Binding(
                    get: { model.backgroundRefreshSettings.isEnabled },
                    set: { model.setBackgroundRefreshEnabled($0) }
                )) {
                    Text("Refresh in background")
                }
                .toggleStyle(.switch)

                Picker("Refresh every", selection: Binding(
                    get: { model.backgroundRefreshSettings.intervalMinutes },
                    set: { model.setBackgroundRefreshInterval($0) }
                )) {
                    ForEach([5, 10, 15, 30, 60], id: \.self) { minutes in
                        Text(minutes == 60 ? "1 hour" : "\(minutes) min").tag(minutes)
                    }
                }
                .disabled(!model.backgroundRefreshSettings.isEnabled)

                Button("Repair background updates") {
                    model.setBackgroundRefreshEnabled(false)
                    model.setBackgroundRefreshEnabled(true)
                }.disabled(!model.backgroundRefreshSettings.isEnabled)
                Text(model.backgroundRefreshStatusText)
                    .font(.system(size: 11))
                    .foregroundStyle(CPTheme.secondaryText)
            }

            }
            if tab == .alerts {
            Section("Limit Warnings") {
                Toggle(isOn: Binding(
                    get: { model.limitWarningSettings.isEnabled },
                    set: { model.setLimitWarningsEnabled($0) }
                )) {
                    Text("Notify when capacity is low")
                }
                .toggleStyle(.switch)

                Picker("Warn at", selection: Binding(
                    get: { model.limitWarningSettings.thresholdPercentRemaining },
                    set: { model.setLimitWarningThreshold($0) }
                )) {
                    ForEach([5, 10, 15, 20, 25, 50], id: \.self) { percent in
                        Text("\(percent)% left").tag(percent)
                    }
                }
                .disabled(!model.limitWarningSettings.isEnabled)

                Toggle(isOn: Binding(
                    get: { model.limitWarningSettings.playsSound },
                    set: { model.setLimitWarningSoundEnabled($0) }
                )) {
                    Text("Play sound")
                }
                .toggleStyle(.switch)
                .disabled(!model.limitWarningSettings.isEnabled)

                Text(model.limitWarningStatusText)
                    .font(.system(size: 11))
                    .foregroundStyle(CPTheme.secondaryText)

                Divider()

                Toggle(isOn: Binding(
                    get: { model.webhookSettings.isEnabled },
                    set: { model.setWebhookEnabled($0) }
                )) {
                    Text("Send webhook alerts")
                }
                .toggleStyle(.switch)

                Picker("Webhook type", selection: Binding(
                    get: { model.webhookSettings.preset },
                    set: { model.setWebhookPreset($0) }
                )) {
                    ForEach(LimitWarningWebhookPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .disabled(!model.webhookSettings.isEnabled)

                SecureField("Webhook URL", text: $model.webhookURLInputText)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!model.webhookSettings.isEnabled)

                HStack(spacing: 8) {
                    Button("Save URL") { model.saveWebhookURL() }
                        .disabled(!model.webhookSettings.isEnabled || model.webhookURLInputText.isEmpty)
                    Button("Clear URL") { model.clearWebhookURL() }
                        .disabled(model.webhookURLDisplayText.isEmpty)
                    Spacer()
                    Text(model.webhookURLDisplayText.isEmpty ? "No webhook URL saved" : model.webhookURLDisplayText)
                        .font(.system(size: 11))
                        .foregroundStyle(CPTheme.secondaryText)
                }

                TextField("Destination label", text: Binding(
                    get: { model.webhookSettings.destinationLabel },
                    set: { model.setWebhookDestinationLabel($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .disabled(!model.webhookSettings.isEnabled)

                TextField("Discord mention", text: Binding(
                    get: { model.webhookSettings.mentionText },
                    set: { model.setWebhookMentionText($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .disabled(!model.webhookSettings.isEnabled || model.webhookSettings.preset != .discord)

                HStack(spacing: 8) {
                    Button(model.webhookTestButtonText) { model.sendWebhookTest() }
                        .disabled(!model.canSendWebhookTest)
                    Text(model.webhookStatusText)
                        .font(.system(size: 11))
                        .foregroundStyle(CPTheme.secondaryText)
                    Spacer()
                }
            }

            }
            if tab == .display {
                WidgetDisplaySettingsSections(
                    snapshot: widgetPreviewSnapshot,
                    preferences: model.widgetPreferences,
                    colors: ContextPanelSettingsControlColors(
                        primaryText: CPTheme.primaryText,
                        secondaryText: CPTheme.secondaryText,
                        tertiaryText: CPTheme.tertiaryText
                    ),
                    providerLabel: { ProviderBadge(provider: $0) },
                    onVisibilityChange: model.setWidgetMainLimit(_:isVisible:),
                    onMove: model.moveWidgetMainLimits(from:to:)
                )
            }
        }
        .formStyle(.grouped)
        }
        .frame(width: 720)
        .frame(minHeight: 600)
        .sheet(isPresented: Binding(
            get: { pendingRemovalID != nil }, set: { if !$0 { pendingRemovalID = nil } }
        )) {
            removalConfirmation
        }
        .sheet(item: $grokKeyAccount) { account in
            GrokKeySheet { credential in
                guard model.saveGrokCredential(credential, account: account) else { return false }
                refreshAfterAuthorization()
                return true
            }
        }
        .sheet(isPresented: $showsAddAccount) {
            AddAccountSheet(model: model, onAdded: refreshAfterAuthorization)
        }
        .sheet(isPresented: $model.isClaudeOAuthCodeSheetPresented) {
            ClaudeOAuthCodeSheet(model: model) {}
        }
        .sheet(item: $galleryRoute) { route in
            SettingsValidationGallerySheet(route: route)
        }
        .onChange(of: focusedName) { previous, current in
            if previous != current, let previous { commitName(previous) }
        }
        .onDisappear {
            widgetPreviewTask?.cancel()
            for field in Array(nameDrafts.keys) { commitName(field) }
        }
        .onAppear {
            model.load()
            consumeNavigationRequest(clearWhenEmpty: true)
        }
        .task(id: tab) {
            guard tab == .display else { return }
            while !Task.isCancelled {
                reloadWidgetPreview()
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
            }
        }
        .onReceive(appModel.$storedSnapshot) { _ in
            if tab == .display { reloadWidgetPreview() }
        }
        .onChange(of: navigation.request?.id) { _, _ in
            consumeNavigationRequest()
        }
        .onChange(of: model.authorizationRefreshCounter) { _, _ in
            refreshAfterAuthorization()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: .contextPanelRefreshAgentRegistrationDiagnosticDidChange
            )
        ) { _ in
            model.reloadBackgroundRefreshRegistrationDiagnostic()
        }
    }

    private var removalConfirmation: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AccountTerms.removeAccountEverywhereTitle).font(.headline)
            let account = (model.settingsAccounts + model.retiredSettingsAccounts).first { $0.id == pendingRemovalID }
            let name = account?.presentedName(reports: appModel.storedSnapshot?.reports ?? []) ?? "this account"
            Text("Removes \(name) from Context Panel on all your devices. Your files and sign-ins stay on this Mac.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(AccountTerms.cancel) { pendingRemovalID = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(AccountTerms.removeAccountEverywhere) {
                    if let id = pendingRemovalID { model.removeAccount(id, onRemoved: refreshAfterAuthorization) }
                    pendingRemovalID = nil
                }
                .buttonStyle(.borderedProminent)
                .tint(CPTheme.token(.destructiveFill))
                .foregroundStyle(CPTheme.token(.actionText))
            }
        }
        .padding(24).frame(width: 420)
    }

    private func nameBinding(_ field: SettingsNameField) -> Binding<String> {
        AccountNameEditing.binding(for: field, drafts: $nameDrafts, savedName: {
            switch field {
            case let .account(id): model.accounts.first { $0.id == id }?.displayName ?? ""
            case let .alias(id, logical): model.accounts.first { $0.id == id }?.accountAliases?[logical] ?? ""
            }
        }, onEdit: { nameInputError = nil })
    }
    private func commitName(_ field: SettingsNameField) {
        guard nameDrafts[field] != nil else { return }
        let allowsEmpty: Bool
        switch field {
        case let .account(id): allowsEmpty = model.accounts.first { $0.id == id }?.provider == .anthropic
        case .alias: allowsEmpty = true
        }
        nameInputError = AccountNameEditing.commit(for: field, drafts: $nameDrafts, allowsEmpty: allowsEmpty) { value in
            switch field {
            case let .account(id):
                let account = model.accounts.first { $0.id == id }
                let soleLogicalID = account?.soleProviderReportAccountID(in: appModel.storedSnapshot?.reports ?? [])
                return model.renameAccount(id, name: value, soleLogicalID: soleLogicalID)
            case let .alias(id, logical): return model.renameAccount(id, name: value, logicalID: logical)
            }
        }
        guard nameInputError == nil else { return }
        appModel.loadSnapshot(reloadWidgetTimelines: false)
        // A cleared Claude name takes the cached login on the next read, so read now (#760).
        if case let .account(id) = field, model.accounts.first(where: { $0.id == id })?.displayName.isEmpty == true {
            refreshAfterAuthorization()
        }
    }

    private func reloadWidgetPreview() {
        guard tab == .display else { return }
        widgetPreviewTask?.cancel()
        widgetPreviewTask = Task {
            let snapshot = await appModel.savedWidgetPreviewSnapshot()
            guard !Task.isCancelled, tab == .display else { return }
            widgetPreviewSnapshot = snapshot
        }
    }

    private func consumeNavigationRequest(clearWhenEmpty: Bool = false) {
        guard let request = navigation.consumeRequest() else {
            if clearWhenEmpty {
                focusedDestination = nil
            }
            return
        }
        if case let .validationGallery(route) = request.destination {
            galleryRoute = route
            focusedDestination = nil
        } else {
            focusedDestination = request.destination
            if request.destination == .cacheStats { tab = .display }
        }
    }

    private func authorizeAuthFile(for account: LocalProviderAccountConfiguration) {
        model.authorizeAuthFile(for: account) {
            refreshAfterAuthorization()
        }
    }

    private var cacheStatsSetupSection: some View {
        Section("Cache Stats") {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.promptCacheSetupText)
                    .font(.system(size: 12))
                    .foregroundStyle(CPTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if let account = model.promptCacheSetupAccount {
                    Button(model.hasSavedPromptCacheUsageAuthorization(account) ? "Change Usage Folder" : "Enable Cache Stats") {
                        authorizePromptCacheUsage(for: account)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func authorizePromptCacheUsage(for account: LocalProviderAccountConfiguration) {
        model.authorizePromptCacheUsage(for: account) {
            refreshAfterAuthorization()
        }
    }

    private func reconnectOAuth(for account: LocalProviderAccountConfiguration) {
        switch account.connectorKind {
        case .claudeOAuthUsage:
            model.authorizeClaudeOAuth(for: account)
        case .googleAntigravityQuota:
            model.copyAntigravityBridgeSetupCommand()
        case .codexRateLimits, .grokWeeklyUsage:
            break
        }
    }

    private func disconnectOAuth(for account: LocalProviderAccountConfiguration) {
        Task {
            guard await model.disconnectOAuth(for: account) else { return }
            await appModel.refreshLocalConnectors()
        }
    }

    private func refreshAfterAuthorization() {
        Task {
            await appModel.refreshLocalConnectors()
            model.load()
        }
    }
}

private struct SettingsValidationGallerySheet: View {
    @Environment(\.dismiss) private var dismiss

    let route: ValidationGalleryRoute

    var body: some View {
        NavigationStack {
            MacValidationGallery.view(route: route)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            dismiss()
                        }
                    }
                }
        }
        .frame(minWidth: 1_120, minHeight: 720)
    }
}

/// The Mac Validation Gallery: the shared gallery with the app's own presentations.
/// Settings shows it, and the shared-view renderer draws it on the host.
public enum MacValidationGallery {
    @MainActor
    public static func view(route: ValidationGalleryRoute) -> ValidationGalleryView {
        ValidationGalleryView(
            route: route,
            supportedPresentations: [.overview, .detail, .reconnect, .diagnostics, .widget],
            applicationPreview: { context in
                AnyView(MacValidationGalleryPreview(context: context))
            }
        )
    }

    /// Offscreen App Store composition. No app lifecycle or installed runtime is opened.
    @MainActor
    public static func appStorePresentation(snapshot: WidgetSnapshot, now: Date, detail: Bool) -> some View {
        MacAppStorePresentation(snapshot: snapshot, now: now, detail: detail)
    }

    /// One app presentation of the gallery without the gallery around it, for the
    /// framed shared-view cell the renderer draws.
    @MainActor
    public static func presentation(route: ValidationGalleryRoute) -> some View {
        MacValidationGalleryPreview(context: ValidationGalleryContext(route: route))
    }
}

@MainActor
private struct MacAppStorePresentation: View {
    @StateObject private var model: ContextPanelAppModel
    let snapshot: WidgetSnapshot
    let now: Date
    let detail: Bool

    init(snapshot: WidgetSnapshot, now: Date, detail: Bool) {
        self.snapshot = snapshot; self.now = now; self.detail = detail
        _model = StateObject(wrappedValue: ContextPanelAppModel.appStoreFixture(snapshot: snapshot, now: now))
    }

    private var selection: AppNavigationSelection {
        if detail, let account = snapshot.accountOverview(now: now).accounts.first {
            return .providerAccount(account.metadata.provider, account.id)
        }
        return .overview
    }

    var body: some View {
        AppLayout(model: model, snapshot: snapshot.usageSnapshot,
            selection: .constant(selection), fixedPresentationDate: now) {
            if detail, let account = snapshot.accountOverview(now: now).accounts.first {
                AccountDashboard(model: model, provider: account.metadata.provider, accountID: account.id,
                    fixedPresentationDate: now)
            } else {
                OverviewDashboard(model: model, snapshot: snapshot.usageSnapshot, presentationDate: now)
            }
        }
    }
}

@MainActor
struct MacValidationGalleryPreview: View {
    @Environment(\.colorScheme) private var hostColorScheme
    @StateObject private var model: ContextPanelAppModel

    let context: ValidationGalleryContext

    init(context: ValidationGalleryContext) {
        self.context = context
        _model = StateObject(wrappedValue: ContextPanelAppModel.validationFixture(context: context))
    }

    private var previewColorScheme: ColorScheme {
        switch context.appearance {
        case .adaptive:
            hostColorScheme
        case .light:
            .light
        case .dark:
            .dark
        }
    }

    var body: some View {
        Group {
            switch context.presentation {
            case .overview:
                OverviewDashboard(
                    model: model,
                    snapshot: context.snapshot.usageSnapshot,
                    presentationDate: context.presentationDate
                )
            case .detail:
                if let summary = context.snapshot.usageSnapshot.mainLimitSummaries.first {
                    MainLimitDetail(
                        model: model,
                        summary: summary,
                        generatedAt: context.snapshot.generatedAt,
                        presentationDate: context.presentationDate
                    )
                } else {
                    ContentUnavailableView(
                        "No sample limit",
                        systemImage: "gauge.with.dots.needle.0percent",
                        description: Text("Choose a sample state with a limit to review the detail presentation.")
                    )
                }
            case .reconnect:
                ReconnectDashboardLayout(
                    appModel: model,
                    accountsTitle: nil,
                    onRefresh: {}
                ) {
                    EmptyView()
                }
            case .diagnostics:
                MacValidationDiagnosticsPreview(context: context)
            case .settings, .widget:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 460, alignment: .topLeading)
        .environment(\.colorScheme, previewColorScheme)
    }
}

struct MacValidationDiagnosticsPreview: View {
    let context: ValidationGalleryContext

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeader(title: "Diagnostics", trailing: "Sample state")
                DetailCard(title: "Snapshot") {
                    DetailRow(label: "Status", value: context.snapshot.status.previewStatusText)
                    DetailRow(
                        label: "Updated",
                        value: context.snapshot.generatedAt.formatted(date: .abbreviated, time: .shortened)
                    )
                    DetailRow(label: "Fixture", value: context.fixture.title)
                    DetailRow(label: "Proof", value: "Shared view only")
                }
                ProviderAccessAlertsSection(alerts: context.snapshot.providerAccessAlerts)
                PromptCacheOverviewCard(
                    summary: PromptCacheSummary(
                        observations: context.snapshot.promptCacheObservations,
                        now: context.presentationDate
                    )
                )
                if let syncErrorMessage = context.snapshot.syncErrorMessage {
                    DetailCard(title: "Refresh") {
                        Text(syncErrorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(CPTheme.statusColor(.failure))
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(CPTheme.background)
    }
}

struct AddAccountSheet: View {
    @ObservedObject var model: SettingsPaneModel
    let onAdded: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var provider: Provider = .openAI
    @State private var name = ""
    @State private var homes: [URL] = []
    @State private var selectedHome: URL?
    @State private var scopeRoot: URL?
    @State private var hasSearched = false
    @State private var isAdding = false
    @State private var grokKey = ""
    @State private var grokExpiry = Date()
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Add account").font(.title2.weight(.semibold))
            Picker("Provider", selection: $provider) {
                ForEach(Provider.allCases) { Text($0.accountDisplayName).tag($0) }
            }.pickerStyle(.segmented)
            TextField(provider == .anthropic ? "Name (optional, uses your Claude login)" : "Local account name", text: $name).textFieldStyle(.roundedBorder)
            if provider == .openAI {
                Button("Find Codex sign-ins…") {
                    model.findCodexHomes { root, results in
                        scopeRoot = root; homes = results; hasSearched = true; selectedHome = nil
                    }
                }
                if hasSearched && homes.isEmpty { Text("No Codex homes found in that folder.").foregroundStyle(.secondary) }
                ScrollView {
                  VStack(spacing: 4) {
                ForEach(homes, id: \.self) { home in
                    Button {
                        selectedHome = home
                    } label: {
                        HStack {
                            Image(systemName: selectedHome == home ? "checkmark.circle.fill" : "circle")
                            Text(home.lastPathComponent)
                            Spacer()
                            if isConnected(home) { Text("Already connected").foregroundStyle(.secondary) }
                        }.padding(8).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(isConnected(home))
                }
                  }
                }.frame(maxHeight: 140)
                Text("Folder names identify these choices. Credentials are not displayed.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if provider == .anthropic {
                Text("Sign in with this account’s Claude login.").foregroundStyle(.secondary)
            } else if provider == .grok {
                GrokKeyFields(key: $grokKey, expiry: $grokExpiry)
            } else {
                Text("Add Antigravity, then use Copy Setup in its account settings.").foregroundStyle(.secondary)
            }
            if let error = model.errorMessage { Text(error).font(.caption).foregroundStyle(.red) }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button(provider == .anthropic ? "Sign in" : "Add account") { add() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isAdding || provider != .anthropic && provider != .grok && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 80
                        || (provider == .grok && grokCredential == nil)
                        || (provider == .openAI && selectedHome == nil)
                        || (provider == .google && model.settingsAccounts.contains { $0.provider == .google }))
            }
        }.padding(24).frame(width: 520, height: 440)
    }
    private var grokCredential: GrokBuildCredential? {
        grokExpiry > Date() ? GrokBuildCredential(key: grokKey, expiresAt: grokExpiry) : nil
    }

    private func isConnected(_ home: URL) -> Bool {
        model.settingsAccounts.contains { account in
            guard account.provider == .openAI, let path = account.authPath else { return false }
            return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).deletingLastPathComponent()
                .resolvingSymlinksInPath() == home.resolvingSymlinksInPath()
        }
    }
    private func add() {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider == .openAI, let selectedHome {
            isAdding = true
            model.addCodexAccount(name: label, home: selectedHome, scopeRoot: scopeRoot) { succeeded in
                isAdding = false
                if succeeded { onAdded(); dismiss() }
            }
            return
        }
        if provider == .grok {
            guard let credential = grokCredential, model.addGrokAccount(name: label, credential: credential) else { return }
            grokKey = ""
            onAdded()
            dismiss()
            return
        }
        let existing = Set(model.accounts.map(\.id))
        model.addAccount(provider: provider)
        guard let account = model.accounts.first(where: { !existing.contains($0.id) }) else { return }
        model.renameAccount(account.id, name: label)
        if provider == .anthropic { model.authorizeClaudeOAuth(for: account) }
        onAdded()
        dismiss()
    }

}

private struct GrokKeyFields: View {
    @Binding var key: String
    @Binding var expiry: Date

    var body: some View {
        SecureField("Grok Build key", text: $key).textFieldStyle(.roundedBorder)
        DatePicker("Key expires", selection: $expiry, in: Date()..., displayedComponents: .date)
        Text("Choose the future expiration date shown for the key on grok.com.").font(.caption).foregroundStyle(.secondary)
    }
}

private struct GrokKeySheet: View {
    let onSave: (GrokBuildCredential) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var expiry = Date()
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Grok Build key").font(.headline)
            GrokKeyFields(key: $key, expiry: $expiry)
            if failed { Text("Couldn’t save the Grok key in Keychain.").foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save key") {
                    guard let credential = GrokBuildCredential(key: key, expiresAt: expiry) else { return }
                    if onSave(credential) { key = ""; dismiss() }
                    else { failed = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(expiry <= Date() || GrokBuildCredential(key: key, expiresAt: expiry) == nil)
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}

struct ClaudeOAuthCodeSheet: View {
    @ObservedObject var model: SettingsPaneModel
    let onConnected: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect Claude")
                .font(.system(size: 18, weight: .semibold))
            Text("After approving Claude in the browser, paste the authorization code here.")
                .font(.system(size: 12))
                .foregroundStyle(CPTheme.secondaryText)
            if let url = model.pendingClaudeOAuthAuthorizationURL {
                Link("Open Claude authorization", destination: url)
                    .foregroundStyle(CPTheme.accentText)
                    .font(.system(size: 12, weight: .medium))
                Text(url.absoluteString)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(CPTheme.tertiaryText)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }
            TextField("Authorization code", text: $code)
                .textFieldStyle(.roundedBorder)
            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CPTheme.statusColor(.failure))
                    .textSelection(.enabled)
            }
            HStack {
                Button("Cancel") {
                    model.cancelClaudeOAuth()
                    dismiss()
                }
                .disabled(model.isCompletingClaudeOAuth)
                Spacer()
                Button(model.isCompletingClaudeOAuth ? "Connecting" : "Connect") {
                    model.completeClaudeOAuth(code: code) {
                        onConnected()
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isCompletingClaudeOAuth)
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled(model.isCompletingClaudeOAuth)
    }
}

struct SettingsAccountRefreshSummary: Equatable {
    let text: String
    let status: UsageStatus
}

struct RefreshDiagnosticRow: Identifiable, Equatable {
    let id: String
    let label: String
    let value: String
}

private extension RefreshDiagnosticsDecision {
    var displayText: String {
        switch self {
        case .refreshed:
            "refreshed"
        case .skippedFresh:
            "skipped fresh"
        case .skippedAlreadyRunning:
            "already running"
        case .skippedNoReports:
            "no reports"
        case .failed:
            "failed"
        }
    }
}

private extension CompanionSyncDiagnosticsOutcome {
    var displayText: String {
        switch self {
        case .healthy:
            "healthy"
        case .partial:
            "partial"
        case .unavailable:
            "unavailable"
        case .stale:
            "stale"
        case .failed:
            "failed"
        }
    }
}

@MainActor
final class SettingsPaneModel: NSObject, ObservableObject {
    @Published private(set) var accounts: [LocalProviderAccountConfiguration] = []
    /// Usage-credit expiry days entered here, by provider (#1099).
    @Published private(set) var usageCreditExpiries: [Provider: Date] = [:]
    /// Shown under the account whose Use last mark was just moved to it.
    @Published private(set) var agentUseNotice: (accountID: String, text: String)?
    @Published private var savedWidgetPreferences: WidgetDisplayPreferences = .defaultPreferences
    var widgetPreferences: WidgetDisplayPreferences { savedWidgetPreferences.includingGrokWeeklyOption(for: accounts) }
    @Published private(set) var backgroundRefreshSettings: BackgroundRefreshSettings = .defaultSettings
    @Published private(set) var isRemovingAccount = false
    @Published private(set) var backgroundRefreshRegistrationDiagnostic: RefreshAgentRegistrationDiagnostic?
    @Published private(set) var limitWarningSettings: LimitWarningSettings = .defaultSettings
    @Published private(set) var webhookSettings: LimitWarningWebhookSettings = .defaultSettings
    @Published private(set) var webhookDeliveryState: LimitWarningWebhookDeliveryState = .empty
    @Published private(set) var webhookURLDisplayText: String = ""
    @Published var webhookURLInputText: String = ""
    @Published private(set) var isSendingWebhookTest = false
    @Published private(set) var lastWebhookTestSentAt: Date?
    @Published private(set) var status: UsageStatus = .unknown
    @Published private(set) var errorMessage: String?
    @Published private(set) var noticeMessage: String?
    @Published private(set) var authorizedPaths: Set<String> = []
    @Published private(set) var missingAuthPaths: Set<String> = []
    @Published private(set) var legacyAuthPaths: Set<String> = []
    @Published private(set) var authorizedPromptCacheUsagePaths: Set<String> = []
    @Published private(set) var missingPromptCacheUsagePaths: Set<String> = []
    @Published var isClaudeOAuthCodeSheetPresented = false
    @Published private(set) var isCompletingClaudeOAuth = false
    @Published private(set) var authorizationRefreshCounter = 0

    private let bookmarkStore = SecureFileBookmarkStore(storeURL: ContextPanelLocations.bookmarkStoreURL())
    private let credentialStore = ProviderCredentialStore()
    private var recentlyVerifiedAuthPaths: Set<String> = []
    private var recentlyVerifiedPromptCacheUsagePaths: Set<String> = []
    private var pendingClaudeOAuth: PendingClaudeOAuth?
    private var completingClaudeOAuthState: String?
    private var claudeOAuthCompletionTask: Task<Void, Never>?
    private var webhookTestCooldownTask: Task<Void, Never>?
    private var backgroundRefreshRegistrationErrorMessage: String?

    deinit {
        claudeOAuthCompletionTask?.cancel()
        webhookTestCooldownTask?.cancel()
    }

    var pendingClaudeOAuthAuthorizationURL: URL? {
        pendingClaudeOAuth?.authorizationURL
    }

    private let store = AccountConfigurationStore(
        configurationURL: ContextPanelLocations.accountConfigurationURL(),
        fallbackConfigurationURL: ContextPanelLocations.legacyAccountConfigurationURL()
    )
    private let widgetPreferenceStore = WidgetDisplayPreferencesStore(
        preferencesURL: ContextPanelLocations.widgetDisplayPreferencesURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let backgroundRefreshSettingsStore = BackgroundRefreshSettingsStore(
        settingsURL: ContextPanelLocations.backgroundRefreshSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let limitWarningSettingsStore = LimitWarningSettingsStore(
        settingsURL: ContextPanelLocations.limitWarningSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let limitWarningStateStore = LimitWarningStateStore(
        stateURL: ContextPanelLocations.limitWarningStateURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let limitWarningPendingNotificationStore = LimitWarningPendingNotificationStore(
        queueURL: ContextPanelLocations.limitWarningPendingNotificationsURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let webhookSettingsStore = LimitWarningWebhookSettingsStore(
        settingsURL: ContextPanelLocations.webhookSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let webhookDeliveryStateStore = LimitWarningWebhookDeliveryStateStore(
        stateURL: ContextPanelLocations.webhookDeliveryStateURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let refreshDiagnosticsStore = RefreshDiagnosticsStateStore(
        stateURL: ContextPanelLocations.refreshDiagnosticsStateURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let webhookSecretStore = LimitWarningWebhookSecretStore()

    private var webhookDeliveryService: LimitWarningWebhookDeliveryService {
        LimitWarningWebhookDeliveryService(
            warningSettingsStore: limitWarningSettingsStore,
            settingsStore: webhookSettingsStore,
            stateStore: webhookDeliveryStateStore,
            secretStore: webhookSecretStore
        )
    }

    private var antigravityBridgeStore: GoogleAntigravityUsageSnapshotStore? {
        ContextPanelLocations.googleAntigravityUsageSnapshotURL().map {
            GoogleAntigravityUsageSnapshotStore(snapshotURL: $0)
        }
    }

    private var widgetPreferenceStores: WidgetDisplayPreferencesStoreSet {
        WidgetDisplayPreferencesStoreSet(stores: [widgetPreferenceStore])
    }

    var configurationPath: String {
        store.configurationURL.path
    }

    var promptCacheSetupAccount: LocalProviderAccountConfiguration? {
        accounts.first { account in
            account.isEnabled &&
                account.supportsPromptCacheTelemetry &&
                needsPromptCacheUsageAuthorization(account)
        } ?? accounts.first { account in
            account.isEnabled && account.supportsPromptCacheTelemetry
        }
    }

    var promptCacheSetupText: String {
        guard let account = promptCacheSetupAccount else {
            return "Cache stats need an active OpenAI account with a usage folder."
        }
        if hasSavedPromptCacheUsageAuthorization(account) {
            return "Cache stats are on for \(account.displayName)."
        }
        return "Choose the \(account.effectiveCodexClient?.telemetryFolderName ?? "usage") folder for \(account.displayName) to see its cache stats."
    }

    var backgroundRefreshStatusText: String {
        if backgroundRefreshSettings.isEnabled {
            if let backgroundRefreshRegistrationDiagnostic {
                return backgroundRefreshRegistrationDiagnostic.userFacingMessage
            }
            return "Updates run every \(backgroundRefreshSettings.intervalMinutes) minutes in the background."
        }
        return "Background updates are off. Manual refresh still works."
    }

    var limitWarningStatusText: String {
        if limitWarningSettings.isEnabled {
            return "Context Panel warns once when a main limit falls to \(limitWarningSettings.thresholdPercentRemaining)% remaining."
        }
        return "Warnings are off. Turn them on to get a local alert before a main limit runs out."
    }

    var webhookStatusText: String {
        guard let latest = webhookDeliveryState.latestRecord else {
            if let latestTest = webhookDeliveryState.latestTestRecord {
                let time = latestTest.lastAttemptedAt.formatted(date: .omitted, time: .shortened)
                if latestTest.succeeded {
                    return "Last webhook test sent at \(time)."
                }
                if let status = latestTest.lastHTTPStatus {
                    return "Last webhook test failed at \(time): HTTP \(status)."
                }
                return "Last webhook test failed at \(time): \(latestTest.lastError ?? "unknown error")."
            }
            if webhookSettings.isEnabled {
                return "Webhook alerts are on. No delivery attempts yet."
            }
            return "Webhook alerts are off. Add a webhook URL to send limit warnings outside this Mac."
        }
        let time = latest.lastAttemptedAt.formatted(date: .omitted, time: .shortened)
        if latest.succeeded {
            return "Last webhook sent at \(time)."
        }
        if let status = latest.lastHTTPStatus {
            return "Last webhook failed at \(time): HTTP \(status)."
        }
        return "Last webhook failed at \(time): \(latest.lastError ?? "unknown error")."
    }

    var refreshDiagnosticsState: RefreshDiagnosticsState {
        refreshDiagnosticsStore.load()
    }

    func refreshDiagnosticRows(now: Date) -> [RefreshDiagnosticRow] {
        let state = refreshDiagnosticsState
        var rows: [RefreshDiagnosticRow] = []
        if let run = state.lastRun {
            rows.append(RefreshDiagnosticRow(
                id: "last-agent-wake",
                label: run.source == .refreshAgent ? "Agent last woke" : "App refresh started",
                value: relativeDiagnosticTime(run.startedAt, now: now)
            ))
            rows.append(RefreshDiagnosticRow(
                id: "last-refresh-decision",
                label: "Refresh decision",
                value: diagnosticDecisionText(run)
            ))
        } else {
            rows.append(RefreshDiagnosticRow(
                id: "last-agent-wake",
                label: "Agent last woke",
                value: "No background run recorded"
            ))
        }
        if let successfulRun = state.lastSuccessfulRun {
            rows.append(RefreshDiagnosticRow(
                id: "last-successful-run",
                label: "Last successful run",
                value: diagnosticSuccessText(successfulRun, now: now)
            ))
        }
        rows.append(RefreshDiagnosticRow(
            id: "last-companion-publish",
            label: "Companion publish",
            value: state.lastCompanionPublish.map { diagnosticCompanionSyncText($0, now: now) }
                ?? "No companion publish recorded"
        ))
        rows.append(RefreshDiagnosticRow(
            id: "last-companion-load",
            label: "Companion load",
            value: state.lastCompanionLoad.map { diagnosticCompanionSyncText($0, now: now) }
                ?? "No companion load recorded"
        ))
        if let evaluatedAt = state.lastAlertEvaluationAt {
            let eventCount = state.lastAlertEvaluationEventCount ?? 0
            rows.append(RefreshDiagnosticRow(
                id: "last-alert-eval",
                label: "Limit warning eval",
                value: "\(relativeDiagnosticTime(evaluatedAt, now: now)) · \(eventCount) event\(eventCount == 1 ? "" : "s")"
            ))
        }
        if let notification = state.lastLocalNotification {
            rows.append(RefreshDiagnosticRow(
                id: "last-local-notification",
                label: "Local warning queue",
                value: diagnosticAlertText(notification, now: now)
            ))
        }
        if let webhook = state.lastWebhook {
            rows.append(RefreshDiagnosticRow(
                id: "last-webhook",
                label: "Webhook warning",
                value: diagnosticAlertText(webhook, now: now)
            ))
        }
        return rows
    }

    private func diagnosticDecisionText(_ run: RefreshDiagnosticsRun) -> String {
        let decision = run.decision?.displayText ?? "running"
        var parts = [decision]
        if let intervalSeconds = run.intervalSeconds {
            parts.append("every \(max(intervalSeconds / 60, 1)) min")
        }
        if let reportCount = run.reportCount {
            let failureCount = run.failureCount ?? 0
            if failureCount > 0 {
                parts.append("\(failureCount)/\(reportCount) provider failures")
            } else {
                parts.append("\(reportCount) provider reports")
            }
        }
        if let errorMessage = run.errorMessage, !errorMessage.isEmpty {
            parts.append(errorMessage)
        }
        return parts.joined(separator: " · ")
    }

    private func diagnosticSuccessText(_ run: RefreshDiagnosticsRun, now: Date) -> String {
        let time = run.savedSnapshotAt ?? run.finishedAt ?? run.startedAt
        let reportCount = run.reportCount ?? 0
        let failureCount = run.failureCount ?? 0
        let limitCount = run.limitCount ?? 0
        var parts = [relativeDiagnosticTime(time, now: now)]
        parts.append("\(reportCount) reports")
        parts.append("\(limitCount) limits")
        if failureCount > 0 {
            parts.append("\(failureCount) failure\(failureCount == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    private func diagnosticCompanionSyncText(_ record: CompanionSyncDiagnosticsRecord, now: Date) -> String {
        var parts = [relativeDiagnosticTime(record.attemptedAt, now: now), record.outcome.displayText]
        if let appGroupSucceeded = record.appGroupSucceeded {
            parts.append(appGroupSucceeded ? "app group ok" : "app group failed")
        }
        if let iCloudAvailable = record.iCloudAvailable, !iCloudAvailable {
            parts.append("iCloud unavailable")
        } else if let iCloudSucceeded = record.iCloudSucceeded {
            parts.append(iCloudSucceeded ? "iCloud ok" : "iCloud failed")
        }
        if let loadedDocument = record.loadedDocument {
            parts.append(loadedDocument ? "loaded" : "not loaded")
        }
        if record.cloudKitMissingRecord == true {
            parts.append("CloudKit record missing")
        }
        if let mirroredDocument = record.mirroredDocument {
            parts.append(mirroredDocument ? "mirrored" : "mirror failed")
        }
        if record.stale == true {
            parts.append("stale mirror")
        }
        if let error = record.errorMessage, !error.isEmpty {
            parts.append(error)
        }
        return parts.joined(separator: " · ")
    }

    private func diagnosticAlertText(_ record: RefreshDiagnosticsAlertRecord, now: Date) -> String {
        var parts = [relativeDiagnosticTime(record.attemptedAt, now: now)]
        if record.succeeded {
            parts.append("succeeded")
        } else if record.channel == .localNotification, record.errorMessage == nil {
            parts.append("queued")
        } else {
            parts.append("failed")
        }
        parts.append("\(record.eventCount) event\(record.eventCount == 1 ? "" : "s")")
        if let status = record.lastHTTPStatus {
            parts.append("HTTP \(status)")
        }
        if let error = record.errorMessage, !error.isEmpty {
            parts.append(error)
        }
        return parts.joined(separator: " · ")
    }

    private func relativeDiagnosticTime(_ date: Date, now: Date) -> String {
        let seconds = max(Int(now.timeIntervalSince(date)), 0)
        if seconds < 60 { return "just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    var canSendWebhookTest: Bool {
        webhookSettings.isEnabled
            && !webhookURLDisplayText.isEmpty
            && !isSendingWebhookTest
            && !isWebhookTestCoolingDown
    }

    var webhookTestButtonText: String {
        if isSendingWebhookTest { return "Sending..." }
        if isWebhookTestCoolingDown { return "Sent" }
        return "Send Test"
    }

    private var isWebhookTestCoolingDown: Bool {
        guard let lastWebhookTestSentAt else { return false }
        return Date().timeIntervalSince(lastWebhookTestSentAt) < 30
    }

    var settingsAccounts: [LocalProviderAccountConfiguration] {
        AccountConfigurationDocument(updatedAt: .distantPast, accounts: accounts).settingsAccounts
    }

    var retiredSettingsAccounts: [LocalProviderAccountConfiguration] {
        accounts.filter { $0.isRetiredSource }
    }

    func load() {
        let result = store.load()
        accounts = result.document.accounts
        usageCreditExpiries = result.document.enteredUsageCreditExpiries
        let retiredHome = ContextPanelLocations.realUserHomeDirectory().appending(path: ".codex-lab")
        let prefix = retiredHome.standardizedFileURL.path + "/"
        let stillUsed = accounts.contains { account in
            [account.authPath, account.codexQuotaPath].compactMap { $0 }.contains {
                NSString(string: $0).expandingTildeInPath.hasPrefix(prefix)
            }
        }
        if result.status != .failure && !stillUsed {
            do { try bookmarkStore.removeBookmarks(under: retiredHome) }
            catch { errorMessage = "The unused Codex Lab folder permission could not be removed. Your account setup is preserved." }
        }
        var loadedAuthorizedPaths = Set(settingsAccounts.compactMap { account -> String? in
            guard let authPath = account.effectiveAuthPath else { return nil }
            guard account.connectorKind.requiresSecurityScopedAuthFile else { return nil }
            let expanded = NSString(string: authPath).expandingTildeInPath
            return bookmarkStore.hasReadableCurrentBookmark(for: expanded) || hasImportedCredential(for: account)
                ? expanded
                : nil
        })
        loadedAuthorizedPaths.formUnion(recentlyVerifiedAuthPaths)
        authorizedPaths = loadedAuthorizedPaths

        var loadedMissingPaths = Set(settingsAccounts.compactMap { account -> String? in
            guard let authPath = account.effectiveAuthPath else { return nil }
            guard account.connectorKind.requiresSecurityScopedAuthFile else { return nil }
            let expanded = NSString(string: authPath).expandingTildeInPath
            return bookmarkStore.hasReadableCurrentBookmark(for: expanded) || hasImportedCredential(for: account)
                ? nil
                : expanded
        })
        loadedMissingPaths.subtract(recentlyVerifiedAuthPaths)
        missingAuthPaths = loadedMissingPaths

        var loadedLegacyPaths = Set(settingsAccounts.compactMap { account -> String? in
            guard let authPath = account.effectiveAuthPath else { return nil }
            guard account.connectorKind.requiresSecurityScopedAuthFile else { return nil }
            let expanded = NSString(string: authPath).expandingTildeInPath
            guard !hasImportedCredential(for: account) else { return nil }
            return bookmarkStore.hasBookmark(for: expanded) && !bookmarkStore.hasCurrentBookmark(for: expanded) ? expanded : nil
        })
        loadedLegacyPaths.subtract(recentlyVerifiedAuthPaths)
        legacyAuthPaths = loadedLegacyPaths

        let usagePaths = promptCacheUsagePaths(for: accounts)
        var loadedUsagePaths = Set(usagePaths.filter { path in
            bookmarkStore.hasCurrentBookmark(for: path) && bookmarkStore.canResolveBookmark(for: path)
        })
        loadedUsagePaths.formUnion(recentlyVerifiedPromptCacheUsagePaths)
        authorizedPromptCacheUsagePaths = loadedUsagePaths

        var loadedMissingUsagePaths = Set(usagePaths.filter { path in
            !bookmarkStore.hasCurrentBookmark(for: path) || !bookmarkStore.canResolveBookmark(for: path)
        })
        loadedMissingUsagePaths.subtract(recentlyVerifiedPromptCacheUsagePaths)
        missingPromptCacheUsagePaths = loadedMissingUsagePaths

        savedWidgetPreferences = widgetPreferenceStores.load()
        backgroundRefreshSettings = backgroundRefreshSettingsStore.load()
        reloadBackgroundRefreshRegistrationDiagnostic()
        limitWarningSettings = limitWarningSettingsStore.load()
        webhookSettings = webhookSettingsStore.load()
        webhookDeliveryState = webhookDeliveryStateStore.load()
        refreshWebhookURLDisplayText()
        status = result.status
        if errorMessage == nil {
            errorMessage = result.errorMessage
        }
    }

    func setBackgroundRefreshEnabled(_ isEnabled: Bool) {
        var updated = backgroundRefreshSettings
        updated.isEnabled = isEnabled
        if saveBackgroundRefreshSettings(updated) {
            reconcileRefreshAgentRegistration(settings: updated)
            if updated.isEnabled {
                RefreshAgentRegistration.repairIfEnabledAgentDoesNotLaunch(
                    settingsStore: backgroundRefreshSettingsStore
                ) { [weak self] _ in
                    self?.reloadBackgroundRefreshRegistrationDiagnostic()
                }
            }
        }
    }

    func setBackgroundRefreshInterval(_ minutes: Int) {
        var updated = backgroundRefreshSettings
        updated.setIntervalMinutes(minutes)
        if saveBackgroundRefreshSettings(updated) {
            reconcileRefreshAgentRegistration(settings: updated)
        }
    }

    func setLimitWarningsEnabled(_ isEnabled: Bool) {
        if isEnabled {
            Task { await enableLimitWarningNotifications() }
        } else {
            var updated = limitWarningSettings
            updated.isEnabled = false
            if saveLimitWarningSettings(updated) {
                clearLimitWarningState()
            }
        }
    }

    func setLimitWarningThreshold(_ percent: Int) {
        var updated = limitWarningSettings
        updated.setThresholdPercentRemaining(percent)
        if saveLimitWarningSettings(updated) {
            clearLimitWarningState()
        }
    }

    func setLimitWarningSoundEnabled(_ isEnabled: Bool) {
        var updated = limitWarningSettings
        updated.playsSound = isEnabled
        _ = saveLimitWarningSettings(updated)
    }

    func setWebhookEnabled(_ isEnabled: Bool) {
        var updated = webhookSettings
        updated.isEnabled = isEnabled
        _ = saveWebhookSettings(updated)
    }

    func setWebhookPreset(_ preset: LimitWarningWebhookPreset) {
        var updated = webhookSettings
        updated.preset = preset
        saveWebhookSettingsAndResetState(updated)
    }

    func setWebhookDestinationLabel(_ label: String) {
        var updated = webhookSettings
        updated.setDestinationLabel(label)
        _ = saveWebhookSettings(updated)
    }

    func setWebhookMentionText(_ text: String) {
        var updated = webhookSettings
        updated.setMentionText(text)
        _ = saveWebhookSettings(updated)
    }

    func saveWebhookURL() {
        let trimmed = webhookURLInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = LimitWarningWebhookSecretStore.validatedWebhookURL(trimmed) else {
            errorMessage = "Webhook URL must be a valid https URL."
            return
        }
        let service = webhookDeliveryService
        let secretStore = webhookSecretStore
        Task { @MainActor [weak self] in
            do {
                try await service.updateConfiguration { try secretStore.saveWebhookURL(url) }
                self?.webhookURLInputText = ""
                self?.webhookURLDisplayText = Self.redactedWebhookURL(url)
                self?.webhookDeliveryState = .empty
            } catch {
                self?.errorMessage = "Webhook URL could not be saved: \(error.localizedDescription)"
            }
        }
    }

    func clearWebhookURL() {
        let service = webhookDeliveryService
        let secretStore = webhookSecretStore
        Task { @MainActor [weak self] in
            do {
                try await service.updateConfiguration { try secretStore.deleteWebhookURL() }
                self?.webhookURLDisplayText = ""
                self?.webhookURLInputText = ""
                self?.webhookDeliveryState = .empty
            } catch {
                self?.errorMessage = "Webhook URL could not be cleared: \(error.localizedDescription)"
            }
        }
    }

    func sendWebhookTest() {
        guard canSendWebhookTest else { return }
        isSendingWebhookTest = true
        Task {
            let service = webhookDeliveryService
            let result = await service.sendTest()
            await MainActor.run {
                webhookDeliveryState = webhookDeliveryStateStore.load()
                isSendingWebhookTest = false
                let sentAt = Date()
                lastWebhookTestSentAt = sentAt
                scheduleWebhookTestCooldownRefresh(sentAt: sentAt)
                if result.succeeded {
                    errorMessage = nil
                } else if let message = result.errorMessage {
                    errorMessage = "Webhook test failed: \(message)"
                } else {
                    errorMessage = "Webhook test could not be sent. Save a webhook URL first."
                }
            }
        }
    }

    @discardableResult
    private func saveBackgroundRefreshSettings(_ updated: BackgroundRefreshSettings) -> Bool {
        do {
            try backgroundRefreshSettingsStore.save(updated)
            backgroundRefreshSettings = updated
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    private func saveLimitWarningSettings(_ updated: LimitWarningSettings) -> Bool {
        do {
            try limitWarningSettingsStore.save(updated)
            limitWarningSettings = updated
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    private func saveWebhookSettings(_ updated: LimitWarningWebhookSettings) -> Bool {
        do {
            try webhookSettingsStore.save(updated)
            webhookSettings = updated
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func saveWebhookSettingsAndResetState(_ updated: LimitWarningWebhookSettings) {
        let service = webhookDeliveryService
        let settingsStore = webhookSettingsStore
        Task { @MainActor [weak self] in
            do {
                try await service.updateConfiguration { try settingsStore.save(updated) }
                self?.webhookSettings = updated
                self?.webhookDeliveryState = .empty
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    private func refreshWebhookURLDisplayText() {
        do {
            if let url = try webhookSecretStore.loadWebhookURL() {
                webhookURLDisplayText = Self.redactedWebhookURL(url)
            } else {
                webhookURLDisplayText = ""
            }
        } catch {
            webhookURLDisplayText = ""
        }
    }

    private static func redactedWebhookURL(_ url: URL) -> String {
        guard let host = url.host else { return "Saved webhook URL" }
        return "Saved webhook for \(host)"
    }

    private func clearLimitWarningState() {
        do {
            try limitWarningStateStore.save(.empty)
            try limitWarningPendingNotificationStore.save(.empty)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func scheduleWebhookTestCooldownRefresh(sentAt: Date) {
        webhookTestCooldownTask?.cancel()
        webhookTestCooldownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, self.lastWebhookTestSentAt == sentAt else { return }
            self.lastWebhookTestSentAt = nil
            self.webhookTestCooldownTask = nil
        }
    }

    @MainActor
    private func enableLimitWarningNotifications() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            var updated = limitWarningSettings
            updated.isEnabled = true
            _ = saveLimitWarningSettings(updated)
        case .notDetermined:
            do {
                let isAuthorized = try await center.requestAuthorization(options: [.alert, .sound])
                if isAuthorized {
                    var updated = limitWarningSettings
                    updated.isEnabled = true
                    _ = saveLimitWarningSettings(updated)
                } else {
                    var updated = limitWarningSettings
                    updated.isEnabled = false
                    _ = saveLimitWarningSettings(updated)
                    errorMessage = "Notifications are off for Context Panel. Enable them in System Settings to receive limit warnings."
                }
            } catch {
                var updated = limitWarningSettings
                updated.isEnabled = false
                _ = saveLimitWarningSettings(updated)
                errorMessage = "Limit warning notifications could not be enabled: \(error.localizedDescription)"
            }
        case .denied:
            var updated = limitWarningSettings
            updated.isEnabled = false
            _ = saveLimitWarningSettings(updated)
            errorMessage = "Notifications are off for Context Panel. Enable them in System Settings to receive limit warnings."
        @unknown default:
            var updated = limitWarningSettings
            updated.isEnabled = false
            _ = saveLimitWarningSettings(updated)
            errorMessage = "Context Panel could not read its notification permission. Check System Settings before enabling limit warnings."
        }
    }

    private func reconcileRefreshAgentRegistration(settings: BackgroundRefreshSettings) {
        do {
            try RefreshAgentRegistration.reconcile(settings: settings)
            reloadBackgroundRefreshRegistrationDiagnostic()
        } catch {
            let diagnostic = RefreshAgentRegistration.currentDiagnostic
            backgroundRefreshRegistrationDiagnostic = diagnostic
            setBackgroundRefreshRegistrationError(
                diagnostic?.userFacingMessage ??
                    "Background refresh could not be updated: \(error.localizedDescription)"
            )
        }
    }

    func reloadBackgroundRefreshRegistrationDiagnostic() {
        let diagnostic = RefreshAgentRegistration.currentDiagnostic
        backgroundRefreshRegistrationDiagnostic = diagnostic
        setBackgroundRefreshRegistrationError(diagnostic?.userFacingMessage)
    }

    private func setBackgroundRefreshRegistrationError(_ message: String?) {
        if errorMessage == backgroundRefreshRegistrationErrorMessage {
            errorMessage = nil
        }
        backgroundRefreshRegistrationErrorMessage = message
        if let message {
            errorMessage = message
        }
    }

    func addAccount(provider: Provider) {
        guard !isRemovingAccount else { return }
        if provider == .google {
            guard !settingsAccounts.contains(where: { $0.provider == .google }),
                  let account = AccountConfigurationStore.defaultDocument().accounts.first(where: { $0.provider == .google }) else { return }
            accounts.append(LocalProviderAccountConfiguration(id: "local-" + UUID().uuidString.lowercased(),
                provider: account.provider, connectorKind: account.connectorKind, displayName: account.displayName, restorationRequestedAt: Date()))
            saveAccounts()
            return
        }
        guard provider == .openAI || provider == .anthropic else { return }
        accounts.append(LocalProviderAccountConfiguration(
            id: "local-" + UUID().uuidString.lowercased(), provider: provider,
            connectorKind: provider == .openAI ? .codexRateLimits : .claudeOAuthUsage,
            // An empty Claude name uses the account's login (#760).
            displayName: provider == .anthropic ? "" : "\(provider.displayName) \(accounts.filter { $0.provider == provider }.count + 1)",
            authPath: nil,
            codexClient: provider == .openAI ? .codex : nil,
            restorationRequestedAt: Date()
        ))
        saveAccounts()
    }

    func addGrokAccount(name: String, credential: GrokBuildCredential) -> Bool {
        guard !isRemovingAccount else { return false }
        let account = LocalProviderAccountConfiguration(id: "local-" + UUID().uuidString.lowercased(),
            provider: .grok, connectorKind: .grokWeeklyUsage, displayName: name.isEmpty ? "Grok Premium" : name,
            restorationRequestedAt: Date())
        guard saveGrokCredential(credential, account: account) else { return false }
        accounts.append(account)
        if saveAccounts() { return true }
        accounts.removeAll { $0.id == account.id }
        try? credentialStore.delete(accountID: account.id)
        return false
    }

    func saveGrokCredential(_ credential: GrokBuildCredential, account: LocalProviderAccountConfiguration) -> Bool {
        guard !isRemovingAccount, account.connectorKind == .grokWeeklyUsage else { return false }
        do {
            try credentialStore.save(JSONEncoder().encode(credential), accountID: account.id)
            errorMessage = nil
            return true
        } catch {
            errorMessage = "Couldn’t save the Grok key in Keychain."
            return false
        }
    }

    func moveAccount(_ accountID: String, offset: Int) {
        guard !isRemovingAccount, let visibleIndex = settingsAccounts.firstIndex(where: { $0.id == accountID }) else { return }
        let destination = visibleIndex + offset
        guard settingsAccounts.indices.contains(destination),
              let sourceIndex = accounts.firstIndex(where: { $0.id == accountID }),
              let destinationIndex = accounts.firstIndex(where: { $0.id == settingsAccounts[destination].id }) else { return }
        accounts.swapAt(sourceIndex, destinationIndex)
        saveAccounts()
    }

    @discardableResult
    func renameAccount(_ accountID: String, name: String, logicalID: String? = nil, soleLogicalID: String? = nil) -> Bool {
        guard !isRemovingAccount else { return false }
        guard name.count <= 80,
              let index = accounts.firstIndex(where: { $0.id == accountID }) else { return false }
        let previousAccount = accounts[index]
        if let logicalID {
            var aliases = accounts[index].accountAliases ?? [:]
            aliases[logicalID] = name.isEmpty ? nil : name
            accounts[index].accountAliases = aliases
        } else {
            accounts[index].displayName = name
            if let soleLogicalID {
                accounts[index].accountAliases?[soleLogicalID] = nil
                for report in SnapshotRefreshStores.appDefault().primary.loadCurrent().snapshot?.reports ?? []
                    where report.accountID == soleLogicalID {
                    if let legacy = report.legacyAccountID { accounts[index].accountAliases?[legacy] = nil }
                }
            }
        }
        if saveAccounts() { return true }
        if let retainedIndex = accounts.firstIndex(where: { $0.id == accountID }) {
            accounts[retainedIndex] = previousAccount
        }
        return false
    }

    func removeAccount(_ accountID: String, onRemoved: @escaping () -> Void) {
        guard !isRemovingAccount else { return }
        isRemovingAccount = true
        Task { @MainActor in
            defer { isRemovingAccount = false }
            do {
                let scope = accounts.first { $0.id == accountID }?.provider == .grok
                    ? nil : await CompanionCloudKitSyncStoreFactory.make().currentUserScope()
                let snapshot = SnapshotRefreshStores.appDefault().primary.loadCurrent().snapshot
                guard let document = try await store.removeAccount(id: accountID, storedSnapshot: snapshot,
                    userScope: scope, deleteGrokCredential: { [credentialStore] in try credentialStore.delete(accountID: $0) }
                ) else {
                    errorMessage = "Another refresh is running. Try removing the account again in a moment."
                    return
                }
                if pendingClaudeOAuth?.accountID == accountID { cancelClaudeOAuth() }
                accounts = document.accounts
                errorMessage = nil
                reloadContextPanelWidgetTimeline()
                onRemoved()
            } catch {
                errorMessage = ConnectorRedactor.safeErrorDescription(error)
            }
        }
    }

    func setAuthPath(_ accountID: String, path: String) {
        guard !isRemovingAccount else { return }
        guard let index = accounts.firstIndex(where: { $0.id == accountID }),
              path != (accounts[index].authPath ?? "") else { return }
        // A new source must not continue polling the old imported credential.
        do {
            var candidate = accounts[index]
            candidate.authPath = path
            if candidate.provider == .openAI, candidate.isEnabled, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = try CodexHomeBinding.usingAuthFile(account: candidate, siblings: accounts)
            }
            try credentialStore.delete(accountID: accountID)
            accounts[index] = candidate
            saveAccounts()
        } catch let error as CodexHomeBindingError {
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = "The previous source could not be disconnected."
        }
    }

    func setWidgetAccountVisibility(_ accountID: String, isVisible: Bool) {
        guard !isRemovingAccount, let index = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        accounts[index].showInWidgets = isVisible
        // Preserve legacy paused accounts; active accounts keep collecting when hidden.
        saveAccounts()
    }
    func setAgentUse(_ accountID: String, _ agentUse: AgentUse, reports: [StoredProviderReport]) {
        guard !isRemovingAccount, accounts.contains(where: { $0.id == accountID }) else { return }
        let notice = accounts.setAgentUse(accountID, agentUse, reports: reports)
        agentUseNotice = notice.map { (accountID, $0) }
        saveAccounts()
    }
    func setAccount(_ accountID: String, isEnabled: Bool) {
        guard !isRemovingAccount else { return }
        guard let index = accounts.firstIndex(where: { $0.id == accountID && !$0.isRetiredSource }) else { return }
        do {
            if isEnabled, accounts[index].provider == .openAI,
               let path = accounts[index].authPath, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = try CodexHomeBinding.usingAuthFile(account: accounts[index], siblings: accounts)
            }
            accounts[index].isEnabled = isEnabled
            saveAccounts()
        } catch { errorMessage = ConnectorRedactor.safeErrorDescription(error) }
    }

    func copyAntigravityBridgeSetupCommand() {
        copyAntigravityBridgeCommand(
            GoogleAntigravityUsageSetup.setupCommand(applicationBundleURL: Bundle.main.bundleURL),
            notice: "Copied setup command. Paste into Terminal to add the Context Panel hook, then restart existing AGY sessions. Other hooks stay in place."
        )
    }

    func copyAntigravityBridgeRemovalCommand() {
        copyAntigravityBridgeCommand(
            GoogleAntigravityUsageSetup.removeCommand,
            notice: "Copied removal command. Paste into Terminal, restart existing AGY sessions, then use Forget in Context Panel."
        )
    }

    func forgetAntigravityBridgeData() {
        do {
            try antigravityBridgeStore?.delete()
            noticeMessage = "Cleared saved Antigravity usage."
            errorMessage = nil
        } catch {
            noticeMessage = nil
            errorMessage = "Antigravity bridge data could not be forgotten."
        }
    }

    private func copyAntigravityBridgeCommand(_ command: String, notice: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(command, forType: .string) else {
            noticeMessage = nil
            errorMessage = "The Antigravity bridge command could not be copied."
            return
        }
        errorMessage = nil
        noticeMessage = notice
    }

    func setWidgetMainLimit(_ preference: WidgetMainLimitPreference, isVisible: Bool) {
        var updated = widgetPreferences
        updated.setMainLimit(provider: preference.provider, window: preference.window, isVisible: isVisible)
        saveWidgetPreferences(updated)
    }

    func moveWidgetMainLimits(from source: IndexSet, to destination: Int) {
        var updated = widgetPreferences
        updated.moveMainLimits(fromOffsets: source, toOffset: destination)
        saveWidgetPreferences(updated)
    }

    private func saveWidgetPreferences(_ updated: WidgetDisplayPreferences) {
        do {
            try widgetPreferenceStores.save(updated)
            savedWidgetPreferences = updated
            reloadContextPanelWidgetTimeline()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    /// Saves the day as its start, so credits left when that day begins count as expiring unused.
    func setUsageCreditExpiry(_ provider: Provider, _ date: Date?) {
        guard !isRemovingAccount else { return }
        do {
            let loaded = store.load()
            guard loaded.status != .failure else { throw AccountConfigurationMutationError.unreadableConfiguration }
            var document = loaded.document
            document.setEnteredUsageCreditExpiry(provider, date.map { Calendar.current.startOfDay(for: $0) })
            document.updatedAt = Date()
            try store.save(document)
            usageCreditExpiries = document.enteredUsageCreditExpiries
        } catch { errorMessage = error.localizedDescription }
    }

    private func saveAccounts() -> Bool {
        guard !isRemovingAccount else { return false }
        do {
            let loaded = store.load()
            guard loaded.status != .failure else { throw AccountConfigurationMutationError.unreadableConfiguration }
            var document = loaded.document
            document.updatedAt = Date()
            accounts.removeAll { document.removedAccountIDs.contains($0.id) }
            document.accounts = accounts
            try store.save(document)
            reloadContextPanelWidgetTimeline()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func needsAuthorization(_ account: LocalProviderAccountConfiguration) -> Bool {
        guard account.isEnabled else { return false }
        if let path = account.codexQuotaPath {
            let expanded = NSString(string: path).expandingTildeInPath
            return !bookmarkStore.hasCurrentBookmark(for: expanded) || !bookmarkStore.canResolveBookmark(for: expanded)
        }
        if account.connectorKind == .claudeOAuthUsage || account.connectorKind == .grokWeeklyUsage {
            return !hasImportedCredential(for: account)
        }
        if account.connectorKind == .googleAntigravityQuota {
            return antigravityBridgeSnapshot() == nil
        }
        guard let authPath = account.effectiveAuthPath else { return false }
        guard account.connectorKind.requiresSecurityScopedAuthFile else { return false }
        let expanded = NSString(string: authPath).expandingTildeInPath
        return !bookmarkStore.hasReadableCurrentBookmark(for: expanded) && !hasImportedCredential(for: account)
    }

    func hasSavedAuthorization(_ account: LocalProviderAccountConfiguration) -> Bool {
        if let path = account.codexQuotaPath {
            let expanded = NSString(string: path).expandingTildeInPath
            return bookmarkStore.hasCurrentBookmark(for: expanded) && bookmarkStore.canResolveBookmark(for: expanded)
        }
        if account.connectorKind == .claudeOAuthUsage || account.connectorKind == .grokWeeklyUsage {
            return hasImportedCredential(for: account)
        }
        if account.connectorKind == .googleAntigravityQuota {
            return antigravityBridgeSnapshot() != nil
        }
        guard let authPath = account.effectiveAuthPath else { return false }
        guard account.connectorKind.requiresSecurityScopedAuthFile else { return false }
        let expanded = NSString(string: authPath).expandingTildeInPath
        return authorizedPaths.contains(expanded)
    }

    func needsPromptCacheUsageAuthorization(_ account: LocalProviderAccountConfiguration) -> Bool {
        guard account.isEnabled, account.supportsPromptCacheTelemetry else { return false }
        return !promptCacheUsagePaths(for: [account]).allSatisfy { authorizedPromptCacheUsagePaths.contains($0) }
    }

    func hasSavedPromptCacheUsageAuthorization(_ account: LocalProviderAccountConfiguration) -> Bool {
        guard account.supportsPromptCacheTelemetry else { return false }
        let paths = promptCacheUsagePaths(for: [account])
        return !paths.isEmpty && paths.allSatisfy { authorizedPromptCacheUsagePaths.contains($0) }
    }

    func hasLegacyAuthorization(_ account: LocalProviderAccountConfiguration) -> Bool {
        guard account.isEnabled else { return false }
        guard let authPath = account.effectiveAuthPath else { return false }
        guard account.connectorKind.requiresSecurityScopedAuthFile else { return false }
        let expanded = NSString(string: authPath).expandingTildeInPath
        return legacyAuthPaths.contains(expanded)
    }

    func canAuthorizeAuthFile(for account: LocalProviderAccountConfiguration) -> Bool {
        account.connectorKind.requiresSecurityScopedAuthFile && account.codexQuotaPath == nil
    }

    func canAuthorizePromptCacheUsage(for account: LocalProviderAccountConfiguration) -> Bool {
        account.supportsPromptCacheTelemetry
    }

    func canManageOAuth(for account: LocalProviderAccountConfiguration) -> Bool {
        account.connectorKind == .claudeOAuthUsage
    }

    func authorizationSummary(
        for account: LocalProviderAccountConfiguration,
        storedSnapshot: StoredUsageSnapshot?
    ) -> SettingsAccountRefreshSummary {
        if account.connectorKind == .googleAntigravityQuota {
            guard let snapshot = antigravityBridgeSnapshot() else {
                return SettingsAccountRefreshSummary(text: "Setup required", status: .unknown)
            }
            let activeBuckets = snapshot.buckets.filter { !$0.isDisabled }
            if activeBuckets.isEmpty || activeBuckets.allSatisfy({ $0.remainingFraction == nil }) {
                return SettingsAccountRefreshSummary(text: "Connected · No usage yet", status: .unknown)
            }
            if activeBuckets.contains(where: { bucket in
                guard let resetsAt = bucket.resetsAt else { return false }
                return resetsAt > snapshot.observedAt && resetsAt <= Date()
            }) {
                return SettingsAccountRefreshSummary(text: "Connected · Waiting for a reading after reset", status: .healthy)
            }
            return SettingsAccountRefreshSummary(text: "Connected", status: .healthy)
        }

        if account.connectorKind == .grokWeeklyUsage {
            let report = storedSnapshot?.reports.filter { account.matchesProviderReport($0) }
                .max { $0.generatedAt < $1.generatedAt }
            if report?.accessState.kind == .signInRejected {
                return SettingsAccountRefreshSummary(text: "Key rejected", status: .failure)
            }
            let saved = hasSavedAuthorization(account)
            return SettingsAccountRefreshSummary(text: saved ? "Key saved" : "Key required",
                                                 status: saved ? .healthy : .unknown)
        }

        if account.connectorKind == .claudeOAuthUsage,
           let report = storedSnapshot?.reports
            .filter({ account.matchesProviderReport($0) })
            .max(by: { $0.generatedAt < $1.generatedAt }),
           report.requiresCredentialReconnect {
            return SettingsAccountRefreshSummary(text: "Reconnect required", status: .failure)
        }

        let text = switch account.connectorKind {
        case .claudeOAuthUsage, .grokWeeklyUsage:
            "Connected"
        case .googleAntigravityQuota:
            "Setup required"
        case .codexRateLimits:
            "File saved"
        }
        let status: UsageStatus = switch account.connectorKind {
        case .googleAntigravityQuota:
            .unknown
        case .claudeOAuthUsage, .codexRateLimits, .grokWeeklyUsage:
            .healthy
        }
        return SettingsAccountRefreshSummary(text: text, status: status)
    }

    func disconnectOAuth(for account: LocalProviderAccountConfiguration) async -> Bool {
        guard canManageOAuth(for: account) else { return false }
        if pendingClaudeOAuth?.accountID == account.id {
            cancelClaudeOAuth()
        }
        let accountIDs = oauthCredentialAccountIDs(for: account)
        let credentialStore = credentialStore
        do {
            guard try await Self.deleteOAuthCredentials(
                accountIDs: accountIDs,
                credentialStore: credentialStore
            ) else {
                errorMessage = "Another refresh is still running. Try disconnecting again in a moment."
                return false
            }
            errorMessage = nil
            load()
            reloadContextPanelWidgetTimeline()
            return true
        } catch {
            errorMessage = error.localizedDescription
        }
        return false
    }

    private nonisolated static func deleteOAuthCredentials(
        accountIDs: [String],
        credentialStore: ProviderCredentialStore
    ) async throws -> Bool {
        let lock = SnapshotRefreshLock.appDefault()
        let startedAt = ContinuousClock.now
        while !Task.isCancelled {
            if let _ = try await lock.withLock({
                for accountID in accountIDs {
                    try credentialStore.delete(accountID: accountID)
                }
            }) {
                return true
            }
            guard startedAt.duration(to: ContinuousClock.now) < .seconds(30) else {
                return false
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CancellationError()
    }

    private func oauthCredentialAccountIDs(for account: LocalProviderAccountConfiguration) -> [String] {
        account.oauthCredentialAccountIDs
    }

    func refreshSummary(for account: LocalProviderAccountConfiguration, storedSnapshot: StoredUsageSnapshot?) -> SettingsAccountRefreshSummary? {
        guard account.isEnabled else { return nil }
        guard !needsAuthorization(account) else { return nil }
        guard !hasLegacyAuthorization(account) else { return nil }

        guard let storedSnapshot else {
            return SettingsAccountRefreshSummary(text: "No update yet", status: .unknown)
        }
        let reports = storedSnapshot.reports.filter { account.matchesProviderReport($0) }
        guard !reports.isEmpty else {
            return SettingsAccountRefreshSummary(text: "No update yet", status: .unknown)
        }

        let refreshSubject = refreshSubjectText(for: account)
        if reports.contains(where: \.requiresCredentialReconnect) {
            return SettingsAccountRefreshSummary(
                text: "Last \(refreshSubject) failed; reconnect required",
                status: .failure
            )
        }
        if !reports.reconnectBlockingFailures(coveredBy: storedSnapshot.snapshot.limits).isEmpty {
            return SettingsAccountRefreshSummary(text: "Couldn't update usage. See Diagnostics.", status: .failure)
        }
        if reports.contains(where: { $0.status == .stale }) {
            return SettingsAccountRefreshSummary(text: "Showing an older reading.", status: .stale)
        }
        if reports.contains(where: { $0.status == .unknown }) {
            return SettingsAccountRefreshSummary(text: "Waiting for a reading.", status: .unknown)
        }

        let successfulReports = reports.filter { report in
            report.status != .failure && report.status != .stale && report.status != .unknown
        }
        guard !successfulReports.isEmpty else {
            return SettingsAccountRefreshSummary(text: "No reading available.", status: .unknown)
        }
        let count = successfulReports.count
        let accountText: String
        if account.connectorKind == .codexRateLimits, count > 1 {
            accountText = "\(count) OpenAI accounts"
        } else {
            accountText = successfulReports.first?.accountName ?? account.displayName
        }
        return SettingsAccountRefreshSummary(text: "Last update worked for \(accountText).", status: .healthy)
    }

    private func refreshSubjectText(for account: LocalProviderAccountConfiguration) -> String {
        switch account.connectorKind {
        case .codexRateLimits:
            "OpenAI refresh"
        case .googleAntigravityQuota:
            "Google refresh"
        case .claudeOAuthUsage:
            "Claude refresh"
        case .grokWeeklyUsage:
            "Grok refresh"
        }
    }

    func authorizeClaudeOAuth(for account: LocalProviderAccountConfiguration) {
        guard account.connectorKind == .claudeOAuthUsage else { return }
        do {
            claudeOAuthCompletionTask?.cancel()
            claudeOAuthCompletionTask = nil
            let flow = try PendingClaudeOAuth(accountID: account.id)
            pendingClaudeOAuth = flow
            completingClaudeOAuthState = nil
            isCompletingClaudeOAuth = false
            isClaudeOAuthCodeSheetPresented = true
            contextPanelLogger.info("Claude OAuth connect clicked for accountID=\(account.id, privacy: .private)")
            let opened = NSWorkspace.shared.open(flow.authorizationURL)
            contextPanelLogger.info("Claude OAuth authorization URL open result=\(opened, privacy: .public)")
            if !opened {
                errorMessage = "Claude authorization did not open automatically. Use the link in the Connect Claude sheet."
            }
        } catch {
            contextPanelLogger.error("Claude OAuth connect failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
            errorMessage = error.localizedDescription
        }
    }

    func cancelClaudeOAuth() {
        claudeOAuthCompletionTask?.cancel()
        claudeOAuthCompletionTask = nil
        pendingClaudeOAuth = nil
        completingClaudeOAuthState = nil
        isCompletingClaudeOAuth = false
    }

    func completeClaudeOAuth(code: String, onConnected: @escaping () -> Void) {
        guard let flow = pendingClaudeOAuth else { return }
        let authorizationCode = ClaudeOAuthFlow.normalizedAuthorizationCode(from: code)
        guard !authorizationCode.code.isEmpty else { return }
        isCompletingClaudeOAuth = true
        completingClaudeOAuthState = flow.state
        contextPanelLogger.info("Claude OAuth code exchange started")
        let exchangeService = ClaudeOAuthCodeExchangeService(credentialStore: credentialStore)
        let flowAccountID = flow.accountID
        let flowState = flow.state
        claudeOAuthCompletionTask?.cancel()
        claudeOAuthCompletionTask = Task { [weak self] in
            do {
                _ = try await exchangeService.exchangeAndCommit(
                    authorizationCode: authorizationCode,
                    codeVerifier: flow.pkce.verifier,
                    state: flow.state,
                    redirectURI: flow.redirectURI
                ) { [weak self] encodedCredentials in
                    guard let self else { throw CancellationError() }
                    try await self.commitClaudeOAuthCredentials(
                        encodedCredentials,
                        accountID: flowAccountID,
                        state: flowState
                    )
                }
                await MainActor.run {
                    guard let self else { return }
                    guard self.pendingClaudeOAuth?.accountID == flow.accountID,
                          self.pendingClaudeOAuth?.state == flow.state
                    else {
                        contextPanelLogger.info("Claude OAuth code exchange ignored because the flow is no longer active")
                        if self.completingClaudeOAuthState == flow.state {
                            self.isCompletingClaudeOAuth = false
                            self.completingClaudeOAuthState = nil
                        }
                        return
                    }
                    contextPanelLogger.info("Claude OAuth code exchange succeeded")
                    self.pendingClaudeOAuth = nil
                    self.claudeOAuthCompletionTask = nil
                    self.isCompletingClaudeOAuth = false
                    self.completingClaudeOAuthState = nil
                    self.isClaudeOAuthCodeSheetPresented = false
                    self.errorMessage = nil
                    self.authorizationRefreshCounter += 1
                    onConnected()
                }
            } catch {
                await MainActor.run {
                    contextPanelLogger.error("Claude OAuth code exchange failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
                    guard let self else { return }
                    if self.completingClaudeOAuthState == flow.state {
                        self.claudeOAuthCompletionTask = nil
                        self.isCompletingClaudeOAuth = false
                        self.completingClaudeOAuthState = nil
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func commitClaudeOAuthCredentials(_ data: Data, accountID: String, state: String) throws {
        guard !Task.isCancelled,
              pendingClaudeOAuth?.accountID == accountID,
              pendingClaudeOAuth?.state == state,
              completingClaudeOAuthState == state
        else {
            throw CancellationError()
        }
        try credentialStore.save(data, accountID: accountID)
    }

    func authorizeAuthFile(for account: LocalProviderAccountConfiguration, onVerified: @escaping () -> Void = {}) {
        guard let authPath = account.effectiveAuthPath else { return }
        guard account.connectorKind.requiresSecurityScopedAuthFile else { return }
        let expanded = NSString(string: authPath).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expanded)

        let panel = NSOpenPanel()
        panel.message = "Select \(fileURL.lastPathComponent) for \(account.displayName)."
        panel.prompt = "Select File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = fileURL.deletingLastPathComponent()
        panel.nameFieldStringValue = fileURL.lastPathComponent
        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.json]
        } else {
            panel.allowedFileTypes = ["json"]
        }

        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            guard url.lastPathComponent == fileURL.lastPathComponent else {
                errorMessage = "Select \(fileURL.lastPathComponent) for \(account.displayName)."
                return
            }
            do {
                try bookmarkStore.createAndStoreBookmark(for: url, path: expanded)
                guard bookmarkStore.canReadBookmark(for: expanded) else {
                    errorMessage = "File access could not be verified for \(account.displayName)."
                    missingAuthPaths.insert(expanded)
                    authorizedPaths.remove(expanded)
                    return
                }
                try credentialStore.save(try bookmarkStore.readData(for: expanded) ?? Data(), accountID: account.id)
                authorizedPaths.insert(expanded)
                missingAuthPaths.remove(expanded)
                legacyAuthPaths.remove(expanded)
                recentlyVerifiedAuthPaths.insert(expanded)
                errorMessage = nil
                onVerified()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func useCodexAuthFile(_ accountID: String) {
        guard let index = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        do {
            accounts[index] = try CodexHomeBinding.usingAuthFile(account: accounts[index], siblings: accounts)
            saveAccounts()
        } catch { errorMessage = ConnectorRedactor.safeErrorDescription(error) }
    }

    func authorizeCodexHome(for account: LocalProviderAccountConfiguration, onVerified: @escaping () -> Void = {}) {
        let panel = NSOpenPanel()
        panel.message = "Choose the folder Codex uses for this account so Context Panel can read its usage."
        panel.prompt = "Choose Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = ContextPanelLocations.realUserHomeDirectory()
        panel.begin { [weak self] response in
            guard let self, response == .OK, let home = panel.url else { return }
            self.connectCodexHome(for: account, home: home, onVerified: onVerified)
        }
    }

    func connectCodexHome(for account: LocalProviderAccountConfiguration, home: URL, scopeRoot: URL? = nil,
                          onVerified: @escaping () -> Void = {}) {
            Task { @MainActor in
                let root = scopeRoot ?? home
                let scoped = root.startAccessingSecurityScopedResource()
                defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                do {
                    guard let revised = try await CodexHomeBinding.commit(
                        accountID: account.id, home: home, accountStore: self.store,
                        bookmarkStore: self.bookmarkStore,
                        deleteImportedCredential: { [credentialStore = self.credentialStore] id in
                            try credentialStore.delete(accountID: id)
                        }
                    ) else {
                        self.errorMessage = "Another refresh is running. Try connecting the home again in a moment."
                        return
                    }
                    self.accounts = revised.accounts
                    reloadContextPanelWidgetTimeline()
                    self.errorMessage = nil
                    onVerified()
                } catch {
                    self.errorMessage = ConnectorRedactor.safeErrorDescription(error)
                }
            }
    }

    func addCodexAccount(name: String, home: URL, scopeRoot: URL?, onCompletion: @escaping (Bool) -> Void) {
        let account = LocalProviderAccountConfiguration(id: "local-" + UUID().uuidString.lowercased(),
            provider: .openAI, connectorKind: .codexRateLimits, displayName: name, codexClient: .codex, restorationRequestedAt: Date())
        Task { @MainActor in
            let root = scopeRoot ?? home
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            do {
                guard let revised = try await CodexHomeBinding.add(account: account, home: home,
                    accountStore: store, bookmarkStore: bookmarkStore) else {
                    errorMessage = "A refresh is running. Your account has not been added; try Add account again in a moment."
                    onCompletion(false)
                    return
                }
                accounts = revised.accounts
                errorMessage = nil
                reloadContextPanelWidgetTimeline()
                onCompletion(true)
            } catch {
                errorMessage = ConnectorRedactor.safeErrorDescription(error)
                onCompletion(false)
            }
        }
    }

    func findCodexHomes(onFound: @escaping (URL, [URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.message = "Choose your Codex accounts folder, or a single Codex home."
        panel.prompt = "Find accounts"
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.directoryURL = ContextPanelLocations.realUserHomeDirectory()
        panel.begin { [weak self] response in
            guard let self, response == .OK, let root = panel.url else { return }
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            do {
                let homes = try CodexHomeDiscovery.find(in: root)
                onFound(root, homes)
            } catch { self.errorMessage = "This folder could not be searched." }
        }
    }

    func authorizeCodexQuota(for account: LocalProviderAccountConfiguration, onVerified: @escaping () -> Void = {}) {
        let panel = NSOpenPanel()
        panel.message = "Select this account's sessions folder. Quota events do not identify the login; choose a folder used only by this account. No login files are read or copied."
        panel.prompt = "Select Sessions"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if let path = account.codexQuotaPath {
            panel.directoryURL = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        } else if let path = account.authPath {
            panel.directoryURL = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
                .deletingLastPathComponent()
        }
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url,
                  let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
            guard !CodexHomeBinding.isSharedSessionMismatch(account: accounts[index], sessions: url, siblings: accounts) else {
                errorMessage = "More than one account uses this folder. Choose the sessions folder for just this account."
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try bookmarkStore.createAndStoreBookmark(for: url, path: url.path)
                guard bookmarkStore.canResolveBookmark(for: url.path) else {
                    errorMessage = "Couldn't open this sessions folder. Choose it again."
                    return
                }
                accounts[index].codexQuotaPath = url.path
                saveAccounts()
                errorMessage = nil
                onVerified()
            } catch {
                errorMessage = "Couldn't save access to this sessions folder. Choose it again."
            }
        }
    }

    func authorizePromptCacheUsage(for account: LocalProviderAccountConfiguration, onVerified: @escaping () -> Void = {}) {
        guard let usageDirectory = account.promptCacheDirectory else { return }

        let panel = NSOpenPanel()
        panel.message = "Choose the \(account.effectiveCodexClient?.telemetryFolderName ?? "usage") folder for \(account.displayName). Context Panel reads token counts and leaves your conversations private."
        panel.prompt = "Select Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = usageDirectory

        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
            let expectedPath = ContextPanelLocations.normalizedPath(usageDirectory.path)
            guard ContextPanelLocations.promptCacheDirectorySelectionMatches(selected: url, expected: usageDirectory) else {
                errorMessage = "Choose \(ConnectorRedactor.redactedPath(expectedPath)) to see cache stats for \(account.displayName)."
                return
            }
            do {
                try bookmarkStore.createAndStoreBookmark(for: url, path: expectedPath)
                guard bookmarkStore.canResolveBookmark(for: expectedPath) else {
                    errorMessage = "Couldn't open the usage folder for \(account.displayName)."
                    missingPromptCacheUsagePaths.insert(expectedPath)
                    authorizedPromptCacheUsagePaths.remove(expectedPath)
                    return
                }
                authorizedPromptCacheUsagePaths.insert(expectedPath)
                missingPromptCacheUsagePaths.remove(expectedPath)
                recentlyVerifiedPromptCacheUsagePaths.insert(expectedPath)
                errorMessage = nil
                onVerified()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func codexSourceWarning(for account: LocalProviderAccountConfiguration, snapshot: StoredUsageSnapshot?) -> String? {
        guard account.isEnabled, account.connectorKind == .codexRateLimits, account.codexQuotaPath == nil,
              let path = account.effectiveAuthPath else { return nil }
        let expanded = NSString(string: path).expandingTildeInPath
        let available = (!ContextPanelLocations.isRunningInAppSandbox && FileManager.default.isReadableFile(atPath: expanded))
            || (try? bookmarkStore.withResolvedURL(for: expanded) { url in
                (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }) == true
        let sourceState = CodexHomeBinding.sourceState(
            account: account, authFileAvailable: available, hasSavedLogin: hasImportedCredential(for: account)
        )
        if sourceState == .unavailableUsingSavedLogin {
            return "Can't reach this account's folder. Using its saved sign-in."
        }
        guard sourceState == .unavailable else { return nil }
        let accountIDs = Set(snapshot?.reports.filter { account.matchesProviderReport($0) }.map(\.accountID) ?? [])
        let hasReading = snapshot?.snapshot.limits.contains { limit in
            limit.provider == account.provider && (
                limit.configuredAccountID == account.id || (
                    limit.configuredAccountID == nil && accountIDs.contains(limit.accountID)
                )
            )
        } ?? false
        return hasReading
            ? "Can't reach this account's folder. Showing the last reading."
            : "Can't reach this account's folder."
    }

    func detailText(for account: LocalProviderAccountConfiguration) -> String {
        if !account.isEnabled {
            return "Off · \(ConnectorRedactor.redactedPath(account.effectiveAuthPath ?? detailSourceLabel(for: account)))"
        }
        let path = account.effectiveAuthPath ?? detailSourceLabel(for: account)
        return "\(setupInstruction(for: account)) · \(ConnectorRedactor.redactedPath(path))"
    }

    func promptCacheUsageDetailText(for account: LocalProviderAccountConfiguration) -> String? {
        guard let path = account.promptCacheDirectory?.path else { return nil }
        let detail: String
        switch account.effectiveCodexClient {
        case .codex: detail = "Recent Codex sessions in this folder"
        default: detail = "Usage folder"
        }
        return "\(detail) · \(ConnectorRedactor.redactedPath(path))"
    }

    private func detailSourceLabel(for account: LocalProviderAccountConfiguration) -> String {
        switch account.connectorKind {
        case .googleAntigravityQuota:
            return "Antigravity usage"
        case .claudeOAuthUsage:
            return "Claude OAuth"
        case .grokWeeklyUsage:
            return "Grok Build key"
        default:
            return account.connectorKind.rawValue
        }
    }

    private func setupInstruction(for account: LocalProviderAccountConfiguration) -> String {
        if account.codexQuotaPath != nil { return "Use Codex on this account to get a new reading" }
        switch account.connectorKind {
        case .codexRateLimits:
            if account.effectiveCodexClient == .codex {
                return "Select auth.json for Codex"
            }
            return "Select the OpenAI CLI auth JSON file"
        case .googleAntigravityQuota:
            return "Click Copy Setup and paste the command into Terminal. Restart any open AGY sessions. Context Panel reads your usage when AGY runs, and which Google account is signed in so your other devices can show it."
        case .claudeOAuthUsage:
            return "Connect Claude with OAuth for automatic background refresh"
        case .grokWeeklyUsage:
            return "Add a Grok Build key in Settings"
        }
    }

    private func promptCacheUsagePaths(for accounts: [LocalProviderAccountConfiguration]) -> [String] {
        Array(Set(accounts.compactMap { account -> String? in
            guard account.isEnabled, let path = account.promptCacheDirectory?.path else { return nil }
            return ContextPanelLocations.normalizedPath(path)
        })).sorted()
    }

    private func hasImportedCredential(for account: LocalProviderAccountConfiguration) -> Bool {
        switch account.connectorKind {
        case .googleAntigravityQuota:
            return antigravityBridgeSnapshot() != nil
        case .claudeOAuthUsage:
            return oauthCredentialAccountIDs(for: account).contains { accountID in
                (try? credentialStore.load(accountID: accountID)) != nil
            }
        case .grokWeeklyUsage:
            return (try? credentialStore.contains(accountID: account.id)) == true
        case .codexRateLimits:
            return (try? credentialStore.load(accountID: account.id)) != nil
        }
    }

    private func antigravityBridgeSnapshot() -> GoogleAntigravityUsageSnapshot? {
        try? antigravityBridgeStore?.load()
    }

}

private struct PendingClaudeOAuth {
    let accountID: String
    let pkce: OAuthPKCEChallenge
    let state: String
    let redirectURI: String
    let authorizationURL: URL

    init(accountID: String) throws {
        self.accountID = accountID
        pkce = try OAuthPKCE.makeChallenge()
        state = try OAuthPKCE.makeChallenge(byteCount: 24).verifier
        redirectURI = ClaudeOAuthFlow.manualRedirectURI
        authorizationURL = try ClaudeOAuthFlow.authorizationURL(codeChallenge: pkce.challenge, state: state, redirectURI: redirectURI)
    }
}

private extension AccountConnectorKind {
    var requiresSecurityScopedAuthFile: Bool {
        switch self {
        case .codexRateLimits:
            return true
        case .googleAntigravityQuota, .claudeOAuthUsage, .grokWeeklyUsage:
            return false
        }
    }
}

struct AccountsSidebar: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    @Binding var selection: AppNavigationSelection?
    var fixedPresentationDate: Date? = nil
    private var presentationDate: Date { fixedPresentationDate ?? Date() }

    var body: some View {
        List(selection: Binding(
            get: { selection?.sidebarSelection(in: snapshot) },
            set: { selection = $0 }
        )) {
            Section {
                Label("Overview", systemImage: "gauge.medium")
                    .tag(AppNavigationSelection.overview)
                Label("Deadlines", systemImage: "calendar.badge.clock")
                    .tag(AppNavigationSelection.deadlines)
                if model.shouldShowReconnectNavigation {
                    Label(model.attentionNavigationTitle, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(CPTheme.statusColor(.failure))
                        .tag(AppNavigationSelection.reconnect)
                }
            }
            Section(AccountTerms.accounts) {
                let overview = model.accountOverview(at: presentationDate)
                let totals = overview.providerTotals(now: presentationDate)
                let reports = model.storedSnapshot?.reports ?? []
                ForEach(Provider.allCases) { provider in
                    let accounts = overview.accounts.filter { $0.metadata.provider == provider }
                    let summaries = snapshot.mainLimitSummaries.filter { $0.provider == provider }
                    let providerTotal = totals.first(where: { $0.provider == provider })
                    let providerResetCredits = overview.bankedResetHolders(provider: provider)
                    let coverage = AccountTerms.coverageOutlook(overview.paceForecast(provider: provider), now: presentationDate)
                    let spokenHeader = providerAccessibilityLabel(provider: provider, total: providerTotal, coverage: coverage.line,
                                                                   resetCredits: providerResetCredits)
                    if !accounts.isEmpty || shouldShowProviderNavigation(provider: provider, summaries: summaries, reports: reports) {
                        Button { selection = .provider(provider) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                ProviderBadge(provider: provider)
                                Text(provider.accountDisplayName).font(.system(size: 13, weight: .semibold))
                                StatusMark(status: providerStatusIncludingAccessAlerts(provider: provider,
                                    baseStatuses: summaries.map(\.status), alerts: model.providerAccessAlerts), size: 7)
                                if let providerResetCredits {
                                    Image(systemName: "arrow.counterclockwise.circle")
                                        .help(resetCreditHelpText(providerResetCredits))
                                        .accessibilityLabel(AccountTerms.bankedResets)
                                }
                            }
                            if let total = totals.first(where: { $0.provider == provider }) {
                                Text(AccountTerms.sidebarRemaining(total))
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text(AccountTerms.unknown).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(spokenHeader)
                        .accessibilityHint("Opens provider usage, limits and history")
                        .tag(AppNavigationSelection.provider(provider))
                        ForEach(accounts) { account in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(account.metadata.label).font(.system(size: 13, weight: .medium)).lineLimit(2)
                                Text(AccountTerms.tightest + " " + account.remainingText + " " + AccountTerms.left)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.leading, 12)
                            .tag(AppNavigationSelection.providerAccount(provider, account.id))
                            .accessibilityLabel(account.accessibilityText)
                        }
                    }
                }
            }
        }
        .navigationTitle("Context Panel")
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Button {
                    Task { await model.refreshLocalConnectors() }
                } label: {
                    Label(model.isRefreshing ? "Refreshing" : "Refresh", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.isRefreshing)

            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .padding(12)
        }
    }

    private func providerAccessibilityLabel(provider: Provider, total: AccountProviderTotal?, coverage: String,
                                            resetCredits: AccountOverview.BankedResetHolders?) -> String {
        var parts = [provider.accountDisplayName, total.map(AccountTerms.sidebarRemaining) ?? AccountTerms.unknown, coverage]
        if let resetCredits { parts.append(resetCreditAccessibilityText(resetCredits)) }
        return parts.joined(separator: ", ")
    }

}

private extension Array where Element == MainLimitSummary {
    var sortedForSidebar: [MainLimitSummary] {
        sorted(by: { lhs, rhs in
            let lhsWindowRank = lhs.window.sortRankForSidebar
            let rhsWindowRank = rhs.window.sortRankForSidebar
            if lhsWindowRank != rhsWindowRank { return lhsWindowRank < rhsWindowRank }
            if lhs.previewWindowLine != rhs.previewWindowLine { return lhs.previewWindowLine < rhs.previewWindowLine }
            return lhs.id < rhs.id
        })
    }
}

private extension MainLimitWindow {
    var sortRankForSidebar: Int {
        switch self {
        case .fiveHour:
            0
        case .weekly:
            1
        case .daily:
            2
        case .availability:
            3
        }
    }
}

struct MainContent: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    let selection: AppNavigationSelection
    var openLimit: (String) -> Void = { _ in }

    var body: some View {
        switch selection {
        case .overview:
            OverviewDashboard(model: model, snapshot: snapshot)
        case .deadlines:
            AccountDeadlinesDashboard(model: model)
        case .reconnect:
            ReconnectDashboard(appModel: model, snapshot: snapshot)
        case .provider(let provider):
            ProviderDashboard(model: model, snapshot: snapshot, provider: provider, openLimit: openLimit)
        case let .providerAccount(provider, accountID):
            AccountDashboard(model: model, provider: provider, accountID: accountID)
        case .mainLimit(let id):
            if let summary = snapshot.mainLimitSummaries.first(where: { $0.id == id }) {
                MainLimitDetail(model: model, summary: summary, generatedAt: snapshot.generatedAt)
            } else {
                OverviewDashboard(model: model, snapshot: snapshot)
            }
        }
    }
}

struct OverviewDashboard: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    let presentationDate: Date?
    init(model: ContextPanelAppModel, snapshot: UsageSnapshot, presentationDate: Date? = nil) {
        self.model = model; self.snapshot = snapshot; self.presentationDate = presentationDate
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = presentationDate ?? context.date
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    AccountDashboardPanel(overview: model.accountOverview(at: now), now: now, openAccount: { account in
                        model.navigate(to: .providerAccount(account.metadata.provider, account.id))
                    }, openDeadlines: { model.navigate(to: .deadlines) })
                    DisclosureGroup("Pace, cache and window details") {
                        OverviewTechnicalDetails(model: model, snapshot: snapshot, presentationDate: now).frame(minHeight: 600)
                    }
                }.padding(24)
            }.background(CPTheme.background)
        }
    }
}

struct AccountDeadlinesDashboard: View {
    @ObservedObject var model: ContextPanelAppModel
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let overview = model.accountOverview(at: context.date)
            ScrollView {
                AccountDeadlinesPanel(overview: overview, now: context.date) { id in
                    if let account = overview.accounts.first(where: { $0.id == id }) {
                        model.navigate(to: .providerAccount(account.metadata.provider, id))
                    }
                }.padding(24)
            }.background(CPTheme.background)
        }
    }
}

struct AccountDashboard: View {
    @ObservedObject var model: ContextPanelAppModel
    let provider: Provider
    let accountID: String
    var fixedPresentationDate: Date? = nil
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = fixedPresentationDate ?? context.date
            let presentation = model.accountPresentation(at: now)
            let overview = presentation.overview
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let account = overview.accounts.first(where: { $0.id == accountID || model.rawAccountID(for: $0.id) == accountID }) {
                        AccountDashboardDetail(account: account, overview: overview, now: now, showsCodexPromptStatus: true)
                        DisclosureGroup("Provider diagnostics, pace and history") {
                            AccountDiagnosticsView(model: model, provider: provider, now: now,
                                diagnostics: AccountOverview.Diagnostics(account: account,
                                    snapshot: presentation.snapshot, reports: presentation.reports))
                        }
                    } else {
                        Text("This account is no longer in the saved setup.").foregroundStyle(.secondary)
                    }
                }.padding(24)
            }.background(CPTheme.background)
        }
    }
}

struct OverviewTechnicalDetails: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    let presentationDate: Date
    let usesLiveClock: Bool

    init(
        model: ContextPanelAppModel,
        snapshot: UsageSnapshot,
        presentationDate: Date? = nil
    ) {
        self.model = model
        self.snapshot = snapshot
        self.presentationDate = presentationDate ?? Date()
        self.usesLiveClock = presentationDate == nil
    }

    private var savedSummaries: [MainLimitSummary] {
        model.widgetPreferences.visibleMainLimitSummaries(
            from: snapshot.mainLimitSummaries,
            maximumCount: snapshot.mainLimitSummaries.count
        )
    }

    var body: some View {
        let keepWorkingForecast = KeepWorkingForecast(
            summaries: snapshot.mainLimitSummaries,
            observedBurnRates: model.observedBurnRates,
            settings: model.fastModeForecastSettings,
            now: presentationDate
        )
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                HeaderCard(model: model, snapshot: snapshot, keepWorkingForecast: keepWorkingForecast)
                if keepWorkingForecast.remainingPercent != nil && !keepWorkingForecast.isLimited {
                    UsagePaceCard(keepWorkingForecast: keepWorkingForecast)
                }
                AccountCapacityCard(
                    rows: AccountCapacity.rows(configuration: model.configuredAccounts,
                        snapshot: snapshot, reports: model.storedSnapshot?.reports ?? [], now: presentationDate),
                    burnRates: model.accountBurnRates, now: presentationDate, usesLiveClock: usesLiveClock,
                    enteredCreditExpiries: model.enteredUsageCreditExpiries
                )
                SetupStatusStrip(model: model)
                ProviderAccessAlertsSection(alerts: model.providerAccessAlerts)
                PromptCacheOverviewCard(summary: model.promptCacheSummary)
                SectionHeader(
                    title: "All Limits",
                    trailing: keepWorkingForecast.rows.isEmpty ? "No limits selected" : "\(keepWorkingForecast.rows.count) windows"
                )
                if savedSummaries.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No limits selected")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(CPTheme.primaryText)
                        Text("Choose at least one limit in Settings to show it here.")
                            .font(.system(size: 12))
                            .foregroundStyle(CPTheme.secondaryText)
                    }
                    .padding(.vertical, 8)
                } else {
                    if keepWorkingForecast.rows.isEmpty {
                        VStack(spacing: 10) {
                            ForEach(savedSummaries) { summary in
                                MainLimitRow(
                                    summary: summary,
                                    status: providerStatusIncludingAccessAlerts(
                                        provider: summary.provider,
                                        baseStatuses: [summary.status],
                                        alerts: model.providerAccessAlerts
                                    )
                                )
                            }
                        }
                    } else {
                        AllLimitsScanCard(
                            rows: keepWorkingForecast.rows.filter { row in
                                savedSummaries.contains { $0.id == row.id }
                            },
                            providerAccessAlerts: model.providerAccessAlerts
                        )
                    }
                    let additionalSummaries = savedSummaries.filter {
                        $0.window != .fiveHour && $0.window != .weekly
                    }
                    if !additionalSummaries.isEmpty {
                        SectionHeader(title: "Other Limits")
                        VStack(spacing: 10) {
                            ForEach(additionalSummaries) { summary in
                                MainLimitRow(
                                    summary: summary,
                                    status: providerStatusIncludingAccessAlerts(
                                        provider: summary.provider,
                                        baseStatuses: [summary.status],
                                        alerts: model.providerAccessAlerts
                                    )
                                )
                            }
                        }
                    }
                }
                AdditionalLimitsSection(snapshot: snapshot)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(CPTheme.background)
    }
}

struct UsagePaceCard: View {
    let keepWorkingForecast: KeepWorkingForecast

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Usage pace")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(keepWorkingForecast.paceBand.copy.capitalized)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(paceColor)
            }

            if let recent = keepWorkingForecast.recentPercentPerHour,
               let required = keepWorkingForecast.requiredPercentPerHour {
                HStack(alignment: .lastTextBaseline, spacing: 18) {
                    PaceMetric(label: "Recent pace", value: rateText(recent), color: paceColor)
                    Divider().frame(height: 30)
                    PaceMetric(label: "To last until reset", value: rateText(required), color: CPTheme.primaryText)
                    Spacer(minLength: 0)
                }

                PaceBandControl(
                    paceBand: keepWorkingForecast.paceBand,
                    paceRatio: recent / max(required, 0.000_001)
                )
            } else {
                Text("Measuring recent use")
                    .font(.system(size: 13))
                    .foregroundStyle(CPTheme.secondaryText)
            }

            if let outcome = keepWorkingForecast.outcomeCopy(density: .full) {
                Text(outcome)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(paceColor)
            }
        }
        .padding(18)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(CPTheme.stroke(cornerRadius: 12))
    }

    private var paceColor: Color {
        switch keepWorkingForecast.paceBand {
        case .over:
            CPTheme.statusColor(.close)
        case .under, .on, .idle:
            CPTheme.statusColor(.healthy)
        case .unknown:
            CPTheme.secondaryText
        }
    }

    private func rateText(_ rate: Double) -> String {
        "\(KeepWorkingForecast.rateText(rate))/h"
    }
}

private struct PaceMetric: View {
    let label: String
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            CPLabel(label)
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
        }
    }
}

private struct PaceBandControl: View {
    let paceBand: KeepWorkingPaceBand
    let paceRatio: Double

    private var markerPosition: CGFloat {
        let normalized = min(max(paceRatio, 0), 2)
        return normalized <= 1 ? CGFloat(normalized * 0.5) : CGFloat(0.5 + (normalized - 1) * 0.25)
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text("Under pace")
                Spacer()
                Text("On pace")
                Spacer()
                Text("Over pace")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(CPTheme.tertiaryText)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(CPTheme.line)
                    Capsule()
                        .fill(CPTheme.statusColor(.healthy).opacity(0.75))
                        .frame(width: proxy.size.width * 0.5)
                    Capsule()
                        .fill(CPTheme.statusColor(.close).opacity(0.75))
                        .frame(width: proxy.size.width * 0.5)
                        .offset(x: proxy.size.width * 0.5)
                    Rectangle()
                        .fill(CPTheme.primaryText.opacity(0.75))
                        .frame(width: 1, height: 12)
                        .offset(x: proxy.size.width * 0.5)
                    Circle()
                        .fill(markerColor)
                        .frame(width: 10, height: 10)
                        .offset(x: min(max(proxy.size.width * markerPosition - 5, 0), proxy.size.width - 10))
                }
            }
            .frame(height: 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage pace")
        .accessibilityValue(paceBand.copy)
    }

    private var markerColor: Color {
        switch paceBand {
        case .over:
            CPTheme.statusColor(.close)
        case .under, .on, .idle:
            CPTheme.statusColor(.healthy)
        case .unknown:
            CPTheme.secondaryText
        }
    }
}

private enum AllLimitsScanLayout {
    static let spacing: CGFloat = 12
    static let providerWidth: CGFloat = 46
    static let minimumLimitWidth: CGFloat = 150
    static let statusWidth: CGFloat = 82
}

struct AllLimitsScanCard: View {
    let rows: [KeepWorkingLimitRow]
    let providerAccessAlerts: [ProviderAccessAlert]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: AllLimitsScanLayout.spacing) {
                Text("Provider")
                    .frame(width: AllLimitsScanLayout.providerWidth, alignment: .leading)
                Text("5-hour")
                    .frame(
                        minWidth: AllLimitsScanLayout.minimumLimitWidth,
                        maxWidth: .infinity,
                        alignment: .leading
                    )
                Text("Weekly")
                    .frame(
                        minWidth: AllLimitsScanLayout.minimumLimitWidth,
                        maxWidth: .infinity,
                        alignment: .leading
                    )
                Text("Status")
                    .frame(width: AllLimitsScanLayout.statusWidth, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(CPTheme.tertiaryText)

            ForEach(providers) { provider in
                let fiveHour = rows.first { $0.provider == provider && $0.window == .fiveHour }
                let weekly = rows.first { $0.provider == provider && $0.window == .weekly }
                if fiveHour != nil || weekly != nil {
                    AllLimitsScanRow(
                        provider: provider,
                        fiveHour: fiveHour,
                        weekly: weekly,
                        status: providerStatusIncludingAccessAlerts(
                            provider: provider,
                            baseStatuses: [fiveHour?.status, weekly?.status].compactMap { $0 },
                            alerts: providerAccessAlerts
                        )
                    )
                }
            }
        }
        .padding(16)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(CPTheme.stroke(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var providers: [Provider] {
        rows.reduce(into: []) { result, row in
            if !result.contains(row.provider) {
                result.append(row.provider)
            }
        }
    }
}

private struct AllLimitsScanRow: View {
    let provider: Provider
    let fiveHour: KeepWorkingLimitRow?
    let weekly: KeepWorkingLimitRow?
    let status: UsageStatus

    var body: some View {
        HStack(spacing: AllLimitsScanLayout.spacing) {
            ProviderBadge(provider: provider, compact: true)
                .frame(width: AllLimitsScanLayout.providerWidth, alignment: .leading)
            LimitWindowScanCell(row: fiveHour, fallback: "5-hour")
                .frame(
                    minWidth: AllLimitsScanLayout.minimumLimitWidth,
                    maxWidth: .infinity,
                    alignment: .leading
                )
            LimitWindowScanCell(row: weekly, fallback: "Weekly")
                .frame(
                    minWidth: AllLimitsScanLayout.minimumLimitWidth,
                    maxWidth: .infinity,
                    alignment: .leading
                )
            Text(status.previewStatusText.capitalized)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(CPTheme.statusColor(status))
                .frame(width: AllLimitsScanLayout.statusWidth, alignment: .trailing)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            Divider().opacity(0.55)
        }
    }
}

private struct LimitWindowScanCell: View {
    let row: KeepWorkingLimitRow?
    let fallback: String

    var body: some View {
        if let row {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(resetCopy(row))
                        .font(.system(size: 10))
                        .foregroundStyle(CPTheme.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(row.remainingPercent.map { "\($0)%" } ?? "—")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                }
                RemainingCapacityScanBar(remainingPercent: row.remainingPercent, status: row.status)
            }
        } else {
            Text("No \(fallback.lowercased()) data")
                .font(.system(size: 10))
                .foregroundStyle(CPTheme.tertiaryText)
        }
    }

    private func resetCopy(_ row: KeepWorkingLimitRow) -> String {
        guard let resetsAt = row.resetsAt else { return "Reset unknown" }
        return ContextPanelDateFormatting.resetDeadline(resetsAt)
    }
}

private struct RemainingCapacityScanBar: View {
    let remainingPercent: Int?
    let status: UsageStatus

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(CPTheme.line)
                .overlay(alignment: .leading) {
                    if let remainingPercent {
                        Capsule()
                            .fill(CPTheme.statusColor(status))
                            .frame(width: proxy.size.width * CGFloat(remainingPercent) / 100)
                    }
                }
        }
        .frame(height: 4)
    }
}

struct ReconnectDashboard: View {
    @ObservedObject var appModel: ContextPanelAppModel
    let snapshot: UsageSnapshot
    @StateObject private var settingsModel = SettingsPaneModel()
    private var accountsNeedingAction: [LocalProviderAccountConfiguration] {
        settingsModel.accounts.filter { account in
            account.isEnabled && (
                settingsModel.needsAuthorization(account)
                    || settingsModel.hasLegacyAuthorization(account)
                    || appModel.reportNeedsAttention(account)
            )
        }
    }

    var body: some View {
        ReconnectDashboardLayout(
            appModel: appModel,
            accountsTitle: accountsNeedingAction.isEmpty ? nil : "Accounts",
            onRefresh: {
                Task { await appModel.refreshLocalConnectors() }
            }
        ) {
            ForEach(accountsNeedingAction) { account in
                ReconnectAccountRow(
                    account: account,
                    settingsModel: settingsModel,
                    attentionReport: appModel.providerReportNeedingAttention(for: account),
                    storedSnapshot: appModel.storedSnapshot,
                    refreshSummary: settingsModel.refreshSummary(
                        for: account,
                        storedSnapshot: appModel.storedSnapshot
                    ),
                    onRefresh: {
                        Task {
                            await appModel.refreshLocalConnectors()
                            settingsModel.load()
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $settingsModel.isClaudeOAuthCodeSheetPresented) {
            ClaudeOAuthCodeSheet(model: settingsModel) {
                Task {
                    await appModel.refreshLocalConnectors()
                    settingsModel.load()
                }
            }
        }
        .onAppear {
            settingsModel.load()
        }
        .onChange(of: settingsModel.authorizationRefreshCounter) { _, _ in
            refreshAfterAuthorization()
        }
    }

    private func refreshAfterAuthorization() {
        Task {
            await appModel.refreshLocalConnectors()
            settingsModel.load()
        }
    }
}

private struct ReconnectDashboardLayout<AccountsContent: View>: View {
    @ObservedObject var appModel: ContextPanelAppModel

    let accountsTitle: String?
    let onRefresh: () -> Void
    @ViewBuilder let accountsContent: AccountsContent

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 18) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(CPTheme.statusColor(.failure))
                    VStack(alignment: .leading, spacing: 7) {
                        Text(appModel.attentionNavigationTitle)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(CPTheme.primaryText)
                        if let summary = appModel.reconnectSummaryText {
                            Text(summary)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(CPTheme.secondaryText)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 12)
                    Button(action: onRefresh) {
                        Label(
                            appModel.isRefreshing ? "Refreshing" : "Refresh now",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appModel.isRefreshing)
                }
                .padding(22)
                .background(CPTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(CPTheme.stroke(cornerRadius: 12))

                if !appModel.providerReportsNeedingAttention.isEmpty {
                    DetailCard(title: "Refresh Status") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(appModel.diagnosticProviderReports) { report in
                                DiagnosticReportRow(report: report)
                            }
                        }
                    }
                }

                if let accountsTitle {
                    DetailCard(title: accountsTitle) {
                        VStack(alignment: .leading, spacing: 10) {
                            accountsContent
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(CPTheme.background)
    }
}

struct PromptCacheOverviewCard: View {
    let summary: PromptCacheSummary

    private var currentRate: Double? {
        summary.latestHitRate
    }

    private var averageRate: Double? {
        summary.tokenWeightedHitRate
    }

    var body: some View {
        if summary.isAvailable {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(currentRate.map(Self.percentText) ?? "—")
                        .font(.system(size: 28, weight: .semibold, design: .monospaced))
                        .foregroundStyle(CPTheme.primaryText)
                    Text("Current hit rate")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(CPTheme.tertiaryText)
                        .textCase(.uppercase)
                }
                .frame(width: 112, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "chart.xyaxis.line")
                            .foregroundStyle(CPTheme.secondaryText)
                        Text("Prompt Cache")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(CPTheme.primaryText)
                        Text(comparisonText)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(CPTheme.statusColor(comparisonTone))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(CPTheme.statusColor(comparisonTone).opacity(0.10))
                            .clipShape(Capsule())
                    }
                    Text(summary.hasPossibleCacheBreak ? "The latest cache hit rate dropped sharply." : "Latest cache hit rate and the recent average by token.")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(summary.hasPossibleCacheBreak ? CPTheme.statusColor(.close) : CPTheme.secondaryText)
                        .lineLimit(2)
                    HStack(spacing: 14) {
                        PromptCacheMetric(label: "Average", value: averageRate.map(Self.percentText) ?? "--")
                        PromptCacheMetric(label: "Input", value: Self.compactNumber(summary.totalInputTokens))
                        PromptCacheMetric(label: "Cached", value: Self.compactNumber(summary.totalCachedInputTokens))
                        PromptCacheMetric(label: "Uncached", value: summary.totalUncachedInputTokens.map(Self.compactNumber) ?? "--")
                        if let latest = summary.latest {
                            PromptCacheMetric(label: latest.windowLabel, value: relativeAge(latest.observedAt))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(CPTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(CPTheme.stroke(cornerRadius: 8))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Prompt cache")
            .accessibilityValue(accessibilityValue)
        }
    }

    private var comparisonText: String {
        switch summary.latestRateComparison {
        case .above(let points):
            return "\(points) \(points == 1 ? "pt" : "pts") above average"
        case .below(let points):
            return "\(points) \(points == 1 ? "pt" : "pts") below average"
        case .matching:
            return "Matches average"
        case .unavailable:
            return "Average unavailable"
        }
    }

    private var comparisonTone: UsageStatus {
        switch summary.latestRateComparison {
        case .above, .matching:
            return .healthy
        case .below:
            return .close
        case .unavailable:
            return .unknown
        }
    }

    private var accessibilityValue: String {
        let current = currentRate.map { "\(Int(($0 * 100).rounded())) percent" } ?? "unknown"
        var value = "Hit rate \(current)."
        if let averageRate {
            value += " \(comparisonText). Recent average \(Int((averageRate * 100).rounded())) percent."
        } else {
            value += " Recent average unavailable."
        }
        if summary.hasPossibleCacheBreak {
            value += " The latest cache hit rate dropped sharply."
        }
        value += " Input \(summary.totalInputTokens) tokens. Cached \(summary.totalCachedInputTokens) tokens."
        if let uncached = summary.totalUncachedInputTokens {
            value += " Uncached \(uncached) tokens."
        }
        if let latest = summary.latest {
            let age = relativeAge(latest.observedAt)
            value += age == "now"
                ? " \(latest.windowLabel), observed now."
                : " \(latest.windowLabel), observed \(age) ago."
        }
        return value
    }

    private func relativeAge(_ date: Date) -> String {
        let seconds = max(Int(Date().timeIntervalSince(date)), 0)
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }

    private static func percentText(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private static func compactNumber(_ value: Int) -> String {
        switch value {
        case 1_000_000...:
            return String(format: "%.1fM", Double(value) / 1_000_000)
        case 1_000...:
            return String(format: "%.1fK", Double(value) / 1_000)
        default:
            return "\(value)"
        }
    }
}

struct PromptCacheMetric: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(CPTheme.primaryText)
                .lineLimit(1)
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(CPTheme.tertiaryText)
                .textCase(.uppercase)
                .lineLimit(1)
        }
    }
}

private struct DiagnosticReportRow: View {
    let report: DiagnosticProviderReport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusMark(status: report.status, size: 8)
                Text(report.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CPTheme.primaryText)
                Spacer()
                Text(report.summary)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CPTheme.statusColor(report.status))
            }
            if let detail = report.detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(CPTheme.tertiaryText)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(CPTheme.surface2)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct ReconnectAccountRow: View {
    let account: LocalProviderAccountConfiguration
    @ObservedObject var settingsModel: SettingsPaneModel
    let attentionReport: StoredProviderReport?
    let storedSnapshot: StoredUsageSnapshot?
    let refreshSummary: SettingsAccountRefreshSummary?
    let onRefresh: () -> Void
    @State private var showsGrokKey = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ProviderBadge(provider: account.provider)
            VStack(alignment: .leading, spacing: 4) {
                Text(account.presentedName(reports: attentionReport.map { [$0] } ?? []))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CPTheme.primaryText)
                Text(statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CPTheme.secondaryText)
                    .lineLimit(2)
                if let refreshSummary {
                    Text(refreshSummary.text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CPTheme.statusColor(refreshSummary.status))
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            actionButton
        }
        .padding(10)
        .background(CPTheme.surface2)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .sheet(isPresented: $showsGrokKey) {
            GrokKeySheet { credential in
                guard settingsModel.saveGrokCredential(credential, account: account) else { return false }
                onRefresh()
                return true
            }
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        if attentionReport?.hasProviderConfigurationFailure == true {
            Button("Refresh") { onRefresh() }
                .buttonStyle(.bordered)
        } else if account.connectorKind == .grokWeeklyUsage,
                  settingsModel.needsAuthorization(account) || attentionReport?.accessState.kind == .signInRejected {
            let needsKey = settingsModel.needsAuthorization(account)
            Button(needsKey ? "Add Grok key" : AccountTerms.replaceGrokKey) { showsGrokKey = true }
                .buttonStyle(.borderedProminent)
        } else if settingsModel.canAuthorizeAuthFile(for: account), shouldOfferAuthFileReconnect {
            Button("Reconnect") {
                settingsModel.authorizeAuthFile(for: account, onVerified: onRefresh)
            }
            .buttonStyle(.borderedProminent)
        } else if account.connectorKind == .claudeOAuthUsage {
            Button("Reconnect") {
                settingsModel.authorizeClaudeOAuth(for: account)
            }
            .buttonStyle(.borderedProminent)
        } else if account.connectorKind == .googleAntigravityQuota {
            if settingsModel.needsAuthorization(account) {
                Button("Copy Setup") { settingsModel.copyAntigravityBridgeSetupCommand() }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Refresh") { onRefresh() }
                    .buttonStyle(.bordered)
            }
        } else {
            Button("Refresh") { onRefresh() }
                .buttonStyle(.bordered)
        }
    }

    private var shouldOfferAuthFileReconnect: Bool {
        settingsModel.needsAuthorization(account)
            || settingsModel.hasLegacyAuthorization(account)
            || (account.connectorKind == .codexRateLimits && refreshSummary?.status == .failure)
    }

    private var statusText: String {
        if account.connectorKind == .grokWeeklyUsage {
            if settingsModel.needsAuthorization(account) { return "Add a Grok Build key to read usage." }
            if attentionReport?.accessState.kind == .signInRejected { return "Grok rejected the saved key." }
            return attentionReport?.userFacingErrorMessage ?? "Manage the Grok key in Settings."
        }
        if settingsModel.needsAuthorization(account) {
            return account.connectorKind == .googleAntigravityQuota
                ? "Set up Antigravity usage once to see it here."
                : "Account access is missing."
        }
        if settingsModel.hasLegacyAuthorization(account) { return "File access needs to be refreshed." }
        if account.connectorKind == .codexRateLimits, refreshSummary?.status == .failure {
            return attentionReport?.userFacingErrorMessage
                ?? "Use Codex once with this home, or sign in again there, then refresh Context Panel."
        }
        if account.connectorKind == .claudeOAuthUsage { return "Reconnect Claude if refresh keeps failing." }
        if account.connectorKind == .googleAntigravityQuota {
            if attentionReport?.hasProviderConfigurationFailure == true {
                return "Google setup is missing from this build. Check provider configuration, then refresh."
            }
            return attentionReport?.userFacingErrorMessage
                ?? "Usage updates when AGY runs."
        }
        return settingsModel.codexSourceWarning(for: account, snapshot: storedSnapshot)
            ?? settingsModel.detailText(for: account)
    }
}

struct ProviderDashboard: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    let provider: Provider
    var openLimit: ((String) -> Void)? = nil
    @State private var selectedLimit: MainLimitSummary?

    private var summaries: [MainLimitSummary] {
        snapshot.mainLimitSummaries.filter { $0.provider == provider }
    }

    var body: some View {
        let start = Date()
        let reports = (model.storedSnapshot?.reports ?? []).filter { $0.provider == provider }
        let transitions = reports.resetCreditTransitionDates(after: start)
            + snapshot.limits.filter { $0.provider == provider }.compactMap(\.resetsAt).filter { $0 > start }
        TimelineView(.explicit([start] + Array(Set(transitions)).sorted())) { transition in
            TimelineView(.periodic(from: start, by: 30)) { tick in
                content(at: max(transition.date, tick.date))
            }
        }
    }

    @ViewBuilder private func content(at now: Date) -> some View {
        let overview = model.accountOverview(at: now).filtered(to: provider)
        let forecast = overview.paceForecast(provider: provider)
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 22) {
                AccountDashboardPanel(
                    overview: overview,
                    now: now,
                    accountDetails: { account in
                        AnyView(AccountDashboardDetail(account: account, overview: overview, now: now,
                            showsHeader: false, showsHorizon: false, showsCodexPromptStatus: true))
                    },
                    openAccount: { account in
                        model.navigate(to: .providerAccount(account.metadata.provider, account.id))
                    },
                    openDeadlines: { model.navigate(to: .deadlines) }
                )
                providerHistoryLinks
                unusedCapacitySection(
                    atPace: forecast.flatMap { forecast in
                        model.storedSnapshot.map { ProviderUnusedAtPace(forecast: forecast, stored: $0,
                            enteredCreditExpiry: model.enteredUsageCreditExpiries[provider]) }
                    },
                    expiryNeedsMoreWork: forecast?.expiryNeedsMoreWork == true,
                    weekly: model.storedSnapshot?.unusedCapacity.flatMap { stored in
                        stored.isSameWeek(as: now) ? stored.providers.first { $0.provider == provider } : nil
                    })
                ProviderAccessAlertsSection(alerts: model.providerAccessAlerts.filter { $0.provider == provider })
                if model.storeStatus != .healthy {
                    TagLabel(model.storeStatus.previewStatusText.capitalized)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(CPTheme.background)
        .sheet(item: $selectedLimit) { summary in
            MainLimitDetail(model: model, summary: summary, generatedAt: snapshot.generatedAt)
                .frame(minWidth: 700, minHeight: 600)
        }
    }

    @ViewBuilder
    private func unusedCapacitySection(atPace: ProviderUnusedAtPace?, expiryNeedsMoreWork: Bool, weekly: ProviderUnusedCapacity?) -> some View {
        let expiry = expiryNeedsMoreWork ? ProviderUnusedAtPace.expiryNeedsMoreWorkLine : nil
        let lines = [expiry, provider == .grok ? nil : atPace?.usageCreditsLine, weekly?.lastWeekLine, weekly?.thisWeekLine].compactMap { $0 }
        if !lines.isEmpty { VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Unused capacity")
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.system(size: 12))
                    .foregroundStyle(CPTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } }
    }

    private var providerHistoryLinks: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("History · pooled windows")
                .font(.system(size: 12)).foregroundStyle(CPTheme.secondaryText)
            HStack(spacing: 12) {
                ForEach(summaries.sorted { lhs, rhs in
                    if (lhs.window == .weekly) != (rhs.window == .weekly) { return lhs.window == .weekly }
                    return lhs.previewWindowName < rhs.previewWindowName
                }) { summary in
                    Button {
                        if let openLimit { openLimit(summary.id) }
                        else { selectedLimit = summary }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                StatusMark(status: providerStatusIncludingAccessAlerts(
                                    provider: provider, baseStatuses: [summary.status], alerts: model.providerAccessAlerts), size: 6)
                                Label(summary.previewWindowName + " history", systemImage: "chart.xyaxis.line")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            Text(summary.accountText + " reported · " + summary.previewUsageText)
                                .font(.system(size: 11)).foregroundStyle(CPTheme.secondaryText)
                            Text(summary.previewResetConfidenceText)
                                .font(.system(size: 11)).foregroundStyle(CPTheme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(CPTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(CPTheme.stroke(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(summary.previewWindowName + " pooled window history, " + summary.quantitativeAccessibilityLabel)
                    .accessibilityValue(summary.usedPressureAccessibilityValue(status: providerStatusIncludingAccessAlerts(
                        provider: provider, baseStatuses: [summary.status], alerts: model.providerAccessAlerts)))
                    .accessibilityHint("Opens limit history and forecast")
                    .help(summary.previewResetConfidenceText)
                }
            }
        }
    }

}

/// One account's provider details on its account page: its windows, usage and banked resets (#1077).
struct AccountDiagnosticsView: View {
    @ObservedObject var model: ContextPanelAppModel
    let provider: Provider
    let now: Date
    let diagnostics: AccountOverview.Diagnostics
    @State private var selectedLimit: MainLimitSummary?

    private var summaries: [MainLimitSummary] {
        diagnostics.snapshot.mainLimitSummaries.filter { $0.provider == provider }
    }

    private func status(_ base: [UsageStatus]) -> UsageStatus {
        providerStatusIncludingAccessAlerts(provider: provider, baseStatuses: base, alerts: model.providerAccessAlerts)
    }

    var body: some View {
        let overallStatus = status(summaries.map(\.status))
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 8) {
                StatusMark(status: overallStatus, size: 8)
                    .accessibilityLabel(provider.accountDisplayName + " overall status, " + overallStatus.accessibilityStatusText)
                    .help("Overall provider status: " + overallStatus.accessibilityStatusText)
                Text(provider.accountDisplayName + " · \(summaries.count) main windows")
                    .font(.system(size: 12))
                    .foregroundStyle(CPTheme.secondaryText)
                if let resets = diagnostics.bankedResetHolders {
                    ResetCreditAvailabilityTag(summary: resets)
                }
                if model.storeStatus != .healthy {
                    TagLabel(model.storeStatus.previewStatusText.capitalized)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            ProviderAccessAlertsSection(alerts: model.providerAccessAlerts.filter { $0.provider == provider })
            SectionHeader(title: "Window details", trailing: "\(summaries.count) windows")
            VStack(spacing: 10) {
                ForEach(summaries) { summary in
                    Button { selectedLimit = summary } label: {
                        MainLimitRow(summary: summary, status: status([summary.status]))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens limit history and forecast")
                }
            }
            if provider == .openAI {
                OpenAIAccountLimitsSection(summaries: summaries, reports: diagnostics.reports, now: now,
                    adviceByAccountID: diagnostics.bankedAdvice)
            } else {
                ProviderAccountLimitsSection(summaries: summaries)
                if !diagnostics.reports.isEmpty {
                    BankedResetDeadlinesView(reports: diagnostics.reports,
                        presentationDate: now, adviceByAccountID: diagnostics.bankedAdvice)
                }
            }
            if !diagnostics.snapshot.additionalLimits.isEmpty {
                AdditionalLimitsSection(snapshot: diagnostics.snapshot, provider: provider)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .sheet(item: $selectedLimit) { summary in
            MainLimitDetail(model: model, summary: summary, generatedAt: diagnostics.snapshot.generatedAt)
                .frame(minWidth: 700, minHeight: 600)
        }
    }
}

struct ProviderAccountLimitsSection: View {
    let summaries: [MainLimitSummary]

    var body: some View {
        if !summaries.isEmpty {
            DetailCard(title: "Account Limits") {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(summaries.sortedForSidebar) { summary in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(summary.previewWindowName)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(CPTheme.primaryText)
                                Spacer()
                                Text(summary.previewRemainingHeadline)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(CPTheme.secondaryText)
                            }
                            ForEach(summary.previewLimits) { limit in
                                MainLimitAccountRow(limit: limit)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct OpenAIAccountLimitsSection: View {
    let summaries: [MainLimitSummary]
    let reports: [StoredProviderReport]
    let now: Date
    let adviceByAccountID: [String: AccountOverview.BankedAdvice]

    private var accounts: [OpenAIAccountLimitSummary] {
        OpenAIAccountLimitSummary.accounts(from: summaries, reports: reports)
    }

    /// Each account's newest report that holds banked resets.
    private var bankedReportByAccountID: [String: StoredProviderReport] {
        Dictionary(
            reports.filter { ($0.resetCredits?.presented(at: now).availableCount ?? 0) > 0 }.map { ($0.accountID, $0) },
            uniquingKeysWith: { current, candidate in candidate.generatedAt > current.generatedAt ? candidate : current }
        )
    }

    var body: some View {
        if !accounts.isEmpty {
            DetailCard(title: "OpenAI Accounts") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(accounts) { account in
                        OpenAIAccountLimitRow(
                            account: account,
                            bankedReport: bankedReportByAccountID[account.accountID],
                            now: now,
                            adviceByAccountID: adviceByAccountID
                        )
                    }
                }
            }
        }
    }
}

private struct OpenAIAccountLimitRow: View {
    let account: OpenAIAccountLimitSummary
    let bankedReport: StoredProviderReport?
    let now: Date
    let adviceByAccountID: [String: AccountOverview.BankedAdvice]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CPTheme.primaryText)
                        .lineLimit(1)
                    if let planText = account.planText {
                        Text(planText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(CPTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                StatusMark(status: account.status, size: 8)
            }
            HStack(spacing: 8) {
                let missingText = account.limits.isEmpty ? "Unknown" : "Not reported by OpenAI"
                OpenAIAccountWindowPill(title: "Weekly", limit: account.limit(for: .weekly), missingText: missingText)
                OpenAIAccountWindowPill(title: "5h", limit: account.limit(for: .fiveHour), missingText: missingText)
            }
            if let bankedReport {
                Divider()
                    .overlay(CPTheme.line)
                BankedResetDeadlinesView(reports: [bankedReport], presentationDate: now, adviceByAccountID: adviceByAccountID)
            }
        }
        .padding(10)
        .background(CPTheme.surface2)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct OpenAIAccountWindowPill: View {
    let title: String
    let limit: UsageLimit?
    /// A window missing beside reported ones is one OpenAI does not report; with no readings it is unknown.
    let missingText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(CPTheme.secondaryText)
            if let limit {
                Text(limit.previewUsageText)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(CPTheme.primaryText)
                UsagePressureBar(usedRatio: limit.usageRatio, status: limit.status, height: 4)
                Text(limit.resetText)
                    .font(.system(size: 10))
                    .foregroundStyle(CPTheme.tertiaryText)
                    .lineLimit(1)
            } else {
                Text(missingText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CPTheme.secondaryText)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct OpenAIAccountLimitSummary: Identifiable {
    let accountID: String
    let accountName: String
    let limits: [UsageLimit]
    let reportStatus: UsageStatus?

    var id: String { accountID }

    var displayName: String {
        accountNameParts.first ?? accountName
    }

    var planText: String? {
        if accountNameParts.count > 1 {
            return accountNameParts.dropFirst().joined(separator: " · ")
        }
        return limits.lazy.compactMap(\.planText).first
    }

    var status: UsageStatus {
        let statuses = limits.map(\.status) + [reportStatus].compactMap { $0 }
        return statuses.isEmpty ? .unknown : statuses.contextPanelWorstStatus
    }

    func limit(for window: MainLimitWindow) -> UsageLimit? {
        limits.first { $0.mainLimitWindow == window }
    }

    private var accountNameParts: [String] {
        accountName
            .split(separator: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func accounts(
        from summaries: [MainLimitSummary],
        reports: [StoredProviderReport]
    ) -> [OpenAIAccountLimitSummary] {
        let limits = summaries
            .filter { $0.provider == .openAI }
            .flatMap(\.limits)
            .filter { $0.isMainLimit }
        let positiveResetReports = reports.filter {
            $0.provider == .openAI && ($0.resetCredits?.availableCount ?? 0) > 0
        }
        let reportsByAccountID = Dictionary(grouping: positiveResetReports, by: \.accountID)
            .compactMapValues(preferredReport)
        let accountIDs = Set(limits.map(\.accountID)).union(reportsByAccountID.keys)
        return accountIDs
            .map { accountID in
                let report = reportsByAccountID[accountID]
                let accountLimits = limits.filter { $0.accountID == accountID }
                return OpenAIAccountLimitSummary(
                    accountID: accountID,
                    accountName: accountLimits.first?.accountName ?? report?.accountName ?? "OpenAI Account",
                    limits: accountLimits.sortedForOpenAIAccount,
                    reportStatus: report?.status
                )
            }
            .sorted { lhs, rhs in
                lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    private static func preferredReport(in reports: [StoredProviderReport]) -> StoredProviderReport? {
        reports.max { lhs, rhs in
            if lhs.generatedAt != rhs.generatedAt {
                return lhs.generatedAt < rhs.generatedAt
            }
            let lhsObservedAt = lhs.resetCredits?.observedAt ?? .distantPast
            let rhsObservedAt = rhs.resetCredits?.observedAt ?? .distantPast
            if lhsObservedAt != rhsObservedAt {
                return lhsObservedAt < rhsObservedAt
            }
            return lhs.accountID > rhs.accountID
        }
    }
}

func shouldShowProviderNavigation(
    provider: Provider,
    summaries: [MainLimitSummary],
    reports: [StoredProviderReport]
) -> Bool {
    if !summaries.isEmpty {
        return true
    }
    guard provider == .openAI else {
        return false
    }
    return reports.contains {
        $0.provider == provider && ($0.resetCredits?.availableCount ?? 0) > 0
    }
}

func providerStatusIncludingAccessAlerts(
    provider: Provider,
    baseStatuses: [UsageStatus],
    alerts: [ProviderAccessAlert]
) -> UsageStatus {
    let accessStatuses = alerts
        .filter { $0.provider == provider }
        .map(\.status)
    let statuses = baseStatuses + accessStatuses
    return statuses.isEmpty ? .unknown : statuses.contextPanelWorstStatus
}

struct HeaderCard: View {
    @ObservedObject var model: ContextPanelAppModel
    let snapshot: UsageSnapshot
    let keepWorkingForecast: KeepWorkingForecast

    private var answerSelection: MainLimitAnswerSelection {
        model.widgetPreferences.mainLimitAnswerSelection(from: snapshot.mainLimitSummaries)
    }

    private var primaryLane: WidgetMainLimitLane? {
        answerSelection.primary
    }

    private var primarySummary: MainLimitSummary? {
        if let activeWindow = keepWorkingForecast.activeWindow,
           let forecastSummary = snapshot.mainLimitSummaries.first(where: {
               $0.provider == .openAI && $0.window == activeWindow
           }) {
            return forecastSummary
        }
        return primaryLane?.summary
    }

    private var closestSummary: MainLimitSummary? {
        answerSelection.closest?.summary
    }

    private var closestStatus: UsageStatus {
        guard let closestSummary else { return .unknown }
        return displayStatus(source: providerStatusIncludingAccessAlerts(
            provider: closestSummary.provider,
            baseStatuses: [closestSummary.status],
            alerts: model.providerAccessAlerts
        ))
    }

    private var primaryStatus: UsageStatus {
        guard let provider = primarySummary?.provider else {
            return displayStatus(source: .unknown)
        }
        return displayStatus(source: providerStatusIncludingAccessAlerts(
            provider: provider,
            baseStatuses: primarySummary.map { [$0.status] } ?? [],
            alerts: model.providerAccessAlerts
        ))
    }

    private var resetCreditSummary: AccountOverview.BankedResetHolders? {
        model.accountOverview(at: Date()).bankedResetHolders()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                Text(keepWorkingForecast.remainingPercent == nil ? snapshot.headline : keepWorkingForecast.promptCopy)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(CPTheme.primaryText)
                    .lineLimit(1)
                Text(keepWorkingForecast.accountCount > 0
                    ? "OpenAI · \(keepWorkingForecast.accountCopy) combined"
                    : snapshot.subheadline)
                    .font(.system(size: 13))
                    .foregroundStyle(CPTheme.secondaryText)
                if keepWorkingForecast.remainingPercent != nil,
                   let outcome = keepWorkingForecast.outcomeCopy(density: .full) {
                    Text(outcome)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(CPTheme.statusColor(
                            keepWorkingForecast.isLimited
                                ? .limited
                                : keepWorkingForecast.paceBand == .over ? .close : .healthy
                        ))
                }
                if let reset = keepWorkingForecast.resetCopy(density: .full) {
                    Text(reset)
                        .font(.system(size: 12))
                    .foregroundStyle(CPTheme.secondaryText)
                }
                if keepWorkingForecast.remainingPercent == nil {
                    Text(model.fastModeForecast.copy)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(CPTheme.secondaryText)
                }
                HStack(spacing: 8) {
                    if let recentUse = keepWorkingForecast.recentUsedCopy(density: .full) {
                        TagLabel(recentUse)
                    }
                    TagLabel("\(snapshot.mainLimitSummaries.count) windows")
                    if let resetCreditSummary {
                        ResetCreditAvailabilityTag(summary: resetCreditSummary)
                    }
                    if model.storeStatus != .healthy {
                        TagLabel(model.storeStatus.previewStatusText.capitalized)
                    }
                }
            }
            Spacer(minLength: 16)
            VStack(spacing: 8) {
                MetricDial(
                    metric: .remainingCapacity(remainingRatio: primarySummary?.remainingCapacityRatio),
                    status: primaryStatus,
                    accessibilityName: primarySummary.map {
                        "Main limit, \($0.provider.displayName), \($0.window.displayName), remaining capacity"
                    } ?? "Main limit remaining capacity",
                    sublabel: "left",
                    size: 116
                )
                Text(primarySummary.map { "\($0.provider.displayName) · \($0.window.displayName)" } ?? "No limits selected")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CPTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(maxWidth: 180)
                if let closestSummary {
                    Divider()
                        .frame(width: 168)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            StatusMark(status: closestStatus, size: 7)
                            Text("Closest to limit")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(CPTheme.primaryText)
                        }
                        Text(
                            "\(closestSummary.provider.displayName) · \(closestSummary.previewWindowName) · \(closestSummary.previewRemainingHeadline)"
                        )
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(CPTheme.secondaryText)
                        .lineLimit(2)
                    }
                    .frame(width: 180, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Closest to limit")
                    .accessibilityValue(
                        "\(closestSummary.provider.displayName), \(closestSummary.previewWindowName), \(closestSummary.previewRemainingHeadline), \(closestStatus.accessibilityStatusText)"
                    )
                }
            }
        }
        .padding(22)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(CPTheme.stroke(cornerRadius: 12))
        .shadow(color: .black.opacity(0.05), radius: 14, x: 0, y: 8)
    }

    private func displayStatus(source: UsageStatus) -> UsageStatus {
        switch model.storeStatus {
        case .failure:
            .failure
        case .stale:
            .stale
        case .loading:
            .loading
        case .healthy, .close, .limited, .unknown:
            source
        }
    }
}

struct SetupStatusStrip: View {
    @ObservedObject var model: ContextPanelAppModel

    var body: some View {
        HStack(spacing: 12) {
            SetupStatusItem(
                title: "Saved usage",
                value: model.storeStatus == .healthy ? "Ready" : model.storeStatus.previewStatusText.capitalized,
                status: model.storeStatus
            )
            SetupStatusItem(
                title: "History",
                value: "\(model.historyCount) entries",
                status: model.historyCount > 0 ? .healthy : .unknown
            )
            SetupStatusItem(
                title: "Last refresh",
                value: model.lastRefreshText,
                status: model.isRefreshing ? .loading : .healthy
            )
            Spacer(minLength: 12)
            if let errorMessage = model.errorMessage {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(model.primaryErrorStatusText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CPTheme.statusColor(.failure))
                        .lineLimit(1)
                    if let detail = model.primaryErrorDetailText {
                        Text(detail)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(CPTheme.secondaryText)
                            .multilineTextAlignment(.trailing)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: 420, alignment: .trailing)
                .fixedSize(horizontal: false, vertical: true)
                .help(errorMessage)
            }
        }
        .padding(14)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(CPTheme.stroke(cornerRadius: 10))
    }
}

struct ProviderAccessAlertsSection: View {
    let alerts: [ProviderAccessAlert]

    var body: some View {
        if !alerts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Provider Access", trailing: alerts.count == 1 ? "1 account" : "\(alerts.count) accounts")
                ForEach(alerts) { alert in
                    ProviderAccessAlertCard(alert: alert)
                }
            }
        }
    }
}

private struct ProviderAccessAlertCard: View {
    let alert: ProviderAccessAlert

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(CPTheme.statusColor(alert.status))
                .frame(width: 28, height: 28)
                .background(CPTheme.statusColor(alert.status).opacity(0.12), in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(alert.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CPTheme.primaryText)
                Text(alert.accountName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CPTheme.tertiaryText)
                    .lineLimit(1)
                Text(alert.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(CPTheme.secondaryText)
                if let resetText = alert.resetDisplayText() {
                    Text("Plan access resets \(resetText)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CPTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
        }
        .padding(14)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(CPTheme.stroke(cornerRadius: 10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var symbolName: String {
        switch alert.accessState.kind {
        case .blockedUntilReset:
            "exclamationmark.octagon.fill"
        case .paidFallbackActive:
            alert.usesUsageCredits ? "ticket.fill" : "dollarsign.circle.fill"
        case .degraded:
            "questionmark.circle.fill"
        case .available, .pressure, .unknown, .signInExpired, .signInRejected:
            "circle.fill"
        }
    }

    private var accessibilityLabel: String {
        var components = [alert.title, alert.accountName, alert.detail]
        if let resetText = alert.resetAccessibilityText() {
            components.append("Plan access resets at \(resetText)")
        }
        return components.joined(separator: ". ")
    }
}

struct SetupStatusItem: View {
    let title: String
    let value: String
    let status: UsageStatus

    var body: some View {
        HStack(spacing: 8) {
            StatusMark(status: status, size: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(CPTheme.tertiaryText)
                    .textCase(.uppercase)
                Text(value)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CPTheme.secondaryText)
                    .lineLimit(1)
            }
        }
    }
}

struct WidgetPreviewGrid: View {
    let snapshot: UsageSnapshot

    var body: some View {
            VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Usage Glance", trailing: "Native preview")
            HStack(alignment: .top, spacing: 12) {
                SmallWidgetPreview(snapshot: snapshot)
                MediumWidgetPreview(snapshot: snapshot)
            }
            LargeWidgetPreview(snapshot: snapshot)
        }
    }
}

struct SmallWidgetPreview: View {
    let snapshot: UsageSnapshot

    var body: some View {
        WidgetShell(width: 220, height: 220) {
            VStack(alignment: .leading, spacing: 10) {
                WidgetHeader(status: snapshot.aggregateStatus)
                Spacer()
                Text(snapshot.tightestMainLimitSummary?.previewRemainingHeadline ?? "No data")
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                    .foregroundStyle(CPTheme.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(snapshot.tightestMainLimitSummary?.previewWindowLine ?? "Add OpenAI, Anthropic, or Google.")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CPTheme.primaryText)
                    .lineLimit(2)
                Text(snapshot.tightestMainLimitSummary?.previewResetConfidenceText ?? snapshot.subheadline)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CPTheme.secondaryText)
                UsagePressureBar(
                    usedRatio: snapshot.tightestMainLimitSummary?.usageRatio,
                    status: snapshot.aggregateStatus,
                    height: 6
                )
                Spacer()
                ProviderMiniStatus(snapshot: snapshot)
            }
        }
    }
}

struct MediumWidgetPreview: View {
    let snapshot: UsageSnapshot

    var body: some View {
        WidgetShell(width: 460, height: 220) {
            HStack(spacing: 18) {
                VStack(alignment: .leading) {
                    WidgetHeader(status: snapshot.aggregateStatus)
                    Spacer()
                    Text(snapshot.tightestMainLimitSummary?.previewRemainingHeadline ?? "No data")
                        .font(.system(size: 30, weight: .semibold, design: .monospaced))
                        .foregroundStyle(CPTheme.primaryText)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                    Text(snapshot.tightestMainLimitSummary?.provider.displayName ?? "Set up accounts")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CPTheme.secondaryText)
                        .textCase(.uppercase)
                    UsagePressureBar(
                        usedRatio: snapshot.tightestMainLimitSummary?.usageRatio,
                        status: snapshot.aggregateStatus,
                        height: 6
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snapshot.fastModeForecast.copy)
                            .font(.system(size: 18, weight: .semibold))
                        Text(snapshot.providerPressureText)
                            .font(.system(size: 11))
                            .foregroundStyle(CPTheme.tertiaryText)
                    }
                    Spacer()
                    Text(snapshot.nearestResetText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(CPTheme.tertiaryText)
                }
                .frame(width: 150, alignment: .leading)

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: "Window details", trailing: "\(snapshot.mainLimitSummaries.count) windows")
                    ForEach(snapshot.mostConstrainedMainLimitSummaries.prefix(4)) { summary in
                        MainLimitRow(summary: summary, compact: true)
                    }
                }
            }
        }
    }
}

struct LargeWidgetPreview: View {
    let snapshot: UsageSnapshot

    var body: some View {
        WidgetShell(width: 460, height: 460) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        CPLabel("Context Panel")
                        Text(snapshot.fastModeForecast.copy)
                            .font(.system(size: 25, weight: .semibold))
                            .foregroundStyle(CPTheme.primaryText)
                        Text(snapshot.tightestMainLimitSummary?.previewWindowLine ?? snapshot.tightestSupportText)
                            .font(.system(size: 12))
                            .foregroundStyle(CPTheme.secondaryText)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(snapshot.tightestMainLimitSummary?.previewRemainingHeadline ?? "No data")
                            .font(.system(size: 26, weight: .semibold, design: .monospaced))
                            .foregroundStyle(CPTheme.primaryText)
                        Text(snapshot.providerPressureText)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(CPTheme.secondaryText)
                    }
                }

                ProviderGroupGrid(snapshot: snapshot, compact: true)

                Spacer(minLength: 0)
                Divider()
                HStack {
                    Text(snapshot.fastModeForecast.copy)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CPTheme.accentText)
                        .lineLimit(1)
                    Spacer()
                    Text(snapshot.nearestResetText)
                        .font(.system(size: 10))
                        .foregroundStyle(CPTheme.tertiaryText)
                }
            }
        }
    }
}

struct ProviderGroupGrid: View {
    let snapshot: UsageSnapshot
    var compact = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ForEach(Provider.allCases) { provider in
                let summaries = snapshot.mainLimitSummaries.filter { $0.provider == provider }
                if !summaries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            ProviderBadge(provider: provider, compact: true)
                            Text(provider.displayName)
                                .font(.system(size: 11, weight: .semibold))
                                .textCase(.uppercase)
                            Spacer()
                            StatusMark(status: summaries.map(\.status).worstStatus, size: 7)
                        }
                        .foregroundStyle(CPTheme.secondaryText)
                        Divider()
                        ForEach(summaries.prefix(compact ? 3 : 4)) { summary in
                            MainLimitRow(summary: summary, compact: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
    }
}

struct AdditionalLimitsSection: View {
    let snapshot: UsageSnapshot
    var provider: Provider?
    @State private var isExpanded = false

    private var limits: [UsageLimit] {
        snapshot.additionalLimits
            .filter { provider == nil || $0.provider == provider }
            .sorted { lhs, rhs in
                if lhs.provider != rhs.provider {
                    let lhsIndex = Provider.allCases.firstIndex(of: lhs.provider) ?? 0
                    let rhsIndex = Provider.allCases.firstIndex(of: rhs.provider) ?? 0
                    return lhsIndex < rhsIndex
                }
                if lhs.accountName != rhs.accountName {
                    return lhs.accountName < rhs.accountName
                }
                return lhs.displayLabel < rhs.displayLabel
            }
    }

    var body: some View {
        if !limits.isEmpty {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(spacing: 8) {
                    ForEach(limits) { limit in
                        AdditionalLimitRow(limit: limit)
                    }
                }
                .padding(.top, 10)
            } label: {
                SectionHeader(title: "Additional Limits", trailing: "\(limits.count) hidden from widget")
            }
            .padding(14)
            .background(CPTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(CPTheme.stroke(cornerRadius: 10))
        }
    }
}

struct AdditionalLimitRow: View {
    let limit: UsageLimit

    private var displayLimit: UsageLimit {
        limit.previewDisplayLimit
    }

    var body: some View {
        HStack(spacing: 10) {
            ProviderBadge(provider: displayLimit.provider, compact: true)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayLimit.additionalLimitTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(CPTheme.primaryText)
                    .lineLimit(1)
                Text(displayLimit.additionalLimitSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(CPTheme.secondaryText)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(displayLimit.previewUsageText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(CPTheme.secondaryText)
                Text(displayLimit.resetText)
                    .font(.system(size: 10))
                    .foregroundStyle(CPTheme.tertiaryText)
            }
        }
        .padding(10)
        .background(CPTheme.surface2)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct MainLimitDetail: View {
    @ObservedObject var model: ContextPanelAppModel
    let summary: MainLimitSummary
    let generatedAt: Date
    let presentationDate: Date

    init(
        model: ContextPanelAppModel,
        summary: MainLimitSummary,
        generatedAt: Date,
        presentationDate: Date = Date()
    ) {
        self.model = model
        self.summary = summary
        self.generatedAt = generatedAt
        self.presentationDate = presentationDate
    }

    private var providerAccessAlerts: [ProviderAccessAlert] {
        model.providerAccessAlerts.filter { $0.provider == summary.provider }
    }

    private var presentationStatus: UsageStatus {
        providerStatusIncludingAccessAlerts(
            provider: summary.provider,
            baseStatuses: [summary.status],
            alerts: providerAccessAlerts
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    ProviderBadge(provider: summary.provider)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(summary.previewWindowName)
                            .font(.system(size: 22, weight: .semibold))
                        Text("\(summary.provider.displayName) · \(summary.accountText)")
                            .font(.system(size: 13))
                            .foregroundStyle(CPTheme.secondaryText)
                    }
                    Spacer()
                    StatusMark(status: presentationStatus, size: 10)
                        .accessibilityHidden(true)
                }

                ProviderAccessAlertsSection(alerts: providerAccessAlerts)

                HStack(alignment: .top, spacing: 18) {
                    MetricDial(
                        metric: .remainingCapacity(remainingRatio: summary.remainingCapacityRatio),
                        status: presentationStatus,
                        accessibilityName: "\(summary.provider.displayName) \(summary.previewWindowName) remaining capacity",
                        sublabel: "remaining",
                        displayText: summary.detailRemainingValue,
                        accessibilityValue: summary.detailRemainingAccessibilityValue(status: presentationStatus),
                        size: 140
                    )
                    .frame(width: 180)
                    .assumedResetHelp(summary.hasAssumedScheduledResetCapacity)

                    DetailCard(title: "Forecast") {
                        Text(forecastCopy)
                            .font(.system(size: 15, weight: .medium))
                        Text("Fast mode spends about 2× capacity for about 1.5× throughput.")
                            .font(.system(size: 12))
                            .foregroundStyle(CPTheme.secondaryText)
                        Text("Confidence: \(summary.confidence.rawValue)")
                            .font(.system(size: 12))
                            .foregroundStyle(CPTheme.secondaryText)
                    }
                }

                DetailCard(title: "Accounts") {
                    ForEach(summary.previewLimits) { limit in
                        MainLimitAccountRow(limit: limit, presentationDate: presentationDate)
                    }
                }

                DetailCard(title: "Pooled capacity") {
                    if let caption = summary.pooledCapacityCaption {
                        Text(caption)
                            .font(.system(size: 11))
                            .foregroundStyle(CPTheme.secondaryText)
                    }
                    DetailRow(label: "Remaining", value: summary.detailRemainingText)
                    DetailRow(label: "Used", value: summary.detailUsedValue)
                    DetailRow(label: summary.detailPoolLabel, value: summary.detailLimitValue)
                    DetailRow(label: "Status", value: presentationStatus.accessibilityStatusText)
                    DetailRow(label: "Updated", value: summary.lastUpdatedAt.map(model.relativeTime) ?? "unknown")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(summary.pooledCapacityAccessibilityLabel)
                .accessibilityValue(summary.pooledCapacityAccessibilityValue(
                    updatedText: summary.lastUpdatedAt.map(model.relativeTime) ?? "unknown",
                    status: presentationStatus
                ))
            }
            .padding(22)
        }
        .background(CPTheme.background)
        .navigationTitle("Details")
    }

    private var forecastCopy: String {
        guard let limit = summary.pooledLimit else {
            return "No limit data for this window yet."
        }
        if summary.provider == .openAI, limit.unit == .percent {
            let settings = model.fastModeForecastSettings
            let standardBurnRate = model.observedBurnRates[summary.id]?.unitsPerHour
                ?? settings.defaultStandardBurnRateUnitsPerHour
            return FastModeCapacityForecast(
                limitID: summary.id,
                accountName: limit.accountName,
                providerLimits: summary.liveLimits,
                now: presentationDate,
                standardBurnRate: standardBurnRate.map {
                    BurnRate(mode: .standard, unitsPerHour: $0)
                },
                fastBurnRate: standardBurnRate.map {
                    BurnRate(mode: .fast, unitsPerHour: $0 * settings.fastModeMultiplier)
                },
                reserveUnits: settings.reserveUnits,
                minimumSafeHours: settings.minimumSafeHours
            ).copy
        }
        return limit.note ?? "Fast-mode forecast currently applies to OpenAI main windows."
    }
}

struct MainLimitAccountRow: View {
    let limit: UsageLimit
    let presentationDate: Date

    init(limit: UsageLimit, presentationDate: Date = Date()) {
        self.limit = limit
        self.presentationDate = presentationDate
    }

    var body: some View {
        HStack(spacing: 12) {
            StatusMark(status: limit.status, size: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(limit.mainLimitAccountTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(CPTheme.primaryText)
                    .lineLimit(1)
                Text(limit.mainLimitAccountSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(CPTheme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 3) {
                Text(usageText)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(CPTheme.primaryText)
                    .assumedResetHelp(limit.isAssumedAfterScheduledReset)
                Text(limit.previewResetConfidenceText(relativeTo: presentationDate))
                    .font(.system(size: 10))
                    .foregroundStyle(CPTheme.tertiaryText)
            }
        }
        .padding(10)
        .background(CPTheme.surface2)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(limit.mainLimitAccessibilityLabel)
        .accessibilityValue(limit.remainingCapacityAccessibilityValue)
    }

    private var usageText: String {
        limit.previewRemainingHeadline
    }
}

struct DetailCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CPLabel(title)
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(CPTheme.stroke(cornerRadius: 10))
    }
}

private extension View {
    @ViewBuilder
    func assumedResetHelp(_ isAssumed: Bool) -> some View {
        if isAssumed {
            help(UsagePresentationAssumption.scheduledReset.accessibilityText)
        } else {
            self
        }
    }
}

struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(CPTheme.secondaryText)
            Spacer()
            Text(value)
                .font(.system(.caption, design: .monospaced, weight: .medium))
        }
        .font(.system(size: 13))
    }
}

struct WidgetShell<Content: View>: View {
    let width: CGFloat
    let height: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(16)
            .frame(width: width, height: height)
            .background(CPTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(CPTheme.stroke(cornerRadius: 20))
            .shadow(color: .black.opacity(0.05), radius: 12, x: 0, y: 6)
    }
}

struct WidgetHeader: View {
    let status: UsageStatus

    var body: some View {
        HStack {
            CPLabel("Context Panel")
            Spacer()
            Text(status.previewStatusText)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(CPTheme.statusColor(status))
                .textCase(.uppercase)
        }
    }
}

struct ProviderMiniStatus: View {
    let snapshot: UsageSnapshot

    var body: some View {
        HStack(spacing: 14) {
            ForEach(Provider.allCases) { provider in
                let hasMainLimits = snapshot.mainLimitSummaries.contains { $0.provider == provider }
                Text(provider.shortName)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hasMainLimits ? CPTheme.providerColor(provider) : CPTheme.tertiaryText)
                    .lineLimit(1)
                    .opacity(hasMainLimits ? 1 : 0.35)
            }
        }
    }
}

struct MainLimitRow: View {
    let summary: MainLimitSummary
    var compact = false
    var status: UsageStatus? = nil

    private var presentationStatus: UsageStatus {
        status ?? summary.status
    }

    var body: some View {
        HStack(spacing: 10) {
            ProviderBadge(provider: summary.provider, compact: true)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(compact ? summary.compactPreviewWindowLine : summary.previewWindowLine)
                        .font(.system(size: compact ? 12 : 13, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Text(summary.previewUsageText)
                        .font(.system(size: compact ? 10 : 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(CPTheme.secondaryText)
                }
                HStack(spacing: 8) {
                    UsagePressureBar(usedRatio: summary.usageRatio, status: presentationStatus)
                    Text(compact ? summary.resetText : summary.previewResetConfidenceText)
                        .font(.system(size: 10))
                        .foregroundStyle(presentationStatus == .stale ? CPTheme.statusColor(.stale) : CPTheme.tertiaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(compact ? 0 : 10)
        .background(compact ? Color.clear : CPTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: compact ? 0 : 8, style: .continuous))
        .overlay {
            if !compact {
                CPTheme.stroke(cornerRadius: 8)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.quantitativeAccessibilityLabel)
        .accessibilityValue(summary.usedPressureAccessibilityValue(status: presentationStatus))
    }
}

@MainActor
final class ContextPanelAppModel: ObservableObject {
    @Published private(set) var storedSnapshot: StoredUsageSnapshot?
    @Published private(set) var storeStatus: UsageStatus = .unknown
    @Published private(set) var historyCount: Int = 0
    @Published private(set) var configuredAccounts: [LocalProviderAccountConfiguration] = []
    private var configuredPublisherID: String?
    /// Usage-credit expiry days entered in Settings (#1099); a provider-reported date wins over these.
    @Published private(set) var enteredUsageCreditExpiries: [Provider: Date] = [:]
    @Published private var savedWidgetPreferences: WidgetDisplayPreferences = .defaultPreferences
    var widgetPreferences: WidgetDisplayPreferences { savedWidgetPreferences.includingGrokWeeklyOption(for: configuredAccounts) }
    @Published private(set) var fastModeForecastSettings: FastModeForecastSettings = .defaultSettings
    @Published private(set) var observedBurnRates: [String: ObservedBurnRate] = [:]
    @Published private(set) var accountBurnRates: [String: [String: ObservedBurnRate]] = [:]
    @Published private(set) var launchEvidence: UseNextEvidence?
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastRefreshAt: Date?
    @Published private(set) var navigationRequest: AppNavigationSelection?
    private var isDeliveringPendingLimitWarnings = false
    private var pendingLimitWarningDeliveryRequested = false
    private var observedBurnRatesTask: Task<Void, Never>?
    private var backgroundRefreshDiagnosticMessage: String?

    private let refreshService: SnapshotRefreshService
    private let refreshRunner: SnapshotRefreshRunner
    private let forecastSettingsStore = FastModeForecastSettingsStore(
        settingsURL: ContextPanelLocations.fastModeForecastSettingsURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let widgetPreferencesStore = WidgetDisplayPreferencesStore(
        preferencesURL: ContextPanelLocations.widgetDisplayPreferencesURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private let refreshDiagnosticsStore = RefreshDiagnosticsStateStore(
        stateURL: ContextPanelLocations.refreshDiagnosticsStateURL(appGroupID: ContextPanelLocations.appGroupID)
    )
    private lazy var limitWarningNotificationService = AppLimitWarningNotificationService.appDefault(refreshService: refreshService)
    private let refreshAttentionPolicyCache = SnapshotStoreStalenessPolicyCache(
        initialPolicy: SnapshotStoreStalenessPolicy(maximumAge: SnapshotFreshness.appMaximumAge),
        loadPolicy: {
            SnapshotStoreStalenessPolicy.appDefault(maximumAge: SnapshotFreshness.appMaximumAge)
        }
    )
    private let fixedPresentationDate: Date?
    private var fixtureDisplayMetadata: [AccountDisplayMetadata]?
    private var sharedPresentationDocument: (document: CompanionSyncDocument?, builtAt: Date)?
    private var sharedPresentationInvalidation: AnyCancellable?

    private var presentationDate: Date {
        fixedPresentationDate ?? Date()
    }

    private var observedSnapshot: UsageSnapshot {
        storedSnapshot?.snapshot ?? UsageSnapshot(generatedAt: presentationDate, limits: [])
    }

    var currentSnapshot: UsageSnapshot {
        if let storedSnapshot, let shared = sharedPresentation(stored: storedSnapshot, now: presentationDate) {
            return shared.usageSnapshot
        }
        return observedSnapshot.presented(at: presentationDate)
    }

    /// Views ask for the presentation on every one-second tick. The shared document reads and decodes
    /// saved files, so it is built once per model change, or once a minute, and only the cheap,
    /// time-dependent projection runs per tick (#1098).
    private func sharedPresentation(stored: StoredUsageSnapshot, now: Date) -> WidgetSnapshot? {
        guard fixedPresentationDate == nil else { return nil }
        if sharedPresentationDocument.map({ abs(now.timeIntervalSince($0.builtAt)) >= 60 }) ?? true {
            sharedPresentationDocument = (refreshService.sharedPresentationDocument(stored: stored, now: now,
                accountBurnRates: accountBurnRates, observedBurnRates: observedBurnRates, launchEvidence: launchEvidence), now)
        }
        return sharedPresentationDocument?.document.map {
            WidgetSnapshot.fromCompanionSync(CompanionSyncLoadResult(document: $0, status: .healthy), now: now)
        }
    }

    var fastModeForecast: FastModeCapacityPortfolioForecast {
        currentSnapshot.mainLimitSummaries.openAIFastModeCapacityForecast(
            observedBurnRates: observedBurnRates,
            settings: fastModeForecastSettings
        )
    }

    var promptCacheSummary: PromptCacheSummary {
        PromptCacheSummary(
            observations: storedSnapshot?.promptCacheObservations ?? [],
            now: presentationDate
        )
    }

    var providerAccessAlerts: [ProviderAccessAlert] {
        guard let storedSnapshot else { return [] }
        return storedSnapshot.providerAccessAlerts(
            stalenessPolicy: refreshAttentionPolicyCache.policy,
            now: presentationDate
        )
    }

    var lastRefreshText: String {
        lastRefreshAt.map(relativeTime) ?? "not yet"
    }

    var primaryErrorStatusText: String {
        if let backgroundRefreshDiagnosticMessage, errorMessage == backgroundRefreshDiagnosticMessage {
            return backgroundRefreshDiagnosticMessage
        }
        return attentionNavigationTitle
    }

    var primaryErrorDetailText: String? {
        if backgroundRefreshDiagnosticMessage != nil, errorMessage == backgroundRefreshDiagnosticMessage {
            return nil
        }
        if let report = primaryProviderReportNeedingAttention {
            return report.updateDetail
        }
        if let refreshAttentionSummary, storeStatus == .stale {
            return refreshAttentionSummary.refreshNeededDetail
        }
        return nil
    }

    var shouldShowReconnectNavigation: Bool {
        storeStatus == .failure || storeStatus == .stale || !providerReportsNeedingAttention.isEmpty
    }

    var attentionNavigationTitle: String {
        if let report = primaryProviderReportNeedingAttention, report.status == .failure {
            if report.hasProviderConfigurationFailure {
                return "Fix \(report.provider.displayName) setup"
            }
            if report.requiresCredentialReconnect {
                return "Reconnect \(report.accountName)"
            }
            return "Couldn't update \(report.provider.displayName)"
        }
        if storeStatus == .failure {
            return "Couldn't update usage"
        }
        return refreshAttentionSummary?.refreshNeededTitle ?? "Waiting for an update"
    }

    var reconnectSummaryText: String? {
        if isRefreshing { return nil }
        if let report = primaryProviderReportNeedingAttention {
            return report.updateDetail
        }
        if let refreshAttentionSummary, storeStatus == .stale {
            return refreshAttentionSummary.refreshNeededDetail
        }
        if storeStatus == .stale || storeStatus == .failure, storedSnapshot != nil {
            return "Showing the last reading."
        }
        return nil
    }

    var refreshAttentionSummary: RefreshAttentionSummary? {
        refreshAttentionPolicyCache.policy.refreshAttentionSummary(
            for: storedSnapshot,
            now: presentationDate
        )
    }

    var providerReportsNeedingAttention: [StoredProviderReport] {
        guard let storedSnapshot else { return [] }
        return storedSnapshot.reports.reconnectBlockingFailures(coveredBy: storedSnapshot.snapshot.limits)
            + storedSnapshot.reports.filter(\.needsNonFailureRefreshAttention)
    }

    private var primaryProviderReportNeedingAttention: StoredProviderReport? {
        providerReportsNeedingAttention.sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status.attentionSortRank > rhs.status.attentionSortRank }
            if lhs.provider != rhs.provider { return lhs.provider.displayName < rhs.provider.displayName }
            return lhs.accountName < rhs.accountName
        }.first
    }

    func reportNeedsAttention(_ account: LocalProviderAccountConfiguration) -> Bool {
        providerReportNeedingAttention(for: account) != nil
    }

    func providerReportNeedingAttention(for account: LocalProviderAccountConfiguration) -> StoredProviderReport? {
        providerReportsNeedingAttention.first { account.matchesProviderReport($0) }
    }

    var lastSuccessfulProviderRefreshText: String? {
        guard let report = storedSnapshot?.reports
            .filter({ $0.status != .failure && $0.status != .unknown })
            .max(by: { $0.generatedAt < $1.generatedAt })
        else { return nil }
        return "\(report.provider.displayName) · \(report.accountName) · \(relativeTime(report.generatedAt))"
    }

    var diagnosticProviderReports: [DiagnosticProviderReport] {
        storedSnapshot?.reports
            .filter(\.needsRefreshAttention)
            .sorted { lhs, rhs in
                if lhs.status != rhs.status { return lhs.status.attentionSortRank > rhs.status.attentionSortRank }
                if lhs.provider != rhs.provider { return lhs.provider.displayName < rhs.provider.displayName }
                return lhs.accountName < rhs.accountName
            }
            .map { report in
                DiagnosticProviderReport(
                    id: "\(report.provider.rawValue)-\(report.accountID)-\(report.status.rawValue)",
                    title: "\(report.provider.displayName) · \(report.accountName)",
                    summary: "\(report.status.previewStatusText) · \(relativeTime(report.generatedAt))",
                    status: report.status,
                    detail: report.userFacingErrorMessage
                )
            } ?? []
    }

    init(
        refreshService: SnapshotRefreshService? = nil,
        fixedPresentationDate: Date? = nil
    ) {
        let resolvedRefreshService = refreshService ?? .appDefault(
            companionRemoteStore: CompanionCloudKitSyncStoreFactory.make(),
            snapshotDidChange: { reloadContextPanelWidgetTimeline() }
        )
        self.refreshService = resolvedRefreshService
        refreshRunner = SnapshotRefreshRunner(service: resolvedRefreshService)
        self.fixedPresentationDate = fixedPresentationDate
        // Every published change (snapshot, rates, settings, accounts) can change the shared document.
        sharedPresentationInvalidation = objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.sharedPresentationDocument = nil }
        }
    }

    static func validationFixture(context: ValidationGalleryContext) -> ContextPanelAppModel {
        fixture(snapshot: context.snapshot, stored: context.storedSnapshot,
            now: context.presentationDate, preferences: context.displayPreferences, historyCount: 3)
    }

    static func appStoreFixture(snapshot: WidgetSnapshot, now: Date) -> ContextPanelAppModel {
        fixture(snapshot: snapshot,
            stored: StoredUsageSnapshot(savedAt: now, snapshot: snapshot.usageSnapshot, reports: snapshot.reports),
            now: now, preferences: .defaultPreferences, historyCount: 0)
    }

    private static func fixture(snapshot: WidgetSnapshot, stored: StoredUsageSnapshot, now: Date,
                                preferences: WidgetDisplayPreferences, historyCount: Int) -> ContextPanelAppModel {
        let validationDirectory = FileManager.default.temporaryDirectory.appending(
            path: "ContextPanelValidationGallery", directoryHint: .isDirectory)
        let refreshService = SnapshotRefreshService(
            accountStore: AccountConfigurationStore(configurationURL: validationDirectory.appending(path: "accounts.json")),
            stores: SnapshotRefreshStores(primary: JSONSnapshotStore(rootDirectory: validationDirectory)),
            promptCacheTelemetryMirror: { _, _ in }, promptCacheTelemetryReader: { _ in [] })
        let model = ContextPanelAppModel(refreshService: refreshService, fixedPresentationDate: now)
        model.storedSnapshot = stored
        model.launchEvidence = snapshot.launchEvidence
        model.storeStatus = snapshot.status
        model.historyCount = historyCount
        model.savedWidgetPreferences = preferences
        model.fastModeForecastSettings = snapshot.fastModeForecastSettings
        model.observedBurnRates = snapshot.observedBurnRates
        model.accountBurnRates = snapshot.accountBurnRates ?? [:]
        model.fixtureDisplayMetadata = snapshot.accountDisplayMetadata
        model.errorMessage = snapshot.syncErrorMessage
        model.lastRefreshAt = snapshot.generatedAt
        return model
    }

    /// The background refresh agent cannot re-save a bookmark once Codex replaces a renewed `auth.json` (#1214);
    /// the app's own read re-saves it and imports the renewed sign-in for the agent's next refresh.
    func renewSignInFileAccess() {
        _ = refreshService.importConfiguredAuthFiles()
    }

    func loadSnapshot(reloadWidgetTimelines: Bool = true) {
        fastModeForecastSettings = forecastSettingsStore.load()
        savedWidgetPreferences = widgetPreferencesStore.load()
        let configuration = refreshService.loadConfiguredAccounts().document
        configuredAccounts = configuration.accounts
        configuredPublisherID = configuration.publisherID
        enteredUsageCreditExpiries = configuration.enteredUsageCreditExpiries
        let refreshAttentionPolicy = refreshAttentionPolicyCache.reload()
        let result = refreshService.loadCurrent(
            policy: refreshAttentionPolicy,
            now: Date()
        )
        storedSnapshot = result.snapshot
        lastRefreshAt = result.snapshot?.savedAt
        storeStatus = result.status
        if let loadErrorMessage = result.errorMessage, !loadErrorMessage.isEmpty {
            errorMessage = loadErrorMessage
        } else if let attentionMessage = primaryProviderReportNeedingAttention?.userFacingErrorMessage,
                  !attentionMessage.isEmpty {
            errorMessage = attentionMessage
        } else {
            errorMessage = backgroundRefreshDiagnosticMessage
        }
        historyCount = refreshService.historyCount()
        refreshObservedBurnRates()
        if reloadWidgetTimelines {
            reloadContextPanelWidgetTimeline()
        }
    }

    private func refreshObservedBurnRates(now: Date = Date()) {
        observedBurnRatesTask?.cancel()
        let refreshService = refreshService
        let currentSnapshot = observedSnapshot
        let currentStored = storedSnapshot ?? StoredUsageSnapshot(savedAt: now, snapshot: currentSnapshot)
        let configuration = configuredAccounts
        let publisherID = configuredPublisherID
        let generatedAt = currentSnapshot.generatedAt
        observedBurnRatesTask = Task.detached(priority: .userInitiated) { [weak self] in
            let history = refreshService.loadHistory(
                query: SnapshotStoreQuery(since: min(now, currentSnapshot.generatedAt).addingTimeInterval(-24 * 3_600))
            )
            guard !Task.isCancelled else { return }
            let rates = MainLimitBurnRateEstimator.observedBurnRates(
                current: currentSnapshot,
                history: history,
                now: now
            )
            let accountRates = AccountBurnRateEstimator.observedBurnRates(current: currentSnapshot, history: history, now: now)
            let evidence = UseNextEvidence.make(stored: currentStored, history: history, configuration: configuration,
                publisherID: publisherID, receipts: refreshService.loadLaunchReceipts(now: now), shared: true)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self?.observedSnapshot.generatedAt == generatedAt else { return }
                self?.launchEvidence = evidence
                self?.observedBurnRates = rates
                self?.accountBurnRates = accountRates
            }
        }
    }

    func navigate(to selection: AppNavigationSelection) { navigationRequest = selection }

    func invalidateSharedAccounts() {
        refreshService.invalidateSharedAccounts()
        loadSnapshot()
    }

    func accountOverview(at now: Date) -> AccountOverview {
        accountPresentation(at: now).overview
    }

    /// The overview with the limits and reports it was built from, so all three share account IDs.
    func accountPresentation(at now: Date) -> (overview: AccountOverview, snapshot: UsageSnapshot, reports: [StoredProviderReport]) {
        let stored = storedSnapshot ?? StoredUsageSnapshot(savedAt: now,
            snapshot: UsageSnapshot(generatedAt: now, limits: []))
        if let shared = sharedPresentation(stored: stored, now: now) {
            return (shared.accountOverview(now: now, maximumAge: SnapshotFreshness.appMaximumAge), shared.usageSnapshot, shared.reports)
        }
        let overview = AccountOverview(snapshot: stored.snapshot, reports: stored.reports,
            metadata: fixedPresentationDate == nil ? AccountDisplayMetadata.local(configuration: configuredAccounts, stored: stored, now: now) : fixtureDisplayMetadata, now: now,
            accountBurnRates: accountBurnRates, launchEvidence: launchEvidence ?? UseNextEvidence())
        return (overview, stored.snapshot.presented(at: now), stored.reports)
    }

    func savedWidgetPreviewSnapshot(now: Date = Date()) async -> WidgetSnapshot {
        let service = refreshService
        let settings = fastModeForecastSettings
        return await Task.detached(priority: .utility) {
            service.savedWidgetPreviewSnapshot(now: now, forecastSettings: settings)
        }.value
    }

    func rawAccountID(for safeID: String) -> String? {
        if let report = storedSnapshot?.selectingSharedAccountObservations().reports.first(where: { report in
            report.sharedAccountIdentity.map { AccountDisplayMetadata.safeID(report.provider, $0.accountID) == safeID } == true
        }) { return report.accountID }
        return AccountCapacity.rows(configuration: configuredAccounts, snapshot: observedSnapshot,
            reports: storedSnapshot?.reports ?? [], now: Date()).first {
                AccountDisplayMetadata.safeID($0.provider, $0.id) == safeID
            }?.id
    }

    func handleOpenURL(_ url: URL) {
        switch url.host?.lowercased() {
        case "settings":
            break
        case "reconnect":
            navigationRequest = .reconnect
        case "overview":
            navigationRequest = .overview
        case "deadlines":
            navigationRequest = .deadlines
        case "provider":
            let providerValue = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            guard let provider = Provider(rawValue: providerValue) else {
                navigationRequest = .overview
                return
            }
            let accountID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first { $0.name == "account" }?
                .value
            navigationRequest = accountID.map { .providerAccount(provider, $0) } ?? .provider(provider)
        default:
            navigationRequest = .overview
        }
    }

    func clearNavigationRequest() {
        navigationRequest = nil
    }

    func refreshLocalConnectors() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let startedAt = Date()
        let runID = recordRefreshStarted(at: startedAt)

        do {
            let decision = try await refreshRunner.refresh()
            recordRefreshFinished(runID: runID, decision: decision, finishedAt: Date())
            if case .skippedAlreadyRunning = decision {
                loadSnapshot(reloadWidgetTimelines: false)
                storeStatus = .stale
                errorMessage = "An update is already running."
                return
            }
            await limitWarningNotificationService.notifyIfNeeded(decision: decision)
            loadSnapshot(reloadWidgetTimelines: false)
        } catch {
            recordRefreshFailed(runID: runID, finishedAt: Date(), error: error)
            storeStatus = .failure
            errorMessage = "Couldn't finish updating usage."
        }
    }

    private func recordRefreshStarted(at startedAt: Date) -> String {
        let runID = UUID().uuidString
        try? refreshDiagnosticsStore.update { state in
            state.recordRunStarted(id: runID, source: .app, at: startedAt)
        }
        return runID
    }

    private func recordRefreshFinished(runID: String, decision: SnapshotRefreshRunDecision, finishedAt: Date) {
        try? refreshDiagnosticsStore.update { state in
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

    private func recordRefreshFailed(runID: String, finishedAt: Date, error: Error) {
        try? refreshDiagnosticsStore.update { state in
            state.recordRunFinished(
                id: runID,
                decision: .failed,
                finishedAt: finishedAt,
                errorMessage: error.localizedDescription
            )
        }
    }

    func deliverPendingLimitWarnings() async {
        if isDeliveringPendingLimitWarnings {
            pendingLimitWarningDeliveryRequested = true
            return
        }
        isDeliveringPendingLimitWarnings = true
        defer { isDeliveringPendingLimitWarnings = false }
        repeat {
            pendingLimitWarningDeliveryRequested = false
            await limitWarningNotificationService.deliverPendingNotifications()
        } while pendingLimitWarningDeliveryRequested
    }

    func setError(_ message: String) {
        storeStatus = .failure
        errorMessage = ConnectorRedactor.safeErrorDescription(message)
    }

    func updateBackgroundRefreshDiagnostic(_ diagnostic: RefreshAgentRegistrationDiagnostic?) {
        let message = diagnostic?.userFacingMessage
        if errorMessage == backgroundRefreshDiagnosticMessage {
            errorMessage = nil
        }
        backgroundRefreshDiagnosticMessage = message
        if errorMessage == nil { errorMessage = message }
    }

    func relativeTime(_ date: Date) -> String {
        let seconds = max(Int(presentationDate.timeIntervalSince(date)), 0)
        if seconds < 60 { return "just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

}

struct DiagnosticProviderReport: Identifiable, Equatable {
    let id: String
    let title: String
    let summary: String
    let status: UsageStatus
    let detail: String?
}

struct MetricDial: View {
    let metric: MetricProgress
    let status: UsageStatus
    let accessibilityName: String
    let sublabel: String
    var displayText: String? = nil
    var accessibilityValue: String? = nil
    var size: CGFloat = 96
    var thickness: CGFloat = 6

    var body: some View {
        ZStack {
            Circle()
                .stroke(CPTheme.line, lineWidth: thickness)
            if let ratio = metric.ratio {
                Circle()
                    .trim(from: 0, to: ratio)
                    .stroke(
                        CPTheme.statusColor(status),
                        style: StrokeStyle(lineWidth: thickness, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            } else {
                Circle()
                    .stroke(
                        CPTheme.statusColor(status),
                        style: StrokeStyle(lineWidth: 1.5, dash: [4, 4])
                    )
            }
            VStack(spacing: 0) {
                Text(displayText ?? metric.percentText)
                    .font(.system(size: size > 100 ? 30 : 22, weight: .semibold, design: .monospaced))
                    .foregroundStyle(CPTheme.primaryText)
                Text(sublabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CPTheme.tertiaryText)
                    .textCase(.uppercase)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(accessibilityValue ?? (metric.isIndeterminate ? metric.accessibilityValue : "\(metric.accessibilityValue), \(status.accessibilityStatusText)"))
    }
}

private struct AppLimitWarningNotificationService {
    let settingsStore: LimitWarningSettingsStore
    let stateStore: LimitWarningStateStore
    let pendingNotificationStore: LimitWarningPendingNotificationStore
    let webhookService: LimitWarningWebhookDeliveryService
    let notificationCenter: UNUserNotificationCenter
    let diagnosticsStore: RefreshDiagnosticsStateStore
    /// Reads saved inputs for banked-reset advice (#1079); nil sends limit warnings only.
    let refreshService: SnapshotRefreshService?

    static func appDefault(refreshService: SnapshotRefreshService? = nil) -> AppLimitWarningNotificationService {
        AppLimitWarningNotificationService(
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
            notificationCenter: .current(),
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
        var commitPlan = LimitWarningNotificationCommitPlan(
            currentState: state,
            targetState: result.state,
            snapshot: presentationSnapshot,
            settings: settings,
            resetNotices: resetNotices
        )
        guard commitPlan.hasPendingChanges else { return }
        if commitPlan.hasPersistedStateChanges {
            do {
                try stateStore.save(commitPlan.persistedState)
            } catch {
                contextPanelLogger.error("limit warning state save failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
            }
        }
        if result.events.isEmpty {
            return
        }

        if !result.events.isEmpty {
            guard await notificationsAreAuthorized() else {
                recordLocalNotificationDiagnostics(
                    attemptedAt: outcome.savedAt,
                    succeededAt: nil,
                    eventCount: result.events.count,
                    errorMessage: "notifications are not authorized for Context Panel"
                )
                return
            }
        }
        for event in result.events {
            guard await deliver(event: event, playsSound: settings.playsSound) else {
                recordLocalNotificationDiagnostics(
                    attemptedAt: outcome.savedAt,
                    succeededAt: nil,
                    eventCount: result.events.count,
                    errorMessage: "notification delivery failed"
                )
                return
            }
            commitPlan.commitDeliveredEvent(for: event.laneID)
            do {
                try stateStore.save(commitPlan.persistedState)
            } catch {
                contextPanelLogger.error("limit warning state save failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
            }
        }
        recordLocalNotificationDiagnostics(
            attemptedAt: outcome.savedAt,
            succeededAt: outcome.savedAt,
            eventCount: result.events.count,
            errorMessage: nil
        )
    }

    func deliverPendingNotifications() async {
        let queue = pendingNotificationStore.load()
        guard !queue.notifications.isEmpty else { return }
        let state = stateStore.load()
        let alreadyDeliveredNotifications = queue.notifications.filter { notification in
            state.record(for: notification.id)?.matchesDeliveredNotification(notification) == true
        }
        removePendingNotifications(alreadyDeliveredNotifications)

        let pendingNotifications = queue.notifications.filter { notification in
            !alreadyDeliveredNotifications.contains(notification)
        }
        guard !pendingNotifications.isEmpty else { return }
        guard await notificationsAreAuthorized() else {
            recordLocalNotificationDiagnostics(
                attemptedAt: Date(),
                succeededAt: nil,
                eventCount: pendingNotifications.count,
                errorMessage: "notifications are not authorized for Context Panel"
            )
            contextPanelLogger.error("pending limit warnings could not be delivered: notifications are not authorized for Context Panel")
            return
        }

        var deliveredNotifications: [LimitWarningPendingNotification] = []
        var commitPlan = LimitWarningNotificationCommitPlan(
            currentState: state,
            targetState: pendingTargetState(from: pendingNotifications, currentState: state),
            snapshot: pendingSnapshot(from: pendingNotifications),
            settings: settingsStore.load(),
            prunesMissingLanes: false
        )
        for notification in pendingNotifications {
            if await deliver(event: notification.event, playsSound: notification.playsSound) {
                var deliveredCommitPlan = commitPlan
                deliveredCommitPlan.commitDeliveredEvent(for: notification.id)
                do {
                    try stateStore.save(deliveredCommitPlan.persistedState)
                    commitPlan = deliveredCommitPlan
                    deliveredNotifications.append(notification)
                } catch {
                    contextPanelLogger.error("limit warning state save failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
                }
            }
        }
        removePendingNotifications(deliveredNotifications)
        recordLocalNotificationDiagnostics(
            attemptedAt: Date(),
            succeededAt: deliveredNotifications.isEmpty ? nil : Date(),
            eventCount: pendingNotifications.count,
            errorMessage: deliveredNotifications.isEmpty ? "no pending notifications delivered" : nil
        )
    }

    private func recordAlertEvaluation(at evaluatedAt: Date, eventCount: Int) {
        try? diagnosticsStore.update { state in
            state.recordAlertEvaluation(at: evaluatedAt, eventCount: eventCount)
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

    private func removePendingNotifications(_ notifications: [LimitWarningPendingNotification]) {
        guard !notifications.isEmpty else { return }
        do {
            var updatedQueue = pendingNotificationStore.load()
            updatedQueue.remove(notifications)
            try pendingNotificationStore.save(updatedQueue)
        } catch {
            contextPanelLogger.error("pending limit warning queue update failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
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
            contextPanelLogger.error("pending limit warning queue pruning failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
        }
    }

    private func notificationsAreAuthorized() async -> Bool {
        let settings = await notificationCenter.notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    private func loadPersistedSnapshot() -> StoredUsageSnapshot? {
        JSONSnapshotStore(
            rootDirectory: ContextPanelLocations.snapshotDirectory(appGroupID: ContextPanelLocations.appGroupID)
        ).loadCurrent().snapshot
    }

    private func pendingTargetState(
        from notifications: [LimitWarningPendingNotification],
        currentState: LimitWarningState
    ) -> LimitWarningState {
        var state = currentState
        for notification in notifications {
            state.upsert(notification.event.deliveryRecord(at: notification.queuedAt))
        }
        return state
    }

    private func pendingSnapshot(from notifications: [LimitWarningPendingNotification]) -> UsageSnapshot {
        UsageSnapshot(
            generatedAt: notifications.last?.queuedAt ?? Date(),
            limits: []
        )
    }

    @discardableResult
    private func deliver(event: LimitWarningEvent, playsSound: Bool) async -> Bool {
        await deliver(event.notificationPresentation(playsSound: playsSound))
    }

    @discardableResult
    private func deliver(_ presentation: LimitWarningNotificationPresentation) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = presentation.title
        content.body = presentation.body
        if presentation.playsSound {
            content.sound = .default
        }
        let request = UNNotificationRequest(
            identifier: presentation.identifier,
            content: content,
            trigger: nil
        )
        do {
            try await notificationCenter.add(request)
            return true
        } catch {
            contextPanelLogger.error("limit warning notification failed: \(ConnectorRedactor.safeErrorDescription(error), privacy: .private)")
            return false
        }
    }
}

struct UsagePressureBar: View {
    let usedRatio: Double?
    let status: UsageStatus
    var height: CGFloat = 4

    private var metric: MetricProgress {
        .usedPressure(usedRatio: usedRatio)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(CPTheme.line)
                if let ratio = metric.ratio {
                    Capsule()
                        .fill(CPTheme.statusColor(status))
                        .frame(width: proxy.size.width * ratio)
                } else {
                    Capsule()
                        .stroke(
                            CPTheme.statusColor(status),
                            style: StrokeStyle(lineWidth: 1, dash: [2, 2])
                        )
                }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage pressure")
        .accessibilityValue(metric.accessibilityValue)
    }
}

struct ProviderBadge: View {
    let provider: Provider
    var compact = false

    var body: some View {
        Text(provider.shortName)
            .font(.system(size: compact ? 10 : 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(CPTheme.providerColor(provider))
            .lineLimit(1)
    }
}

struct StatusMark: View {
    let status: UsageStatus
    var size: CGFloat = 8

    var body: some View {
        Group {
            switch status {
            case .healthy:
                Circle().fill(CPTheme.statusColor(status))
            case .close:
                Circle().trim(from: 0, to: 0.75).stroke(CPTheme.statusColor(status), lineWidth: 2)
            case .limited:
                RoundedRectangle(cornerRadius: 1).fill(CPTheme.statusColor(status))
            case .stale:
                Circle().stroke(CPTheme.statusColor(status), style: StrokeStyle(lineWidth: 1.4, dash: [2, 2]))
            case .unknown:
                Text("?").font(.system(size: size + 3, weight: .semibold)).foregroundStyle(CPTheme.statusColor(status))
            case .failure:
                Image(systemName: "xmark").font(.system(size: size, weight: .bold)).foregroundStyle(CPTheme.statusColor(status))
            case .loading:
                Circle().stroke(CPTheme.statusColor(status), lineWidth: 1.4)
            }
        }
        .frame(width: size, height: size)
    }
}

struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { proxy in
            Path { path in
                guard let first = values.first else { return }
                let points = values.enumerated().map { index, value in
                    CGPoint(
                        x: proxy.size.width * CGFloat(index) / CGFloat(max(values.count - 1, 1)),
                        y: proxy.size.height * CGFloat(1 - min(max(value, 0), 1))
                    )
                }
                path.move(to: CGPoint(x: 0, y: proxy.size.height * CGFloat(1 - first)))
                points.dropFirst().forEach { path.addLine(to: $0) }
            }
            .stroke(CPTheme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }
}

struct SectionHeader: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.9)
                .textCase(.uppercase)
                .foregroundStyle(CPTheme.tertiaryText)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(CPTheme.tertiaryText)
            }
        }
    }
}

struct CPLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(CPTheme.tertiaryText)
    }
}

struct TagLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(CPTheme.secondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(CPTheme.accent.opacity(0.08))
            .clipShape(Capsule())
    }
}

private struct ResetCreditAvailabilityTag: View {
    let summary: AccountOverview.BankedResetHolders
    @State private var isHovering = false

    private var tone: Color {
        summary.isLastSeenOnly ? CPTheme.statusColor(.stale) : CPTheme.banked
    }

    private var destination: URL {
        URL(string: "contextpanel://provider/\(summary.provider.rawValue)")!
    }

    var body: some View {
        Link(destination: destination) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.counterclockwise.circle")
                    .font(.system(size: 10, weight: .semibold))
                Text(resetCreditTagText(summary))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(tone)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(tone.opacity(isHovering ? 0.05 : 0.03))
            .clipShape(Capsule())
            .overlay {
                Capsule()
                    .stroke(tone.opacity(isHovering ? 0.42 : 0.18), lineWidth: 1)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(resetCreditHelpText(summary))
        .accessibilityLabel(resetCreditAccessibilityText(summary))
        .accessibilityHint("Opens \(summary.provider.displayName) detail in Context Panel")
        .onHover { isHovering in
            self.isHovering = isHovering
            (isHovering ? NSCursor.pointingHand : NSCursor.arrow).set()
        }
    }
}

private func resetCreditTagText(_ summary: AccountOverview.BankedResetHolders) -> String {
    let prefix = AccountTerms.bankedResets + (summary.isLastSeenOnly ? " " + AccountTerms.lastSeen : "")
    return "\(prefix) · \(summary.accountCountText)"
}

private func resetCreditHelpText(_ summary: AccountOverview.BankedResetHolders) -> String {
    summary.isLastSeenOnly
        ? "\(AccountTerms.bankedResets) were \(AccountTerms.lastSeen) on \(summary.accountCountText)."
        : "\(AccountTerms.bankedResets) are available on \(summary.accountCountText)."
}

private func resetCreditAccessibilityText(_ summary: AccountOverview.BankedResetHolders) -> String {
    summary.isLastSeenOnly
        ? "\(AccountTerms.bankedResets) were \(AccountTerms.lastSeen) on \(summary.providerAccountCountText)."
        : "\(AccountTerms.bankedResets) are available on \(summary.providerAccountCountText)."
}

enum CPTheme {
    static let background = token(.surface)
    static let surface = token(.card)
    static let surface2 = token(.surface)
    static let line = token(.line)
    static let primaryText = token(.primary)
    static let secondaryText = token(.secondary)
    static let tertiaryText = token(.tertiary)
    static let accent = token(.actionFill)
    static let accentText = token(.next)
    static let banked = token(.banked)

    static func providerColor(_ provider: Provider) -> Color {
        token(provider.colorToken)
    }
    static func statusColor(_ status: UsageStatus) -> Color { token(status.accountState.colorToken) }
    static func stroke(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(line, lineWidth: 1)
    }
    static func token(_ token: AccountColorToken) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = token.rgb(dark: dark)
            return NSColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: token.opacity(dark: dark))
        })
    }
}

extension UsageSnapshot {
    var headline: String {
        "Know whether you can keep working."
    }

    var subheadline: String {
        "OpenAI, Anthropic, and Google capacity with local confidence."
    }

    var tightestMainLimitSummary: MainLimitSummary? {
        mostConstrainedMainLimitSummaries.first
    }

    var tightestUsageText: String {
        guard let tightestMainLimitSummary else { return "Set up accounts" }
        return tightestMainLimitSummary.previewRemainingHeadline
    }

    var tightestSupportText: String {
        guard let tightestMainLimitSummary else { return "Add OpenAI, Anthropic, or Google." }
        return "\(tightestMainLimitSummary.provider.shortName) · \(tightestMainLimitSummary.previewWindowName) · \(tightestMainLimitSummary.accountText)"
    }

    var tightestRemainingCapacityRatio: Double? {
        tightestMainLimitSummary?.remainingCapacityRatio
    }

    var fastModeForecast: FastModeCapacityPortfolioForecast {
        fastModeForecast(settings: .defaultSettings)
    }

    func fastModeForecast(settings: FastModeForecastSettings) -> FastModeCapacityPortfolioForecast {
        mainLimitSummaries.openAIFastModeCapacityForecast(
            settings: settings
        )
    }

    var providerPressureText: String {
        let limited = mainLimitSummaries.filter { $0.status == .limited }.count
        let close = mainLimitSummaries.filter { $0.status == .close }.count
        if limited > 0 || close > 0 {
            return "\(limited) limited · \(close) close"
        }
        return "main windows healthy"
    }

    var nearestResetText: String {
        let futureResets = mainLimitSummaries.compactMap(\.resetsAt).filter { $0 > Date() }.sorted()
        guard let reset = futureResets.first else { return "reset unknown" }
        return "nearest reset \(reset.widgetRelativeText)"
    }

    var additionalLimits: [UsageLimit] {
        limits.filter { !$0.isMainLimit }
    }
}

extension MainLimitSummary {
    var previewLimits: [UsageLimit] {
        let displayLimitsByID = Dictionary(
            liveLimits.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return limits.map { displayLimitsByID[$0.id] ?? $0.previewDisplayLimit }
    }

    var previewWindowName: String {
        displayWindowName
    }

    var compactPreviewWindowName: String {
        compactDisplayWindowName
    }

    var previewRemainingHeadline: String {
        guard unit != nil, remaining != nil else {
            if status == .failure { return "Failed" }
            return "Unknown"
        }
        if let roundedRemainingPercent { return "\(assumptionPrefix)\(roundedRemainingPercent)% left" }
        guard let remaining else { return "Unknown" }
        return "\(assumptionPrefix)\(remaining) left"
    }

    var compactUsageText: String {
        guard unit != nil, used != nil, limit != nil else {
            return status == .failure ? "—" : "?"
        }
        if let roundedUsedPercent {
            return "\(assumptionPrefix)\(roundedUsedPercent)% used"
        }
        guard let used, let limit else { return "?" }
        return "\(assumptionPrefix)\(used)/\(limit)"
    }

    var previewUsageText: String {
        guard unit != nil, used != nil, limit != nil else {
            return status == .failure ? "refresh failed" : "unknown"
        }
        if let roundedUsedPercent {
            return "\(assumptionPrefix)\(roundedUsedPercent)% used"
        }
        guard let used, let limit else { return "unknown" }
        return "\(assumptionPrefix)\(used)/\(limit) used"
    }

    var previewWindowLine: String {
        "\(previewWindowName) · \(accountText)"
    }

    var compactPreviewWindowLine: String {
        "\(compactPreviewWindowName) · \(accountText)"
    }

    var sidebarTimingText: String {
        if status == .stale {
            guard let lastUpdatedAt else { return "stale · update time unknown" }
            return "stale · updated \(lastUpdatedAt.widgetRelativeText)"
        }
        return resetText
    }

    var accountText: String {
        accountCount == 1 ? "1 account" : "\(accountCount) accounts"
    }

    var resetText: String {
        guard let resetsAt else { return hasAssumedScheduledResetCapacity ? "assumed reset · date unknown" : "reset not reported" }
        let deadline = ContextPanelDateFormatting.resetDeadline(resetsAt)
        if status == .failure { return "refresh failed · reset \(deadline)" }
        if hasAssumedScheduledResetCapacity { return "assumed after reset \(deadline)" }
        return "\(resetsAt < Date() ? "reset passed" : "resets") \(deadline)"
    }

    var previewResetConfidenceText: String {
        if hasAssumedScheduledResetCapacity {
            return resetText
        }
        return "\(resetText) · \(confidence.previewText)"
    }

    var detailRemainingValue: String {
        if let pooledPercentCapacity {
            return "\(assumptionPrefix)\(pooledPercentCapacity.remainingPercent)%"
        }
        return remaining.map { "\(assumptionPrefix)\($0)" } ?? "?"
    }

    func detailRemainingAccessibilityValue(status: UsageStatus) -> String {
        if let pooledPercentCapacity {
            let value = "\(assumptionAccessibilityPrefix)\(pooledPercentCapacity.remainingPercent) percent remaining, \(status.accessibilityStatusText)"
            return accessibilityValueWithAssumption(value)
        }
        guard let remaining else { return "Remaining capacity unknown" }
        return accessibilityValueWithAssumption(
            "\(assumptionAccessibilityPrefix)\(remaining) \(accessibilityUnitText) remaining, \(status.accessibilityStatusText)"
        )
    }

    var detailUsedValue: String {
        if let pooledPercentCapacity {
            return "\(assumptionPrefix)\(pooledPercentCapacity.usedPoints) pts · \(pooledPercentCapacity.usedPercent)%"
        }
        let value = detailValue(used)
        return hasAssumedScheduledResetCapacity && value != "?" ? "≈\(value)" : value
    }

    var detailLimitValue: String {
        if let pooledPercentCapacity {
            return "\(pooledPercentCapacity.poolPoints) pts"
        }
        return detailValue(limit)
    }

    var detailRemainingText: String {
        if let pooledPercentCapacity {
            return "\(assumptionPrefix)\(pooledPercentCapacity.remainingPoints) pts · \(pooledPercentCapacity.remainingPercent)%"
        }
        let value = detailValue(remaining)
        return hasAssumedScheduledResetCapacity && value != "?" ? "≈\(value)" : value
    }

    var detailPoolLabel: String {
        pooledPercentCapacity == nil ? "Limit" : "Pool"
    }

    var pooledCapacityCaption: String? {
        guard let pooledPercentCapacity else { return nil }
        let scope = pooledCapacityScopeText(pooledPercentCapacity)
        if let pointsPerAccount = pooledPercentCapacity.pointsPerAccount {
            return "\(scope), normalized to \(pointsPerAccount) pts each"
        }
        return "\(scope), \(pooledPercentCapacity.poolPoints) pooled pts total"
    }

    var quantitativeAccessibilityLabel: String {
        "\(provider.displayName), \(previewWindowName), \(accountText)"
    }

    func usedPressureAccessibilityValue(status: UsageStatus) -> String {
        let usage: String
        if let roundedUsedPercent {
            usage = "\(assumptionAccessibilityPrefix)\(roundedUsedPercent) percent used"
        } else if let used, let limit {
            usage = "\(assumptionAccessibilityPrefix)\(used) of \(limit) \(accessibilityUnitText) used"
        } else {
            usage = "Usage unknown"
        }
        if hasAssumedScheduledResetCapacity {
            return "\(usage), \(accessibilityStateText(status: status)). \(resetAccessibilityText)."
        }
        return "\(usage), \(accessibilityStateText(status: status)). \(resetAccessibilityText). \(confidence.previewText)."
    }

    func pooledCapacityAccessibilityValue(updatedText: String, status: UsageStatus) -> String {
        let capacity: String
        if let pooledPercentCapacity {
            capacity = "\(assumptionAccessibilityPrefix)\(pooledPercentCapacity.remainingPercent) percent remaining, \(pooledPercentCapacity.remainingPoints) of \(pooledPercentCapacity.poolPoints) points. \(assumptionAccessibilityPrefix)\(pooledPercentCapacity.usedPercent) percent used"
        } else {
            capacity = "\(detailRemainingText) remaining. \(detailUsedValue) used. \(detailLimitValue) limit"
        }
        let value = "\(pooledCapacityScopeText(pooledPercentCapacity)). \(capacity). \(accessibilityStateText(status: status)). Updated \(updatedText)."
        return accessibilityValueWithAssumption(value)
    }

    var pooledCapacityAccessibilityLabel: String {
        "Pooled \(provider.displayName) \(previewWindowName) capacity, \(pooledCapacityScopeText(pooledPercentCapacity))"
    }

    var resetAccessibilityText: String {
        if hasAssumedScheduledResetCapacity {
            return UsagePresentationAssumption.scheduledReset.accessibilityText + (resetsAt.map { " at " + ContextPanelDateFormatting.resetDeadline($0) } ?? "; date unknown")
        }
        guard let resetsAt else { return status == .failure ? "Refresh failed; reset not reported" : "Reset not reported" }
        return status == .failure ? "Refresh failed; last observed reset " + ContextPanelDateFormatting.resetDeadline(resetsAt) : resetsAt.accessibilityResetText
    }

    private var assumptionPrefix: String {
        hasAssumedScheduledResetCapacity ? "≈" : ""
    }

    private var assumptionAccessibilityPrefix: String {
        hasAssumedScheduledResetCapacity ? "approximately " : ""
    }

    private func accessibilityValueWithAssumption(_ value: String) -> String {
        guard hasAssumedScheduledResetCapacity else { return value }
        return "\(value). \(resetAccessibilityText)."
    }

    private func accessibilityStateText(status: UsageStatus) -> String {
        if status == .stale, let lastUpdatedAt {
            return "stale, updated \(lastUpdatedAt.accessibilityAgeText)"
        }
        if status == .stale { return "stale, update time unknown" }
        return status.accessibilityStatusText
    }

    private func pooledCapacityScopeText(_ pooledPercentCapacity: PooledPercentCapacity?) -> String {
        guard let pooledPercentCapacity else { return accountText }
        let contributing = pooledPercentCapacity.contributingAccountCount
        guard contributing != accountCount else { return accountText }
        return "\(contributing) of \(accountCount) accounts contributing"
    }

    private var accessibilityUnitText: String {
        switch unit {
        case .percent:
            return "percentage points"
        case .tokens:
            return "tokens"
        case .requests:
            return "requests"
        case .credits:
            return "credits"
        case .units, .unknown, nil:
            return "units"
        }
    }

    private func detailValue(_ value: Int?) -> String {
        guard let value else { return "unknown" }
        guard let unit else { return "\(value)" }
        switch unit {
        case .percent:
            return "\(value) pts"
        case .tokens:
            return "\(value) tokens"
        case .requests:
            return "\(value) requests"
        case .credits:
            return "\(value) credits"
        case .units, .unknown:
            return "\(value) units"
        }
    }
}

private extension String {
    var isModelCapacityDisplayLabel: Bool {
        localizedCaseInsensitiveCompare("Model capacity") == .orderedSame
            || localizedCaseInsensitiveCompare("Availability") == .orderedSame
    }
}

extension UsageLimit {
    var previewDisplayLimit: UsageLimit {
        self
    }

    var planText: String? {
        guard let note else { return nil }
        let prefix = "plan:"
        guard note.lowercased().hasPrefix(prefix) else { return nil }
        let rawPlan = note.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPlan.isEmpty else { return nil }
        return rawPlan.capitalized
    }

    var previewRemainingHeadline: String {
        guard let remaining else {
            if status == .failure { return "Failed" }
            return "Unknown"
        }
        if unit == .percent { return "\(assumptionPrefix)\(remaining)% left" }
        return "\(assumptionPrefix)\(remaining) left"
    }

    var compactUsageText: String {
        if provider == .anthropic, unit == .unknown, status == .unknown {
            return "unknown"
        }
        guard let used, let limit else { return status == .failure ? "—" : "?" }
        return "\(assumptionPrefix)\(used)/\(limit)"
    }

    var percentText: String {
        if provider == .anthropic, unit == .unknown, status == .unknown {
            return "unknown"
        }
        guard let usageRatio else { return status == .failure ? "—" : "?" }
        return "\(assumptionPrefix)\(Int(usageRatio * 100))%"
    }

    var previewUsageText: String {
        if provider == .anthropic, unit == .unknown, status == .unknown {
            return "limit unknown"
        }
        if isModelCapacityLimit {
            return previewRemainingHeadline
        }
        if unit == .percent, let used {
            return "\(assumptionPrefix)\(used)% used"
        }
        if let used, let limit {
            return "\(assumptionPrefix)\(used)/\(limit) used"
        }
        if status == .failure { return "refresh failed" }
        return "unknown"
    }

    var sidebarUsageText: String {
        if provider == .anthropic, unit == .unknown, status == .unknown {
            return "unknown"
        }
        if isModelCapacityLimit {
            return previewRemainingHeadline
        }
        if unit == .percent, let used {
            return "\(assumptionPrefix)\(used)%"
        }
        guard let used, let limit else { return status == .failure ? "—" : "?" }
        return "\(assumptionPrefix)\(used)/\(limit)"
    }

    var sidebarTitleText: String {
        if mainLimitWindow == .availability {
            return [modelLabel, "capacity"].compactMap { $0 }.joined(separator: " ")
        }
        if let mainLimitWindow {
            let title = [mainLimitWindow.shortName, modelLabel ?? displayLabel]
                .compactMap { value in
                    guard !value.isEmpty else { return nil }
                    return value
                }
                .deduplicated()
                .joined(separator: " ")
            return title.isEmpty ? mainLimitWindow.displayName : title
        }
        let title = [windowLabel, modelLabel, displayLabel]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .deduplicated()
            .joined(separator: " · ")
        return title.isEmpty ? displayLabel : title
    }

    var isVisibleInSidebar: Bool {
        return true
    }

    var mainLimitAccountTitle: String {
        if mainLimitWindow == .availability {
            return modelLabel ?? displayLabel
        }
        if hasDistinctModelLabel {
            return [modelLabel, mainLimitWindow?.displayName]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .deduplicated()
                .joined(separator: " · ")
        }
        return accountName
    }

    var mainLimitAccountSubtitle: String {
        if mainLimitWindow == .availability {
            return [windowLabel, accountName]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .deduplicated()
                .joined(separator: " · ")
        }
        if hasDistinctModelLabel {
            return [accountName, displayLabel]
                .compactMap { value in
                    guard !value.isEmpty else { return nil }
                    return value
                }
                .deduplicated()
                .joined(separator: " · ")
        }
        return displayLabel
    }

    var mainLimitAccessibilityLabel: String {
        [mainLimitAccountTitle, mainLimitAccountSubtitle]
            .filter { !$0.isEmpty }
            .deduplicated()
            .joined(separator: ", ")
    }

    var remainingCapacityAccessibilityValue: String {
        let capacity: String
        if unit == .percent, let remaining {
            capacity = "\(assumptionAccessibilityPrefix)\(remaining) percent remaining"
        } else if let remaining {
            capacity = "\(assumptionAccessibilityPrefix)\(remaining) \(accessibilityUnitText) remaining"
        } else {
            capacity = "Remaining capacity unknown"
        }
        if isAssumedAfterScheduledReset {
            return "\(capacity), \(accessibilityStateText). \(resetAccessibilityText)."
        }
        return "\(capacity), \(accessibilityStateText). \(resetAccessibilityText). \(confidence.previewText)."
    }

    private var resetAccessibilityText: String {
        if isAssumedAfterScheduledReset {
            return UsagePresentationAssumption.scheduledReset.accessibilityText + (resetsAt.map { " at " + ContextPanelDateFormatting.resetDeadline($0) } ?? "; date unknown")
        }
        guard let resetsAt else { return status == .failure ? "Refresh failed; reset not reported" : "Reset not reported" }
        return status == .failure ? "Refresh failed; last observed reset " + ContextPanelDateFormatting.resetDeadline(resetsAt) : resetsAt.accessibilityResetText
    }

    private var accessibilityStateText: String {
        if status == .stale, let lastUpdatedAt {
            return "stale, updated \(lastUpdatedAt.accessibilityAgeText)"
        }
        if status == .stale { return "stale, update time unknown" }
        return status.accessibilityStatusText
    }

    private var accessibilityUnitText: String {
        switch unit {
        case .percent:
            return "percentage points"
        case .tokens:
            return "tokens"
        case .requests:
            return "requests"
        case .credits:
            return "credits"
        case .units, .unknown:
            return "units"
        }
    }

    private var hasDistinctModelLabel: Bool {
        guard let modelLabel, !modelLabel.isEmpty else { return false }
        let normalizedModel = modelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedAccount = accountName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedModel != normalizedAccount else { return false }
        let normalizedDisplay = displayLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalizedModel != normalizedDisplay
    }

    var additionalLimitTitle: String {
        if isModelCapacityLimit, let modelLabel, !modelLabel.isEmpty {
            return modelLabel
        }
        return displayLabel
    }

    var additionalLimitSubtitle: String {
        if isModelCapacityLimit {
            return [accountName, windowLabel]
                .compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                .deduplicated()
                .joined(separator: " · ")
        }
        return contextLabel.isEmpty ? accountName : contextLabel
    }

    var isModelCapacityLimit: Bool {
        windowLabel?.isModelCapacityDisplayLabel == true
    }

    var sidebarDetailText: String {
        let parts = [accountName, resetText]
            .compactMap { value in
                guard !value.isEmpty else { return nil }
                return value
            }
            .deduplicated()
        return parts.joined(separator: " · ")
    }

    var previewWindowLine: String {
        [provider.shortName, accountName, displayLabel, modelLabel]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .deduplicated()
            .joined(separator: " · ")
    }

    var resetText: String {
        resetText(relativeTo: Date())
    }

    var previewResetConfidenceText: String {
        previewResetConfidenceText(relativeTo: Date())
    }

    func previewResetConfidenceText(relativeTo presentationDate: Date) -> String {
        if isAssumedAfterScheduledReset {
            return resetText(relativeTo: presentationDate)
        }
        return "\(resetText(relativeTo: presentationDate)) · \(confidence.previewText)"
    }

    func resetText(relativeTo presentationDate: Date) -> String {
        guard let resetsAt else { return "reset not reported" }
        let deadline = ContextPanelDateFormatting.resetDeadline(resetsAt)
        if status == .failure { return "refresh failed · reset \(deadline)" }
        if isAssumedAfterScheduledReset { return "assumed after reset \(deadline)" }
        return "\(resetsAt < presentationDate ? "reset passed" : "resets") \(deadline)"
    }

    private var assumptionPrefix: String {
        isAssumedAfterScheduledReset ? "≈" : ""
    }

    private var assumptionAccessibilityPrefix: String {
        isAssumedAfterScheduledReset ? "approximately " : ""
    }
}

private extension Array where Element == UsageLimit {
    var sortedForOpenAIAccount: [UsageLimit] {
        sorted { lhs, rhs in
            let lhsRank = lhs.mainLimitWindow?.openAIAccountSortRank ?? Int.max
            let rhsRank = rhs.mainLimitWindow?.openAIAccountSortRank ?? Int.max
            if lhsRank != rhsRank { return lhsRank < rhsRank }
            return lhs.displayLabel.localizedCaseInsensitiveCompare(rhs.displayLabel) == .orderedAscending
        }
    }
}

private extension MainLimitWindow {
    var openAIAccountSortRank: Int {
        switch self {
        case .weekly: return 0
        case .fiveHour: return 1
        case .daily: return 2
        case .availability: return 3
        }
    }
}

extension UsageStatus {
    var previewStatusText: String {
        switch self {
        case .healthy:
            "ok"
        case .close:
            "close"
        case .limited:
            "limited"
        case .stale:
            "stale"
        case .unknown:
            "unknown"
        case .failure:
            "failed"
        case .loading:
            "loading"
        }
    }

    var attentionSortRank: Int {
        switch self {
        case .failure: 3
        case .unknown: 2
        case .stale: 1
        case .healthy, .close, .limited, .loading: 0
        }
    }

    var accessibilityStatusText: String {
        switch self {
        case .healthy:
            "available"
        case .close:
            "close to limit"
        case .limited:
            "limited"
        case .stale:
            "stale"
        case .unknown:
            "unknown"
        case .failure:
            "refresh failed"
        case .loading:
            "refreshing"
        }
    }
}

private extension StoredProviderReport {
    var needsRefreshAttention: Bool {
        status == .failure || needsNonFailureRefreshAttention
    }

    var needsNonFailureRefreshAttention: Bool {
        status == .stale || (status == .unknown && errorMessage != nil)
    }

    var hasProviderConfigurationFailure: Bool {
        guard provider == .google else { return false }
        guard let errorMessage else { return false }
        return errorMessage.localizedCaseInsensitiveContains("client id is not configured")
            || errorMessage.localizedCaseInsensitiveContains("client_id is missing")
            || errorMessage.localizedCaseInsensitiveContains("client secret is not configured")
            || errorMessage.localizedCaseInsensitiveContains("client_secret is missing")
    }
}

extension UsageConfidence {
    var previewText: String {
        switch self {
        case .official:
            "official"
        case .observed:
            "observed"
        case .manual:
            "manual"
        case .estimated:
            "estimated"
        case .unknown:
            "confidence unknown"
        }
    }
}

extension Array where Element == String {
    fileprivate func deduplicated() -> [String] {
        reduce(into: []) { result, value in
            if !result.contains(value) {
                result.append(value)
            }
        }
    }
}

extension Date {
    var widgetRelativeText: String {
        widgetRelativeText(relativeTo: Date())
    }

    func widgetRelativeText(relativeTo presentationDate: Date) -> String {
        let seconds = Int(timeIntervalSince(presentationDate))
        if abs(seconds) < 60 { return "now" }
        if seconds >= 0 {
            let minutes = Self.roundedUpMinutes(seconds: seconds)
            if minutes < 60 { return "in \(minutes)m" }
            let hours = Self.roundedUpHours(minutes: minutes)
            if hours <= 24 { return "in \(hours)h" }
            return "in \(Self.formatDaysAndHours(hours: hours))"
        }
        let elapsed = abs(seconds)
        let minutes = elapsed / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(Self.formatDaysAndHours(hours: hours)) ago"
    }

    var shouldShowWidgetDateTime: Bool {
        shouldShowWidgetDateTime(relativeTo: Date())
    }

    func shouldShowWidgetDateTime(relativeTo presentationDate: Date) -> Bool {
        abs(timeIntervalSince(presentationDate)) >= 24 * 3_600
    }

    var widgetDateTimeWithRelativeText: String {
        let relative = widgetRelativeText
        let compactRelative = relative.hasPrefix("in ") ? String(relative.dropFirst(3)) : relative
        return "\(widgetDateTimeText) (\(compactRelative))"
    }

    var widgetDateTimeText: String {
        ContextPanelDateFormatting.resetDeadline(self, compact: true)
    }

    var accessibilityResetText: String {
        let deadline = ContextPanelDateFormatting.resetDeadline(self)
        return self <= Date() ? "Reset passed at \(deadline)" : "Resets at \(deadline)"
    }

    var accessibilityAgeText: String {
        let seconds = max(Int(Date().timeIntervalSince(self)), 0)
        if seconds < 60 { return "just now" }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes) \(minutes == 1 ? "minute" : "minutes") ago"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours) \(hours == 1 ? "hour" : "hours") ago"
        }
        let days = hours / 24
        return "\(days) \(days == 1 ? "day" : "days") ago"
    }

    private static func formatDaysAndHours(hours: Int) -> String {
        let days = hours / 24
        let remainingHours = hours % 24
        if remainingHours == 0 {
            return "\(days)d"
        }
        return "\(days)d \(remainingHours)h"
    }

    private static func roundedUpMinutes(seconds: Int) -> Int {
        max((seconds + 59) / 60, 1)
    }

    private static func roundedUpHours(minutes: Int) -> Int {
        max((minutes + 59) / 60, 1)
    }
}

extension [UsageStatus] {
    var worstStatus: UsageStatus {
        contextPanelWorstStatus
    }
}

struct AccountCapacityCard: View {
    let rows: [AccountCapacity]
    let burnRates: [String: [String: ObservedBurnRate]]
    let now: Date
    var usesLiveClock = true
    var enteredCreditExpiries: [Provider: Date] = [:]

    var body: some View {
        if usesLiveClock {
            TimelineView(.explicit([now] + rows.compactMap(\.report).resetCreditTransitionDates(after: now))) { context in
                content(at: context.date)
            }
        } else {
            content(at: now)
        }
    }

    private func content(at date: Date) -> some View {
        DetailCard(title: "All Accounts") {
            VStack(alignment: .leading, spacing: 16) {
                if rows.isEmpty {
                    Text("Add your provider accounts in Settings.")
                }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            ProviderBadge(provider: row.provider)
                            Text(row.name).font(.headline)
                            Spacer()
                            Text(stateText(row)).font(.caption)
                                .foregroundStyle(row.signInExpiryText == nil ? CPTheme.statusColor(row.status) : CPTheme.secondaryText)
                        }
                        if row.limits.isEmpty {
                            Text("Usage unknown · burn unknown · next reset unknown")
                                .font(.caption).foregroundStyle(CPTheme.secondaryText)
                        }
                        ForEach(row.limits) { limit in
                            HStack(alignment: .firstTextBaseline) {
                                Text(limit.label).frame(width: 150, alignment: .leading)
                                Text(usageText(limit)).monospacedDigit()
                                Spacer()
                                Text(burnText(row: row, limit: limit)).monospacedDigit()
                                Text(limit.resetText(relativeTo: date))
                                    .frame(minWidth: 180, alignment: .trailing)
                            }
                            .font(.caption)
                            .foregroundStyle(CPTheme.secondaryText)
                        }
                        if let credits = row.report?.usageCredits {
                            Text(creditText(credits) + " · " + creditExpiryText(credits, provider: row.provider))
                                .font(.caption).foregroundStyle(CPTheme.secondaryText)
                        }
                        if let resets = row.report?.resetCredits?.presented(at: date) {
                            Text(AccountTerms.bankedResets + ": \(resets.availableCount) · observed \(dateText(resets.observedAt))")
                                .font(.caption)
                            let dates = resets.knownExpiries.isEmpty
                                ? resets.earliestKnownExpiry.map { [$0] } ?? [] : resets.knownExpiries
                            ForEach(Array(dates.enumerated()), id: \.offset) { _, date in
                                Text(AccountTerms.bankedResetExpires + " \(dateText(date))")
                                    .font(.caption).foregroundStyle(CPTheme.secondaryText)
                            }
                            if dates.count < resets.availableCount {
                                Text(AccountTerms.bankedResetCount(resets.availableCount - dates.count) + " · expiry dates unknown")
                                    .font(.caption).foregroundStyle(CPTheme.secondaryText)
                            }
                        } else if row.provider == .openAI || row.provider == .anthropic {
                            Text(AccountTerms.bankedResets + " " + AccountTerms.unknown)
                                .accessibilityLabel(AccountTerms.bankedResets + " unknown")
                                .font(.caption).foregroundStyle(CPTheme.secondaryText)
                        }
                    }
                    if row.id != rows.last?.id { Divider() }
                }
            }
        }
    }

    private func dateText(_ date: Date) -> String {
        ContextPanelDateFormatting.resetDeadline(date)
    }

    private func stateText(_ row: AccountCapacity) -> String {
        if let text = row.signInExpiryText { return text }
        switch row.state {
        case .off: return "Off"
        case .notConnected: return "Not connected · check Settings"
        case .unavailable: return "Unavailable · check Settings"
        case .unknown: return "Unknown · check Settings"
        case .stale: return "Waiting for a new reading"
        case .refreshing: return "Refreshing"
        case .limited: return "Limited"
        case .closeToLimit: return "Close to limit"
        case .available: return "Available"
        }
    }

    private func usageText(_ limit: UsageLimit) -> String {
        guard let used = limit.used, let total = limit.limit else { return "Usage unknown" }
        let prefix = limit.isAssumedAfterScheduledReset ? "≈" : ""
        return limit.unit == .percent ? "\(prefix)\(used)% used" : "\(prefix)\(used) / \(total) used"
    }

    private func burnText(row: AccountCapacity, limit: UsageLimit) -> String {
        guard row.isEnabled, [.healthy, .close, .limited].contains(row.status),
              let rate = burnRates[row.id]?[limit.id] else { return "Burn unknown" }
        let unit = limit.unit == .percent ? "%/h" : "units/h"
        return String(format: "%.1f", rate.unitsPerHour) + unit + (rate.sampleCount == 0 ? " window average" : " observed")
    }

    private func creditExpiryText(_ credits: ProviderUsageCreditSummary, provider: Provider) -> String {
        if let date = credits.expiresAt { return "expire \(dateText(date))" }
        if let date = enteredCreditExpiries[provider] { return "expire \(date.formatted(.dateTime.month(.abbreviated).day())) (entered)" }
        return "expiry not reported"
    }

    private func creditText(_ credits: ProviderUsageCreditSummary) -> String {
        if credits.unlimited { return "Unlimited usage credits" }
        if let balance = credits.balance {
            return "\(balance.formatted()) usage credits"
        }
        return credits.hasCredits ? "Usage credits available · balance unknown" : "No usage credits"
    }
}
