import Foundation

/// Describes this process and its work, not a promise that iCloud or Immich is healthy.
struct SyncRuntimeStatus: Equatable {
    enum Phase { case awaitingPhotos, matchingPaused, serviceStopping, servicePausing, serviceStopped, servicePaused, protectionPaused, uploadPaused, uploading, checking, attention, waiting, disabled }
    let phase: Phase
    let title: String
    let detail: String

    init(storageAvailable: Bool, pauseReason: String?, uploadRunning: Bool, uploadPaused: Bool,
         deletionRunning: Bool, deletionActivity: String, errorCount: Int, conflictCount: Int,
         uploadScheduled: Bool, deletionEnabled: Bool, matchingEnabled: Bool = false, serviceMode: ImmiBridgeServiceMode = .running, uncertainCount: Int = 0, matchingOnly:Bool = false, initialIndexPending:Bool = false, photoAccessAvailable:Bool = true) {
        if !storageAvailable {
            phase = .protectionPaused; title = "安全状态异常，删除已锁定"
            detail = "安全状态无法读取，需要检查；程序已启动不代表可以执行删除。"
        } else if pauseReason != nil, matchingOnly, deletionRunning, deletionActivity.hasPrefix("重新核验") {
            phase = .checking;title = "正在重新核验关联条件"
            detail = "原暂停记录仍保留；只读核验成功后才恢复关联，不执行删除。"
        } else if let reason = pauseReason {
            phase = matchingOnly ? .matchingPaused:.protectionPaused; title = matchingOnly ? "关联已暂停，需要处理":"自动删除已暂停，需要处理"
            detail = (uploadRunning ? "上传任务仍在运行。" : "") + reason
        } else if serviceMode == .stopped && (uploadRunning || deletionRunning) {
            phase = .serviceStopping; title = "正在停止同步服务"
            detail = "新任务已阻止；已发出的请求仍可能在结束，需要等待核验。"
        } else if serviceMode == .paused && (uploadRunning || deletionRunning) {
            phase = .servicePausing; title = "正在暂停同步服务"
            detail = "正在取消当前任务并保留进度；没有声称请求已撤回。"
        } else if serviceMode == .stopped {
            phase = .serviceStopped; title = "同步服务已停止"
            detail = "状态窗口仍在运行；不会启动匹配、上传或自动删除。"
        } else if serviceMode == .paused {
            phase = .servicePaused; title = "同步服务已暂停"
            detail = "配置和进度保留；继续不会清除已有安全保护。"
        } else if uncertainCount > 0 {
            phase = .attention; title = "有请求结果尚未确认"
            detail = "\(uncertainCount) 项请求需要核验；不能重发或视为同步成功。"
        } else if uploadPaused {
            phase = .uploadPaused; title = "上传已暂停"
            detail = "等待用户恢复；暂停期间不会显示为同步完成。"
        } else if uploadRunning {
            phase = .uploading; title = "正在执行上传任务"
            detail = "扫描、下载与上传的具体阶段见下方进度。"
        } else if deletionRunning {
            phase = .checking; title = matchingOnly ? "正在关联照片":"正在处理同步任务"
            detail = deletionActivity
        } else if matchingEnabled && !photoAccessAvailable {
            phase = .awaitingPhotos;title = "等待照片读取授权"
            detail = "已有建库进度保留。请授权完整照片访问，随后可继续原队列。"
        } else if errorCount > 0 || conflictCount > 0 {
            phase = .attention; title = "有待处理事项"
            detail = "上传错误 \(errorCount) 项，照片冲突 \(conflictCount) 项；请查看记录。"
        } else if uploadScheduled || deletionEnabled || matchingEnabled {
            phase = .waiting; title = "等待图库变化或下一轮检查"
            detail = matchingEnabled ? "正在等待图库变化或下一次匹配；上传与删除由各自独立开关控制。" : "目前没有任务执行；等待不代表已经检查服务器或 iCloud。"
        } else {
            phase = .disabled; title = "程序已启动，自动同步未启用"
            detail = "可以查看状态和手动检查；不会因为打开窗口而开启自动删除。"
        }
    }

    var symbol: String {
        switch phase {
        case .awaitingPhotos: return "lock.fill"
        case .matchingPaused, .protectionPaused, .attention: return "exclamationmark.triangle.fill"
        case .serviceStopping, .serviceStopped: return "stop.circle"
        case .servicePausing, .servicePaused, .uploadPaused: return "pause.circle.fill"
        case .uploading, .checking: return "arrow.triangle.2.circlepath"
        case .waiting: return "clock"
        case .disabled: return "power"
        }
    }

    var badge: String {
        switch phase {
        case .awaitingPhotos: return "待授权"
        case .matchingPaused: return "关联暂停"
        case .protectionPaused: return "停删"
        case .attention: return "待处理"
        case .serviceStopping: return "停止中"
        case .servicePausing: return "暂停中"
        case .serviceStopped: return "已停止"
        case .servicePaused, .uploadPaused: return "已暂停"
        case .uploading: return "上传中"
        case .checking: return "同步中"
        case .waiting: return "等待"
        case .disabled: return "已启动"
        }
    }
}
