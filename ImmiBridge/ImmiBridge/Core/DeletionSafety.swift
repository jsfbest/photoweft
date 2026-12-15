import Foundation
import CryptoKit
import Darwin

enum ForwardSyncTrace {
    static let notification = Notification.Name("PhotoWeftSyncTrace")
    static func record(_ message:String) {NotificationCenter.default.post(name:notification,object:message)}
}

enum ForwardNetworkFailurePolicy {
    static func underlying(_ error: Error) -> NSError? {
        let root = error as NSError
        return root.userInfo[NSUnderlyingErrorKey] as? NSError
    }

    static func isTransient(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else {return false}
        switch ns.code {
        case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet, NSURLErrorSecureConnectionFailed,
             NSURLErrorResourceUnavailable:
            return true
        default:
            return false
        }
    }

    static func summary(_ error: Error) -> String {
        guard (error as NSError).domain == NSURLErrorDomain else {return "未分类网络错误"}
        switch (error as NSError).code {
        case NSURLErrorTimedOut: return "请求超时"
        case NSURLErrorNetworkConnectionLost: return "网络连接中断"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "无法解析服务器地址"
        case NSURLErrorCannotConnectToHost: return "无法连接服务器"
        case NSURLErrorNotConnectedToInternet: return "设备当前未连接互联网"
        case NSURLErrorSecureConnectionFailed: return "安全连接失败（TLS、证书或本地代理中断）"
        case NSURLErrorResourceUnavailable: return "网络资源暂时不可用"
        default: return "网络请求失败"
        }
    }
}

struct ForwardRequestFailure: Error, LocalizedError, Equatable, Sendable {
    let summary: String
    let errorDomain: String
    let errorCode: Int
    let underlyingDomain: String?
    let underlyingCode: Int?
    let attempts: Int

    var errorDescription: String? {
        "\(summary)；已尝试 \(attempts) 次。错误 \(errorDomain) \(errorCode)" +
          (underlyingDomain.flatMap {domain in underlyingCode.map {"，底层 \(domain) \($0)"}} ?? "") + "。"
    }

    init(error: Error, attempts: Int, summary: String? = nil) {
        let root = error as NSError
        let underlying = ForwardNetworkFailurePolicy.underlying(error)
        self.summary = summary ?? ForwardNetworkFailurePolicy.summary(error)
        self.errorDomain = root.domain
        self.errorCode = root.code
        self.underlyingDomain = underlying?.domain
        self.underlyingCode = underlying?.code
        self.attempts = attempts
    }

    init(summary: String, errorDomain: String, errorCode: Int, attempts: Int) {
        self.summary = summary
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.underlyingDomain = nil
        self.underlyingCode = nil
        self.attempts = attempts
    }
}

struct DeletionFailureDetail: Codable, Equatable, Sendable {
    let occurredAt: Date
    let stage: String
    let summary: String
    let errorDomain: String?
    let errorCode: Int?
    let underlyingDomain: String?
    let underlyingCode: Int?
    let attempts: Int?

    static func capture(_ error: Error, stage: String?, now: Date = Date()) -> Self {
        let stage = stage ?? "同步检查"
        if let failure = error as? ForwardRequestFailure {
            return Self(occurredAt:now, stage:stage, summary:failure.summary,
              errorDomain:failure.errorDomain, errorCode:failure.errorCode,
              underlyingDomain:failure.underlyingDomain, underlyingCode:failure.underlyingCode,
              attempts:failure.attempts)
        }
        if let safety = error as? DeletionSafetyError {
            return Self(occurredAt:now, stage:stage, summary:safety.localizedDescription,
              errorDomain:"DeletionSafety", errorCode:nil, underlyingDomain:nil,
              underlyingCode:nil, attempts:nil)
        }
        let root = error as NSError
        let underlying = ForwardNetworkFailurePolicy.underlying(error)
        let summary = root.domain == NSURLErrorDomain
          ? ForwardNetworkFailurePolicy.summary(error)
          : "未分类错误"
        return Self(occurredAt:now, stage:stage, summary:summary,
          errorDomain:root.domain, errorCode:root.code,
          underlyingDomain:underlying?.domain, underlyingCode:underlying?.code,
          attempts:nil)
    }
}

/// The destructive boundary is independent of PhotoKit, credentials, and the upload pipeline.
/// A backend must supply fresh evidence for every item; a missing/error response is never deletion evidence.
struct DeletionScope: Codable, Equatable, Sendable {
    let server: String
    let ownerID: String
    let libraryID: String
}

struct DeletionTarget: Codable, Equatable, Sendable {
    let sourceIDs: [String]
    let remoteID: String
    let checksum: String
}

struct DeletionObservation: Sendable {
    let scope: DeletionScope
    let observedAt: Date
    let baselineCount: Int
    let currentCount: Int
    let targets: [DeletionTarget]
    let fullyAuthorized: Bool
    let libraryAvailable: Bool
    let scanComplete: Bool
    let hasDeletionEvidence: Bool
    let trashEnabled: Bool
    let trashDays: Int
    let errors: [String]
    var previousCount: Int? = nil
    var recentDeletedCount: Int = 0
    var sourceDeletionEvents: [ForwardSourceDeletionEvent]? = nil

    func validate(now: Date) throws {
        guard fullyAuthorized, libraryAvailable, scanComplete, hasDeletionEvidence,
              trashEnabled, trashDays >= 7, errors.isEmpty,
              baselineCount > 0, currentCount > 0, recentDeletedCount >= 0,
              (previousCount ?? baselineCount) >= 0,
              observedAt <= now, now.timeIntervalSince(observedAt) <= 300 else {
            throw DeletionSafetyError.unsafeObservation
        }
        guard !scope.server.isEmpty, !scope.ownerID.isEmpty, !scope.libraryID.isEmpty,
              targets.allSatisfy({ !$0.remoteID.isEmpty && !$0.checksum.isEmpty &&
                  !$0.sourceIDs.isEmpty && !$0.sourceIDs.contains(where: \.isEmpty) &&
                  Set($0.sourceIDs).count == $0.sourceIDs.count }),
              Set(targets.map(\.remoteID)).count == targets.count else {
            throw DeletionSafetyError.invalidTargets
        }
    }
}

