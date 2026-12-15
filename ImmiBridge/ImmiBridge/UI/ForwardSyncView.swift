import SwiftUI
import Combine
import Photos
import AppKit
import UniformTypeIdentifiers

@MainActor
final class ForwardSyncViewModel: ObservableObject {
    @Published private(set) var state = DeletionSafetyState()
    @Published private(set) var busy = false
    @Published private(set) var statusUpdatedAt = Date()
    @Published private(set) var matchDiagnostics: [ForwardMatchDiagnosis] = []
    @Published private(set) var matchDiagnosticTotal = 0
    @Published private(set) var matchDiagnosticGeneratedAt: Date?
    func acceptMatchDiagnostics(_ report: ForwardMatchDiagnosticReport) {
        matchDiagnostics = report.items;matchDiagnosticTotal = report.totalSources;matchDiagnosticGeneratedAt = Date()
    }
    @Published private(set) var activity = "等待操作"
    @Published private(set) var lastOperationCompletedAt: Date?
    @Published private(set) var message = "可靠关联的资源自动纳入删除管理；实际删除与恢复由删除开关及安全检查控制。"
    @Published private(set) var safetyReady = false
    let safety: DeletionSafetyController?
    private let executionAllowed: Bool
    private let observePhotoChanges: Bool
    private var serviceEvents: [String] = []
    private var lastNotifiedPause: String?
    var controlReplies: [UUID: (ImmiBridgeControlRequest, ImmiBridgeControlResponse)] = [:]
    var controlReplyOrder: [UUID] = []
    @Published private(set) var controlEndpointFile: String?
    private var timer: Timer?
    private var runningTask: Task<Void, Never>?
    private var progressTask: Task<Void,Never>?
    private var sourceValidationTask: Task<Void,Never>?
    private var sourceValidationPending = false
    private weak var hostModel: PhotoBackupViewModel?
    private var photoObserver: ForwardPhotoChangeTrigger?
    private var observedLibrary: PHPhotoLibrary?
    private var wakeObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var traceObserver: NSObjectProtocol?
    private var debouncer = ForwardChangeDebouncer()
    private var dirtyDeadline: Date?
    private var idleAuditDeadline: Date?
    @Published private(set) var nextAutomaticCheckAt: Date?
    @Published private(set) var hashingDeferred = false

    init(stateURL: URL? = nil, executionAllowed: Bool = true, observePhotoChanges: Bool = true) {
        self.executionAllowed = executionAllowed
        self.observePhotoChanges = observePhotoChanges
        do {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ImmiBridgeSafety", isDirectory: true)
            let store = try DeletionSafetyFileStore(url: stateURL ?? root.appendingPathComponent("forward-safety.json"))
            let controller = try DeletionSafetyController(store: store)
            let saved = try store.load()
            self.safety = controller
            // This loads local state only; it does not read Photos or contact a server.
            self.state = saved
            self.safetyReady = true
        } catch {
            self.safety = nil
            self.message = "安全状态无法读取，删除功能已锁定。请保留状态文件进行检查。"
        }
        traceObserver = NotificationCenter.default.addObserver(forName:ForwardSyncTrace.notification,object:nil,queue:nil) { [weak self] note in
            guard let text = note.object as? String else {return}
            Task { @MainActor [weak self] in self?.recordActivity("诊断：" + text) }
        }
    }

    var displayPauseReason:String? {
        guard let reason = state.pausedReason else {return nil}
        if TestEnvironmentBoundary.productionReadOnly, state.operations.isEmpty,
           reason == DeletionSafetyError.stalePlan.localizedDescription {
            return "关联时照片库快照发生变化。不是因为建库未完成；作废旧预览并重新检查即可保留进度继续。"
        }
        if TestEnvironmentBoundary.productionReadOnly, !((hostModel?.photosIsConnected) ?? false),
           reason == DeletionSafetyError.unsafeObservation.localizedDescription {
            return "当前尚未取得完整照片权限。请先授权，再作废旧预览重新检查；已保存的建库进度保留。"
        }
        return reason
    }
    func photoAuthorizationChanged() {refreshAndRecheckPrerequisites()}
    func connectionCheckCompleted() {refreshAndRecheckPrerequisites()}
    func refreshAndRecheckPrerequisites() {
        guard let model = hostModel else {return}
        model.refreshPhotosAuthorizationStatus()
        Task {
            await refresh()
            guard executionAllowed, !busy, model.photosIsConnected, model.immichIsConnected,
                  state.canRecoverReadOnlyMatching else {return}
            perform(server:model.immichServerURL,key:model.immichApiKey,activity:"重新核验关联条件（不执行删除）",successMessage:"已重新核验，继续原有建库进度。") {service in
                for attempt in 0..<3 {
                    do {_ = try await service.recoverReadOnlyMatchingIfPossible();return}
                    catch {
                        guard error as? DeletionSafetyError == .matchingSourceChanged, attempt < 2 else {throw error}
                        try await Task.sleep(nanoseconds:1_000_000_000)
                    }
                }
            }
        }
    }
    func publishControlEndpoint(_ path: String?) { controlEndpointFile = path }

    func issueControl(_ request: ImmiBridgeControlRequest, model: PhotoBackupViewModel) {
        Task {
            let reply = await dispatchControl(request, model:model, endpoint:controlEndpointFile)
            message = reply.message
            recordActivity(reply.ok ? reply.message : "拒绝：" + reply.message)
        }
    }

    func service(server: String, key: String) throws -> ForwardSyncService? {
        guard safety != nil else { throw DeletionSafetyError.corruptState }
        guard state.catalog != nil else { return nil }
        return try makeService(server: server, key: key)
    }

    private func makeService(server: String, key: String) throws -> ForwardSyncService {
        guard safetyReady else { throw DeletionSafetyError.corruptState }
        guard executionAllowed else { throw DeletionSafetyError.testEnvironmentOnly }
        guard let safety, let url = URL(string: server) else { throw DeletionSafetyError.disabled }
        let api = try ForwardImmichAPI(serverURL: url, apiKey: key)
        if let scope = state.catalog?.scope, scope.server != api.serverIdentity { throw DeletionSafetyError.scopeChanged }
        return ForwardSyncService(safety: safety, photos: ForwardPhotoKitSource(), api: api)
    }

