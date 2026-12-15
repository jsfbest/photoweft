import Foundation
import Darwin
import DeletionSafety

var asJSON = CommandLine.arguments.contains("--json")
do {
    let invocation = try ImmiBridgeCLIInvocation.parse(Array(CommandLine.arguments.dropFirst()))
    if invocation.help { print(ImmiBridgeCLIInvocation.usage); exit(0) }
    asJSON = invocation.json
    let response = try ImmiBridgeLocalClient.send(invocation.request, endpointFile:invocation.endpointFile)
    if asJSON {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        print(String(decoding:try encoder.encode(response),as:UTF8.self))
    } else {
        print(response.message)
        if let status = response.status {
            print("服务: \(status.service.rawValue)  活动: \(status.activity)")
            print("匹配: \(status.matchingEnabled ? "开":"关")  删除: \(status.deletionEnabled ? "开":"关")  Mac 上传: \(status.uploadEnabled ? "开":"关")")
            if let mode = status.performanceMode {print("关联模式: " + mode)}
            if let index = status.indexProgress { print("关联进度: 核对 \(index.completedSources)/\(index.totalSources)，校验值 \(index.indexedSources)，资源映射 \(index.matchedResources)") }
            if let index = status.indexProgress, let sources = index.unassociatedSources {
                print("未关联照片: \(sources) 张  缺少视频配对: \(index.missingPairSources ?? 0) 张  其他内容版本: \(index.optionalVariantResources ?? 0) 项  辅助数据: \(index.auxiliaryResources ?? 0) 项")
            }
            if let pause = status.safetyPause { print("安全暂停: " + pause) }
            if let failure = status.lastFailure {
                print("最近失败: \(failure.occurredAt.formatted()) · \(failure.stage) · \(failure.summary)")
                var details:[String] = []
                if let domain = failure.errorDomain, let code = failure.errorCode {details.append("\(domain) \(code)")}
                if let domain = failure.underlyingDomain, let code = failure.underlyingCode {details.append("底层 \(domain) \(code)")}
                if let attempts = failure.attempts {details.append("尝试 \(attempts) 次")}
                if !details.isEmpty {print("失败详情: " + details.joined(separator:" · "))}
            }
            if status.unconfirmedRequests > 0 { print("未确认请求: \(status.unconfirmedRequests)") }
        }
        if let settings = response.settings {
            print("警报: 滚动 \(settings.windowMinutes) 分钟内累计超过 \(settings.percent)%")
            print("24 小时保护: \(settings.dailyGuardEnabled ? "开":"关")  超过 \(settings.dailyCount) 张 / \(settings.dailyPercent)% / \(settings.dailyRemoteCount) 个远端资源")
        }
        if let plan = response.plan {
            print("计划: \(plan.id)\nFingerprint: \(plan.fingerprint)\n到期: \(plan.expiresAt.formatted())")
            if let count = plan.daySourceCount { print("最近 24 小时已观察/计划删除 \(count) 张") }
            for reason in plan.reasons { print("保护: " + reason) }
        }
        if let token = response.reviewToken { print("Review token: " + token) }
        if let total = response.totalItems { print("共 \(total) 项，显示 \(response.items?.count ?? 0) 项") }
        for item in response.items ?? response.plan?.items ?? [] { print("\(item.action) \(item.id) \(item.name ?? "")") }
        for line in response.lines ?? [] { print(line) }
    }
    exit(response.ok ? 0:5)
} catch {
    let code: Int32
    if case ImmiBridgeControlError.appNotRunning = error { code = 3 }
    else if case ImmiBridgeControlError.invalidArguments = error { code = 2 }
    else { code = 4 }
    if asJSON {
        let data = try! JSONSerialization.data(withJSONObject:["ok":false,"code":code == 3 ? "not_running":"client_error","message":error.localizedDescription], options:[.sortedKeys])
        print(String(decoding:data,as:UTF8.self))
    } else { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)) }
    exit(code)
}