struct DeletionLimits: Codable, Equatable, Sendable {
    var perRun = 25
    var perRunFraction = 0.01
    var strictWindowFraction: Bool? = nil
    var smallLibraryFloor = 5
    var windowSeconds: TimeInterval = 3600
    var perWindow = 25
    var perWindowFraction = 0.01
    var perDay = 100
    var perDayFraction = 0.02
    var remotePerRun = 50
    var remotePerWindow = 50
    var remotePerDay = 200
    var planLifetime: TimeInterval = 300

    func validate() throws {
        guard perRun > 0, perWindow > 0, perDay > 0, smallLibraryFloor > 0,
              remotePerRun > 0, remotePerWindow > 0, remotePerDay > 0,
              perRunFraction > 0, perRunFraction <= 1,
              perWindowFraction > 0, perWindowFraction <= 1,
              perDayFraction > 0, perDayFraction <= 1,
              windowSeconds > 0, windowSeconds <= 86400,
              planLifetime > 0, planLifetime <= 300 else {
            throw DeletionSafetyError.invalidLimits
        }
    }
}

struct DeletionPlan: Codable, Equatable, Sendable {
    let id: UUID
    let scope: DeletionScope
    let createdAt: Date
    let expiresAt: Date
    let baselineCount: Int
    let currentCount: Int
    let targets: [DeletionTarget]
    let limits: DeletionLimits
    let reasons: [String]
    var restoreTargets: [DeletionTarget] = []
    var windowSourceCount: Int? = nil
    var daySourceCount: Int? = nil
    var effectiveBaselineCount: Int? = nil
    var sourceCount: Int { Set(targets.flatMap(\.sourceIDs)).count }
    var fingerprint: String {
        // UUID and deterministic canonical JSON bind approval to this exact plan, including its policy.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(self) else { return "" }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct DeletionApproval: Codable, Equatable, Sendable {
    let planID: UUID
    let fingerprint: String
}

enum DeletionOperationStatus: String, Codable, Sendable {
    case requested, trashed, restoreRequested, restored, trashNotApplied, restoreNotApplied
}

struct DeletionOperation: Codable, Sendable {
    let planID: UUID
    let scope: DeletionScope
    let target: DeletionTarget
    let requestedAt: Date
    var status: DeletionOperationStatus
}

struct DeletionSafetyState: Codable, Sendable {
    var schemaVersion = 1
    var revision = 0
    var scope: DeletionScope?
    var enabled = false
    var serviceMode: ImmiBridgeServiceMode? = nil
    var effectiveServiceMode: ImmiBridgeServiceMode { serviceMode ?? .running }
    // Reverse deletion is deliberately not offered by this safety boundary.
    var pausedReason: String?
    var lastFailure: DeletionFailureDetail? = nil
    var plan: DeletionPlan?
    var approval: DeletionApproval?
    var operations: [DeletionOperation] = []
    var baselineCount: Int?
    var catalog: ForwardSyncCatalog?
    var canRecoverReadOnlyMatching:Bool {
        let reasons = [DeletionSafetyError.unsafeObservation.localizedDescription,DeletionSafetyError.stalePlan.localizedDescription]
        return TestEnvironmentBoundary.productionReadOnly && effectiveServiceMode == .running && !enabled &&
          operations.isEmpty && catalog?.matching?.enabled == true &&
          catalog?.knownDeletedIDs.isEmpty == true && catalog?.recentDeletedCount == 0 &&
          (catalog?.deletionEvents?.isEmpty ?? true) &&
          (plan?.targets.isEmpty ?? true) && (plan?.restoreTargets.isEmpty ?? true) && (plan?.reasons.isEmpty ?? true) &&
          pausedReason.map {reasons.contains($0)} == true
    }
    var retiredCatalogs: [ForwardSyncCatalog] = []
    var deletionSettings: ForwardDeletionSettings? = nil
}

enum DeletionSafetyError: Error, Equatable, LocalizedError {
    case automaticPlanSuperseded
    case executionInterrupted
    case remoteAssetMissing
    case matchingSourceChanged
    case productionReadOnly
    case unsafeObservation, invalidTargets, invalidLimits, disabled, paused, busy
    case scopeChanged, expired, stalePlan, approvalRequired, remoteMismatch, sourcePresent
    case unconfirmedResult, uncertainOperation, persistenceConflict, corruptState, clockMovedBackwards
    case cancelled, testEnvironmentOnly, uploadsDisabled, serviceNotRunning, staleSettings
    case diagnosticLimitExceeded
    case photoAuthorizationRevoked

