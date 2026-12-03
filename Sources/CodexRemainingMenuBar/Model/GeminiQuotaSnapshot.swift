import Foundation

struct GeminiQuotaSnapshot: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case cli }

    let source: Source?
    let pools: [QuotaPool]
    let planName: String?
    let accountEmail: String?
    let fetchedAt: Date

    var geminiPools: [QuotaPool] { pools.filter(\.isGemini) }
    var otherPools: [QuotaPool] { pools.filter { !$0.isGemini } }

    var mostConstrainedRemainingPercent: Int? {
        let preferredPools = geminiPools
        return (preferredPools.isEmpty ? pools : preferredPools)
            .compactMap(\.mostConstrainedRemainingPercent).min()
    }
}

struct QuotaPool: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let groupName: String?
    let isGemini: Bool
    let windows: [QuotaWindow]

    var mostConstrainedRemainingPercent: Int? {
        windows.map(\.remainingPercent).min()
    }
}

struct QuotaWindow: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let remainingFraction: Double
    let resetsAt: Date?
    let durationMinutes: Int?

    init(id: String, label: String, remainingFraction: Double, resetsAt: Date?, durationMinutes: Int?) {
        self.id = id
        self.label = label
        self.remainingFraction = remainingFraction.isNaN ? 0 : min(1, max(0, remainingFraction))
        self.resetsAt = resetsAt
        self.durationMinutes = durationMinutes
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            label: try values.decode(String.self, forKey: .label),
            remainingFraction: try values.decode(Double.self, forKey: .remainingFraction),
            resetsAt: try values.decodeIfPresent(Date.self, forKey: .resetsAt),
            durationMinutes: try values.decodeIfPresent(Int.self, forKey: .durationMinutes)
        )
    }

    var remainingPercent: Int { Int((remainingFraction * 100).rounded()) }
    var usedPercent: Int { max(0, min(100, 100 - remainingPercent)) }
}

enum GeminiQuotaParsingError: LocalizedError, Equatable {
    case invalidRoot
    case noQuotaData

    var errorDescription: String? {
        switch self {
        case .invalidRoot: return "Antigravity 返回了无法识别的数据。"
        case .noQuotaData: return "Antigravity 没有返回可展示的额度。"
        }
    }
}

extension GeminiQuotaSnapshot {
    init(retrieveUserQuotaSummary result: JSONValue, fetchedAt: Date = Date()) throws {
        guard let root = result.objectValue else { throw GeminiQuotaParsingError.invalidRoot }
        let groups = Self.array(root["groups"])
        let pools: [QuotaPool]
        if groups.isEmpty {
            let windows = Self.array(root["quotas"]).enumerated().compactMap { index, value in
                Self.summaryWindow(value, id: "gemini-\(index)", grouped: false)
            }
            pools = windows.isEmpty ? [] : [
                QuotaPool(id: "gemini", displayName: "Gemini", groupName: nil, isGemini: true, windows: windows)
            ]
        } else {
            pools = groups.enumerated().compactMap { index, value in
                guard let group = value.objectValue else { return nil }
                let id = Self.firstText([group["groupId"], group["id"]]) ?? "group-\(index)"
                let name = Self.firstText([group["displayName"]]) ?? "Gemini Models"
                let windows = Self.array(group["buckets"]).enumerated().compactMap { bucketIndex, value in
                    Self.summaryWindow(value, id: "\(id)-\(bucketIndex)", grouped: true)
                }
                guard !windows.isEmpty else { return nil }
                return QuotaPool(
                    id: id, displayName: name, groupName: Self.firstText([group["groupName"]]),
                    isGemini: Self.isGemini(name: name, id: id, allowGoogleName: true), windows: windows
                )
            }
        }

        guard !pools.isEmpty else { throw GeminiQuotaParsingError.noQuotaData }
        let plan = root["plan"]?.objectValue
        let planInfo = root["planInfo"]?.objectValue
        self.pools = pools.sorted {
            if $0.isGemini != $1.isGemini { return $0.isGemini }
            return $0.displayName < $1.displayName
        }
        source = nil
        planName = Self.firstText([plan?["name"], planInfo?["name"], planInfo?["planName"], plan?["tierId"], planInfo?["tier"]],
                                  excludingUnspecifiedTier: true)
        accountEmail = Self.firstText([root["accountEmail"], root["email"]])
        self.fetchedAt = fetchedAt
    }

