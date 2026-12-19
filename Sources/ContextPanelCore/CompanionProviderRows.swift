import Foundation

/// Old companion decoders fail on an unfamiliar provider in any of their arrays.
protocol CompanionProviderRow: Codable {
    var provider: Provider { get }
}

extension CompanionLimit: CompanionProviderRow {}
extension CompanionProviderStatus: CompanionProviderRow {}
extension CompanionPromptCacheSummary: CompanionProviderRow {}
extension CompanionAccountRetentionState: CompanionProviderRow {}
extension AccountDisplayMetadata: CompanionProviderRow {}
extension CompanionAccountIdentityAlias: CompanionProviderRow {}
extension LaunchReceipt: CompanionProviderRow {}
extension WidgetMainLimitPreference: CompanionProviderRow {}

extension Provider {
    // Keep this set fixed to the values shipped before extensible companion rows.
    var usesOriginalCompanionFields: Bool {
        switch self {
        case .openAI, .anthropic, .google: true
        default: false
        }
    }
}

extension KeyedEncodingContainer {
    mutating func encodeProviderRows<Row: CompanionProviderRow>(
        _ rows: [Row]?, forKey key: Key, additionalKey: Key
    ) throws {
        guard let rows else { return }
        var original: [Row] = []
        var additional: [AdditionalProviderRow<Row>] = []
        for (position, row) in rows.enumerated() {
            if row.provider.usesOriginalCompanionFields {
                original.append(row)
            } else {
                additional.append(AdditionalProviderRow(position: position, row: KnownProviderRow(row: row)))
            }
        }
        try encode(original, forKey: key)
        if !additional.isEmpty {
            try encode(additional, forKey: additionalKey)
        }
    }
}

extension KeyedDecodingContainer {
    func decodeProviderRows<Row: CompanionProviderRow>(
        _ type: Row.Type, forKey key: Key, additionalKey: Key, required: Bool = false
    ) throws -> [Row]? {
        let original = required
            ? try decode([KnownProviderRow<Row>].self, forKey: key)
            : try decodeIfPresent([KnownProviderRow<Row>].self, forKey: key)
        let additional = try decodeIfPresent([AdditionalProviderRow<Row>].self, forKey: additionalKey)
        guard original != nil || additional != nil else { return nil }
        var rows = original?.compactMap(\.row) ?? []
        for entry in additional ?? [] {
            guard let row = entry.row?.row else { continue }
            rows.insert(row, at: min(max(0, entry.position), rows.count))
        }
        return rows
    }
}

private struct KnownProviderRow<Row: CompanionProviderRow>: Codable {
    let row: Row?

    private enum CodingKeys: String, CodingKey { case provider }

    init(row: Row) { self.row = row }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let provider = try container.decode(String.self, forKey: .provider)
        row = try Provider(rawValue: provider).map { _ in try Row(from: decoder) }
    }

    func encode(to encoder: Encoder) throws {
        try row?.encode(to: encoder)
    }
}

private struct AdditionalProviderRow<Row: CompanionProviderRow>: Codable {
    let position: Int
    let row: KnownProviderRow<Row>?

    private enum CodingKeys: String, CodingKey { case position, row }

    init(position: Int, row: KnownProviderRow<Row>) {
        self.position = position
        self.row = row
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        position = try container.decode(Int.self, forKey: .position)
        // A newer shape in these optional fields must never hide the main readings.
        row = try? container.decode(KnownProviderRow<Row>.self, forKey: .row)
    }
}