    var errorDescription: String? {
        switch self {
        case .automaticPlanSuperseded: return "照片库有新的变化，本轮清单已安全结束；将自动重新检查待办。"
        case .executionInterrupted: return "删除任务已中断，已停止后续操作；请查看安全暂停原因。"
        case .remoteAssetMissing: return "此前移入回收站的远端资源无法访问，可能已清理或读取权限发生变化；已停删，请核验历史资源。"
        case .diagnosticLimitExceeded: return "同名候选超过本次诊断上限，未生成完整结论；没有执行资产写入。"
        case .unsafeObservation: return "权限、图库、扫描、删除证据或回收站状态不满足要求，已停止删除。"
        case .photoAuthorizationRevoked: return "照片库完整访问权限已撤销，删除已暂停；重新授权后请检查并继续删除。"
        case .invalidTargets: return "删除清单缺少身份信息或包含重复目标，已停止删除。"
        case .invalidLimits: return "删除保护阈值无效，已停止删除。"
        case .disabled: return "删除功能尚未启用。"
        case .paused: return "删除已暂停，需要用户审核或取消当前清单。"
        case .busy: return "另一个删除检查正在进行。"
        case .scopeChanged: return "服务器、账号或照片库发生变化，已停止删除。"
        case .expired: return "预览已过期，请重新检查并审核。"
        case .stalePlan: return "删除清单已变化，请重新审核。"
        case .approvalRequired: return "需要用户批准当前具体清单。"
        case .remoteMismatch: return "远端资产身份、归属或内部图库检查失败。"
        case .sourcePresent: return "源照片仍存在或已恢复，已停止删除。"
        case .unconfirmedResult: return "未能确认资产已进入回收站，已停止后续删除。"
        case .uncertainOperation: return "此前请求结果不明，必须先核验，不能直接继续。"
        case .persistenceConflict: return "状态被另一个进程修改，已停止删除。"
        case .corruptState: return "安全状态无法读取或格式异常，已停止删除。"
        case .clockMovedBackwards: return "系统时间异常，已停止删除。"
        case .staleSettings: return "设置已由 CLI 或其他窗口更新，请重新载入后再保存。"
        case .serviceNotRunning: return "同步服务已暂停或停止；请先启动或继续。"
        case .uploadsDisabled: return "Mac 上传/补传开关已关闭，本程序不会上传照片或视频。"
        case .matchingSourceChanged: return "读取期间照片库发生变化，本批已重新排队，已保存的关联进度保留。"
        case .productionReadOnly: return "正式只读接入版本：上传、删除、恢复均已锁定，只能检查连接、匹配和生成预览。"
        case .testEnvironmentOnly: return "隔离测试版本：仅允许本机 32400–32499 测试端口，照片读取仅允许独立 macOS 用户 immibridge-test。正式环境尚未开放。"
        case .cancelled: return "删除已由用户停止。"
        }
    }
}

protocol DeletionSafetyPersistence: Sendable {
    func load() throws -> DeletionSafetyState
    func save(_ state: DeletionSafetyState, expectedRevision: Int) throws
}

/// Dedicated safety file, never an upstream upload or Photos database. flock + revision checks
/// prevent two app instances from silently overwriting each other's stop latch or journal.
final class DeletionSafetyFileStore: DeletionSafetyPersistence, @unchecked Sendable {
    private let url: URL
    private let lockURL: URL
    private let lock = NSLock()

    init(url: URL) throws {
        self.url = url
        self.lockURL = url.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let previouslyInitialized = FileManager.default.fileExists(atPath: lockURL.path)
        try locked {
            if !FileManager.default.fileExists(atPath: url.path) {
                guard !previouslyInitialized else { throw DeletionSafetyError.corruptState }
                try write(DeletionSafetyState())
            }
        }
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        defer { flock(fd, LOCK_UN) }
        return try action()
    }

    private func read() throws -> DeletionSafetyState {
        let state = try JSONDecoder().decode(DeletionSafetyState.self, from: Data(contentsOf: url))
        guard state.schemaVersion == 1, state.revision >= 0 else { throw DeletionSafetyError.corruptState }
        return state
    }

    private func write(_ state: DeletionSafetyState) throws {
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard parent >= 0 else { throw POSIXError(.EIO) }
        defer { close(parent) }
        guard fsync(parent) == 0 else { throw POSIXError(.EIO) }
    }

    func load() throws -> DeletionSafetyState { try locked { try read() } }

