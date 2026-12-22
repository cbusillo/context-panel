#if os(macOS)
import ContextPanelCore
import ContextPanelWidgetUI
import SwiftUI

/// The Display form's sections are shared with the native presentation host.
/// Only layout, visibility and ordering callbacks persist settings; size is local.
public struct WidgetDisplaySettingsSections<ProviderLabel: View>: View {
    let snapshot: WidgetSnapshot?
    let accounts: [LocalProviderAccountConfiguration]
    let accountName: (LocalProviderAccountConfiguration) -> String
    let preferences: WidgetDisplayPreferences
    let colors: ContextPanelSettingsControlColors
    let providerLabel: (Provider) -> ProviderLabel
    let onAccountVisibilityChange: @MainActor (LocalProviderAccountConfiguration, Bool) -> Void
    let onVisibilityChange: @MainActor (WidgetMainLimitPreference, Bool) -> Void
    let onMove: @MainActor (IndexSet, Int) -> Void
    let presentationDate: Date?
    @State private var family: SettingsWidgetPreviewFamily

    public init(
        snapshot: WidgetSnapshot?, accounts: [LocalProviderAccountConfiguration],
        accountName: @escaping (LocalProviderAccountConfiguration) -> String,
        preferences: WidgetDisplayPreferences,
        colors: ContextPanelSettingsControlColors = .init(),
        initialFamily: SettingsWidgetPreviewFamily = .medium,
        presentationDate: Date? = nil,
        @ViewBuilder providerLabel: @escaping (Provider) -> ProviderLabel,
        onAccountVisibilityChange: @escaping @MainActor (LocalProviderAccountConfiguration, Bool) -> Void,
        onVisibilityChange: @escaping @MainActor (WidgetMainLimitPreference, Bool) -> Void,
        onMove: @escaping @MainActor (IndexSet, Int) -> Void
    ) {
        self.snapshot = snapshot
        self.accounts = accounts
        self.accountName = accountName
        self.preferences = preferences
        self.colors = colors
        self.providerLabel = providerLabel
        self.onAccountVisibilityChange = onAccountVisibilityChange
        self.onVisibilityChange = onVisibilityChange
        self.onMove = onMove
        self.presentationDate = presentationDate
        _family = State(initialValue: initialFamily)
    }

    public var body: some View {
        Section("Widget preview") {
            Picker("Preview size", selection: $family) {
                ForEach(SettingsWidgetPreviewFamily.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if let snapshot {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    SettingsWidgetPreview(snapshot: snapshot,
                        family: family, presentationDate: presentationDate ?? context.date)
                        .frame(maxWidth: .infinity)
                }
                .padding(.vertical, 8)
                if let lastReadingAt = snapshot.lastReadingAt {
                    Text("Last updated \(lastReadingAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Loading saved widget data…").foregroundStyle(.secondary)
            }
            Text("Preview only. Choose the size of your placed widget in macOS.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if !accounts.isEmpty {
            Section(AccountTerms.showInWidgets) {
                ForEach(accounts) { account in
                    Toggle(isOn: Binding(
                        get: { account.showInWidgets ?? account.isEnabled },
                        set: { isVisible in MainActor.assumeIsolated { onAccountVisibilityChange(account, isVisible) } }
                    )) {
                        HStack(spacing: 10) {
                            providerLabel(account.provider)
                            Text(accountName(account)).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .toggleStyle(.switch)
                }
                Text("Applies to widgets on all your devices. Hidden accounts stay in the app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Section("App, Watch and TV limits") {
            Text("Choose which limits the app, Apple Watch and Apple TV show first, and drag rows to set their priority.")
                .font(.system(size: 11)).foregroundStyle(colors.secondaryText)
            List {
                WidgetMainLimitSettingsRows(
                    preferences: preferences, colors: colors, providerLabel: providerLabel,
                    onVisibilityChange: onVisibilityChange, onMove: onMove
                )
            }
            .listStyle(.inset)
            .frame(height: max(36 * CGFloat(preferences.mainLimits.count), 36 * 4) + 16)
        }
    }
}
#endif
