import Foundation

public struct LimitWarningSettings: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public var isEnabled: Bool
    public var thresholdPercentRemaining: Int
    public var playsSound: Bool

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case isEnabled
        case thresholdPercentRemaining
        case playsSound
    }

    public init(
        isEnabled: Bool = false,
        thresholdPercentRemaining: Int = 10,
        playsSound: Bool = true
    ) {
        schemaVersion = 1
        self.isEnabled = isEnabled
        self.thresholdPercentRemaining = Self.clampedThreshold(percent: thresholdPercentRemaining)
        self.playsSound = playsSound
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        thresholdPercentRemaining = Self.clampedThreshold(
            percent: try container.decode(Int.self, forKey: .thresholdPercentRemaining)
        )
        playsSound = try container.decodeIfPresent(Bool.self, forKey: .playsSound) ?? true
    }

    public static var defaultSettings: LimitWarningSettings {
        LimitWarningSettings()
    }

    public var thresholdCapacityRatio: Double {
        Double(thresholdPercentRemaining) / 100
    }

    public mutating func setThresholdPercentRemaining(_ percent: Int) {
        thresholdPercentRemaining = Self.clampedThreshold(percent: percent)
    }

    private static func clampedThreshold(percent: Int) -> Int {
        min(max(percent, 1), 75)
    }
}

public struct LimitWarningSettingsStore: Sendable {
    public let settingsURL: URL

    public init(settingsURL: URL) {
        self.settingsURL = settingsURL
    }

    public func load() -> LimitWarningSettings {
        loadIfAvailable() ?? .defaultSettings
    }

    public func loadIfAvailable() -> LimitWarningSettings? {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else {
            return nil
        }

        do {
            let settings = try Self.makeDecoder().decode(
                LimitWarningSettings.self,
                from: try Data(contentsOf: settingsURL)
            )
            guard settings.schemaVersion == 1 else { return nil }
            return settings
        } catch {
            return nil
        }
    }

    public func save(_ settings: LimitWarningSettings) throws {
        let directory = settingsURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(settings)
        try data.write(to: settingsURL, options: [.atomic])
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}

public struct LimitWarningRecord: Codable, Equatable, Sendable {
    public let laneID: String
    public var lastThresholdPercentRemaining: Int
    public var lastNotifiedAt: Date
    public var lastCapacityRatio: Double
    public var resetIdentity: String?

    public init(
        laneID: String,
        lastThresholdPercentRemaining: Int,
        lastNotifiedAt: Date,
        lastCapacityRatio: Double,
        resetIdentity: String?
    ) {
        self.laneID = laneID
        self.lastThresholdPercentRemaining = lastThresholdPercentRemaining
        self.lastNotifiedAt = lastNotifiedAt
        self.lastCapacityRatio = lastCapacityRatio
        self.resetIdentity = resetIdentity
    }

    public func matchesDeliveredNotification(_ notification: LimitWarningPendingNotification) -> Bool {
        laneID == notification.id
            && lastThresholdPercentRemaining == notification.event.thresholdPercentRemaining
            && resetIdentity == notification.event.resetIdentity
    }
}

public struct LimitWarningState: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public var records: [LimitWarningRecord]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case records
    }

    public init(records: [LimitWarningRecord] = []) {
        schemaVersion = 1
        self.records = Self.normalized(records)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        records = Self.normalized(try container.decode([LimitWarningRecord].self, forKey: .records))
    }

    public static var empty: LimitWarningState { LimitWarningState() }

    public func record(for laneID: String) -> LimitWarningRecord? {
        records.first { $0.laneID == laneID }
    }

    public mutating func upsert(_ record: LimitWarningRecord) {
        if let index = records.firstIndex(where: { $0.laneID == record.laneID }) {
            records[index] = record
        } else {
            records.append(record)
        }
        records = Self.normalized(records)
    }

    public mutating func removeRecord(for laneID: String) {
        records.removeAll { $0.laneID == laneID }
    }

    private static func normalized(_ records: [LimitWarningRecord]) -> [LimitWarningRecord] {
        records
            .reduce(into: [String: LimitWarningRecord]()) { result, record in
                guard !record.laneID.isEmpty else { return }
                if let existing = result[record.laneID], existing.lastNotifiedAt > record.lastNotifiedAt {
                    return
                }
                result[record.laneID] = record
            }
            .values
            .sorted { lhs, rhs in lhs.laneID < rhs.laneID }
    }
}

public struct LimitWarningStateStore: Sendable {
    public let stateURL: URL