    func save(_ state: DeletionSafetyState, expectedRevision: Int) throws {
        try locked {
            let current = try read()
            guard current.revision == expectedRevision, state.revision == expectedRevision + 1 else {
                throw DeletionSafetyError.persistenceConflict
            }
            if current.catalog?.matching?.lookupCompletedKeys == nil, state.catalog?.matching?.lookupCompletedKeys != nil {
                let backup = url.appendingPathExtension("before-index-v2.backup")
                if !FileManager.default.fileExists(atPath:backup.path) {
                    try FileManager.default.copyItem(at:url,to:backup)
                    try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:backup.path)
                    let fd = open(backup.path,O_RDONLY | O_NOFOLLOW)
                    guard fd >= 0 else {throw DeletionSafetyError.corruptState}
                    defer {close(fd)}
                    guard fsync(fd) == 0 else {throw POSIXError(.EIO)}
                } else {
                    let attributes = try FileManager.default.attributesOfItem(atPath:backup.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular,
                          (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
                          ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else {throw DeletionSafetyError.corruptState}
                    let saved = try JSONDecoder().decode(DeletionSafetyState.self,from:Data(contentsOf:backup))
                    guard saved.schemaVersion == 1 else {throw DeletionSafetyError.corruptState}
                }
            }
            try write(state)
        }
    }
}

struct DeletionRemoteState: Sendable {
    let id: String
    let ownerID: String
    let checksum: String
    let isInternal: Bool
    let isTrashed: Bool
    // True only after checking all known source references and Live Photo relationships.
    let hasUnresolvedReferences: Bool
}

protocol DeletionSafetyBackend: Sendable {
    /// Re-fetch the full observation, not an earlier filtered upload result.
    func observe() async throws -> DeletionObservation
    /// Must verify that every source reference is absent with affirmative deletion evidence.
    func confirmSourcesDeleted(_ target: DeletionTarget) async throws -> Bool
    func remoteState(_ id: String) async throws -> DeletionRemoteState
    /// Only trash is exposed. There is intentionally no force or permanent-delete option.
    func trash(_ id: String) async throws
    func restore(_ id: String) async throws
    func confirmSourcesPresent(_ target: DeletionTarget) async throws -> Bool
}

extension DeletionSafetyBackend {
    func restore(_ id: String) async throws { throw DeletionSafetyError.disabled }
    func confirmSourcesPresent(_ target: DeletionTarget) async throws -> Bool { false }
}

actor DeletionSafetyController {
    private let store: any DeletionSafetyPersistence
    private var state: DeletionSafetyState
    private var busy = false
    private var stopRequested = false
    private var automaticPlanID: UUID?
    private var automaticSourceChanged = false
    private var storageFailure = false
    private var lastWallTime: Date?
    private var lastUptime = ProcessInfo.processInfo.systemUptime

    init(store: any DeletionSafetyPersistence) throws {
        let loaded = try store.load()
        var initialized = loaded
        // Starting a process never automatically resumes destructive work. This also protects
        // against a previous disk failure that made persisting a stop reason impossible.
        if initialized.enabled {
            initialized.enabled = false
            initialized.approval = nil
            if initialized.plan != nil && initialized.pausedReason == nil { initialized.pausedReason = "重启后需重新检查并审核未完成清单。" }
            initialized.revision += 1
            try store.save(initialized, expectedRevision: loaded.revision)
        }
        self.store = store
        self.state = initialized
    }

    func snapshot() -> DeletionSafetyState { state }
    func hasActiveExecution() -> Bool { busy }
    func isStorageUsable() -> Bool { !storageFailure }

    func setServiceMode(_ mode: ImmiBridgeServiceMode) throws {
        if mode == .running && busy { throw DeletionSafetyError.busy }
        try persist {
            $0.serviceMode = mode
            // Starting/restarting is never a safety acknowledgement or plan approval.
            if mode != .running { $0.approval = nil }
        }
    }

    func requireActivePlan(_ planID: UUID, now: Date = Date()) throws {
        guard let plan = state.plan, plan.id == planID else {ForwardSyncTrace.record("stale.require_active_plan: current plan missing or replaced");throw DeletionSafetyError.stalePlan}
        try checkActive(plan, now: now)
    }

    func saveCatalog(_ catalog: ForwardSyncCatalog) throws {
        guard !busy else { throw DeletionSafetyError.busy }
        guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
        if let scope = state.scope, scope != catalog.scope { throw DeletionSafetyError.scopeChanged }
        var merged = catalog
        if let current = state.catalog?.matching {merged.matching?.forceHighPerformance = current.forceHighPerformance}
        try persist {
            $0.catalog = merged; $0.scope = catalog.scope
            $0.baselineCount = $0.baselineCount ?? catalog.baselineCount
            $0.plan = nil; $0.approval = nil
        }
    }

    func refreshCatalogForPlan(_ catalog: ForwardSyncCatalog, planID: UUID) throws {
        guard !busy, !stopRequested, state.pausedReason == nil else { throw DeletionSafetyError.paused }
        guard state.plan?.id == planID, let saved = state.catalog,
              saved.scope == catalog.scope, saved.mappings == catalog.mappings,
              saved.currentIDs == catalog.currentIDs else {ForwardSyncTrace.record("stale.refresh_catalog: planEqual=\(state.plan?.id == planID), mapsEqual=\(state.catalog?.mappings == catalog.mappings), idsEqual=\(state.catalog?.currentIDs == catalog.currentIDs)");throw DeletionSafetyError.stalePlan}
        // Preserve the exact reviewed plan while recording newly observed manual decisions.
        try persist { $0.catalog = catalog }
    }

    func archiveMissingRemotes(expectedRevision:Int, candidates:[ForwardMissingRemote]) throws {
        try TestEnvironmentBoundary.requireWritesAllowed()
        guard !busy, !Task.isCancelled, state.effectiveServiceMode == .running,
              state.revision == expectedRevision, var catalog = state.catalog,
              state.pausedReason == DeletionSafetyError.remoteAssetMissing.localizedDescription,
              catalog.missingRemoteAssets == candidates, !candidates.isEmpty else {throw DeletionSafetyError.stalePlan}
        guard !state.operations.contains(where:{$0.status == .requested || $0.status == .restoreRequested}) else {throw DeletionSafetyError.uncertainOperation}
        catalog.archivedRemoteAssets = (catalog.archivedRemoteAssets ?? []) + candidates
        catalog.missingRemoteAssets = []
        let ids = Set(candidates.map(\.remoteID))
        for index in catalog.mappings.indices where ids.contains(catalog.mappings[index].remoteID) {catalog.mappings[index].managed = false}
        try persist {$0.catalog = catalog;$0.plan = nil;$0.approval = nil}
        // Deliberately retain the stop latch and deletion switch. Resume is a separate checked action.
    }

    func setHighPerformance(_ enabled:Bool) throws {
        guard !busy else {throw DeletionSafetyError.busy}
        guard var catalog = state.catalog else {throw DeletionSafetyError.disabled}
        var matching = catalog.matching ?? ForwardMatchingState()
        matching.forceHighPerformance = enabled;catalog.matching = matching
        try persist {$0.catalog = catalog}
    }

    func setMatchingEnabled(_ enabled: Bool) throws {
        guard !busy else { throw DeletionSafetyError.busy }
        guard var catalog = state.catalog else { throw DeletionSafetyError.disabled }
        if catalog.matching?.enabled == enabled { return }
        var matching = catalog.matching ?? ForwardMatchingState()
        matching.enabled = enabled; catalog.matching = matching
        try persist { $0.catalog = catalog; $0.plan = nil; $0.approval = nil }
    }

    func setDeletionSettings(_ settings: ForwardDeletionSettings, expected: ForwardDeletionSettings? = nil) throws {
        guard !busy else { throw DeletionSafetyError.busy }
        if let expected, (state.deletionSettings ?? ForwardDeletionSettings()) != expected { throw DeletionSafetyError.staleSettings }
        try settings.validate()
        if (state.deletionSettings ?? ForwardDeletionSettings()) == settings { return }
        try persist { $0.deletionSettings = settings; $0.plan = nil; $0.approval = nil }
    }

    func rebaselineCatalog(_ catalog: ForwardSyncCatalog) throws {
        guard !busy, !state.enabled, !storageFailure else { throw DeletionSafetyError.disabled }
        guard let old = state.catalog, old.scope.server == catalog.scope.server,
              old.scope.ownerID == catalog.scope.ownerID else { throw DeletionSafetyError.scopeChanged }
        guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
        try persist {
            $0.retiredCatalogs.append(old); $0.catalog = catalog; $0.scope = catalog.scope
            $0.plan = nil; $0.approval = nil; $0.pausedReason = nil
            $0.baselineCount = min($0.baselineCount ?? catalog.baselineCount, catalog.baselineCount)
        }
        stopRequested = false
        lastWallTime = nil
    }

    func reportFailure(_ error: Error, stage: String? = nil) { latch(error, stage:stage) }

    func pauseForMissingPhotosAuthorization() {
        guard state.enabled, state.pausedReason == nil else { return }
        latch(DeletionSafetyError.photoAuthorizationRevoked, stage:"照片权限检查")
    }

    /// A raw PhotoKit notification does not establish that the approved source snapshot
    /// changed. Bind the checked result to this execution so late callbacks cannot stop a new one.
    func verifySourceNotification(planID:UUID, inventory:ForwardInventory?, failure:Error? = nil) {
        guard busy, state.plan?.id == planID, state.pausedReason == nil else {return}
        if let failure {
            if failure as? DeletionSafetyError == .matchingSourceChanged, automaticPlanID == planID {automaticSourceChanged = true}
            else {latch(failure as? DeletionSafetyError == .matchingSourceChanged ? DeletionSafetyError.stalePlan:failure, stage:"图库变化核验")}
            return
        }
        guard let inventory, let catalog = state.catalog else {latch(DeletionSafetyError.unsafeObservation, stage:"图库变化核验");return}
        if inventory.ids != catalog.currentIDs || catalog.matching.map({inventory.signatures != $0.observedSignatures}) == true {
            if automaticPlanID == planID {automaticSourceChanged = true}
            else {ForwardSyncTrace.record("stale.source_notification: automatic=false, idsEqual=\(inventory.ids == catalog.currentIDs)");latch(DeletionSafetyError.stalePlan, stage:"图库变化核验")}
        }
    }

    /// Expected source changes invalidate an unapproved automatic plan, never a safety
    /// pause, budget, journal or manually approved list. The next pass must rebuild everything.
    func deferAutomaticPlanForSourceChange() throws {
        guard !storageFailure, state.effectiveServiceMode == .running, state.enabled,
              state.pausedReason == nil, state.approval == nil,
              state.plan?.reasons.isEmpty != false else {throw DeletionSafetyError.paused}
        guard !state.operations.contains(where:{$0.status == .requested || $0.status == .restoreRequested}) else {throw DeletionSafetyError.uncertainOperation}
        if state.plan != nil {try persist {$0.plan = nil;$0.approval = nil}}
    }

    func completeReadOnlyMatchingRecovery(expectedReason:String,expectedScope:DeletionScope) throws {
        guard !busy, !Task.isCancelled, state.canRecoverReadOnlyMatching,
              state.pausedReason == expectedReason, state.scope == expectedScope else {throw DeletionSafetyError.paused}
        try persist {$0.pausedReason = nil;$0.plan = nil;$0.approval = nil}
        stopRequested = false
    }

    func deferMatchingForSourceChange() throws {
        let deleting = state.enabled || busy
        if deleting {stopRequested = true}
        try persist {
            $0.plan = nil;$0.approval = nil
            if deleting {
                $0.enabled = false
                $0.pausedReason = "图库发生变化，自动删除已停止；请重新检查后再明确启用。"
            }
        }
    }



    private func persist(_ update: (inout DeletionSafetyState) -> Void) throws {
        guard !storageFailure else { throw DeletionSafetyError.corruptState }
        var next = state
        update(&next)
        next.revision += 1
        do { try store.save(next, expectedRevision: state.revision) }
        catch { storageFailure = true; stopRequested = true; throw error }
        state = next
    }

    /// Enabling never clears a pause, grants approval, or reconciles an uncertain request.
    func setEnabled(_ enabled: Bool) throws {
        if enabled { try TestEnvironmentBoundary.requireWritesAllowed() }
        if enabled && busy { throw DeletionSafetyError.busy }
        try persist { $0.enabled = enabled; if !enabled { $0.approval = nil } }
    }

    /// A stop during an in-flight request cannot recall it, but prevents every subsequent request.
    func stop() throws {
        ForwardSyncTrace.record("stop.controller: explicit stop entry invoked")
        stopRequested = true
        try persist { $0.pausedReason = DeletionSafetyError.cancelled.localizedDescription; $0.approval = nil }
    }

    /// Cancel the plan, not the journal. A new scan is required; it cannot reset the rolling budget.
    func cancelPlan() throws {
        guard !busy else { throw DeletionSafetyError.busy }
        let permissionPaused = state.pausedReason != nil
        try persist { $0.plan = nil; $0.approval = nil; if !permissionPaused { $0.pausedReason = nil } }
        stopRequested = permissionPaused
        lastWallTime = nil
    }

    /// Explicit acknowledgement after a fresh read-only check. Keep the stop latch throughout
    /// the check; a concurrent stop, settings change or service restart invalidates its result.
    func resumeDeletion(catalog: ForwardSyncCatalog, observation: DeletionObservation,
                        restoreTargets: [DeletionTarget], expectedRevision: Int) throws -> DeletionPlan {
        try TestEnvironmentBoundary.requireWritesAllowed()
        try Task.checkCancellation()
        guard !busy, !storageFailure else { throw DeletionSafetyError.busy }
        guard state.revision == expectedRevision else { throw DeletionSafetyError.stalePlan }
        guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
        guard state.pausedReason != nil else { throw DeletionSafetyError.paused }
        guard state.plan?.reasons.isEmpty != false else { throw DeletionSafetyError.approvalRequired }
        guard state.catalog?.scope == catalog.scope, observation.scope == catalog.scope else { throw DeletionSafetyError.scopeChanged }
        // saveCatalog/preview also reject every unresolved request, including restore requests.
        try saveCatalog(catalog)
        let plan = try preview(observation, limits: (state.deletionSettings ?? ForwardDeletionSettings()).limits(), restoreTargets: restoreTargets)
        try persist {
            $0.enabled = true
            // A new mass-deletion warning must be reviewed using the exact displayed plan.
            if plan.reasons.isEmpty { $0.pausedReason = nil }
        }
        if plan.reasons.isEmpty { stopRequested = false }
        return plan
    }

    private func latch(_ error: Error, stage: String? = nil) {
        stopRequested = true
        // Persist only a classified message. Arbitrary network error strings can contain secrets.
        let interrupted = error is CancellationError || error as? DeletionSafetyError == .executionInterrupted || error as? DeletionSafetyError == .cancelled
        let reason = interrupted
          ? (state.pausedReason ?? DeletionSafetyError.executionInterrupted.localizedDescription)
          : ((error as? DeletionSafetyError)?.localizedDescription ?? "检查或请求失败，已停止后续删除。")
        let failure = DeletionFailureDetail.capture(error, stage:stage)
        do { try persist { $0.pausedReason = reason; $0.lastFailure = failure; $0.approval = nil } }
        catch { storageFailure = true }
    }

    private func validateClock(_ now: Date) throws {
        let uptime = ProcessInfo.processInfo.systemUptime
        if let lastWallTime {
            let drift = now.timeIntervalSince(lastWallTime) - (uptime - lastUptime)
            guard abs(drift) <= 300 else { throw DeletionSafetyError.clockMovedBackwards }
        }
        lastWallTime = now; lastUptime = uptime
    }

    private func assessment(for input: DeletionObservation, limits: DeletionLimits, now: Date) throws -> (reasons: [String], windowCount: Int, dayCount: Int, baseline: Int) {
        let trashOperations = state.operations.filter { $0.status == .requested || $0.status == .trashed || $0.status == .trashNotApplied }
        let times = trashOperations.map(\.requestedAt)
        guard !times.contains(where: { $0 > now }) else { throw DeletionSafetyError.clockMovedBackwards }
        let sourceIDs = Set(input.targets.flatMap(\.sourceIDs))
        let windowOps = trashOperations.filter { now.timeIntervalSince($0.requestedAt) <= limits.windowSeconds }
        let dayOps = trashOperations.filter { now.timeIntervalSince($0.requestedAt) <= 86400 }
        // Count planned + past operations. Even an uncertain request consumes the budget.
        let events = input.sourceDeletionEvents ?? []
        guard !events.contains(where: { $0.observedAt > now }) else { throw DeletionSafetyError.clockMovedBackwards }
        let recentSourceIDs = Set(events.filter { now.timeIntervalSince($0.observedAt) <= limits.windowSeconds }.map(\.sourceID))
        let windowIDs = Set(windowOps.flatMap { $0.target.sourceIDs }).union(sourceIDs).union(recentSourceIDs)
        let dayIDs = Set(dayOps.flatMap { $0.target.sourceIDs }).union(sourceIDs)
        // Use the smallest accepted baseline in the relevant period, not a larger new scan to dilute risk.
        let baseline = min(input.baselineCount, state.baselineCount ?? input.baselineCount)
        guard baseline > 0 else { throw DeletionSafetyError.corruptState }
        func sourceCap(_ absolute: Int, _ fraction: Double, strict: Bool = false) -> Int {
            let scaled = Double(baseline) * fraction
            // Avoid converting a rounded Double(Int.max) back to Int, which would trap.
            let rounded = floor(scaled + scaled.ulp * 4)
            let relative = rounded >= Double(absolute) ? absolute : Int(rounded)
            return min(absolute, max(strict ? 0 : limits.smallLibraryFloor, relative))
        }
        var out: [String] = []
        if windowIDs.count > sourceCap(limits.perWindow, limits.perWindowFraction, strict: limits.strictWindowFraction == true) { out.append("短时间累计删除数量或比例超限") }
        if limits.perDay != Int.max && dayIDs.count > sourceCap(limits.perDay, limits.perDayFraction) { out.append("24 小时累计删除数量或比例超限") }
        if dayOps.count + input.targets.count > limits.remotePerDay { out.append("24 小时远端资源累计超限") }
        let missing = max(0, (input.previousCount ?? input.baselineCount) - input.currentCount)
        let observedMissing = input.sourceDeletionEvents == nil ? max(input.recentDeletedCount, missing) : missing
        let missingCap = sourceCap(limits.perWindow, limits.perWindowFraction, strict: limits.strictWindowFraction == true)
        if observedMissing > missingCap { out.append("检测到短时间大量删除或图库数量骤降") }
        return (out, windowIDs.count, dayIDs.count, baseline)
    }

    /// Local preview only: this method has no backend and cannot issue an HTTP/PhotoKit write.
    func preview(_ input: DeletionObservation, limits: DeletionLimits = DeletionLimits(), now: Date = Date(), restoreTargets: [DeletionTarget] = []) throws -> DeletionPlan {
        guard !busy else { throw DeletionSafetyError.busy }
        do {
            try limits.validate()
            try input.validate(now: now)
            try validateClock(now)
            if let scope = state.scope, scope != input.scope { throw DeletionSafetyError.scopeChanged }
            if state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) { throw DeletionSafetyError.uncertainOperation }
            let result = try assessment(for: input, limits: limits, now: now)
            let reasons = result.reasons
            let plan = DeletionPlan(id: UUID(), scope: input.scope, createdAt: now,
                                    expiresAt: now.addingTimeInterval(limits.planLifetime),
                                    baselineCount: input.baselineCount, currentCount: input.currentCount,
                                    targets: input.targets.sorted { $0.remoteID < $1.remoteID }, limits: limits, reasons: reasons,
                                    restoreTargets: restoreTargets.sorted { $0.remoteID < $1.remoteID },
                                    windowSourceCount: result.windowCount, daySourceCount: result.dayCount,
                                    effectiveBaselineCount: result.baseline)
            try persist {
                $0.scope = input.scope; $0.plan = plan; $0.approval = nil
                $0.baselineCount = $0.baselineCount ?? input.baselineCount
                // A healthy later scan never silently clears an existing stop latch.
                if !reasons.isEmpty { $0.pausedReason = reasons.joined(separator: "；") }
            }
            return plan
        } catch { latch(error, stage:"删除或恢复执行"); throw error }
    }

