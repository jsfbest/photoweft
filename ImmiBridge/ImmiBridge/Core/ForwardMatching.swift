import Foundation

struct ForwardResourceFingerprint: Codable, Equatable, Sendable {
    struct Key: Hashable, Codable, Sendable {
        let sourceID: String
        let role: String
        let checksum: String
    }
    let sourceID: String
    let role: String
    let checksum: String
    var originalFilename: String? = nil
    var key: Key { Key(sourceID: sourceID, role: role, checksum: checksum) }
    static func unique(_ fingerprints: [Self]) -> [Self] {
        var seen = Set<Key>()
        return fingerprints.filter { seen.insert($0.key).inserted }
    }
}

struct ForwardMatchingState: Codable, Sendable {
    var enabled = true
    // Cached bytes are represented only by hashes; never persist another copy of the media.
    var fingerprints: [ForwardResourceFingerprint] = []
    var indexedSignatures: [String: String] = [:]
    var observedSignatures: [String: String] = [:]
    var nextAttemptAt: Date?
    var retryDelay: TimeInterval = 300
    var retryCursor = 0
    var lastCompletedAt: Date?
    var lastFullInventoryAt: Date?
    // Optional additive fields: old databases keep all their hashes and mappings.
    var lookupCompletedKeys: [ForwardResourceFingerprint.Key]?
    var initialBuildCompletedAt: Date?
    var forceHighPerformance: Bool?
    var pairedVideoResourceVersion: Int?
    var pairedVideoReindexIDs: Set<String>?
    var burstClassificationVersion: Int?
    var pendingBurstClassificationIDs: Set<String>?
    var burstCompanionSourceIDs: Set<String>?

    mutating func prepareBurstClassification(in catalog: ForwardSyncCatalog) {
        guard burstClassificationVersion != 1 else {return}
        pendingBurstClassificationIDs = Set(catalog.currentIDs.subtracting(associatedSourceIDs(in:catalog)).filter {!needsIndex($0)})
        burstClassificationVersion = 1
    }

    /// Only old edited Live Photos need their resource variants enumerated again.
    /// Preserve all mappings and the remaining library's cached hashes.
    mutating func preparePairedVideoUpgrade(currentIDs: Set<String>, missingPairedSourceIDs: Set<String> = []) {
        guard pairedVideoResourceVersion != 2 else { return }
        let paired = Set(fingerprints.filter { $0.role == "pairedVideo" }.map(\.sourceID))
        let edited = Set(fingerprints.filter { ["fullSizePhoto", "edited"].contains($0.role) }.map(\.sourceID))
        pairedVideoReindexIDs = paired.intersection(edited).union(missingPairedSourceIDs).intersection(currentIDs)
        pairedVideoResourceVersion = 2
    }

    static let initialSourceBatchSize = 32
    static let initialLookupBatchSize = 64
    static let hashConcurrency = 2
    static let lookupConcurrency = 4
    static let sourceBatchSize = 10
    static let lookupBatchSize = 25
    static let maximumRetryDelay: TimeInterval = 3600
    static let auditInterval: TimeInterval = 1800

    func unattempted(in catalog:ForwardSyncCatalog) -> [ForwardResourceFingerprint] {
        let checked = Set(lookupCompletedKeys ?? [])
        let companions = burstCompanionSourceIDs ?? []
        return unmatchedVariants(in:catalog).filter {$0.role != "adjustments" && !companions.contains($0.sourceID) && !checked.contains($0.key)}
    }

    func associatedSourceIDs(in catalog:ForwardSyncCatalog) -> Set<String> {
        Set(catalog.mappings.filter { !["pairedVideo","adjustments"].contains($0.role) }.map(\.sourceID))
    }

    func missingPairSourceIDs(in catalog:ForwardSyncCatalog) -> Set<String> {
        let pairs = Set(catalog.mappings.filter {$0.role == "pairedVideo"}.map(\.remoteID))
        return Set(catalog.mappings.filter { mapping in
            guard catalog.currentIDs.contains(mapping.sourceID), let linked = mapping.livePhotoVideoID else {return false}
            return !pairs.contains(linked)
        }.map(\.sourceID))
    }

    func usesHighPerformance(in catalog:ForwardSyncCatalog) -> Bool {
        forceHighPerformance == true || progress(in:catalog).fractionComplete < 0.9
    }
    func refreshInterval(in catalog:ForwardSyncCatalog) -> TimeInterval {usesHighPerformance(in:catalog) ? 1:10}
    func continuationDelay(in catalog:ForwardSyncCatalog,allowHashing:Bool) -> TimeInterval? {
        let missing = catalog.currentIDs.contains {needsIndex($0)}
        guard !unattempted(in:catalog).isEmpty || (missing && allowHashing) || !(pendingBurstClassificationIDs ?? []).intersection(catalog.currentIDs).isEmpty else {return nil}
        return usesHighPerformance(in:catalog) ? 1:60
    }

