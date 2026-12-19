import ContextPanelTVSupport
import ContextPanelWatchSupport
import Foundation
import Testing
@testable import ContextPanelCore

@Test(arguments: [false, true])
func companionPayloadWithGrokKeepsStrictLegacyDecoderUpdating(groupedLaunches: Bool) throws {
    let document = companionProviderDocument(groupedLaunches: groupedLaunches)
    let payload = try CompanionSyncPayloadCodec.encode(document)
    let legacy = try JSONDecoder.contextPanelISO8601.decode(StrictLegacyCompanionDocument.self, from: payload)

    #expect(legacy.snapshot.publishedAt == document.snapshot.publishedAt)
    #expect(legacy.snapshot.limits.map(\.used) == [34])
    #expect(legacy.snapshot.providerStatuses.map(\.provider) == [.openAI])
    #expect(legacy.snapshot.promptCacheSummaries.map(\.provider) == [.openAI])
    #expect(legacy.accountDisplayMetadata.map(\.provider) == [.openAI])
    #expect(legacy.accountRetentionStates.map(\.provider) == [.openAI])
    #expect(legacy.accountIdentityAliases.map(\.provider) == [.openAI])
    #expect(legacy.widgetDisplayPreferences.mainLimits.contains { $0.provider == .openAI })
    #expect(legacy.launchEvidence.providers == [.openAI])
    #expect(try CompanionSyncPayloadCodec.decode(payload) == document)

    let presentation = CompanionPresentationDocument(
        updatedAt: document.snapshot.publishedAt,
        widgetDisplayPreferences: document.widgetDisplayPreferences
    )
    let preferences = try CompanionPresentationPayloadCodec.encode(presentation)
    #expect(try JSONDecoder.contextPanelISO8601.decode(StrictLegacyCompanionDocument.Presentation.self, from: preferences)
        .widgetDisplayPreferences.mainLimits == legacy.widgetDisplayPreferences.mainLimits)
    #expect(try CompanionPresentationPayloadCodec.decode(preferences) == presentation)
}

@Test(arguments: [false, true])
func companionPayloadSkipsFutureProvidersWithoutDroppingKnownRows(groupedLaunches: Bool) throws {
    let document = companionProviderDocument(groupedLaunches: groupedLaunches)
    let payload = try CompanionSyncPayloadCodec.encode(document)
    let future = String(decoding: payload, as: UTF8.self)
        .replacingOccurrences(of: "\"\(Provider.grok.rawValue)\"", with: "\"future-provider\"")
    let decoded = try CompanionSyncPayloadCodec.decode(Data(future.utf8))

    #expect(decoded.snapshot.limits.map(\.provider) == [.openAI])
    #expect(decoded.snapshot.providerStatuses.map(\.provider) == [.openAI])
    #expect(decoded.snapshot.promptCacheSummaries.map(\.provider) == [.openAI])
    #expect(decoded.accountDisplayMetadata?.map(\.provider) == [.openAI])
    #expect(decoded.accountRetentionStates?.map(\.provider) == [.openAI])
    #expect(decoded.accountIdentityAliases?.map(\.provider) == [.openAI])
    #expect(decoded.launchEvidence?.receipts.map(\.provider) == [.openAI])
    #expect(decoded.widgetDisplayPreferences.mainLimits == WidgetDisplayPreferences.defaultPreferences.mainLimits)
}

@Test func companionPayloadKeepsLegacyRowsWhenAdditionalProviderUsesANewerRowShape() throws {
    let document = companionProviderDocument(groupedLaunches: true)
    let payload = try CompanionSyncPayloadCodec.encode(document)
    var json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
    var metadata = try #require(json["additionalAccountDisplayMetadata"] as? [[String: Any]])
    var grok = try #require(metadata.first?["row"] as? [String: Any])
    grok["agentUse"] = "future-value"
    metadata[0]["row"] = grok
    json["additionalAccountDisplayMetadata"] = metadata

    let decoded = try CompanionSyncPayloadCodec.decode(JSONSerialization.data(withJSONObject: json))
    #expect(decoded.accountDisplayMetadata?.map(\.provider) == [.openAI])
    #expect(decoded.snapshot.limits == document.snapshot.limits)
}

