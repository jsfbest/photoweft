import Foundation

public struct ImmiBridgeCLIInvocation {
    public var request: ImmiBridgeControlRequest
    public var json: Bool
    public var endpointFile: URL?
    public var help: Bool

    public static let usage = """
    immibridge <command> [--json] [--endpoint-file PATH | --bundle-id ID]
      performance auto|high               自动按90%调速 / 持续高性能
      status                              程序、引擎、开关和保护状态
      service start|pause|stop|restart     控制 Mac 同步服务，保留安全暂停
      matching on|off                     只读自动关联
      deletion on|off [--confirm]         开启需要 --confirm，不清除保护
      deletion resume --confirm          重新核验后继续删除；大量删除仍须审核清单
      upload on|off [--confirm]           独立 Mac 上传许可，默认关闭
      upload run --confirm               启动已获许可的上传
      settings get
      settings set [--window-minutes N --percent N]
                   [--daily-guard on|off --daily-count N --daily-percent N --daily-remote N]
      check | match --full               处理一批待关联项 / 继续关联（断点续跑，不重建）
      preview | plan                     Dry Run / 查看具体计划
      diagnose | diagnostics [--limit N]  只读核验未关联原因 / 查看结果（默认核验1000张）
      audit                              核对完整 Photos 元数据，不重算全部校验值
      matches [--limit N]                查看匹配与 reviewToken
      adopt --review-token TOKEN --confirm
      conflicts | keep --review-token TOKEN --confirm
      apply --plan UUID --fingerprint HASH --confirm
      cancel-plan --confirm | reconcile  取消旧计划 / 只读核验未确认请求
      missing [--limit N]                查看已停删的远端缺失历史资源
      archive-missing --review-token TOKEN --confirm
                                         重新核验并归档确切清单，不解除停删
      enroll --confirm | rebaseline --confirm
      history | logs [--limit N]
      open-web                            打开当前 Immich 网页（不验证 App 登录）
    CLI 只控制已运行的状态 App，不另开状态写入器，不接收密码或 API Key。
    默认警报：滚动 10 分钟内累计删除超过健康基线 1%；24 小时内累计超过 100 张、
    健康基线 2% 或 200 个远端资源时冻结。实际权限由运行中的 App 决定。
    """