    func progress(in catalog:ForwardSyncCatalog) -> ForwardIndexProgress {
        let indexed = Set(catalog.currentIDs.filter {!needsIndex($0)})
        let mapped = Set(catalog.mappings.map {ForwardResourceFingerprint.Key(sourceID:$0.sourceID,role:$0.role,checksum:$0.checksum)})
        let checked = Set(lookupCompletedKeys ?? []).union(mapped)
        let companions = (burstCompanionSourceIDs ?? []).intersection(catalog.currentIDs)
        let awaiting = Set(fingerprints.filter {$0.role != "adjustments" && !companions.contains($0.sourceID) && indexed.contains($0.sourceID) && !checked.contains($0.key)}.map(\.sourceID))
        let variants = unmatchedVariants(in:catalog)
        let actionable = unmatched(in:catalog)
        var result = ForwardIndexProgress(initialBuild:initialBuildCompletedAt == nil,totalSources:catalog.currentIDs.count,
          indexedSources:indexed.count,completedSources:indexed.subtracting(awaiting).count,
          totalResources:fingerprints.filter {indexed.contains($0.sourceID)}.count,
          matchedResources:catalog.mappings.count,pendingResources:actionable.count)
        result.unassociatedSources = catalog.currentIDs.subtracting(associatedSourceIDs(in:catalog)).subtracting(companions).count
        result.burstCompanionSources = companions.count
        result.missingPairSources = missingPairSourceIDs(in:catalog).count
        result.auxiliaryResources = variants.filter {$0.role == "adjustments"}.count
        let companionResources = variants.filter {$0.role != "adjustments" && companions.contains($0.sourceID)}.count
        result.optionalVariantResources = variants.count - actionable.count - (result.auxiliaryResources ?? 0) - companionResources
        return result
    }

    func needsIndex(_ sourceID: String) -> Bool {
        if pairedVideoReindexIDs?.contains(sourceID) == true { return true }
        guard let observed = observedSignatures[sourceID] else { return true }
        return indexedSignatures[sourceID] != observed
    }

    func unindexedIDs(_ inventory: ForwardInventory) -> Set<String> {
        Set(inventory.ids.filter { pairedVideoReindexIDs?.contains($0) == true || indexedSignatures[$0] != inventory.signatures[$0] })
    }

    func unmatched(in catalog: ForwardSyncCatalog) -> [ForwardResourceFingerprint] {
        let associated = associatedSourceIDs(in:catalog)
        let missingPairs = missingPairSourceIDs(in:catalog)
        let companions = burstCompanionSourceIDs ?? []
        return unmatchedVariants(in:catalog).filter { fingerprint in
            fingerprint.role != "adjustments" && !companions.contains(fingerprint.sourceID) && (!associated.contains(fingerprint.sourceID) ||
              (fingerprint.role == "pairedVideo" && missingPairs.contains(fingerprint.sourceID)))
        }
    }

    func unmatchedVariants(in catalog: ForwardSyncCatalog) -> [ForwardResourceFingerprint] {
        let mapped = Set(catalog.mappings.map { ForwardResourceFingerprint.Key(sourceID: $0.sourceID, role: $0.role, checksum: $0.checksum) })
        return fingerprints.filter { catalog.currentIDs.contains($0.sourceID) && !needsIndex($0.sourceID) && !mapped.contains($0.key) }
    }
}

struct ForwardSourceDeletionEvent: Codable, Sendable {
    let sourceID: String
    let observedAt: Date
}

struct ForwardFilenameCandidate: Sendable {
    let id: String
    let checksum: String
    let isTrashed: Bool
    let isExternal: Bool
}

struct ForwardMatchDiagnosis: Sendable {
    let sourceID: String
    let filename: String
    let result: String
    let candidateIDs: [String]
    var photoDetails: String? = nil
    var explanation: String {
        switch result {
        case "source_burst_companion": return "未选中的连拍附帧，单独列示，不作为未关联照片重复匹配"
        case "exact_active_asset": return "服务端已有同内容资产，需重新核验关联"
        case "exact_asset_in_trash": return "同内容资产在 Immich 回收站，不会自动恢复"
        case "exact_external_asset": return "同内容资产属于外部图库，不纳入删除管理"
        case "same_filename_different_content": return "发现同名或不同格式的文件，但内容校验值不同；不会猜测关联"
        default: return "当前账号中按校验值及原文件名均未找到；不等于从未上传"
        }
    }
}

