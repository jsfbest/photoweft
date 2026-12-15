import SwiftUI

#if !IMMIBRIDGE_GUI_PREVIEW
@main
struct PhotoBackupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            MainRootView()
                .environmentObject(appDelegate.model)
                .environmentObject(appDelegate.scheduler)
        }
        .windowStyle(.hiddenTitleBar)
        #if IMMIBRIDGE_READ_ONLY
        .defaultSize(width:1100,height:900)
        #endif
        .commands {
            CommandGroup(after: .appInfo) {
                Text("开发版请手动安装更新（不会自动替换当前版本）")
            }
        }
    }
}

#endif

#if canImport(XCTest)
struct MainRootView: View {
    var body: some View { EmptyView() }
}
#else
struct MainRootView: View {
    @EnvironmentObject private var model: PhotoBackupViewModel
    @EnvironmentObject private var scheduler: BackupScheduler

    var body: some View {
        ContentView()
            .environmentObject(model)
            .environmentObject(scheduler)
    }
}
#endif