    func approve(planID: UUID, fingerprint: String, now: Date = Date()) throws {
        guard !busy else { throw DeletionSafetyError.busy }
        guard let plan = state.plan, plan.id == planID, !fingerprint.isEmpty,
              plan.fingerprint == fingerprint else { throw DeletionSafetyError.stalePlan }
        guard now >= plan.createdAt, now < plan.expiresAt else { throw DeletionSafetyError.expired }
        guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
        // Error pauses require cancellation and a new healthy preview. A mass-deletion pause can
        // be cleared only by approval of this exact plan, never by toggling the feature off/on.
        if let pause = state.pausedReason, pause != plan.reasons.joined(separator: "；") {
            throw DeletionSafetyError.paused
        }
        try persist { $0.approval = DeletionApproval(planID: planID, fingerprint: fingerprint); $0.pausedReason = nil }
        stopRequested = false
    }

    private func checkInterruption() throws {
        if Task.isCancelled {ForwardSyncTrace.record("interruption.task_cancelled")}
        try Task.checkCancellation()
        if stopRequested {
            throw state.pausedReason == DeletionSafetyError.cancelled.localizedDescription ? DeletionSafetyError.cancelled:.executionInterrupted
        }
        if automaticSourceChanged {throw DeletionSafetyError.automaticPlanSuperseded}
    }

