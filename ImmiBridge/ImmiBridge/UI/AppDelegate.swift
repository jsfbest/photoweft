import AppKit
import Combine
#if !IMMIBRIDGE_READ_ONLY && !IMMIBRIDGE_FORMAL
import Sparkle
#endif
import SwiftUI
import UserNotifications

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    let model: PhotoBackupViewModel
    let scheduler: BackupScheduler
    private let instanceLease: ImmiBridgeInstanceLease
    #if !IMMIBRIDGE_READ_ONLY && !IMMIBRIDGE_FORMAL
    private let updaterController = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    #endif

    private var controlServer: ImmiBridgeLocalServer?
    private var statusSubscriptions = Set<AnyCancellable>()
    private var statusItem: NSStatusItem?
    private let statusMenu = NSMenu()

    /// Strongly retained so "Open Main Window" still works after the window is closed.
    /// SwiftUI releases WindowGroup windows on close by default, which is why reopening
    /// used to fall through to building a brand new window.
    private var mainWindow: NSWindow?

    override init() {
        let directory = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("ImmiBridgeSafety",isDirectory:true)
        do { instanceLease = try ImmiBridgeInstanceLease(directory:directory) }
        catch {
            // No model, Keychain or state writer is constructed on a duplicate launch.
            if let bundle = Bundle.main.bundleIdentifier {
                NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first(where:{$0.processIdentifier != getpid()})?.activate(options:.activateAllWindows)
            }
            FileHandle.standardError.write(Data("已有实例运行或状态目录不安全；未打开同步状态写入器。\n".utf8))
            exit(0)
        }
        model = PhotoBackupViewModel();scheduler = BackupScheduler()
        super.init()
    }

    /// Menu-bar agent mode: keep running with no Dock icon.
    ///
    /// Defaults to **false**. Defaulting to true would make the Dock icon vanish for
    /// everyone on upgrade, which is a surprising thing for an update to do to you.
    static var hideDockIcon: Bool {
        get { UserDefaults.standard.bool(forKey: "hideDockIcon") }
        set {
            UserDefaults.standard.set(newValue, forKey: "hideDockIcon")
            NotificationCenter.default.post(name: .hideDockIconPreferenceChanged, object: nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Request notification permissions
        NotificationManager.shared.requestAuthorization()

        // Register for power/wake notifications
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        // Register for window close notifications to hide from dock when all windows close
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidClose),
            name: NSWindow.willCloseNotification,
            object: nil
        )

        // Track which window is the real main window so we can re-show that instance
        // rather than constructing a replacement.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hideDockPreferenceChanged),
            name: .hideDockIconPreferenceChanged,
            object: nil
        )

        NotificationCenter.default.addObserver(self,selector:#selector(languageChanged),name:Notification.Name("PhotoWeftLanguageChanged"),object:nil)
        setupStatusItem()
        startLocalControl()
        Publishers.Merge3(model.objectWillChange, model.deletionSync.objectWillChange, scheduler.objectWillChange)
            .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.rebuildStatusMenu() }
            }
            .store(in: &statusSubscriptions)
        applyActivationPolicy(forMainWindowVisible: hasVisibleMainWindow())
    }

    private func startLocalControl() {
        let root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("ImmiBridgeSafety",isDirectory:true)
        let endpoint = root.appendingPathComponent("control-endpoint.json")
        let socket = FileManager.default.temporaryDirectory.appendingPathComponent("ib-" + String(UUID().uuidString.prefix(8)) + ".sock")
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) { [weak self] request in
            guard let self else { return ImmiBridgeControlResponse(requestID:request.id,ok:false,code:"stopping",message:"程序正在退出。") }
            return await self.model.deletionSync.dispatchControl(request,model:self.model,endpoint:endpoint.path)
        }
        do {
            try server.start(); controlServer = server
            model.deletionSync.publishControlEndpoint(endpoint.path)
        } catch {
            model.deletionSync.recordActivity("CLI 控制入口启动失败，请检查是否已有实例运行。")
        }
    }

    func applicationWillTerminate(_ notification: Notification) { controlServer?.stop() }

    /// Dock icon click when the Dock icon is showing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openMainWindow() }
        return true
    }

    // MARK: - Window identification

    /// A window we would consider "the app's main window".
    ///
    /// The `NSStatusBarWindow` backing the menu bar item is visible and is **not** an
    /// `NSPanel`, so a plain `!($0 is NSPanel)` test matches it. That was the bug: with the
    /// real window closed, "Open Main Window" would find the status bar window, order it
    /// front, and return — so nothing appeared to happen.
    private func isEligibleMainWindow(_ window: NSWindow) -> Bool {
        if window is NSPanel { return false }
        if String(describing: type(of: window)).contains("StatusBar") { return false }
        // SwiftUI's menu bar extra and other helper windows carry no title bar.
        if !window.styleMask.contains(.titled) { return false }
        return true
    }

    private func hasVisibleMainWindow() -> Bool {
        NSApp.windows.contains { isEligibleMainWindow($0) && $0.isVisible && !$0.isMiniaturized }
    }

    private func applyActivationPolicy(forMainWindowVisible visible: Bool) {
        // Only drop to accessory when the user actually asked for agent mode.
        let policy: NSApplication.ActivationPolicy = (visible || !Self.hideDockIcon) ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    @objc private func hideDockPreferenceChanged() {
        applyActivationPolicy(forMainWindowVisible: hasVisibleMainWindow())
        rebuildStatusMenu()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isEligibleMainWindow(window) else { return }
        if mainWindow !== window {
            mainWindow = window
            // Keep the instance alive across close so we can re-show it.
            window.isReleasedWhenClosed = false
        }
        applyActivationPolicy(forMainWindowVisible: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running so scheduled backups can continue; the menu bar item can reopen the window.
        return false
    }

    @objc private func handleWake() {
        // Notify scheduler to check for missed backups
        NotificationCenter.default.post(name: .systemDidWake, object: nil)
    }

    @objc private func windowDidClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isEligibleMainWindow(window) else { return }
        Task { @MainActor in
            // Let the window finish closing before asking what is still on screen.
            try? await Task.sleep(nanoseconds: 100_000_000)
            applyActivationPolicy(forMainWindowVisible: hasVisibleMainWindow())
        }
    }

    @objc private func languageChanged() {rebuildStatusMenu()}

    private func setupStatusItem() {
        statusMenu.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = statusImage()
        item.menu = statusMenu
        statusItem = item

        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        statusMenu.removeAllItems()

        let titleItem = NSMenuItem(title: statusTitle(), action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        statusMenu.addItem(titleItem)
        let detail = NSMenuItem(title: UIStrings.display(runtimeSummary().detail), action: nil, keyEquivalent: "")
        detail.isEnabled = false
        statusMenu.addItem(detail)
        if model.isRunning {
            let progress = NSMenuItem(title: UIStrings.display("进度 \(Int(model.progressValue))/\(Int(model.progressTotal)) · 上传 \(model.uploadedCount) · 错误 \(model.errorCount)"), action: nil, keyEquivalent: "")
            progress.isEnabled = false
            statusMenu.addItem(progress)
        }
        if let last = model.lastSuccessfulUploadAt {
            let completed = NSMenuItem(title: "最近上传任务成功：" + last.formatted(), action: nil, keyEquivalent: "")
            completed.isEnabled = false
            statusMenu.addItem(completed)
        }
        if TestEnvironmentBoundary.productionReadOnly {
            let pause = NSMenuItem(title:UIStrings.display("暂停后台关联（保留进度）"),action:#selector(pauseMatching),keyEquivalent:"")
            pause.isEnabled = model.deletionSync.state.effectiveServiceMode == .running;statusMenu.addItem(pause)
        } else {statusMenu.addItem(NSMenuItem(title:UIStrings.display("立即停止删除"),action:#selector(stopDeletion),keyEquivalent:""))}
        statusMenu.addItem(NSMenuItem.separator())

        statusMenu.addItem(NSMenuItem(
            title: UIStrings.display("打开状态窗口"),
            action: #selector(openMainWindow),
            keyEquivalent: "o"
        ))


        let dockItem = NSMenuItem(
            title: UIStrings.display("隐藏 Dock 图标（保留菜单栏）"),
            action: #selector(toggleHideDockIcon),
            keyEquivalent: ""
        )
        dockItem.state = Self.hideDockIcon ? .on : .off
        statusMenu.addItem(dockItem)

        let checkItem = NSMenuItem(title: UIStrings.display("立即继续关联"), action: #selector(runBackupNow), keyEquivalent: "r")
        checkItem.isEnabled = !model.deletionSync.busy && !model.isRunning && model.photosIsConnected && model.immichIsConnected && model.deletionSync.state.catalog != nil && model.deletionSync.state.effectiveServiceMode == .running
        statusMenu.addItem(checkItem)

        statusMenu.addItem(NSMenuItem.separator())
        statusMenu.addItem(NSMenuItem(title: UIStrings.display("退出 PhotoWeft（结束后台任务）"), action: #selector(quitApp), keyEquivalent: "q"))

        statusItem?.button?.image = statusImage()
        statusItem?.button?.title = " " + runtimeSummary().badge
        statusItem?.button?.toolTip = statusTitle() + "\n" + UIStrings.display(runtimeSummary().detail)
    }

    private func runtimeSummary() -> SyncRuntimeStatus {
        SyncRuntimeStatus(storageAvailable: model.deletionSync.safetyReady,
          pauseReason: model.deletionSync.displayPauseReason,
          uploadRunning: model.isRunning, uploadPaused: model.isPaused,
          deletionRunning: model.deletionSync.busy, deletionActivity: model.deletionSync.activity,
          errorCount: model.errorCount, conflictCount: model.deletionSync.state.catalog?.conflicts.count ?? 0,
          uploadScheduled: scheduler.isEnabled && model.macUploadEnabled, deletionEnabled: model.deletionSync.state.enabled, matchingEnabled: model.deletionSync.state.catalog?.matching?.enabled == true, serviceMode: model.deletionSync.state.effectiveServiceMode, uncertainCount: model.deletionSync.state.operations.filter { $0.status == .requested || $0.status == .restoreRequested }.count, matchingOnly:TestEnvironmentBoundary.productionReadOnly, initialIndexPending:model.deletionSync.state.catalog?.matching?.initialBuildCompletedAt == nil,photoAccessAvailable:model.photosIsConnected)
    }

    private func statusTitle() -> String { "PhotoWeft — " + UIStrings.display(runtimeSummary().title) }

    private func statusImage() -> NSImage? {
        let summary = runtimeSummary()
        let image = NSImage(systemSymbolName: summary.symbol, accessibilityDescription: summary.title)
        image?.isTemplate = true
        return image
    }

    @objc private func stopDeletion() { model.deletionSync.stop(reason:"用户点击状态菜单立即停止删除") }

    @objc func openMainWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // Prefer the window we retained; fall back to any eligible one. Both filters skip
        // the status bar window, which is neither a panel nor titled.
        if let existing = mainWindow
            ?? NSApp.windows.first(where: { isEligibleMainWindow($0) && $0.isVisible })
            ?? NSApp.windows.first(where: { isEligibleMainWindow($0) })
        {
            existing.makeKeyAndOrderFront(nil)
            mainWindow = existing
            existing.isReleasedWhenClosed = false
            return
        }

        // If the user closed the last SwiftUI window, create a new one.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "PhotoWeft"
        window.center()
        window.contentViewController = NSHostingController(
            rootView: MainRootView()
                .environmentObject(model)
                .environmentObject(scheduler)
        )
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        mainWindow = window
    }

    @objc private func toggleHideDockIcon() {
        Self.hideDockIcon.toggle()
    }

    @objc private func runBackupNow() {
        model.deletionSync.issueControl(ImmiBridgeControlRequest(command:.check),model:model)
        rebuildStatusMenu()
    }

    @objc private func pauseBackup() {
        model.pause()
        rebuildStatusMenu()
    }

    @objc private func resumeBackup() {
        model.resume()
        rebuildStatusMenu()
    }

    @objc private func stopBackup() {
        model.cancel()
        rebuildStatusMenu()
    }

    @objc private func pauseMatching() {model.deletionSync.requestServiceMode(.paused)}

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc func checkForUpdates() {
        // The safety fork must never install an upstream build over its safety state.
        return
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }
}

extension Notification.Name {
    static let systemDidWake = Notification.Name("systemDidWake")
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        model.deletionSync.refreshAndRecheckPrerequisites()
        rebuildStatusMenu()
    }
}