struct ForwardMatchDiagnosticReport: Sendable {
    let items: [ForwardMatchDiagnosis]
    let totalSources: Int
}

/// Coalesces bursts from PhotoKit. A continuous stream must not postpone work indefinitely.
struct ForwardChangeDebouncer {
    private var burstStartedAt: Date?
    mutating func deadline(now: Date) -> Date {
        let started = burstStartedAt ?? now
        burstStartedAt = started
        return min(now.addingTimeInterval(3), started.addingTimeInterval(30))
    }
    mutating func reset() { burstStartedAt = nil }
}

struct ForwardDeletionSettings: Codable, Equatable, Sendable {
    var windowMinutes: Double = 10
    var maximumPercentInWindow: Double = 1
    var dailyGuardEnabled: Bool = true
    var maximumSourcesPerDay: Int = 100
    var maximumPercentPerDay: Double = 2
    var maximumRemoteResourcesPerDay: Int = 200

    init(windowMinutes: Double = 10, maximumPercentInWindow: Double = 1,
         dailyGuardEnabled: Bool = true, maximumSourcesPerDay: Int = 100,
         maximumPercentPerDay: Double = 2, maximumRemoteResourcesPerDay: Int = 200) {
        self.windowMinutes = windowMinutes
        self.maximumPercentInWindow = maximumPercentInWindow
        self.dailyGuardEnabled = dailyGuardEnabled
        self.maximumSourcesPerDay = maximumSourcesPerDay
        self.maximumPercentPerDay = maximumPercentPerDay
        self.maximumRemoteResourcesPerDay = maximumRemoteResourcesPerDay
    }

    private enum CodingKeys: String, CodingKey {
        case windowMinutes, maximumPercentInWindow
        case dailyGuardEnabled, maximumSourcesPerDay, maximumPercentPerDay, maximumRemoteResourcesPerDay
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        windowMinutes = try values.decodeIfPresent(Double.self, forKey: .windowMinutes) ?? 10
        maximumPercentInWindow = try values.decodeIfPresent(Double.self, forKey: .maximumPercentInWindow) ?? 1
        dailyGuardEnabled = try values.decodeIfPresent(Bool.self, forKey: .dailyGuardEnabled) ?? true
        maximumSourcesPerDay = try values.decodeIfPresent(Int.self, forKey: .maximumSourcesPerDay) ?? 100
        maximumPercentPerDay = try values.decodeIfPresent(Double.self, forKey: .maximumPercentPerDay) ?? 2
        maximumRemoteResourcesPerDay = try values.decodeIfPresent(Int.self, forKey: .maximumRemoteResourcesPerDay) ?? 200
    }

    func validate() throws {
        guard maximumPercentInWindow.isFinite, maximumPercentInWindow > 0,
              maximumPercentInWindow <= 100, maximumPercentInWindow / 100 > 0,
              windowMinutes.isFinite, windowMinutes >= 1.0 / 60, windowMinutes <= 1440,
              (1...1_000_000).contains(maximumSourcesPerDay),
              maximumPercentPerDay.isFinite, maximumPercentPerDay > 0,
              maximumPercentPerDay <= 100,
              (1...1_000_000).contains(maximumRemoteResourcesPerDay) else {
            throw DeletionSafetyError.invalidLimits
        }
    }

    func limits() throws -> DeletionLimits {
        try validate()
        var limits = DeletionLimits()
        limits.windowSeconds = windowMinutes * 60
        limits.perWindowFraction = maximumPercentInWindow / 100
        limits.strictWindowFraction = true
        if dailyGuardEnabled {
            limits.perDay = maximumSourcesPerDay
            limits.perDayFraction = maximumPercentPerDay / 100
            limits.remotePerDay = maximumRemoteResourcesPerDay
        } else {
            limits.perDay = Int.max
            limits.perDayFraction = 1
            limits.remotePerDay = Int.max
        }
        // The selected rolling percentage is the only short-term volume limit.
        // Retain legacy limit fields in saved plans without applying fixed batch/remote caps.
        limits.perRun = Int.max
        limits.perRunFraction = 1
        limits.perWindow = Int.max
        limits.remotePerRun = Int.max
        limits.remotePerWindow = Int.max
        return limits
    }
}

