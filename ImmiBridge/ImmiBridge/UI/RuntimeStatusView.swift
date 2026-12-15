import SwiftUI

struct RuntimeStatusView: View {
    @EnvironmentObject private var model: PhotoBackupViewModel
    @EnvironmentObject private var scheduler: BackupScheduler
    @ObservedObject var sync: ForwardSyncViewModel
    var compact = false
    @Environment(\.locale) private var interfaceLocale

    private var summary: SyncRuntimeStatus {
        SyncRuntimeStatus(storageAvailable: sync.safetyReady, pauseReason: sync.displayPauseReason,
          uploadRunning: model.isRunning, uploadPaused: model.isPaused,
          deletionRunning: sync.busy, deletionActivity: sync.activity,
          errorCount: model.errorCount, conflictCount: sync.state.catalog?.conflicts.count ?? 0,
          uploadScheduled: scheduler.isEnabled && model.macUploadEnabled, deletionEnabled: sync.state.enabled, matchingEnabled: sync.state.catalog?.matching?.enabled == true, serviceMode: sync.state.effectiveServiceMode, uncertainCount: sync.state.operations.filter { $0.status == .requested || $0.status == .restoreRequested }.count, matchingOnly:TestEnvironmentBoundary.productionReadOnly, initialIndexPending:sync.state.catalog?.matching?.initialBuildCompletedAt == nil,photoAccessAvailable:model.photosIsConnected)
    }

    var body: some View {
        let _ = interfaceLocale
        GroupBox("运行状态") {
            VStack(alignment: .leading, spacing: 12) {
                Label(UIStrings.display(summary.title), systemImage: summary.symbol).font(.title2.weight(.semibold))
                    .foregroundStyle(summary.phase == .matchingPaused || summary.phase == .protectionPaused || summary.phase == .attention ? Color.orange : Color.primary)
                Text(UIStrings.display(summary.detail)).foregroundStyle(.secondary)
                if compact {
                    HStack {
                        Text(UIStrings.display("服务：" + sync.state.effectiveServiceMode.displayName))
                        Spacer()
                        Button("刷新状态") {sync.refreshAndRecheckPrerequisites()}
                        Menu("Service controls") {
                            Button("启动 / 继续后台任务") {sync.requestServiceMode(.running)}.disabled(sync.state.effectiveServiceMode == .running)
                            Button("暂停后台任务") {sync.requestServiceMode(.paused)}
                            Button("停止后台任务") {sync.requestServiceMode(.stopped)}
                            Button("重启后台服务") {sync.requestRestart()}
                        }
                    }
                    HStack(spacing:24) {
                        Text(UIStrings.display("自动关联：" + (sync.state.catalog?.matching?.enabled == true ? "已启用":"关闭")))
                        Text(UIStrings.display("自动删除：" + (sync.state.enabled ? "已启用，受安全保护约束":"关闭")))
                        Text(UIStrings.display(model.macUploadEnabled ? "Mac upload enabled":"Mac upload off"))
                    }.font(.caption).foregroundStyle(.secondary)
                } else {
                HStack {
                    Text(UIStrings.display("服务：" + sync.state.effectiveServiceMode.displayName)).font(.caption)
                    Button("刷新状态") {sync.refreshAndRecheckPrerequisites()}
                        .help("刷新权限和本机任务状态；已恢复的只读关联暂停会先重新核验，再继续。不会解除删除保护。")
                    Button("启动 / 继续后台任务") { sync.requestServiceMode(.running) }.disabled(sync.busy || sync.state.effectiveServiceMode == .running)
                    Button("暂停后台任务") { sync.requestServiceMode(.paused) }.disabled(sync.state.effectiveServiceMode != .running)
                    Button("停止后台任务") { sync.requestServiceMode(.stopped) }.disabled(sync.state.effectiveServiceMode == .stopped)
                    Button("重启后台服务") { sync.requestRestart() }
                }
                Text("暂停/停止会取消未完成批次，保留已保存进度；继续/重启不会清除安全暂停。关闭窗口后仍在菜单栏运行，退出 App 才结束进程。")
                    .font(.caption).foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text("本次启动：\(model.startedAt.formatted()) · 已运行 \(max(0, Int(context.date.timeIntervalSince(model.startedAt) / 60))) 分钟")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.isRunning {
                    Text(UIStrings.display(model.statusText))
                    if model.progressTotal > 0 {
                        ProgressView(value: min(max(0, model.progressValue), model.progressTotal), total: model.progressTotal)
                        Text("进度 \(Int(model.progressValue)) / \(Int(model.progressTotal)) · 上传 \(model.uploadedCount) · 跳过 \(model.skippedCount) · 错误 \(model.errorCount)")
                            .font(.caption)
                    }
                    if !model.currentAssetName.isEmpty { Text(model.currentAssetName).font(.caption).textSelection(.enabled) }
                }
                HStack(alignment: .top, spacing: 32) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(UIStrings.display("Mac 上传／补传：" + (model.macUploadEnabled ? "已独立启用" : "关闭；新增上传由 Immich 客户端负责")))
                        Text(UIStrings.display("自动关联：" + (sync.state.catalog?.matching?.enabled == true ? "已启用" : "关闭")))
                        Text(UIStrings.display("自动删除：" + (sync.state.enabled ? "已启用，受安全保护约束" : "关闭")))
                        if let next = sync.nextAutomaticCheckAt { Text("下次检查：\(next.formatted())") }
                        if let matching = sync.state.catalog?.matching, let catalog = sync.state.catalog {
                            Text("待服务器匹配：\(matching.unmatched(in: catalog).count) 个资源")
                            if let last = matching.lastCompletedAt { Text("最近匹配检查完成：\(last.formatted())") }
                        }
                        if sync.hashingDeferred { Text("节能等待：原片读取已暂缓") }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        if let server = sync.state.scope?.server { Text(UIStrings.display("关联服务器：" + server)) }
                        Text(UIStrings.display("Immich：" + (model.immichIsConnected ? "上次连接检查通过" : "未验证或检查未通过")))
                        if let checked = model.lastImmichCheckAt { Text("连接检查时间：\(checked.formatted())") }
                        Text(UIStrings.display("Mac 照片库：" + model.photosConnectionText))
                        if let completed = sync.lastOperationCompletedAt { Text("最近任务完成：\(completed.formatted())") }
                        else { Text("最近任务完成：尚无记录") }
                    }
                }.font(.caption)
                }
                HStack {
                    if model.isRunning {
                        Button("暂停上传") { model.pause() }.disabled(model.isPaused)
                    }
                    if !TestEnvironmentBoundary.productionReadOnly {Button("立即停止删除") { sync.stop(reason:"用户点击运行时立即停止删除") }.tint(.red)}
                    Spacer()
                    Text(UIStrings.display(TestEnvironmentBoundary.buildNotice)).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }
}