    public init(stateURL: URL) {
        self.stateURL = stateURL
    }

    public func load() -> LimitWarningState {
        loadIfAvailable() ?? .empty
    }

    public func loadIfAvailable() -> LimitWarningState? {
        guard FileManager.default.fileExists(atPath: stateURL.path) else {
            return nil
        }

        do {
            let state = try Self.makeDecoder().decode(
                LimitWarningState.self,
                from: try Data(contentsOf: stateURL)
            )
            guard state.schemaVersion == 1 else { return nil }
            return state
        } catch {
            return nil
        }
    }

    public func save(_ state: LimitWarningState) throws {
        let directory = stateURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(state)
        try data.write(to: stateURL, options: [.atomic])
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

public struct LimitWarningEvent: Codable, Equatable, Identifiable, Sendable {
    public let laneID: String
    public let provider: Provider
    public let window: MainLimitWindow
    public let thresholdPercentRemaining: Int
    public let capacityRatio: Double
    public let remaining: Int?
    public let limit: Int?
    public let resetsAt: Date?
    public let accountCount: Int
    /// The reset reminder or recommendation shown as the notification title.
    public var resetPrompt: String? = nil
    public var resetDetail: String? = nil

    public var id: String { laneID }

    public var title: String {
        resetPrompt ?? "\(provider.displayName) \(window.displayName) is low"
    }

    public var body: String {
        if let resetDetail { return resetDetail }
        let percent = Int((capacityRatio * 100).rounded())
        let headroom = "\(percent)% left"
        let detail: String
        if let remaining, let limit {
            detail = "\(remaining) of \(limit) remaining"
        } else {
            detail = "capacity is below your warning threshold"
        }
        return "\(headroom) for \(provider.displayName) \(window.displayName); \(detail)."
    }
}

public struct LimitWarningPendingNotification: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let event: LimitWarningEvent
    public let queuedAt: Date
    public let playsSound: Bool

    public init(event: LimitWarningEvent, queuedAt: Date, playsSound: Bool) {
        id = event.laneID
        self.event = event
        self.queuedAt = queuedAt
        self.playsSound = playsSound
    }
}

public extension LimitWarningEvent {
    var resetIdentity: String? {
        resetsAt.map { String(Int($0.timeIntervalSince1970)) }
    }
}

public struct LimitWarningNotificationPresentation: Equatable, Sendable {
    public let identifier: String
    public let title: String
    public let body: String
    public let playsSound: Bool

    public init(identifier: String, title: String, body: String, playsSound: Bool) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.playsSound = playsSound
    }
}

public extension LimitWarningEvent {
    func notificationPresentation(playsSound: Bool) -> LimitWarningNotificationPresentation {
        LimitWarningNotificationPresentation(
            identifier: "context-panel-limit-warning-\(laneID)",
            title: title,
            body: body,
            playsSound: playsSound
        )
    }
}

public extension LimitWarningPendingNotification {
    var presentation: LimitWarningNotificationPresentation {
        event.notificationPresentation(playsSound: playsSound)
    }
}

public struct LimitWarningPendingNotificationQueue: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public var notifications: [LimitWarningPendingNotification]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case notifications
    }

    public init(notifications: [LimitWarningPendingNotification] = []) {
        schemaVersion = 1
        self.notifications = Self.normalized(notifications)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        notifications = Self.normalized(try container.decode([LimitWarningPendingNotification].self, forKey: .notifications))
    }

    public static var empty: LimitWarningPendingNotificationQueue { LimitWarningPendingNotificationQueue() }

    public mutating func append(_ notification: LimitWarningPendingNotification) {
        notifications.removeAll { $0.id == notification.id }
        notifications.append(notification)
        notifications = Self.normalized(notifications)
    }

    public mutating func remove(ids: Set<String>) {
        notifications.removeAll { ids.contains($0.id) }
    }

    public mutating func remove(_ deliveredNotifications: [LimitWarningPendingNotification]) {
        let deliveredByID = Dictionary(
            uniqueKeysWithValues: deliveredNotifications.map { ($0.id, $0) }
        )
        notifications.removeAll { notification in
            deliveredByID[notification.id] == notification
        }
    }

    public mutating func removeNotifications(forMissing laneIDs: Set<String>) {
        notifications.removeAll { !laneIDs.contains($0.id) }
    }

    private static func normalized(_ notifications: [LimitWarningPendingNotification]) -> [LimitWarningPendingNotification] {
        notifications
            .reduce(into: [String: LimitWarningPendingNotification]()) { result, notification in
                if let existing = result[notification.id], existing.queuedAt > notification.queuedAt {
                    return
                }
                result[notification.id] = notification
            }
            .values
            .sorted { lhs, rhs in lhs.queuedAt < rhs.queuedAt }
    }
}