    func refresh() async {
        if let safety {
            state = await safety.snapshot()
            safetyReady = await safety.isStorageUsable()
            if !safetyReady { message = "安全状态保存失败，执行已锁定；请保留状态文件后重启检查。" }
        }
        statusUpdatedAt = Date()
        if state.pausedReason == nil { lastNotifiedPause = nil }
        if executionAllowed, let reason = state.pausedReason, reason != lastNotifiedPause,
           NotificationManager.shared.sendSyncSafetyPause(message:reason) { lastNotifiedPause = reason }
        scheduleNextAutomatic()
    }

    func perform(server: String, key: String, activity: String = "检查同步状态", successMessage:String? = nil, action: @escaping (ForwardSyncService) async throws -> Void) {
        guard safetyReady, !busy, hostModel?.isRunning != true else { return }
        busy = true
        self.activity = activity
        recordActivity("开始：" + activity)
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.busy, let safety = self.safety else {return}
                self.state = await safety.snapshot()
                self.statusUpdatedAt = Date()
                let delay = self.state.catalog.flatMap {c in c.matching?.refreshInterval(in:c)} ?? 10
                do {try await Task.sleep(nanoseconds:UInt64(delay * 1_000_000_000))}catch{return}
            }
        }
        runningTask = Task {
            defer { progressTask?.cancel();progressTask = nil;busy = false; runningTask = nil; scheduleNextAutomatic() }
            do {
                let service = try makeService(server: server, key: key)
                try await action(service)
                lastOperationCompletedAt = Date()
                idleAuditDeadline = Date().addingTimeInterval(ForwardMatchingState.auditInterval)
                recordActivity("完成：" + activity)
                message = successMessage ?? "本批已完成并保存；持续关联开启时自动接续。预览不会执行删除或恢复。"
            } catch {
                let cancellation = Task.isCancelled || error is CancellationError || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled)
                let currentMode = await safety?.snapshot().effectiveServiceMode
                let intentionalStop = cancellation && currentMode != .running
                let replan = error as? DeletionSafetyError == .automaticPlanSuperseded
                if !intentionalStop && !replan && error as? DeletionSafetyError != .serviceNotRunning && error as? DeletionSafetyError != .matchingSourceChanged { await safety?.reportFailure(error, stage:activity) }
                message = error as? DeletionSafetyError == .matchingSourceChanged ? DeletionSafetyError.matchingSourceChanged.localizedDescription : intentionalStop ? "服务已暂停或停止，未完成任务已取消。" : ((error as? DeletionSafetyError)?.localizedDescription ?? "操作失败，已停止后续删除。")
                if replan, let current = await safety?.snapshot(), current.enabled, current.pausedReason == nil, current.effectiveServiceMode == .running {
                    queueSourceRecheck()
                }
                if !intentionalStop, cancellation || error as? DeletionSafetyError == .executionInterrupted || error as? DeletionSafetyError == .cancelled,
                   let reason = await safety?.snapshot().pausedReason {message = reason}
                recordActivity(message)
            }
            await refresh()
        }
    }

    func changeDeletion(_ enabled: Bool) async throws {
        guard let safety else { throw DeletionSafetyError.corruptState }
        if enabled && busy { throw DeletionSafetyError.busy }
        if !enabled, await safety.hasActiveExecution() { runningTask?.cancel() }
        try await safety.setEnabled(enabled)
        await refresh()
    }

    func toggle(_ enabled: Bool) {
        Task {
            do { try await changeDeletion(enabled) }
            catch { message = error.localizedDescription }
        }
    }

    func changeServiceMode(_ mode: ImmiBridgeServiceMode) async throws {
        if mode == .running && busy { throw DeletionSafetyError.busy }
        if mode != .running {
            // Cancellation must happen even if writing the new mode fails (e.g. disk full).
            runningTask?.cancel(); timer?.invalidate(); timer = nil
            nextAutomaticCheckAt = nil; stopObserving()
            if hostModel?.isRunning == true { hostModel?.cancel() }
        }
        guard let safety else { throw DeletionSafetyError.corruptState }
        do { try await safety.setServiceMode(mode) }
        catch { await refresh(); throw error }
        await refresh()
        recordActivity("服务状态：" + mode.rawValue)
    }

    func requestServiceMode(_ mode: ImmiBridgeServiceMode) {
        Task { do { try await changeServiceMode(mode) } catch { message = error.localizedDescription; recordActivity(message) } }
    }

    func requestRestart() {
        Task { do { try await restartService() } catch { message = error.localizedDescription; recordActivity(message) } }
    }

    func restartService() async throws {
        try await changeServiceMode(.stopped)
        let deadline = Date().addingTimeInterval(10)
        while busy && Date() < deadline { try await Task.sleep(nanoseconds:20_000_000) }
        guard !busy else { throw DeletionSafetyError.busy }
        try await changeServiceMode(.running)
    }

    func recordActivity(_ text: String) {
        serviceEvents.append(Date().formatted() + " " + text)
        if serviceEvents.count > 500 { serviceEvents.removeFirst(serviceEvents.count - 500) }
        hostModel?.recordServiceEvent(text)
    }

    func recentServiceEvents(limit: Int) -> [String] { Array(serviceEvents.suffix(max(0,min(limit,500)))) }
    func validateConnection(server: String, key: String) throws { _ = try makeService(server:server,key:key) }

    func localAdopt(_ ids: Set<String>) async throws {
        guard !busy, let safety else { throw DeletionSafetyError.busy }
        guard var catalog = await safety.snapshot().catalog,
              Set(catalog.mappings.filter { !$0.managed && !$0.keptByUser }.map(\.id)) == ids else { throw DeletionSafetyError.stalePlan }
        catalog.adoptMatches(); try await safety.saveCatalog(catalog); await refresh()
    }

    func localKeep(_ ids: Set<String>) async throws {
        guard !busy, let safety else { throw DeletionSafetyError.busy }
        guard var catalog = await safety.snapshot().catalog, Set(catalog.conflicts) == ids else { throw DeletionSafetyError.stalePlan }
        catalog.keepConflicts(); try await safety.saveCatalog(catalog); await refresh()
    }

    func reconcileUsing(_ service: ForwardSyncService, server: String, key: String) async throws {
        guard let catalog = state.catalog, let url = URL(string:server) else { throw DeletionSafetyError.disabled }
        let api = try ForwardImmichAPI(serverURL:url,apiKey:key)
        try await service.safety.reconcile(backend:ForwardDeletionBackend(photos:ForwardPhotoKitSource(),api:api,catalog:catalog,targets:[],strictInventory:false))
    }

    func exportMappings() {
        guard let catalog = state.catalog else { return }
        let panel = NSSavePanel();panel.allowedContentTypes = [.json];panel.nameFieldStringValue = "immibridge-mappings.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder();encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
            try encoder.encode(catalog.mappings).write(to:url,options:.atomic)
            message = "已导出映射元数据，不含密码或 API Key。"
        } catch { message = "映射导出失败，请检查保存位置。" }
        recordActivity(message)
    }

    func openImmichWeb(_ server: String) throws {
        guard executionAllowed, let url = URL(string:server), TestEnvironmentBoundary.permitsConnection(url) else { throw DeletionSafetyError.testEnvironmentOnly }
        let target = url.lastPathComponent == "api" ? url.deletingLastPathComponent() : url
        guard NSWorkspace.shared.open(target) else { throw DeletionSafetyError.unsafeObservation }
    }

    func stop(reason:String = "未注明", file:StaticString = #fileID, line:UInt = #line, function:StaticString = #function) {
        recordActivity("stop.request: \(reason) [\(file):\(line) \(function)]")
        runningTask?.cancel()
        Task {
            do { try await safety?.stop() }
            catch { message = "停止状态保存失败，删除功能已锁定。" }
            await refresh()
        }
    }

    func changeMatching(_ enabled: Bool) async throws {
        guard !busy, let safety else { throw DeletionSafetyError.busy }
        try await safety.setMatchingEnabled(enabled)
        await refresh()
    }

    func toggleMatching(_ enabled: Bool) {
        Task {
            do { try await changeMatching(enabled) }
            catch { message = error.localizedDescription }
        }
    }

    func saveDeletionSettings(_ settings: ForwardDeletionSettings, expected: ForwardDeletionSettings? = nil) async throws {
        guard !busy, let safety else { throw DeletionSafetyError.busy }
        try await safety.setDeletionSettings(settings, expected:expected)
        await refresh()
    }

    func bindAutomatic(to model: PhotoBackupViewModel) {
        guard hostModel == nil else { return }
        hostModel = model
        wakeObserver = NotificationCenter.default.addObserver(forName: .systemDidWake, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sourceChanged() }
        }
        powerObserver = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sourceChanged() }
        }
        scheduleNextAutomatic(initial: true)
    }

    private func sourceChanged() {
        let now = Date()
        dirtyDeadline = debouncer.deadline(now: now)
        if busy {validateSourceNotification()}
        if let deadline = dirtyDeadline, deadline <= now, !busy { runAutomatic() }
        else { scheduleNextAutomatic() }
    }

    func queueSourceRecheck() {
        dirtyDeadline = debouncer.deadline(now:Date())
        scheduleNextAutomatic()
    }

    private func validateSourceNotification() {
        sourceValidationPending = true
        guard sourceValidationTask == nil, let safety else {return}
        sourceValidationTask = Task {
            defer {sourceValidationTask = nil}
            while sourceValidationPending, !Task.isCancelled {
                sourceValidationPending = false
                let snapshot = await safety.snapshot()
                guard await safety.hasActiveExecution(), let planID = snapshot.plan?.id,
                      let catalog = snapshot.catalog else {return}
                do {
                    let inventory = try await ForwardPhotoKitSource().matchingInventory(since:catalog.token,knownIDs:catalog.currentIDs,signatures:catalog.matching?.observedSignatures ?? [:])
                    await safety.verifySourceNotification(planID:planID,inventory:inventory)
                } catch {
                    await safety.verifySourceNotification(planID:planID,inventory:nil,failure:error)
                }
                await refresh()
            }
        }
    }

    private func scheduleNextAutomatic(initial: Bool = false) {
        timer?.invalidate(); timer = nil; nextAutomaticCheckAt = nil
        guard safetyReady, executionAllowed, state.effectiveServiceMode == .running, hostModel != nil, let catalog = state.catalog,
              state.enabled || catalog.matching?.enabled == true else { stopObserving(); return }
        if observePhotoChanges, PHPhotoLibrary.authorizationStatus(for:.readWrite) != .authorized {
            stopObserving();hashingDeferred = false
            if state.enabled && state.pausedReason == nil, let safety {
                Task { [weak self] in
                    guard PHPhotoLibrary.authorizationStatus(for:.readWrite) != .authorized else {return}
                    await safety.pauseForMissingPhotosAuthorization()
                    await self?.refresh()
                }
            }
            return
        }
        if observePhotoChanges, photoObserver == nil, TestEnvironmentBoundary.photosReadsAllowed(),
           PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized {
            let observer = ForwardPhotoChangeTrigger { [weak self] in
                Task { @MainActor [weak self] in self?.sourceChanged() }
            }
            let library = PHPhotoLibrary.shared()
            library.register(observer)
            photoObserver = observer; observedLibrary = library
        }
        guard !busy, state.pausedReason == nil else { return }
        let now = Date()
        let allowHashing = PowerManager.isOnACPower() && !ProcessInfo.processInfo.isLowPowerModeEnabled
        let matchingEnabled = catalog.matching?.enabled == true
        let missingIndex = catalog.matching.map { matching in
            catalog.currentIDs.contains { matching.needsIndex($0) }
        } ?? false
        hashingDeferred = matchingEnabled && missingIndex && !allowHashing
        if idleAuditDeadline == nil {idleAuditDeadline = now.addingTimeInterval(ForwardMatchingState.auditInterval)}
        var next = idleAuditDeadline!
        if let deadline = dirtyDeadline { next = min(next, deadline) }
        if initial || (matchingEnabled && catalog.matching?.lastCompletedAt == nil) { next = min(next, now.addingTimeInterval(3)) }
        if matchingEnabled, let matching = catalog.matching, let delay = matching.continuationDelay(in:catalog,allowHashing:allowHashing) {
            next = min(next,now.addingTimeInterval(delay))
        }
        if matchingEnabled, let matching = catalog.matching, !matching.unmatched(in: catalog).isEmpty,
           let retry = matching.nextAttemptAt { next = min(next, max(now.addingTimeInterval(1), retry)) }
        nextAutomaticCheckAt = next
        let timer = Timer.scheduledTimer(withTimeInterval: max(1, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.runAutomatic() }
        }
        timer.tolerance = min(30, max(0, next.timeIntervalSinceNow / 10))
        self.timer = timer
    }

    private func runAutomatic() {
        guard state.effectiveServiceMode == .running, let model = hostModel else { return }
        guard !busy, !model.isRunning else {
            dirtyDeadline = Date().addingTimeInterval(10); scheduleNextAutomatic(); return
        }
        dirtyDeadline = nil; debouncer.reset()
        let allowHashing = PowerManager.isOnACPower() && !ProcessInfo.processInfo.isLowPowerModeEnabled
        let high = state.catalog.map {$0.matching?.usesHighPerformance(in:$0) == true} ?? false
        let activity = high ? "高性能关联：连续分批读取与核对":"低功耗关联：分批处理变化与待匹配资源"
        perform(server: model.immichServerURL, key: model.immichApiKey, activity:activity) {
            try await $0.automaticRun(allowHashing: allowHashing)
        }
    }

    private func stopObserving() {
        if let observer = photoObserver { observedLibrary?.unregisterChangeObserver(observer) }
        photoObserver = nil; observedLibrary = nil
    }

    deinit {
        if let traceObserver {NotificationCenter.default.removeObserver(traceObserver)}
        sourceValidationTask?.cancel()
        progressTask?.cancel()
        timer?.invalidate()
        if let observer = photoObserver { observedLibrary?.unregisterChangeObserver(observer) }
        if let wakeObserver { NotificationCenter.default.removeObserver(wakeObserver) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
    }

}