@Test func companionWidgetSettingsOfferGrokForSyncedAccountsAndPreserveHiddenChoice() throws {
    let document = companionProviderDocument(groupedLaunches: true)
    let payload = try CompanionSyncPayloadCodec.encode(document)
    let loaded = try CompanionSyncPayloadCodec.decode(payload)
    let preferences = WidgetDisplayPreferences.companionEffectivePreferences(
        localOverride: .defaultPreferences, synced: loaded.widgetDisplayPreferences, document: loaded
    )
    let option = try #require(preferences.mainLimits.first { $0.provider == .grok })
    #expect(option.window == .weekly)
    #expect(option.isVisible)
    var local = preferences
    local.setMainLimit(provider: .grok, window: .weekly, isVisible: false)
    #expect(WidgetDisplayPreferences.companionEffectivePreferences(
        localOverride: local, synced: loaded.widgetDisplayPreferences, document: loaded
    ) == local)
    let widget = WidgetSnapshot.fromCompanionSync(
        CompanionSyncLoadResult(document: loaded, status: .healthy), now: loaded.snapshot.publishedAt
    )
    let accounts = widget.accountOverview(now: loaded.snapshot.publishedAt)
    #expect(accounts.accounts.contains { $0.metadata.provider == .grok })
    #expect(accounts.widgetPicks.contains { $0.provider == .grok && $0.account != nil })

    let watchRows = WatchLimitDisplay.mainLaneRows(from: widget, preferences: preferences,
        maximumCount: preferences.mainLimits.count)
    #expect(watchRows.contains { $0.provider == .grok && $0.remainingText == "66%" })
    let tv = TVTopShelfDocument(snapshot: widget, mode: .countsOnly, now: loaded.snapshot.publishedAt)
    #expect(tv.renderedCards.contains { $0.provider == .grok && $0.remainingPercent == 66 })
}

private func companionProviderDocument(groupedLaunches: Bool) -> CompanionSyncDocument {
    let now = Date(timeIntervalSince1970: 4_000)
    let providers: [Provider] = [.grok, .openAI]
    let limits = providers.map { provider in
        CompanionLimit(limit: UsageLimit(
            provider: provider, accountID: provider.rawValue, accountName: provider.displayName,
            label: "Weekly", windowLabel: "Weekly", unit: .percent, used: 34, limit: 100,
            resetsAt: now.addingTimeInterval(3_600), lastUpdatedAt: now, confidence: .observed
        ))
    }
    var preferences = WidgetDisplayPreferences.defaultPreferences
    preferences.setMainLimit(provider: .grok, window: .weekly, isVisible: false)
    preferences.moveMainLimits(fromOffsets: IndexSet(integer: preferences.mainLimits.count - 1), toOffset: 0)
    let snapshot = CompanionSnapshot(
        generatedAt: now, publishedAt: now, limits: limits,
        providerStatuses: providers.map { provider in
            CompanionProviderStatus(report: StoredProviderReport(
                provider: provider, accountID: provider.rawValue, accountName: provider.displayName,
                generatedAt: now, status: .healthy, errorMessage: nil
            ))
        },
        promptCacheSummaries: CompanionPromptCacheSummary.summaries(observations: providers.map { provider in
            PromptCacheObservation(provider: provider, accountID: provider.rawValue,
                accountName: provider.displayName, observedAt: now, windowLabel: "Weekly",
                tokens: PromptCacheTokenSet(inputTokens: 100, cachedInputTokens: 20))
        })
    )
    return CompanionSyncDocument(
        snapshot: snapshot, widgetDisplayPreferences: preferences,
        accountRetentionStates: limits.map {
            CompanionAccountRetentionState(provider: $0.provider, companionAccountID: $0.companionAccountID, firstIncompleteObservationAt: now)
        },
        accountDisplayMetadata: limits.map {
            let id = AccountDisplayMetadata.safeID($0.provider, $0.companionAccountID)
            return AccountDisplayMetadata(id: id, configurationID: id, provider: $0.provider, label: $0.accountName)
        },
        accountIdentityAliases: limits.map {
            CompanionAccountIdentityAlias(provider: $0.provider, legacyAccountID: "previous-" + $0.companionAccountID,
                replacementAccountID: $0.companionAccountID, configurationID: $0.companionAccountID,
                observedAt: now, reusableIdentity: nil)
        },
        launchEvidence: UseNextEvidence(receipts: limits.map {
            LaunchReceipt(provider: $0.provider, accountID: $0.companionAccountID, launchedAt: now,
                receiptID: groupedLaunches ? "receipt-" + $0.provider.rawValue : nil)
        })
    )
}