    private func checkActive(_ plan: DeletionPlan, now: Date) throws {
        try checkInterruption()
        guard !storageFailure else { throw DeletionSafetyError.corruptState }
        guard state.enabled else { throw DeletionSafetyError.disabled }
        guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
        guard state.pausedReason == nil else { throw DeletionSafetyError.paused }
        guard state.plan == plan else {ForwardSyncTrace.record("stale.check_active: plan replaced, automatic=\(automaticPlanID != nil)");throw DeletionSafetyError.stalePlan}
        guard now >= plan.createdAt else { throw DeletionSafetyError.clockMovedBackwards }
        if now >= plan.expiresAt {
            if automaticPlanID == plan.id { throw DeletionSafetyError.automaticPlanSuperseded }
            throw DeletionSafetyError.expired
        }
        if !plan.reasons.isEmpty {
            guard state.approval == DeletionApproval(planID: plan.id, fingerprint: plan.fingerprint) else {
                throw DeletionSafetyError.approvalRequired
            }
        }
    }

    private func verify(_ remote: DeletionRemoteState, target: DeletionTarget, scope: DeletionScope) throws {
        guard remote.id == target.remoteID, remote.ownerID == scope.ownerID,
              remote.checksum == target.checksum, remote.isInternal,
              !remote.hasUnresolvedReferences else { throw DeletionSafetyError.remoteMismatch }
    }