private final class ForwardPhotoChangeTrigger: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let callback: @Sendable () -> Void
    init(callback: @escaping @Sendable () -> Void) { self.callback = callback }
    func photoLibraryDidChange(_ changeInstance: PHChange) { callback() }
}

enum ForwardSyncPage { case association, deletion, advanced
    var title: String { switch self {case .association:return "Association";case .deletion:return "Deletion & Recovery";case .advanced:return "Advanced"} }
}

struct ForwardSyncView: View {
    var page: ForwardSyncPage = .association
    @Environment(\.locale) private var interfaceLocale
    @EnvironmentObject private var model: PhotoBackupViewModel
    @ObservedObject var sync: ForwardSyncViewModel
    init(sync: ForwardSyncViewModel, page: ForwardSyncPage = .association) {
        self.sync = sync;self.page = page
    }
    @State private var reviewListExpanded = false
    @State private var confirmation: String?
    @State private var reviewedPlan: DeletionPlan?
    @State private var reviewedConflicts: Set<String> = []
    @State private var reviewedToken: String?
    @State private var settingsDraft = ForwardDeletionSettingsDraft()
    @State private var settingsError: String?

    private var confirmationActionTitle: String {
        switch confirmation {
        case "apply": return reviewedPlan?.targets.isEmpty == true ? "确认恢复资源" : "确认移入回收站"
        case "rebaseline": return "归档旧映射并重新建库"
        case "keep": return "保留并退出管理"
        case "cancel": return "作废预览，保留进度"
        case "resume": return "检查通过后继续删除"
        case "archiveMissing": return "核验并归档这份历史清单"
        case "enroll": return "开始关联"
        default: return "确认"
        }
    }