public struct LimitWarningPendingNotificationStore: Sendable {
    public let queueURL: URL

    public init(queueURL: URL) {
        self.queueURL = queueURL
    }

    public func load() -> LimitWarningPendingNotificationQueue {
        loadIfAvailable() ?? .empty
    }

    public func loadIfAvailable() -> LimitWarningPendingNotificationQueue? {
        guard FileManager.default.fileExists(atPath: queueURL.path) else {
            return nil
        }

        do {
            let queue = try Self.makeDecoder().decode(
                LimitWarningPendingNotificationQueue.self,
                from: try Data(contentsOf: queueURL)
            )
            guard queue.schemaVersion == 1 else { return nil }
            return queue
        } catch {
            return nil
        }
    }

    public func save(_ queue: LimitWarningPendingNotificationQueue) throws {
        let directory = queueURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(queue)
        try data.write(to: queueURL, options: [.atomic])
    }

    public func append(_ notifications: [LimitWarningPendingNotification]) throws {
        var queue = load()
        for notification in notifications {
            queue.append(notification)
        }
        try save(queue)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

public enum LimitWarningNotificationWakeup {
    public static let distributedNotificationName = "com.shinycomputers.contextpanel.limit-warning-pending-notifications"
}

public enum LimitWarningSnapshotResolver {
    public static func effectiveSnapshot(
        transientSnapshot: UsageSnapshot,
        persistedSnapshot: StoredUsageSnapshot?
    ) -> UsageSnapshot {
        persistedSnapshot?.snapshot ?? transientSnapshot
    }
}

public struct LimitWarningNotificationCommitPlan: Equatable, Sendable {
    private let currentState: LimitWarningState
    private let targetState: LimitWarningState
    public private(set) var persistedState: LimitWarningState

    public init(
        currentState: LimitWarningState,
        targetState: LimitWarningState,
        snapshot: UsageSnapshot,
        settings: LimitWarningSettings,
        prunesMissingLanes: Bool = true,
        resetNotices: [ResetAssessment] = []
    ) {
        self.currentState = currentState
        self.targetState = targetState
        persistedState = currentState
        pruneRecoveredRecords(
            using: snapshot,
            settings: settings,
            prunesMissingLanes: prunesMissingLanes,
            keeping: LimitWarningEvaluator.deliveredResetLanes(for: resetNotices)
        )
    }

    public var hasPendingChanges: Bool {
        currentState != persistedState || persistedState != targetState
    }

    public var hasPersistedStateChanges: Bool {
        currentState != persistedState
    }

    public mutating func commitDeliveredEvent(for laneID: String) {
        guard let record = targetState.record(for: laneID) else { return }
        persistedState.upsert(record)
    }

    private mutating func pruneRecoveredRecords(
        using snapshot: UsageSnapshot,
        settings: LimitWarningSettings,
        prunesMissingLanes: Bool,
        keeping resetLaneIDs: Set<String>
    ) {
        guard settings.isEnabled else {
            persistedState = .empty
            return
        }
        let summariesByID = Dictionary(uniqueKeysWithValues: snapshot.mainLimitSummaries.map { ($0.id, $0) })
        for record in persistedState.records where !resetLaneIDs.contains(record.laneID) {
            guard let summary = summariesByID[record.laneID] else {
                if prunesMissingLanes {
                    persistedState.removeRecord(for: record.laneID)
                }
                continue
            }
            guard let usageRatio = summary.usageRatio else {
                persistedState.removeRecord(for: record.laneID)
                continue
            }
            let capacityRatio = max(1 - usageRatio, 0)
            if capacityRatio > LimitWarningEvaluator.recoveryCapacityRatio(for: settings) {
                persistedState.removeRecord(for: record.laneID)
            }
        }
    }
}

public enum LimitWarningEvaluator {
    public static func evaluate(
        settings: LimitWarningSettings,
        state: LimitWarningState,
        snapshot: UsageSnapshot,
        now: Date,
        resetNotices: [ResetAssessment] = []
    ) -> (events: [LimitWarningEvent], state: LimitWarningState) {
        guard settings.isEnabled else {
            return ([], .empty)
        }

        var nextState = state
        var events: [LimitWarningEvent] = []
        let currentLaneIDs = Set(snapshot.mainLimitSummaries.map(\.id)).union(deliveredResetLanes(for: resetNotices))
        let staleLaneIDs = nextState.records
            .map(\.laneID)
            .filter { !currentLaneIDs.contains($0) }
        for laneID in staleLaneIDs {
            nextState.removeRecord(for: laneID)
        }

        for summary in snapshot.mainLimitSummaries {
            guard let usageRatio = summary.usageRatio else {
                nextState.removeRecord(for: summary.id)
                continue
            }

            let capacityRatio = max(1 - usageRatio, 0)
            let resetIdentity = summary.resetsAt.map { String(Int($0.timeIntervalSince1970)) }
            let existing = nextState.record(for: summary.id)
            if capacityRatio > recoveryCapacityRatio(for: settings) {
                nextState.removeRecord(for: summary.id)
                continue
            }

            guard capacityRatio <= settings.thresholdCapacityRatio else { continue }
            if shouldNotify(existing: existing, settings: settings, resetIdentity: resetIdentity) {
                let event = LimitWarningEvent(
                    laneID: summary.id,
                    provider: summary.provider,
                    window: summary.window,
                    thresholdPercentRemaining: settings.thresholdPercentRemaining,
                    capacityRatio: capacityRatio,
                    remaining: summary.remaining,
                    limit: summary.limit,
                    resetsAt: summary.resetsAt,
                    accountCount: summary.accountCount
                )
                events.append(event)
                nextState.upsert(LimitWarningRecord(
                    laneID: summary.id,
                    lastThresholdPercentRemaining: settings.thresholdPercentRemaining,
                    lastNotifiedAt: now,
                    lastCapacityRatio: capacityRatio,
                    resetIdentity: resetIdentity
                ))
            }
        }

        // A final-day reminder and a later apply-now recommendation have separate delivery records.
        for notice in resetNotices {
            guard let line = notice.noticeLine else { continue }
            let event = LimitWarningEvent(laneID: notice.notificationLaneID, provider: notice.provider, window: .weekly,
                thresholdPercentRemaining: settings.thresholdPercentRemaining, capacityRatio: 0, remaining: nil, limit: nil,
                resetsAt: notice.expiresAt, accountCount: 1, resetPrompt: line, resetDetail: notice.detail)
            // Receiving the stronger advice also covers a later heads-up about the same expiry.
            if !notice.recommended, !shouldNotify(existing: nextState.record(for: notice.applyLaneID),
                                                  settings: settings, resetIdentity: event.resetIdentity) { continue }
            guard shouldNotify(existing: nextState.record(for: event.laneID), settings: settings,
                               resetIdentity: event.resetIdentity) else { continue }
            events.append(event)
            nextState.upsert(LimitWarningRecord(laneID: event.laneID, lastThresholdPercentRemaining: settings.thresholdPercentRemaining,
                lastNotifiedAt: now, lastCapacityRatio: 0, resetIdentity: event.resetIdentity))
        }

        return (events.sorted { $0.capacityRatio < $1.capacityRatio }, nextState)
    }

    /// Keep only the current advice in the pending notification queue.
    public static func laneIDs(snapshot: UsageSnapshot, resetNotices: [ResetAssessment]) -> Set<String> {
        Set(snapshot.mainLimitSummaries.map(\.id) + resetNotices.map(\.notificationLaneID))
    }

    /// Retain delivery history for both stages while the offer has active advice.
    fileprivate static func deliveredResetLanes(for notices: [ResetAssessment]) -> Set<String> {
        Set(notices.filter { $0.noticeLine != nil }.flatMap { [$0.reminderLaneID, $0.applyLaneID] })
    }

    public static func recoveryCapacityRatio(for settings: LimitWarningSettings) -> Double {
        min(settings.thresholdCapacityRatio + 0.05, 1)
    }

    private static func shouldNotify(
        existing: LimitWarningRecord?,
        settings: LimitWarningSettings,
        resetIdentity: String?
    ) -> Bool {
        guard let existing else { return true }
        if existing.lastThresholdPercentRemaining != settings.thresholdPercentRemaining {
            return true
        }
        if existing.resetIdentity != resetIdentity {
            return true
        }
        return false
    }
}

private extension ResetAssessment {
    var reminderLaneID: String { "reset-use-first:\(accountID)" }
    var applyLaneID: String { "reset-apply:\(accountID)" }
    var notificationLaneID: String { recommended ? applyLaneID : reminderLaneID }
}