/// A GUI draft follows external changes until the user edits it. A concurrent CLI/window
/// update cannot silently replace a draft or be overwritten by stale form values.
struct ForwardDeletionSettingsDraft {
    private(set) var baseline: ForwardDeletionSettings
    var windowText: String
    var percentText: String
    var dailyGuardEnabled: Bool
    var dailyCountText: String
    var dailyPercentText: String
    var dailyRemoteText: String
    private(set) var hasConflict = false
    init(_ settings: ForwardDeletionSettings = ForwardDeletionSettings()) {
        baseline = settings
        windowText = Self.text(settings.windowMinutes)
        percentText = Self.text(settings.maximumPercentInWindow)
        dailyGuardEnabled = settings.dailyGuardEnabled
        dailyCountText = String(settings.maximumSourcesPerDay)
        dailyPercentText = Self.text(settings.maximumPercentPerDay)
        dailyRemoteText = String(settings.maximumRemoteResourcesPerDay)
    }
    private static func text(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.significantDigits(1...15)))
    }
    private static func number(_ text: String) -> Double? {
        let decimal = Locale.current.decimalSeparator ?? "."
        var normalized = ""
        for character in text.trimmingCharacters(in:.whitespacesAndNewlines) {
            if let digit = character.wholeNumberValue, (0...9).contains(digit) { normalized += String(digit) }
            else if character == "." || String(character) == decimal { normalized += "." }
            else if "+-eE".contains(character) { normalized.append(character) }
            else { return nil }
        }
        return Double(normalized)
    }
    var value: ForwardDeletionSettings? {
        guard let window = Self.number(windowText), let percent = Self.number(percentText),
              let dailyCount = Int(dailyCountText.trimmingCharacters(in:.whitespacesAndNewlines)),
              let dailyPercent = Self.number(dailyPercentText),
              let dailyRemote = Int(dailyRemoteText.trimmingCharacters(in:.whitespacesAndNewlines)) else { return nil }
        return ForwardDeletionSettings(
            windowMinutes:window,
            maximumPercentInWindow:percent,
            dailyGuardEnabled:dailyGuardEnabled,
            maximumSourcesPerDay:dailyCount,
            maximumPercentPerDay:dailyPercent,
            maximumRemoteResourcesPerDay:dailyRemote
        )
    }
    func validatedValue() throws -> ForwardDeletionSettings {
        guard let value else { throw DeletionSafetyError.invalidLimits }
        try value.validate();return value
    }
    mutating func receive(_ settings: ForwardDeletionSettings) {
        if value == baseline || value == settings { reload(settings) }
        else if settings != baseline { hasConflict = true }
    }
    mutating func reload(_ settings: ForwardDeletionSettings) {
        baseline = settings
        windowText = Self.text(settings.windowMinutes)
        percentText = Self.text(settings.maximumPercentInWindow)
        dailyGuardEnabled = settings.dailyGuardEnabled
        dailyCountText = String(settings.maximumSourcesPerDay)
        dailyPercentText = Self.text(settings.maximumPercentPerDay)
        dailyRemoteText = String(settings.maximumRemoteResourcesPerDay)
        hasConflict = false
    }
    mutating func acceptSaved(_ settings: ForwardDeletionSettings) { baseline = settings;hasConflict = false }
}

public struct ForwardIndexProgress: Codable, Sendable {
    public let initialBuild: Bool
    public let totalSources: Int
    public let indexedSources: Int
    public let completedSources: Int
    public let totalResources: Int
    public let matchedResources: Int
    public let pendingResources: Int
    public var unassociatedSources: Int? = nil
    public var missingPairSources: Int? = nil
    public var optionalVariantResources: Int? = nil
    public var auxiliaryResources: Int? = nil
    public var burstCompanionSources: Int? = nil
    /// Two stages per project: computing a valid fingerprint and its first server check.
    public var fractionComplete:Double {
        guard totalSources > 0 else {return 0}
        return min(1,max(0,(Double(indexedSources) + Double(completedSources)) / (2 * Double(totalSources))))
    }
    public var percentageText:String {
        let value = fractionComplete >= 1 ? 100:min(99.99,fractionComplete * 100)
        return String(format:"%.2f%%",value)
    }
}

/// Structured cancellation stops queueing new reads on the first observed failure.
/// Results retain input order so mapping review remains deterministic.
func forwardConcurrentMap<Input:Sendable,Output:Sendable>(_ inputs:[Input],limit:Int,
    operation:@escaping @Sendable (Input) async throws -> Output) async throws -> [Output] {
    guard limit > 0 else {throw DeletionSafetyError.invalidLimits}
    return try await withThrowingTaskGroup(of:(Int,Output).self) {group in
        var next = 0;var values:[Int:Output] = [:]
        func submit(_ index:Int) {group.addTask {try Task.checkCancellation();return (index,try await operation(inputs[index]))}}
        while next < min(limit,inputs.count) {submit(next);next += 1}
        do {
            while let (index,value) = try await group.next() {
                values[index] = value;try Task.checkCancellation()
                if next < inputs.count {submit(next);next += 1}
            }
        } catch {group.cancelAll();throw error}
        return inputs.indices.map {values[$0]!}
    }
}