/// Mirrors the pre-Grok reader's provider checks at each typed path, including the grouped receipt keys.
private struct StrictLegacyCompanionDocument: Decodable {
    enum Provider: String, Decodable { case openAI = "openai", anthropic, google }
    struct Row: Decodable, Equatable { let provider: Provider }
    struct Limit: Decodable {
        let provider: Provider
        let used: Int?
    }
    struct Snapshot: Decodable {
        let publishedAt: Date
        let limits: [Limit]
        let providerStatuses: [Row]
        let promptCacheSummaries: [Row]
    }
    struct Preferences: Decodable { let mainLimits: [Row] }
    struct Presentation: Decodable { let widgetDisplayPreferences: Preferences }
    struct Evidence: Decodable {
        let providers: [Provider]
        private enum CodingKeys: String, CodingKey { case launches, receipts }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let groups = try container.decodeIfPresent([String: [String: [String: Date]]].self, forKey: .launches) {
                providers = try groups.keys.map { name in
                    guard let provider = Provider(rawValue: name) else {
                        throw DecodingError.dataCorruptedError(forKey: .launches, in: container, debugDescription: "Unknown launch provider")
                    }
                    return provider
                }
            } else {
                providers = try container.decode([Row].self, forKey: .receipts).map(\.provider)
            }
        }
    }
    let snapshot: Snapshot
    let accountDisplayMetadata: [Row]
    let accountRetentionStates: [Row]
    let accountIdentityAliases: [Row]
    let widgetDisplayPreferences: Preferences
    let launchEvidence: Evidence
}

@Test func companionPublisherPublishesGrokWithoutBreakingTheOldUsageReader() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let sample = companionProviderDocument(groupedLaunches: true).snapshot
    let now = sample.generatedAt
    let input = StoredUsageSnapshot(
        savedAt: now,
        snapshot: UsageSnapshot(generatedAt: now, limits: sample.limits.map(\.usageLimit)),
        reports: sample.providerStatuses.map(\.storedProviderReport)
    )
    let accounts = root.appending(path: "accounts.json")
    let grok = try #require(sample.providerStatuses.first { $0.provider == .grok })
    try AccountConfigurationStore(configurationURL: accounts).save(
        AccountConfigurationDocument(updatedAt: now, accounts: [
            LocalProviderAccountConfiguration(id: grok.companionAccountID, provider: .grok,
                connectorKind: .grokWeeklyUsage, displayName: "Grok Premium")
        ])
    )
    let remote = CompanionRemoteSyncStore(
        saveDocument: { document in
            guard let data = try? CompanionSyncPayloadCodec.encode(document),
                  let legacy = try? JSONDecoder.contextPanelISO8601.decode(StrictLegacyUsageEnvelope.self, from: data),
                  let current = try? CompanionSyncPayloadCodec.decode(data) else {
                Issue.record("The Mac publication could not be read by both companions.")
                return CompanionRemoteSyncOutcome(succeeded: false)
            }
            #expect(legacy.snapshot.limits.map(\.provider) == [.openAI])
            #expect(legacy.snapshot.publishedAt == now)
            #expect(Set(current.snapshot.limits.map(\.provider)) == [.openAI, .grok])
            #expect(current.accountDisplayMetadata?.contains { $0.provider == .grok } == true)
            return CompanionRemoteSyncOutcome(succeeded: true)
        },
        loadDocument: { _ in
            CompanionRemoteSyncLoadResult(result: CompanionSyncLoadResult(document: nil, status: .unknown),
                outcome: CompanionRemoteSyncOutcome(succeeded: true, missingRecord: true))
        }
    )
    let publisher = CompanionSyncPublisher(
        stores: CompanionSyncStoreSet(stores: [CompanionSyncStore(documentURL: root.appending(path: "companion.json"))]),
        remoteStore: remote,
        widgetPreferencesStore: WidgetDisplayPreferencesStore(preferencesURL: root.appending(path: "widget.json")),
        fastModeForecastSettingsStore: FastModeForecastSettingsStore(settingsURL: root.appending(path: "forecast.json")),
        accountConfigurationURL: accounts
    )
    let result = await publisher.publishAll(storedSnapshot: input, publishedAt: now)
    #expect(result.storeOutcomes.contains { $0.storeRole == remote.storeRole && $0.succeeded })
}

private struct StrictLegacyUsageEnvelope: Decodable {
    let snapshot: StrictLegacyCompanionDocument.Snapshot
}