    public static func parse(_ arguments: [String]) throws -> ImmiBridgeCLIInvocation {
        if arguments.isEmpty || arguments.contains("--help") || arguments.first == "help" {
            return ImmiBridgeCLIInvocation(request:.init(command:.status), json:false, endpointFile:nil, help:true)
        }
        var words: [String] = []; var values: [String:String] = [:]; var flags: Set<String> = []
        var index = 0
        let booleans: Set<String> = ["--json","--confirm","--full"]
        let valued: Set<String> = ["--endpoint-file","--bundle-id","--window-minutes","--percent","--daily-guard","--daily-count","--daily-percent","--daily-remote","--plan","--fingerprint","--review-token","--limit"]
        while index < arguments.count {
            let word = arguments[index]
            if booleans.contains(word) {
                guard flags.insert(word).inserted else { throw ImmiBridgeControlError.invalidArguments("重复选项：" + word) }
            } else if valued.contains(word) {
                guard index + 1 < arguments.count, values[word] == nil, !arguments[index+1].hasPrefix("--") else { throw ImmiBridgeControlError.invalidArguments("缺失或重复选项值：" + word) }
                index += 1; values[word] = arguments[index]
            } else if word.hasPrefix("-") {
                throw ImmiBridgeControlError.invalidArguments("未知选项：" + word)
            } else { words.append(word) }
            index += 1
        }
        let command: ImmiBridgeControlCommand
        switch words {
        case ["performance","auto"], ["performance","high"]: command = .performanceSet
        case ["status"]: command = .status
        case ["service","start"]: command = .serviceStart
        case ["service","pause"]: command = .servicePause
        case ["service","stop"]: command = .serviceStop
        case ["service","restart"]: command = .serviceRestart
        case ["matching","on"], ["matching","off"]: command = .matchingSet
        case ["deletion","on"], ["deletion","off"]: command = .deletionSet
        case ["deletion","resume"]: command = .deletionResume
        case ["upload","on"], ["upload","off"]: command = .uploadSet
        case ["upload","run"]: command = .uploadRun
        case ["settings","get"]: command = .settingsGet
        case ["settings","set"]: command = .settingsSet
        case ["check"]: command = .check
        case ["audit"]: command = .audit
        case ["diagnose"]: command = .diagnoseMatches
        case ["diagnostics"]: command = .matchDiagnostics
        case ["missing"]: command = .missingRemotes
        case ["archive-missing"]: command = .archiveMissingRemotes
        case ["match"] where flags.contains("--full"): command = .matchFull
        case ["preview"]: command = .preview
        case ["plan"]: command = .plan
        case ["matches"]: command = .matches
        case ["conflicts"]: command = .keepConflicts // without confirm: read-only listing
        case ["adopt"]: command = .adopt
        case ["keep"]: command = .keepConflicts
        case ["apply"]: command = .apply
        case ["cancel-plan"]: command = .cancelPlan
        case ["reconcile"]: command = .reconcile
        case ["enroll"]: command = .enroll
        case ["rebaseline"]: command = .rebaseline
        case ["history"]: command = .history
        case ["logs"]: command = .logs
        case ["open-web"]: command = .openWeb
        default: throw ImmiBridgeControlError.invalidArguments("未知命令；运行 immibridge --help 查看用法。")
        }
        var request = ImmiBridgeControlRequest(command:command)
        if command == .diagnoseMatches {request.limit = 1000}
        request.confirm = flags.contains("--confirm")
        if command == .performanceSet {request.enabled = words[1] == "high"}
        if [.matchingSet,.deletionSet,.uploadSet].contains(command) { request.enabled = words[1] == "on" }
        if (command == .deletionSet || command == .uploadSet) && request.enabled == true && !request.confirm {
            throw ImmiBridgeControlError.invalidArguments("开启删除或上传需明确添加 --confirm。")
        }
        if [.deletionResume,.uploadRun,.adopt,.apply,.cancelPlan,.enroll,.rebaseline,.archiveMissingRemotes].contains(command) || words == ["keep"] {
            guard request.confirm else { throw ImmiBridgeControlError.invalidArguments("此操作需要 --confirm。") }
        }
        if let value = values["--window-minutes"] { request.windowMinutes = Double(value); guard request.windowMinutes != nil else { throw ImmiBridgeControlError.invalidArguments("时间窗口必须是数字。") } }
        if let value = values["--percent"] { request.percent = Double(value); guard request.percent != nil else { throw ImmiBridgeControlError.invalidArguments("百分比必须是数字。") } }
        if let value = values["--daily-guard"] {
            guard value == "on" || value == "off" else { throw ImmiBridgeControlError.invalidArguments("--daily-guard 只能是 on 或 off。") }
            request.dailyGuardEnabled = value == "on"
        }
        if let value = values["--daily-count"] {
            request.dailyCount = Int(value)
            guard request.dailyCount != nil else { throw ImmiBridgeControlError.invalidArguments("--daily-count 必须是整数。") }
        }
        if let value = values["--daily-percent"] {
            request.dailyPercent = Double(value)
            guard request.dailyPercent != nil else { throw ImmiBridgeControlError.invalidArguments("--daily-percent 必须是数字。") }
        }
        if let value = values["--daily-remote"] {
            request.dailyRemoteCount = Int(value)
            guard request.dailyRemoteCount != nil else { throw ImmiBridgeControlError.invalidArguments("--daily-remote 必须是整数。") }
        }
        if command == .settingsSet {
            guard request.windowMinutes != nil || request.percent != nil || request.dailyGuardEnabled != nil
                || request.dailyCount != nil || request.dailyPercent != nil || request.dailyRemoteCount != nil else {
                throw ImmiBridgeControlError.invalidArguments("请提供至少一个删除保护设置。")
            }
            do {
                try ForwardDeletionSettings(
                    windowMinutes:request.windowMinutes ?? 10,
                    maximumPercentInWindow:request.percent ?? 1,
                    dailyGuardEnabled:request.dailyGuardEnabled ?? true,
                    maximumSourcesPerDay:request.dailyCount ?? 100,
                    maximumPercentPerDay:request.dailyPercent ?? 2,
                    maximumRemoteResourcesPerDay:request.dailyRemoteCount ?? 200
                ).validate()
            } catch { throw ImmiBridgeControlError.invalidArguments("删除保护设置超出有效范围。") }
        } else if request.windowMinutes != nil || request.percent != nil || request.dailyGuardEnabled != nil
            || request.dailyCount != nil || request.dailyPercent != nil || request.dailyRemoteCount != nil {
            throw ImmiBridgeControlError.invalidArguments("警报参数只适用于 settings set。")
        }
        if let id = values["--plan"] { guard let id = UUID(uuidString:id) else { throw ImmiBridgeControlError.invalidArguments("计划 ID 无效。") }; request.planID = id }
        request.fingerprint = values["--fingerprint"]; request.reviewToken = values["--review-token"]
        if command == .apply {
            guard request.planID != nil, let fingerprint = request.fingerprint, fingerprint.count == 64, fingerprint.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw ImmiBridgeControlError.invalidArguments("apply 必须提供当前计划的 --plan 和 --fingerprint。") }
        }
        if command == .adopt || command == .archiveMissingRemotes || words == ["keep"] {
            guard let token = request.reviewToken, token.count == 64, token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw ImmiBridgeControlError.invalidArguments("请先查看清单，再提供 --review-token。") }
        }
        if let value = values["--limit"] { guard let limit = Int(value), (1...5000).contains(limit) else { throw ImmiBridgeControlError.invalidArguments("limit 需在 1–5000 之间。") }; request.limit = limit }
        // Reject flags which could otherwise be silently ignored on an unrelated command.
        if flags.contains("--full") && command != .matchFull { throw ImmiBridgeControlError.invalidArguments("--full 只适用于 match。") }
        if request.planID != nil && command != .apply { throw ImmiBridgeControlError.invalidArguments("--plan 只适用于 apply。") }
        if request.fingerprint != nil && command != .apply { throw ImmiBridgeControlError.invalidArguments("--fingerprint 只适用于 apply。") }
        if request.reviewToken != nil && ![.adopt,.keepConflicts,.archiveMissingRemotes].contains(command) { throw ImmiBridgeControlError.invalidArguments("此命令不接受 review token。") }
        var allowedValues: Set<String> = ["--endpoint-file","--bundle-id"]
        if command == .settingsSet { allowedValues.formUnion(["--window-minutes","--percent","--daily-guard","--daily-count","--daily-percent","--daily-remote"]) }
        if command == .apply { allowedValues.formUnion(["--plan","--fingerprint"]) }
        if command == .adopt || command == .archiveMissingRemotes || (command == .keepConflicts && request.confirm) { allowedValues.insert("--review-token") }
        if [.matches,.history,.logs,.matchDiagnostics,.diagnoseMatches,.missingRemotes].contains(command) || (command == .keepConflicts && !request.confirm) { allowedValues.insert("--limit") }
        guard Set(values.keys).isSubset(of:allowedValues) else { throw ImmiBridgeControlError.invalidArguments("有选项不适用于此命令；不会忽略执行。") }
        guard values["--endpoint-file"] == nil || values["--bundle-id"] == nil else {throw ImmiBridgeControlError.invalidArguments("请只指定 --endpoint-file 或 --bundle-id 中的一项。")}
        let endpoint = try values["--bundle-id"].map {try ImmiBridgeApplicationIdentity.endpointFile(bundleIdentifier:$0)} ?? values["--endpoint-file"].map {URL(fileURLWithPath:$0)}
        return ImmiBridgeCLIInvocation(request:request,json:flags.contains("--json"),endpointFile:endpoint,help:false)
    }
}