    private var unavailable: Bool { sync.busy || model.isRunning || !sync.safetyReady }
    private var readUnavailable:Bool {unavailable || !model.photosIsConnected || !model.immichIsConnected || sync.state.effectiveServiceMode != .running}
    private var readPrerequisiteHelp:String {
        if !model.photosIsConnected {return "请先在顶部授权完整照片读取权限；已有进度不会丢失。"}
        if !model.immichIsConnected {return "请先登录并通过连接检查。"}
        if sync.state.effectiveServiceMode != .running {return "请先启动后台任务。"}
        return "手动处理一个批次；持续关联开启后自动接续，保留每批进度。"
    }

    @ViewBuilder
    private var latestFailureSection: some View {
        if let failure = sync.state.lastFailure {
            VStack(alignment:.leading,spacing:6) {
                Text(UIStrings.display("最近一次失败详情")).font(.headline)
                Text("\(failure.occurredAt.formatted()) · \(UIStrings.display(failure.summary))")
                    .textSelection(.enabled)
                let stageText = UIStrings.display("失败阶段：") + UIStrings.display(failure.stage)
                Text(stageText).font(.caption)
                let technicalDetails = Self.technicalDetails(for:failure)
                if !technicalDetails.isEmpty {
                    Text(technicalDetails).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                }
                if let attempts = failure.attempts {
                    Text("自动尝试 \(attempts) 次后仍失败。").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth:.infinity,alignment:.leading)
            .background(Color.secondary.opacity(0.08), in:RoundedRectangle(cornerRadius:8))
        }
    }

    private static func technicalDetails(for failure:DeletionFailureDetail) -> String {
        let root = failure.errorDomain.flatMap {domain in failure.errorCode.map {"\(domain) \($0)"}}
        let underlying = failure.underlyingDomain.flatMap {domain in failure.underlyingCode.map {"底层 \(domain) \($0)"}}
        return [root,underlying].compactMap{$0}.joined(separator:" · ")
    }

    var body: some View {
        let _ = interfaceLocale
        GroupBox(LocalizedStringKey(page.title)) {
            VStack(alignment: .leading, spacing: 12) {
                if page == .association {
                DisclosureGroup("How association works") {
                Text("校验内容、账号归属及内部图库后，可靠关联的资源自动纳入删除管理。错误立即停删；大量删除冻结整组清单并等待人工判断。")
                Text(UIStrings.display(TestEnvironmentBoundary.productionReadOnly
                     ? "正式只读接入：允许连接、读取已授权照片、匹配及 Dry Run。上传、删除与恢复均由底层锁定，不能通过开关或 CLI 开启。"
                     : TestEnvironmentBoundary.productionFullAccess
                     ? "正式接入：删除与恢复由下方独立开关控制，Mac 上传默认关闭。回收站须保留至少 7 天，任何异常都会停删并等待处理。"
                     : "隔离测试版本：仅允许本机 32400–32499 端口和独立 macOS 测试用户 immibridge-test；正式地址已锁定。回收站须保留至少 7 天，删除同步需要 macOS 13 或更新版本。"))
                    .font(.caption).foregroundStyle(.secondary)
                Text("新增照片上传由 Immich 手机端或 iPad 版客户端负责；本模块只做关联和删除/恢复，不上传或补传；Mac 上传由独立开关控制。")
                    .font(.caption)
                }
                Toggle("持续自动关联已上传照片", isOn: Binding(
                    get: { sync.state.catalog?.matching?.enabled == true },
                    set: { sync.toggleMatching($0) }))
                    .disabled(unavailable || sync.state.catalog == nil)
                    .help(sync.busy ? "当前批次正在处理；如需立即暂停，请使用上方“暂停后台任务”。":"持续更新 Photos 与当前 Immich 账号的对应关系；不会改变下方删除开关。")
                if !model.photosIsConnected {Text("需先在顶部授权完整照片访问，才能继续读取。升级不会清空已保存进度。").font(.caption).foregroundStyle(.orange)}
                Text("关联成功后自动纳入删除管理，无需逐批确认；是否实际同步删除由下方删除开关决定，执行前还会核验照片库与远端资源。")
                    .font(.caption).foregroundStyle(.secondary)
                if let matching = sync.state.catalog?.matching, let catalog = sync.state.catalog {
                    let progress = matching.progress(in:catalog)
                    if let pending = matching.pairedVideoReindexIDs, !pending.isEmpty {
                        Text("正在补齐旧版遗漏的 Live Photo 视频：尚余 \(pending.intersection(catalog.currentIDs).count) 张照片；其他照片的关联与校验值保留。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    GroupBox("关联进度") {
                        VStack(alignment:.leading,spacing:10) {
                            ProgressView(value:progress.fractionComplete,total:1)
                                .progressViewStyle(AssociationProgressBarStyle(progress:progress))
                                .frame(maxWidth:.infinity).frame(height:28)
                            Text("已核对 \(progress.completedSources) / \(progress.totalSources) 个项目；已计算校验值 \(progress.indexedSources) / \(progress.totalSources)。")
                            Text("状态刷新于 \(sync.statusUpdatedAt.formatted(date:.omitted,time:.standard)) · 活动：\(UIStrings.display(sync.busy ? sync.activity : (sync.state.pausedReason == nil ? "等待下一批或图库变化":"等待处理暂停原因")))")
                                .foregroundStyle(.secondary)
                            Text("保留的资源映射 \(progress.matchedResources) 条；尚未关联 \(progress.unassociatedSources ?? 0) 张照片；Live Photo 视频待补齐 \(progress.missingPairSources ?? 0) 张。")
                            Text("百分比表示读取校验与服务器核对的完成程度，不等于已匹配比例；新批次保存后自动更新。")
                            let high = matching.usesHighPerformance(in:catalog)
                            Text(UIStrings.display(matching.forceHighPerformance == true ? "当前：持续高性能；本批结束后按设置生效。":(high ? "当前：自动高性能（关联进度低于90%）":"当前：自动低功耗（关联进度已达90%）")))
                            Toggle("持续高性能模式",isOn:Binding(get:{matching.forceHighPerformance == true},set:{value in
                                var request = ImmiBridgeControlRequest(command:.performanceSet);request.enabled = value
                                sync.issueControl(request,model:model)
                            }))
                            Text("关闭开关后按90%自动调速。高性能处理中约每秒刷新，低功耗处理中约10秒刷新；空闲由事件触发，不持续轮询数据库。")
                        }.font(.caption).frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(maxWidth:.infinity)
                    Text("尚未计算校验值：\(catalog.currentIDs.filter { matching.needsIndex($0) }.count) 张照片。")
                        .font(.caption)
                    Text("编辑调整数据不参与媒体匹配；已关联照片的其他版本不会当作未关联照片反复查询。新版本仍会检查一次，照片变化后重新检查。缺失的必需视频配对仍会继续核验。")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("其他资源版本与辅助数据（不计入未关联照片）") {
                        Text("未选中的连拍附帧：\(progress.burstCompanionSources ?? 0) 张；连拍代表帧和已选帧仍按正常照片核验。")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("其他内容版本：\(progress.optionalVariantResources ?? 0) 项；旧缓存中的编辑调整数据：\(progress.auxiliaryResources ?? 0) 项。这些项目不进入日常重复匹配队列。")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                }
                if sync.hashingDeferred { Text("节能等待：自动原片读取将在接通电源且关闭低电量模式后继续；已有校验值仍可低频匹配。") }
                if let next = sync.nextAutomaticCheckAt { Text("下次检查：\(next.formatted())").font(.caption) }
                }
                if page == .deletion {
                Toggle("自动同步 Apple Photos 的删除与恢复", isOn: Binding(get: { sync.state.enabled }, set: sync.toggle))
                    .disabled(TestEnvironmentBoundary.productionReadOnly || unavailable || sync.state.catalog == nil)
                    .help(TestEnvironmentBoundary.productionReadOnly ? "当前安装版仅做只读验收，不能开启删除；关联完成不会自动解锁。":"可靠关联的资源自动纳入管理；发生异常立即停止，批量超限等待审核。")
                Text("开启后：Apple Photos 删除 → 对应 Immich 资源进回收站；源照片恢复 → 仅恢复本工具此前移入回收站的资源。不会把 Immich 删除反向传回 Photos。")
                    .font(.caption).foregroundStyle(.secondary)
                if TestEnvironmentBoundary.productionReadOnly {
                    Text("当前安装版：正式图库只读验收，所以下方删除开关暂不可用。持续关联是完整删除同步的基础，不代表产品不能删除。")
                        .font(.caption).foregroundStyle(.orange)
                }
                GroupBox("删除数量保护") {
                    VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Text("滚动时间窗口")
                        TextField("分钟", text: $settingsDraft.windowText).frame(width: 70).textFieldStyle(.roundedBorder)
                        Text("分钟内，累计删除超过")
                        TextField("百分比", text: $settingsDraft.percentText).frame(width: 70).textFieldStyle(.roundedBorder)
                        Text("%")
                    }
                    Toggle("启用 24 小时累计保护", isOn:$settingsDraft.dailyGuardEnabled)
                    if settingsDraft.dailyGuardEnabled {
                        HStack {
                            Text("累计删除超过")
                            TextField("100", text:$settingsDraft.dailyCountText).frame(width:72).textFieldStyle(.roundedBorder)
                            Text("张，或超过")
                            TextField("2", text:$settingsDraft.dailyPercentText).frame(width:62).textFieldStyle(.roundedBorder)
                            Text("%")
                        }
                        HStack {
                            Text("远端资源超过")
                            TextField("200", text:$settingsDraft.dailyRemoteText).frame(width:72).textFieldStyle(.roundedBorder)
                            Text("个即暂停")
                        }
                        Text("24 小时内，照片数量、健康基线百分比或远端资源任一先达到阈值，都会冻结整批计划并等待审核。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("24 小时累计保护已关闭；保存后短时间百分比、异常与请求核验保护仍然生效。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Button("保存删除设置") {
                        let settings: ForwardDeletionSettings
                        do { settings = try settingsDraft.validatedValue() }
                        catch { settingsError = error.localizedDescription; return }
                        let expected = settingsDraft.baseline
                        Task {
                            do {
                                try await sync.saveDeletionSettings(settings, expected:expected)
                                settingsDraft.acceptSaved(settings)
                                settingsDraft.receive(sync.state.deletionSettings ?? ForwardDeletionSettings())
                                settingsError = nil
                            } catch { settingsError = error.localizedDescription }
                        }
                    }.disabled(unavailable || settingsDraft.hasConflict)
                    }
                }
                if settingsDraft.hasConflict {
                    HStack {
                        Text("CLI 或其他窗口已修改设置，当前草稿尚未保存。").foregroundStyle(.orange)
                        Button("重新载入当前设置") { settingsDraft.reload(sync.state.deletionSettings ?? ForwardDeletionSettings());settingsError = nil }
                    }.font(.caption)
                }
                let activeSettings = sync.state.deletionSettings ?? ForwardDeletionSettings()
                Text("当前生效：滚动 \(activeSettings.windowMinutes, specifier: "%.6g") 分钟内，累计删除超过 \(activeSettings.maximumPercentInWindow, specifier: "%.6g")% 就警告并暂停。")
                    .font(.caption)
                Text(activeSettings.dailyGuardEnabled
                    ? "24 小时保护：开启；超过 \(activeSettings.maximumSourcesPerDay) 张、健康基线 \(activeSettings.maximumPercentPerDay, specifier: "%.6g")% 或 \(activeSettings.maximumRemoteResourcesPerDay) 个远端资源即暂停。"
                    : "24 小时保护：关闭。短时间百分比保护仍开启。")
                    .font(.caption)
                if let settingsError { Text(UIStrings.display(settingsError)).foregroundStyle(.red).font(.caption) }
                Text("按健康图库基线计算，严格超过才触发；这些是阈值，不是删除等待期或检查间隔。修改设置使旧批准失效，不解除已有暂停。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Immich → Apple Photos 反向删除：关闭，本版本不提供反向写入。")
                    .font(.caption)
                }
                HStack {
                    if page == .association {
                        Button("开始关联") { confirmation = "enroll" }.disabled(readUnavailable || sync.state.catalog != nil)
                        Button("立即继续关联") {sync.issueControl(.init(command:.matchFull),model:model)}.disabled(readUnavailable || sync.state.catalog == nil)
                    }
                    if page == .deletion {
                        Button("预览删除与恢复（不执行）") {sync.issueControl(.init(command:.preview),model:model)}.disabled(readUnavailable || sync.state.catalog == nil)
                    }
                    if page == .advanced {
                        Button("重新建立基线…") {confirmation = "rebaseline"}.disabled(readUnavailable || sync.state.catalog == nil || sync.state.enabled)
                    }
                }
                if page == .association {
                    Text("立即继续关联会马上检查变化；删除开关开启且无安全暂停时，发现删除后直接进入安全检查与回收站流程，无需等待下次调度。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if page == .advanced {
                HStack {
                    Button("核对完整照片索引（保留校验值）") {sync.issueControl(.init(command:.audit),model:model)}.disabled(readUnavailable)
                    Button("只读核验未关联原因") {var request = ImmiBridgeControlRequest(command:.diagnoseMatches);request.limit = 1000;sync.issueControl(request,model:model)}.disabled(unavailable || !model.immichIsConnected)
                }
                        if !sync.matchDiagnostics.isEmpty {
                            DisclosureGroup("上次照片核验结果（已检查 \(sync.matchDiagnostics.count) / \(sync.matchDiagnosticTotal) 张）") {
                                ScrollView {
                                    LazyVStack(alignment:.leading,spacing:8) {
                                        ForEach(sync.matchDiagnostics,id:\.sourceID) { row in
                                            let line = [row.filename, UIStrings.display(row.explanation)].joined(separator:": ")
                                            Text(line)
                                                .font(.caption).textSelection(.enabled)
                                            if let photoDetails = row.photoDetails {
                                                Text(photoDetails).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                            }
                                        }
                                    }
                                }.frame(maxHeight:180)
                            }
                        }
                if let catalog = sync.state.catalog {
                    DisclosureGroup("已关联资源与删除管理范围",isExpanded:$reviewListExpanded) {
                        let pending = catalog.mappings
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:8) {
                                ForEach(pending) { mapping in
                                    let management = mapping.keptByUser ? "已保留，不自动删除" : mapping.managed ? "已自动纳入管理" : "等待校验纳入管理"
                                    let summary = (mapping.originalFilename ?? "文件名未记录") + " · " + mapping.role + " · " + UIStrings.display(management)
                                    Text(summary).font(.caption)
                                    let identity = [mapping.sourceID,mapping.remoteID].joined(separator:" → ")
                                    Text(identity).font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                        }.frame(maxHeight:160)
                        Text("共 \(pending.count) 项；可滚动查看全部项目，也可导出全部映射核对。").font(.caption)
                        Text("可靠关联后自动纳入管理，不会仅因关联成功就删除。只有开启删除开关、取得源照片删除证据并通过全部安全检查，才会移入 Immich 回收站。明确保留的资源不会重新纳入。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("导出全部映射（不含凭据）") { sync.exportMappings() }
                    }
                    Text("基线 \(catalog.baselineCount) 张；当前 \(catalog.currentIDs.count) 张；资源映射 \(catalog.mappings.count) 项，其中已纳入管理 \(catalog.mappings.filter(\.managed).count) 项；尚无映射的源照片 \(catalog.currentIDs.subtracting(Set(catalog.mappings.map(\.sourceID))).count) 张。")
                        .font(.caption)
                    if !catalog.conflicts.isEmpty {
                        DisclosureGroup("\(catalog.conflicts.count) 项资源暂不自动处理（查看原因）") {
                            ScrollView {
                                LazyVStack(alignment:.leading,spacing:8) {
                                    ForEach(catalog.conflicts,id:\.self) { id in
                                        let mappings = catalog.mappings.filter {$0.remoteID == id}
                                        let missingVideo = mappings.contains { mapping in
                                            guard let linked = mapping.livePhotoVideoID else {return false}
                                            return !catalog.mappings.contains {$0.remoteID == linked && $0.role == "pairedVideo"}
                                        }
                                        let filename = mappings.first?.originalFilename ?? UIStrings.display("文件名未记录")
                                        let reason = UIStrings.display(missingVideo ? "Live Photo 视频配对尚未关联完整；配对完成前不自动删除。" : "安全冲突，需要重新核验；暂不自动删除。")
                                        Text([filename,reason].joined(separator:": "))
                                            .font(.caption).foregroundStyle(.orange)
                                        Text(UIStrings.display(id)).font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                                    }
                                }
                            }.frame(maxHeight:180)
                        }
                        Button("保留冲突资产并退出管理") { reviewedConflicts = Set(catalog.conflicts); reviewedToken = sync.reviewToken(Array(reviewedConflicts)); confirmation = "keep" }.disabled(unavailable)
                    }
                }
                }
                if page == .deletion {
                if let catalog = sync.state.catalog, let missing = catalog.missingRemoteAssets, !missing.isEmpty {
                    GroupBox("远端无法访问的历史资源（已停删）") {
                        VStack(alignment:.leading,spacing:8) {
                            Text("这些资源此前已由本工具移入回收站，现无法访问；可能已清理，也可能是读取权限变化。请先核实账号和权限；只有你确认这些资源无需再自动处理时才归档。归档保留映射和历史，不解除停删。")
                                .font(.caption)
                            ScrollView {LazyVStack(alignment:.leading) {
                                ForEach(missing) {row in
                                    let filename = catalog.mappings.first {$0.remoteID == row.remoteID}?.originalFilename ?? "文件名未记录"
                                    let identity = [filename,row.remoteID].joined(separator:" · ")
                                    VStack(alignment:.leading,spacing:2) {
                                        Text(identity).font(.caption).textSelection(.enabled)
                                        if row.accessAmbiguous == true {
                                            Text(UIStrings.display("无法区分已清理或读取权限变化")).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }}.frame(maxHeight:160)
                            Button("核验并归档这些历史资源…") {
                                reviewedToken = sync.reviewToken(missing.map(\.id));confirmation = "archiveMissing"
                            }.disabled(readUnavailable || TestEnvironmentBoundary.productionReadOnly)
                        }.padding(8)
                    }
                }
                if let count = sync.state.catalog?.archivedRemoteAssets?.count, count > 0 {
                    Text("已归档 \(count) 项远端无法访问的历史资源；映射和操作历史保留，已退出自动处理。").font(.caption).foregroundStyle(.secondary)
                }
                if let reason = sync.displayPauseReason {
                    Text(UIStrings.display("暂停原因：" + reason)).foregroundStyle(.red)
                    if !TestEnvironmentBoundary.productionReadOnly {
                        Button("检查并继续删除…") { confirmation = "resume" }
                            .disabled(readUnavailable || sync.state.plan?.reasons.isEmpty == false || sync.state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }))
                            .help("重新核验账号、照片库、回收站和删除数量。检查通过后开启删除与恢复；大量删除须审核具体清单，结果不明的请求须先核验。")
                        Text("继续前会重新检查；大量删除请审核下方清单，结果不明请先核验。不会清空关联进度或累计限额。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                latestFailureSection
                if let plan = sync.state.plan {
                    Text("待恢复：\(plan.restoreTargets.count) 个远端资源；待移入回收站：\(plan.sourceCount) 张逻辑照片 / \(plan.targets.count) 个远端资源。比例 \(Double(plan.sourceCount) / Double(max(1, plan.baselineCount)), format: .percent)。到期：\(plan.expiresAt.formatted())。")
                    if !plan.reasons.isEmpty { Text(UIStrings.display(plan.reasons.joined(separator: "；"))).foregroundStyle(.orange) }
                    if let count = plan.windowSourceCount {
                        Text("最近 \(plan.limits.windowSeconds / 60, specifier: "%.6g") 分钟已观察/计划删除 \(count) 张，占健康基线 \(plan.effectiveBaselineCount ?? plan.baselineCount) 张的 \(Double(count) / Double(max(1, plan.effectiveBaselineCount ?? plan.baselineCount)) * 100, specifier: "%.6g")%。")
                            .font(.caption)
                    }
                    if let count = plan.daySourceCount {
                        Text("最近 24 小时已观察/计划删除 \(count) 张，占健康基线 \(plan.effectiveBaselineCount ?? plan.baselineCount) 张的 \(Double(count) / Double(max(1, plan.effectiveBaselineCount ?? plan.baselineCount)) * 100, specifier: "%.6g")%。")
                            .font(.caption)
                    }
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(plan.targets + plan.restoreTargets, id: \.remoteID) { target in
                                VStack(alignment: .leading) {
                                    Text(UIStrings.display(plan.restoreTargets.contains(target) ? "恢复：" : "移入回收站：") + (sync.state.catalog?.mappings.first(where: { $0.remoteID == target.remoteID })?.originalFilename ?? "文件名未记录，请核对标识"))
                                    Text("Photos: \(target.sourceIDs.joined(separator: ", ")) → Immich: \(target.remoteID)")
                                }
                                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }.frame(maxHeight: 120)
                    HStack {
                        Button("审核并执行这份清单…") { reviewedPlan = plan; confirmation = "apply" }
                            .disabled(unavailable || !sync.state.enabled || Date() >= plan.expiresAt)
                        Button("作废预览，保留进度") { confirmation = "cancel" }.disabled(unavailable)
                    }
                }
                if !sync.state.operations.isEmpty {
                    DisclosureGroup("操作记录（最近 20 项，共 \(sync.state.operations.count) 项）") {
                        ForEach(Array(sync.state.operations.suffix(20).enumerated()), id: \.offset) { _, operation in
                            Text("\(operation.requestedAt.formatted()) · \(operation.status.rawValue) · \(operation.target.remoteID)")
                                .font(.caption).textSelection(.enabled)
                        }
                    }
                }
                if sync.state.pausedReason != nil && sync.state.plan == nil &&
                   sync.state.pausedReason != DeletionSafetyError.photoAuthorizationRevoked.localizedDescription {
                    Button("作废旧预览，保留关联进度") { confirmation = "cancel" }.disabled(unavailable)
                }
                if sync.state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) {
                    Button("核验结果不明的请求（不重发）") {
                        sync.issueControl(ImmiBridgeControlRequest(command:.reconcile), model:model)
                    }.disabled(unavailable)
                }
                }
                if page == .advanced {
                DisclosureGroup("CLI 操作") {
                    if let endpoint = sync.controlEndpointFile {
                        let command = "immibridge status --json --endpoint-file '" + endpoint.replacingOccurrences(of:"'",with:"'\\''") + "'"
                        Text(command).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                        Button("复制 CLI 状态命令") { NSPasteboard.general.clearContents();NSPasteboard.general.setString(command,forType:.string) }
                        Text("CLI 与当前窗口共用引擎；停止或重启不会清除安全保护。").font(.caption).foregroundStyle(.secondary)
                    } else { Text("CLI 控制入口尚未就绪，请查看日志。").font(.caption) }
                }
                }
                HStack {
                    Text(UIStrings.display(sync.message)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !TestEnvironmentBoundary.productionReadOnly {Button("立即停止删除") { sync.stop(reason:"用户点击立即停止删除") }.tint(.red)}
                }
                Text("读取未缓存的原片可能触发 iCloud 下载以计算校验值；已有缓存会复用，不上传或删除。回收站不是永久备份。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(12)
        }
        .onAppear {
            settingsDraft.reload(sync.state.deletionSettings ?? ForwardDeletionSettings())
            sync.bindAutomatic(to: model)
        }
        .onChange(of:sync.state.deletionSettings) { settingsDraft.receive($0 ?? ForwardDeletionSettings()) }
        .alert("确认操作", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } })) {
            Button("取消", role: .cancel) { confirmation = nil }
            Button(UIStrings.display(confirmationActionTitle)) {
                let action = confirmation; confirmation = nil
                let plan = reviewedPlan
                var request = ImmiBridgeControlRequest(command:.status)
                request.confirm = true
                switch action {
                case "enroll": request.command = .enroll
                case "rebaseline": request.command = .rebaseline
                case "keep": request.command = .keepConflicts; request.reviewToken = reviewedToken
                case "cancel": request.command = .cancelPlan
                case "resume": request.command = .deletionResume
                case "archiveMissing": request.command = .archiveMissingRemotes;request.reviewToken = reviewedToken
                case "apply":
                    request.command = .apply; request.planID = plan?.id; request.fingerprint = plan?.fingerprint
                default: return
                }
                sync.issueControl(request, model:model)
            }
        } message: {
            Text(UIStrings.display(confirmation == "archiveMissing" ? "确认已核实清单并决定不再自动处理这些历史资源。程序会复查仍无法访问；不会把权限错误当成源照片删除证据，不修改远端，也不解除安全暂停。" : confirmation == "resume" ? "重新核验当前账号、照片库与回收站配置，并生成最新删除清单。检查正常后开启自动删除与恢复，后台可能执行已纳入管理的资源；大量删除仍需审核具体清单，任何异常继续停删。Mac 上传保持当前设置。" : confirmation == "apply" ? "批准已展示的 \(reviewedPlan?.sourceCount ?? 0) 张逻辑照片 / \(reviewedPlan?.targets.count ?? 0) 个远端资源进入回收站，并恢复 \(reviewedPlan?.restoreTargets.count ?? 0) 个资源。清单变化或任何检查异常都会停止。" : confirmation == "enroll" ? "读取当前已授权的系统照片库建立基线。此操作不修改照片，也不启用删除。" : confirmation == "rebaseline" ? "这不是版本升级操作。会归档旧映射、重新计算校验值并匹配；旧操作历史和累计限额保留。只有更换图库或历史失效时才使用。" : confirmation == "cancel" ? (sync.state.pausedReason == DeletionSafetyError.photoAuthorizationRevoked.localizedDescription ? "只作废这份预览。照片权限停删仍保留；恢复完整权限后，请检查并继续删除。" : "只作废这份预览，保留安全暂停、关联进度、累计限额和未确认请求。继续删除请使用“检查并继续删除”；结果不明须先核验。") : "保留冲突资产，今后不再由此映射自动删除。"))
        }
    }
}

private struct AssociationProgressBarStyle:ProgressViewStyle {
    let progress: ForwardIndexProgress
    func makeBody(configuration:Configuration) -> some View {
        let fraction = progress.fractionComplete
        let percentage = progress.percentageText
        return GeometryReader {geometry in
            ZStack {
                RoundedRectangle(cornerRadius:7).fill(Color.white.opacity(0.13))
                HStack(spacing:0) {
                    RoundedRectangle(cornerRadius:7).fill(Color.blue.opacity(0.85)).frame(width:geometry.size.width * fraction)
                    Spacer(minLength:0)
                }
                Text(UIStrings.display(percentage)).font(.system(.caption,design:.rounded).weight(.bold)).foregroundStyle(.white)
            }
        }.accessibilityLabel("关联进度").accessibilityValue(percentage)
    }
}