    /// Strictly sequential. Persist the intent before the request, then verify trash afterwards.
    /// A timeout is an uncertain operation and latches the whole queue; never retry it blindly.
    func execute(planID: UUID, backend: any DeletionSafetyBackend, automaticReplanning:Bool = false, clock: @Sendable () -> Date = { Date() }) async throws {
        try TestEnvironmentBoundary.requireWritesAllowed()
        guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false;automaticPlanID = nil;automaticSourceChanged = false }
        do {
            guard let plan = state.plan, plan.id == planID else { throw DeletionSafetyError.stalePlan }
            ForwardSyncTrace.record("execute.begin: automatic=\(automaticReplanning), targets=\(plan.targets.count)")
            if automaticReplanning {
                guard plan.reasons.isEmpty, state.approval == nil else {throw DeletionSafetyError.approvalRequired}
                automaticPlanID = planID
            }
            try checkActive(plan, now: clock())
            guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
            // Preflight the WHOLE plan. No prefix of an unsafe batch is allowed to start.
            let fresh = try await backend.observe()
            try fresh.validate(now: clock())
            guard fresh.scope == plan.scope else { throw DeletionSafetyError.scopeChanged }
            guard fresh.baselineCount == plan.baselineCount, fresh.currentCount == plan.currentCount,
                  fresh.targets.sorted(by: { $0.remoteID < $1.remoteID }) == plan.targets else {
                ForwardSyncTrace.record("stale.batch_observation: baselineEqual=\(fresh.baselineCount == plan.baselineCount), count=\(fresh.currentCount)/\(plan.currentCount), targetsEqual=\(fresh.targets.sorted(by:{$0.remoteID < $1.remoteID}) == plan.targets), automatic=\(automaticReplanning)")
                throw DeletionSafetyError.stalePlan
            }
            for target in plan.targets {
                try checkActive(plan, now: clock())
                guard try await backend.confirmSourcesDeleted(target) else { throw DeletionSafetyError.sourcePresent }
                let remote = try await backend.remoteState(target.remoteID)
                try verify(remote, target: target, scope: plan.scope)
            }
            for target in plan.targets {
                try checkActive(plan, now: clock())
                let input = try await backend.observe()
                try input.validate(now: clock())
                guard input.scope == plan.scope else { throw DeletionSafetyError.scopeChanged }
                guard input.baselineCount == plan.baselineCount, input.currentCount == plan.currentCount,
                      input.targets.sorted(by: { $0.remoteID < $1.remoteID }) == plan.targets else {
                    ForwardSyncTrace.record("stale.item_observation: count=\(input.currentCount)/\(plan.currentCount), targetsEqual=\(input.targets.sorted(by:{$0.remoteID < $1.remoteID}) == plan.targets), automatic=\(automaticReplanning)")
                    throw DeletionSafetyError.stalePlan
                }
                guard try await backend.confirmSourcesDeleted(target) else { throw DeletionSafetyError.sourcePresent }
                let remote = try await backend.remoteState(target.remoteID)
                try verify(remote, target: target, scope: plan.scope)
                try checkActive(plan, now: clock())
                if remote.isTrashed { continue }
                let operation = DeletionOperation(planID: plan.id, scope: plan.scope, target: target,
                                                  requestedAt: clock(), status: .requested)
                try persist { $0.operations.append(operation) }
                // Re-read the on-disk revision immediately before sending to catch another process's stop.
                guard try store.load().revision == state.revision else { throw DeletionSafetyError.persistenceConflict }
                try checkActive(plan, now: clock())
                try await backend.trash(target.remoteID)
                let after = try await backend.remoteState(target.remoteID)
                try verify(after, target: target, scope: plan.scope)
                guard after.isTrashed else { throw DeletionSafetyError.unconfirmedResult }
                try persist { $0.operations[$0.operations.count - 1].status = .trashed }
            }
            try checkActive(plan, now: clock())
            try persist { $0.plan = nil; $0.approval = nil }
        } catch {
            if error as? DeletionSafetyError == .automaticPlanSuperseded, automaticPlanID == planID {
                do {try deferAutomaticPlanForSourceChange()} catch {latch(error, stage:"删除或恢复执行");throw error}
            } else {latch(error, stage:"删除或恢复执行")}
            throw error
        }
    }

