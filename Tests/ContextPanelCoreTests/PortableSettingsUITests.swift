@testable import ContextPanelCore
import ContextPanelSettingsUI
import Foundation
import SwiftUI
import Testing

@Test func companionWidgetDisplayPreferencesURLRequiresSharedStorage() {
    let unavailableURL = ContextPanelLocations.companionWidgetDisplayPreferencesURL(
        appGroupID: "missing.group"
    ) { _ in nil }
    let availableURL = ContextPanelLocations.companionWidgetDisplayPreferencesURL(
        appGroupID: "available.group"
    ) { _ in
        URL(fileURLWithPath: "/tmp/context-panel-group", isDirectory: true)
    }

    #expect(unavailableURL == nil)
    #expect(availableURL?.path == "/tmp/context-panel-group/Context Panel/widget-display-preferences.json")
}

@Test func companionWidgetDisplayPreferencesPreferLocalOverride() {
    var synced = WidgetDisplayPreferences.defaultPreferences
    synced.setMainLimit(provider: .openAI, window: .weekly, isVisible: false)
    var local = WidgetDisplayPreferences.defaultPreferences
    local.setMainLimit(provider: .anthropic, window: .weekly, isVisible: false)

    #expect(WidgetDisplayPreferences.companionEffectivePreferences(
        localOverride: local,
        synced: synced
    ) == local)
    #expect(WidgetDisplayPreferences.companionEffectivePreferences(
        localOverride: nil,
        synced: synced
    ) == synced)
    #expect(WidgetDisplayPreferences.companionEffectivePreferences(
        localOverride: nil,
        synced: nil
    ) == .defaultPreferences)
}

@MainActor
@Test func portableSettingsControlsExposeValueAndActionAPIs() {
    let colors = ContextPanelSettingsControlColors()

    _ = CompanionRefreshSettingsControl(
        settings: .defaultSettings,
        errorMessage: nil,
        colors: colors,
        onIntervalChange: { _ in }
    )
    _ = CompanionAppearanceSettingsControl(
        settings: .defaultSettings,
        errorMessage: nil,
        colors: colors,
        onAppAppearanceChange: { _ in },
        onWidgetAppearanceChange: { _ in }
    )
    _ = WidgetMainLimitSettingsRows(
        preferences: .defaultPreferences,
        colors: colors,
        providerLabel: { provider in Text(provider.shortName) },
        onVisibilityChange: { _, _ in },
        onMove: { _, _ in }
    )
    _ = WidgetMainLimitSettingsStack(
        preferences: .defaultPreferences,
        colors: colors,
        isReordering: true,
        providerLabel: { provider in Text(provider.shortName) },
        onVisibilityChange: { _, _ in },
        onMove: { _, _ in }
    )
}

@Test func macMainLimitsOfferGrokForConfiguredAccountsAndKeepHiddenChoice() throws {
    let grok = LocalProviderAccountConfiguration(id: "grok", provider: .grok, connectorKind: .grokWeeklyUsage, displayName: "Grok")
    let saved = WidgetDisplayPreferences.defaultPreferences
    #expect(saved.includingGrokWeeklyOption(for: []) == saved)
    var offered = saved.includingGrokWeeklyOption(for: [grok])
    #expect(try #require(offered.mainLimits.first { $0.provider == .grok }).isVisible)
    offered.setMainLimit(provider: .grok, window: .weekly, isVisible: false)
    #expect(offered.includingGrokWeeklyOption(for: [grok]) == offered)
}
