#if IMMIBRIDGE_GUI_PREVIEW
import SwiftUI
import Combine
import UserNotifications
import AppKit

/// Compiled only for visual/interaction review. No production AppDelegate is instantiated.
@MainActor final class IsolatedPreviewHost: ObservableObject {
    let root: URL
    let model: PhotoBackupViewModel
    let scheduler: BackupScheduler
    private var server: ImmiBridgeLocalServer?
    private let suite: String
    @Published var notificationTestStatus = "系统通知尚未测试"

    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-preview-" + String(UUID().uuidString.prefix(8)),isDirectory:true)
        suite = "immibridge-preview-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        let stateURL = root.appendingPathComponent("safety.json")
        let store = try! DeletionSafetyFileStore(url:stateURL)
        var state = try! store.load()
        let scope = DeletionScope(server:"http://127.0.0.1:32490/api",ownerID:"preview-only",libraryID:"preview-library")
        let signatures = Dictionary(uniqueKeysWithValues:(0..<2000).map {("DEMO-\($0)","v1")})
        var matching = ForwardMatchingState()
        matching.indexedSignatures = signatures;matching.observedSignatures = signatures
        matching.lastCompletedAt = Date()
        var catalog = ForwardSyncCatalog(scope:scope,baselineCount:2000,token:Data([1]),currentIDs:Set(signatures.keys),lastHealthyAt:Date())
        catalog.matching = matching
        let names = ["Seaside.heic","Family.mov","Live Photo.heic","Mountain.heic"]
        for i in 0..<2000 {
            catalog.mappings.append(ForwardResourceMapping(sourceID:"DEMO-\(i)",role:i == 1 ? "video":"original",
              remoteID:String(format:"00000000-0000-4000-8000-%012d",i+1),checksum:String(format:"%040x",i+1),
              livePhotoVideoID:nil,managed:true,originalFilename:names[i % names.count]))
        }
        catalog.matching?.fingerprints = catalog.mappings.map {ForwardResourceFingerprint(sourceID:$0.sourceID,role:$0.role,checksum:$0.checksum,originalFilename:$0.originalFilename)}
        state.scope = scope;state.catalog = catalog;state.deletionSettings = ForwardDeletionSettings()
        let scenario = ProcessInfo.processInfo.arguments.contains("--paused") ? "paused" : "normal"
        if scenario == "paused" {
            let targets = catalog.mappings.prefix(25).map {DeletionTarget(sourceIDs:[$0.sourceID],remoteID:$0.remoteID,checksum:$0.checksum)}
            let reasons = ["短时间累计删除数量或比例超限"]
            catalog.currentIDs.subtract(targets.flatMap(\.sourceIDs))
            catalog.knownDeletedIDs = Set(targets.flatMap(\.sourceIDs))
            catalog.deletionEvents = catalog.knownDeletedIDs.map {ForwardSourceDeletionEvent(sourceID:$0,observedAt:Date())}
            catalog.matching?.observedSignatures = signatures.filter {catalog.currentIDs.contains($0.key)}
            state.catalog = catalog
            state.pausedReason = reasons[0]
            var limits = try! ForwardDeletionSettings().limits()
            limits.planLifetime = 300
            state.plan = DeletionPlan(id:UUID(),scope:scope,createdAt:Date(),expiresAt:Date().addingTimeInterval(300),baselineCount:2000,currentCount:1975,
              targets:targets,limits:limits,reasons:reasons,windowSourceCount:25,effectiveBaselineCount:2000)
        }
        state.revision += 1;try! store.save(state,expectedRevision:0)
        let sync = ForwardSyncViewModel(stateURL:stateURL,executionAllowed:false,observePhotoChanges:false)
        model = PhotoBackupViewModel(defaults:defaults,deletionSync:sync,loadCredentials:false,initializePhotos:false,
          executionAllowed:false,stateDirectory:root.appendingPathComponent("legacy",isDirectory:true))
        model.immichServerURL = "http://127.0.0.1:32490"
        model.immichApiKey = "preview-synthetic-never-sent"
        model.configureSyntheticPreviewConnections()
        scheduler = BackupScheduler(defaults:defaults)
        model.recordServiceEvent("隔离预览：合成数据，不访问 Photos、Keychain 或 Immich。")
        let endpoint = root.appendingPathComponent("control-endpoint.json")
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("ib-pv-" + String(UUID().uuidString.prefix(8)) + ".sock")
        let target = model
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) { request in
            await target.deletionSync.dispatchControl(request,model:target,endpoint:endpoint.path)
        }
        do {try server.start();self.server = server;sync.publishControlEndpoint(endpoint.path)}
        catch {sync.recordActivity("预览 CLI 入口不可用。")}
        if ProcessInfo.processInfo.arguments.contains("--capture-preview") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds:700_000_000)
                self?.capturePreview()
            }
        }
    }

    func testSafetyNotification() async {
        let center = UNUserNotificationCenter.current()
        do {
            guard try await center.requestAuthorization(options:[.alert,.sound]) else {
                notificationTestStatus = "系统通知未授权，未发送测试。";return
            }
            let manager = NotificationManager.shared
            for _ in 0..<20 where manager.authorizationStatus != .authorized {
                manager.checkAuthorizationStatus();try await Task.sleep(nanoseconds:50_000_000)
            }
            center.removeDeliveredNotifications(withIdentifiers:["sync-safety-pause"])
            notificationTestStatus = "3 秒后发送合成停删通知；不访问真实照片。"
            try await Task.sleep(nanoseconds:3_000_000_000)
            let accepted = manager.sendSyncSafetyPause(message:"隔离验收：合成停删警报，不涉及正式图库。")
            try await Task.sleep(nanoseconds:1_000_000_000)
            let delivered = await center.deliveredNotifications().contains {$0.request.identifier == "sync-safety-pause"}
            notificationTestStatus = delivered ? "系统已交付合成停删通知。":"尚未确认系统交付通知。"
            try JSONSerialization.data(withJSONObject:["authorized":true,"accepted":accepted,"delivered":delivered]).write(to:root.appendingPathComponent("notification-test.json"),options:.atomic)
        } catch {notificationTestStatus = "系统通知测试失败，未改变同步状态。"}
    }

    func cleanup() {
        server?.stop()
        UserDefaults.standard.removePersistentDomain(forName:suite)
        try? FileManager.default.removeItem(at:root)
    }
    func capturePreview() {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of:"--preview-language"),
           arguments.indices.contains(index + 1) {
            UserDefaults.standard.set(arguments[index + 1], forKey:"interfaceLanguage")
        }
        let requestedPage: String? = if let index = arguments.firstIndex(of:"--preview-page"),
                                       arguments.indices.contains(index + 1) {
            arguments[index + 1]
        } else {
            UserDefaults.standard.string(forKey:"previewPage")
        }
        let page = requestedPage.flatMap(WorkspacePage.init(rawValue:)) ?? .overview
        let view = NSHostingView(rootView:ContentView(initialPage:page).environmentObject(model).environmentObject(scheduler))
        let bounds = NSRect(x:0,y:0,width:1100,height:820)
        let window = NSWindow(contentRect:bounds,styleMask:[.titled,.resizable],backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:.darkAqua);view.appearance = NSAppearance(named:.darkAqua)
        window.contentView = view;view.frame = bounds;window.title = "PhotoWeft synthetic UI check"
        window.center();window.makeKeyAndOrderFront(nil);view.layoutSubtreeIfNeeded()
        Task { @MainActor [weak self] in
            guard let self else {return}
            try? await Task.sleep(nanoseconds:500_000_000)
            self.model.configureSyntheticPreviewConnections()
            try? await Task.sleep(nanoseconds:300_000_000)
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds) else {return}
            view.cacheDisplay(in:view.bounds,to:bitmap)
            if let data = bitmap.representation(using:.png,properties:[:]) {
                try? data.write(to:self.root.appendingPathComponent("ui-preview.png"))
            }
            withExtendedLifetime(window) {}
        }
    }
    deinit { server?.stop() }
}

@main struct IsolatedPreviewApp: App {
    @StateObject private var host = IsolatedPreviewHost()
    var body: some Scene {
        WindowGroup("PhotoWeft 隔离预览") {
            VStack(spacing:0) {
                Text("隔离预览 · 合成数据 · 不访问照片、Keychain 或服务器")
                    .font(.caption.weight(.semibold)).padding(8).frame(maxWidth:.infinity).background(Color.orange.opacity(0.2))
                HStack {
                    Button("测试系统停删通知（合成）") {Task {await host.testSafetyNotification()}}
                    Text(UIStrings.display(host.notificationTestStatus)).font(.caption)
                }.padding(6)
                ContentView().environmentObject(host.model).environmentObject(host.scheduler)
            }
            .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in host.cleanup() }
        }
        .defaultSize(width:1100,height:920)
        .windowStyle(.hiddenTitleBar)
    }
}
#endif