    /// Restoration is also journalled, verified and fail-closed; it cannot clear a delete pause.
    func restore(_ targets: [DeletionTarget], backend: any DeletionSafetyBackend, planID: UUID? = nil,
                 automaticReplanning:Bool = false, clock: @Sendable () -> Date = { Date() }) async throws {
        try TestEnvironmentBoundary.requireWritesAllowed()
        guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false;automaticPlanID = nil;automaticSourceChanged = false }
        do {
            guard state.enabled else { throw DeletionSafetyError.disabled }
            if automaticReplanning {
                guard let planID, state.plan?.id == planID, state.plan?.reasons.isEmpty == true, state.approval == nil else {throw DeletionSafetyError.approvalRequired}
                automaticPlanID = planID
            }
            if let planID {
                try requireActivePlan(planID, now: clock())
                guard state.plan?.restoreTargets.sorted(by: { $0.remoteID < $1.remoteID }) == targets.sorted(by: { $0.remoteID < $1.remoteID }) else { throw DeletionSafetyError.stalePlan }
            }
            guard !stopRequested, !storageFailure, state.pausedReason == nil else { throw DeletionSafetyError.paused }
            guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
            for target in targets {
                if let planID { try requireActivePlan(planID, now: clock()) }
                guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
                let fresh = try await backend.observe()
                try fresh.validate(now: Date())
                guard fresh.scope == state.scope else { throw DeletionSafetyError.scopeChanged }
                let previous = state.operations.last(where: { $0.target.remoteID == target.remoteID && $0.scope == fresh.scope })
                guard previous?.target == target, previous?.status == .trashed || previous?.status == .restoreNotApplied else {
                    throw DeletionSafetyError.remoteMismatch
                }
                guard try await backend.confirmSourcesPresent(target) else { throw DeletionSafetyError.sourcePresent }
                let remote = try await backend.remoteState(target.remoteID)
                try verify(remote, target: target, scope: fresh.scope)
                guard remote.isTrashed else { throw DeletionSafetyError.remoteMismatch }
                try checkInterruption()
                if let planID { try requireActivePlan(planID, now: clock()) }
                guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
                try persist { $0.operations.append(DeletionOperation(planID: UUID(), scope: fresh.scope, target: target, requestedAt: Date(), status: .restoreRequested)) }
                guard try store.load().revision == state.revision else { throw DeletionSafetyError.persistenceConflict }
                try await backend.restore(target.remoteID)
                let after = try await backend.remoteState(target.remoteID)
                try verify(after, target: target, scope: fresh.scope)
                guard !after.isTrashed else { throw DeletionSafetyError.unconfirmedResult }
                try persist { $0.operations[$0.operations.count - 1].status = .restored }
                try checkInterruption()
            }
        } catch {
            if error as? DeletionSafetyError == .automaticPlanSuperseded, automaticPlanID == planID, planID != nil {
                do {try deferAutomaticPlanForSourceChange()} catch {latch(error, stage:"删除或恢复执行");throw error}
            } else {latch(error, stage:"删除或恢复执行")}
            throw error
        }
    }

    /// Read-only reconciliation. Never resends DELETE and never automatically clears the pause.
    func reconcile(backend: any DeletionSafetyBackend) async throws {
        guard !busy else { throw DeletionSafetyError.busy }
        busy = true; defer { busy = false }
        do {
            for index in state.operations.indices where state.operations[index].status == .requested || state.operations[index].status == .restoreRequested {
                let operation = state.operations[index]
                let input = try await backend.observe()
                try input.validate(now: Date())
                guard input.scope == operation.scope else { throw DeletionSafetyError.scopeChanged }
                let remote = try await backend.remoteState(operation.target.remoteID)
                try verify(remote, target: operation.target, scope: operation.scope)
                let restoring = operation.status == .restoreRequested
                // An active asset is only a point-in-time observation: a timed-out request
                // may still complete later. Never infer that it cannot take effect.
                guard remote.isTrashed != restoring else { throw DeletionSafetyError.uncertainOperation }
                try persist { $0.operations[index].status = restoring ? .restored : .trashed }
            }
        } catch { latch(error, stage:"结果不明请求核验"); throw error }
    }
}