    init(userStatusOrModelConfigs result: JSONValue, fetchedAt: Date = Date()) throws {
        guard let root = result.objectValue else { throw GeminiQuotaParsingError.invalidRoot }
        let status = root["userStatus"]?.objectValue
        let nestedConfigs = Self.array(status?["cascadeModelConfigData"]?.objectValue?["clientModelConfigs"])
        let configs = nestedConfigs.isEmpty ? Self.array(root["clientModelConfigs"]) : nestedConfigs
        var seenIDs = Set<String>()
        var seenLabels = Set<String>()
        let pools: [QuotaPool] = configs.compactMap { value in
            guard let config = value.objectValue,
                  let label = Self.firstText([config["label"]]),
                  let quota = config["quotaInfo"]?.objectValue else { return nil }

            let fraction = quota["remainingFraction"]?.doubleValue
            let reset = Self.resetValue(quota["resetTime"])
            guard fraction != nil || reset != nil else { return nil }
            let modelID = Self.firstText([config["modelOrAlias"]?.objectValue?["model"], config["modelId"]])
            let normalizedLabel = label.lowercased()
            let id = modelID ?? normalizedLabel
            guard !seenIDs.contains(id.lowercased()), !seenLabels.contains(normalizedLabel) else { return nil }
            seenIDs.insert(id.lowercased())
            seenLabels.insert(normalizedLabel)

            let window = QuotaWindow(
                id: "\(id)-quota", label: "当前额度", remainingFraction: Self.normalizedFraction(fraction ?? 0),
                resetsAt: Self.resetDate(reset), durationMinutes: nil
            )
            return QuotaPool(
                id: id, displayName: label, groupName: nil,
                isGemini: Self.isGemini(name: label, id: id), windows: [window]
            )
        }

        guard !pools.isEmpty else { throw GeminiQuotaParsingError.noQuotaData }
        let plan = status?["planStatus"]?.objectValue?["planInfo"]?.objectValue
        self.pools = pools.sorted {
            if $0.isGemini != $1.isGemini { return $0.isGemini }
            if $0.isGemini {
                let lhs = Self.geminiModelPriority($0.displayName)
                let rhs = Self.geminiModelPriority($1.displayName)
                if lhs != rhs { return lhs < rhs }
            }
            return $0.displayName.caseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        planName = Self.firstText([
            status?["userTier"]?.objectValue?["name"],
            plan?["planName"], plan?["displayName"], plan?["tierName"], plan?["teamsTier"]
        ], excludingUnspecifiedTier: true)
        accountEmail = Self.firstText([status?["email"]])
        source = nil
        self.fetchedAt = fetchedAt
    }

    init(cliUsageReport data: Data, fetchedAt: Date = Date()) throws {
        let result = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let root = result.objectValue, root["status"]?.stringValue == "SUCCESS",
              let command = root["command"]?.objectValue, command["name"]?.stringValue == "usage",
              let payload = command["data"]?.objectValue else { throw GeminiQuotaParsingError.invalidRoot }

        let groups: [QuotaPool] = Self.array(payload["groups"]).enumerated().compactMap { index, value in
            guard let group = value.objectValue else { return nil }
            let name = Self.firstText([group["displayName"], group["name"]]) ?? "额度"
            let id = "cli-\(name)-\(index)"
            var seenBuckets = Set<String>()
            let windows = Self.array(group["buckets"]).compactMap { value -> QuotaWindow? in
                guard let bucket = value.objectValue, bucket["disabled"]?.boolValue != true,
                      let bucketID = Self.firstText([bucket["bucketId"], bucket["bucket_id"], bucket["id"]]),
                      let fraction = Self.cliRemainingFraction(bucket), (0...1).contains(fraction),
                      seenBuckets.insert(bucketID).inserted else { return nil }
                let cadence = Self.firstText([bucket["window"]])?.lowercased()
                let label: String
                let duration: Int?
                switch cadence {
                case "5h", "five_hour", "session":
                    label = "5 小时窗口"
                    duration = 300
                case "weekly":
                    label = "每周窗口"
                    duration = 10_080
                default:
                    label = Self.firstText([bucket["displayName"], bucket["name"]]) ?? "当前额度"
                    duration = nil
                }
                return QuotaWindow(
                    id: "\(id)-\(bucketID)", label: label, remainingFraction: fraction,
                    resetsAt: Self.resetDate(Self.resetValue(bucket["reset_time"] ?? bucket["resetTime"])),
                    durationMinutes: duration
                )
            }
            guard !windows.isEmpty else { return nil }
            return QuotaPool(id: id, displayName: name, groupName: nil,
                             isGemini: Self.isGemini(name: name, id: id, allowGoogleName: true), windows: windows)
        }
        guard !groups.isEmpty else { throw GeminiQuotaParsingError.noQuotaData }

        pools = groups.filter(\.isGemini) + groups.filter { !$0.isGemini }
        source = .cli
        planName = nil
        accountEmail = nil
        self.fetchedAt = fetchedAt
    }

    private static func cliRemainingFraction(_ bucket: [String: JSONValue]) -> Double? {
        let remaining = bucket["remaining"]?.objectValue
        if let fraction = bucket["remaining_fraction"]?.doubleValue ?? bucket["remainingFraction"]?.doubleValue
            ?? remaining?["remaining_fraction"]?.doubleValue ?? remaining?["remainingFraction"]?.doubleValue {
            return fraction
        }
        guard let type = remaining?["case"]?.stringValue, type == "remainingFraction" || type == "remaining_fraction" else {
            return nil
        }
        return remaining?["value"]?.doubleValue
    }

    private static func summaryWindow(_ value: JSONValue, id: String, grouped: Bool) -> QuotaWindow? {
        guard let bucket = value.objectValue else { return nil }
        let remaining = bucket["remaining"]?.doubleValue
        let limit = bucket["limit"]?.doubleValue
        let ratio: Double? = if let remaining, let limit, limit > 0 { remaining / limit } else { nil }
        let fraction = bucket["remaining"]?.objectValue?["remainingFraction"]?.doubleValue
            ?? bucket["remainingFraction"]?.doubleValue ?? ratio
        let reset = resetValue(bucket["resetTime"])
        guard let fraction = fraction ?? (grouped && reset != nil ? 0 : nil) else { return nil }

        let window = grouped ? bucket["window"]?.objectValue : nil
        let name = (grouped ? window?["name"] : bucket["quotaType"])?.stringValue?.uppercased() ?? ""
        let duration: Int?
        if let seconds = window?["durationSeconds"]?.intValue, seconds > 0 {
            duration = seconds / 60
        } else if grouped && name.contains("FIVE_HOUR") {
            duration = 300
        } else if grouped && name.contains("WEEKLY") {
            duration = 10_080
        } else {
            duration = nil
        }

        let label: String
        if name.contains("FIVE_HOUR") || duration == 300 {
            label = "5 小时窗口"
        } else if name.contains("WEEKLY") || duration == 10_080 {
            label = "每周窗口"
        } else if let duration {
            label = durationLabel(duration)
        } else {
            label = (grouped ? firstText([bucket["displayName"]]) : nil) ?? "当前额度"
        }

        return QuotaWindow(
            id: id, label: label, remainingFraction: normalizedFraction(fraction),
            resetsAt: resetDate(reset), durationMinutes: duration
        )
    }

    private static func array(_ value: JSONValue?) -> [JSONValue] {
        guard case let .array(items) = value else { return [] }
        return items
    }

    private static func firstText(_ values: [JSONValue?], excludingUnspecifiedTier: Bool = false) -> String? {
        values.lazy.compactMap { $0?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && (!excludingUnspecifiedTier || $0 != "TIER_UNSPECIFIED") }
    }

    private static func isGemini(name: String, id: String, allowGoogleName: Bool = false) -> Bool {
        let combined = "\(name) \(id)".lowercased()
        guard !combined.contains("claude"), !combined.contains("gpt") else { return false }
        return combined.contains("gemini") || (allowGoogleName && name.lowercased().contains("google"))
    }

    private static func geminiModelPriority(_ name: String) -> Int {
        let words = Set(name.lowercased().split { !$0.isLetter && !$0.isNumber })
        if !words.isDisjoint(with: ["pro", "high", "neon", "carbon"]) { return 0 }
        if !words.isDisjoint(with: ["flash", "lite"]) { return 2 }
        return 1
    }

    private static func normalizedFraction(_ value: Double) -> Double {
        value > 1 && value <= 100 ? value / 100 : value
    }

    private static func resetValue(_ value: JSONValue?) -> JSONValue? {
        guard let value, value != .null else { return nil }
        if let string = value.stringValue {
            return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
        }
        return value.doubleValue == nil ? nil : value
    }

    private static func resetDate(_ value: JSONValue?) -> Date? {
        if let seconds = value?.doubleValue, seconds.isFinite { return Date(timeIntervalSince1970: seconds) }
        guard let string = firstText([value]) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func durationLabel(_ minutes: Int) -> String {
        if minutes >= 1_440, minutes.isMultiple(of: 1_440) { return "\(minutes / 1_440) 天窗口" }
        if minutes >= 60, minutes.isMultiple(of: 60) { return "\(minutes / 60) 小时窗口" }
        return "\(minutes) 分钟窗口"
    }
}
