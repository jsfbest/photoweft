import Foundation
import CryptoKit
import AppKit

@MainActor
extension ForwardSyncViewModel {
    // Tokens bind a CLI review to an exact set. Neither client can supply an arbitrary remote ID.
    func reviewToken(_ ids: [String]) -> String {
        let scope = state.scope.map { "\($0.server)|\($0.ownerID)|\($0.libraryID)" } ?? "unbound"
        let data = try! JSONEncoder().encode([scope] + ids.sorted())
        return SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined()
    }

    func controlStatus(model: PhotoBackupViewModel, endpoint: String?) -> ImmiBridgeControlStatus {
        let catalog = state.catalog
        var status = ImmiBridgeControlStatus(appRunning:true, service:state.effectiveServiceMode, busy:busy || model.isRunning,
          activity:busy ? activity : (model.isRunning ? model.statusText : "等待操作"), safetyReady:safetyReady,
          safetyPause:state.pausedReason, matchingEnabled:catalog?.matching?.enabled == true,
          deletionEnabled:state.enabled, uploadEnabled:model.macUploadEnabled,
          totalSources:catalog?.currentIDs.count ?? 0, resourceMappings:catalog?.mappings.count ?? 0,
          pendingMatches:catalog.flatMap { $0.matching?.unmatched(in:$0).count } ?? 0,
          unconfirmedRequests:state.operations.filter { $0.status == .requested || $0.status == .restoreRequested }.count,
          conflicts:catalog?.conflicts.count ?? 0, nextCheck:nextAutomaticCheckAt,
          lastCompleted:lastOperationCompletedAt, formalAccessLocked:TestEnvironmentBoundary.productionReadOnly, controlEndpoint:endpoint)
        if let catalog, let matching = catalog.matching {
            status.indexProgress = matching.progress(in:catalog)
            status.forceHighPerformance = matching.forceHighPerformance == true
            status.performanceMode = matching.forceHighPerformance == true ? "持续高性能":(matching.usesHighPerformance(in:catalog) ? "自动高性能":"自动低功耗")
        }
        status.lastFailure = state.lastFailure.map {
            ImmiBridgeControlFailureDetail(occurredAt:$0.occurredAt,stage:$0.stage,summary:$0.summary,
              errorDomain:$0.errorDomain,errorCode:$0.errorCode,underlyingDomain:$0.underlyingDomain,
              underlyingCode:$0.underlyingCode,attempts:$0.attempts)
        }
        return status
    }

    private func controlPlan() -> ImmiBridgeControlPlan? {
        guard let plan = state.plan else { return nil }
        let items = (plan.targets + plan.restoreTargets).map { target in
            ImmiBridgeControlItem(id:target.remoteID,sourceIDs:target.sourceIDs,
              name:state.catalog?.mappings.first(where:{$0.remoteID == target.remoteID})?.originalFilename,
              action:plan.restoreTargets.contains(target) ? "restore":"trash",state:nil,at:nil)
        }
        return ImmiBridgeControlPlan(id:plan.id,fingerprint:plan.fingerprint,expiresAt:plan.expiresAt,
          reasons:plan.reasons,sourceCount:plan.sourceCount,windowSourceCount:plan.windowSourceCount,
          daySourceCount:plan.daySourceCount,
          effectiveBaseline:plan.effectiveBaselineCount ?? plan.baselineCount,items:items)
    }

    func dispatchControl(_ request: ImmiBridgeControlRequest, model: PhotoBackupViewModel, endpoint: String? = nil) async -> ImmiBridgeControlResponse {
        let readOnly = [.status,.settingsGet,.plan,.matches,.history,.logs,.matchDiagnostics,.missingRemotes].contains(request.command) || (request.command == .keepConflicts && !request.confirm)
        if !readOnly, let (original, cached) = controlReplies[request.id] {
            guard original == request else { return ImmiBridgeControlResponse(requestID:request.id,ok:false,code:"request_id_conflict",message:"同一请求 ID 不能用于不同操作。") }
            var reply = cached; reply.status = controlStatus(model:model,endpoint:endpoint)
            let current = state.deletionSettings ?? ForwardDeletionSettings()
            reply.settings = ImmiBridgeControlSettings(
                windowMinutes:current.windowMinutes,
                percent:current.maximumPercentInWindow,
                dailyGuardEnabled:current.dailyGuardEnabled,
                dailyCount:current.maximumSourcesPerDay,
                dailyPercent:current.maximumPercentPerDay,
                dailyRemoteCount:current.maximumRemoteResourcesPerDay
            )
            reply.message = "此请求已处理，未重复执行；附带当前状态。"
            return reply
        }
        var reply = ImmiBridgeControlResponse(requestID:request.id,ok:true,message:"操作完成。")
        do {
            guard request.version == 1, (1...5000).contains(request.limit) else { throw ImmiBridgeControlError.protocolMismatch }
            switch request.command {
            case .status: reply.message = "本机状态；没有探测 Immich 或读取 Photos。"
            case .matchDiagnostics:
                reply.items = matchDiagnostics.prefix(request.limit).map {ImmiBridgeControlItem(id:$0.sourceID,sourceIDs:[$0.sourceID],name:$0.filename,action:$0.result,state:$0.candidateIDs.joined(separator:",") + ($0.photoDetails.map {"；" + $0} ?? ""),at:nil)}
                reply.totalItems = matchDiagnosticTotal
                reply.message = "本次已核验 \(matchDiagnostics.count) / \(matchDiagnosticTotal) 张；当前返回 \(reply.items?.count ?? 0) 张。" +
                  (matchDiagnostics.count < matchDiagnosticTotal ? "范围尚未全部核验，不能据此判断其余照片。":"本次范围已全部核验。") + "同名候选不会自动关联或授权删除。"
                if let generated = matchDiagnosticGeneratedAt {reply.message += "结果生成于 " + generated.formatted() + "，不是实时状态。"}
                else {reply.message = "尚无核验记录，请先运行 diagnose；当前没有完整诊断结论。"}
            case .diagnoseMatches:
                guard state.effectiveServiceMode == .running, safetyReady, !busy, !model.isRunning else {throw DeletionSafetyError.busy}
                guard model.immichIsConnected else {throw DeletionSafetyError.disabled}
                perform(server:model.immichServerURL,key:model.immichApiKey,activity:"只读核验未关联照片的服务端状态",successMessage:"本次只读核验已结束，请查看已检查数量及总范围；不会按文件名自动关联。") { service in
                    let report = try await service.diagnoseUnassociated(limit:request.limit)
                    self.acceptMatchDiagnostics(report)
                }
                reply.accepted = busy
            case .settingsGet: break
            case .missingRemotes:
                let rows = state.catalog?.missingRemoteAssets ?? []
                reply.items = rows.prefix(request.limit).map {row in ImmiBridgeControlItem(id:row.remoteID,sourceIDs:state.catalog?.mappings.filter {$0.remoteID == row.remoteID}.map(\.sourceID) ?? [],name:state.catalog?.mappings.first {$0.remoteID == row.remoteID}?.originalFilename,action:"missing_after_confirmed_trash",state:row.id,at:row.observedAt)}
                reply.totalItems = rows.count
                reply.reviewToken = !rows.isEmpty && rows.count <= request.limit ? reviewToken(rows.map(\.id)):nil
                reply.message = "只列示此前已确认移入回收站、现无法访问的资源；可能已清理或读取权限变化。核实后可确认退出自动处理，归档将再次检查，保留映射和历史，不解除停删。"
            case .serviceStart: try await changeServiceMode(.running)
            case .servicePause: try await changeServiceMode(.paused)
            case .serviceStop: try await changeServiceMode(.stopped)
            case .serviceRestart: try await restartService()
            case .performanceSet:
                guard let enabled = request.enabled, let safety else {throw DeletionSafetyError.corruptState}
                try await safety.setHighPerformance(enabled);await refresh()
            case .matchingSet:
                guard let enabled = request.enabled else { throw ImmiBridgeControlError.invalidArguments("缺少开关值。") }
                try await changeMatching(enabled)
            case .deletionSet:
                guard let enabled = request.enabled, !enabled || request.confirm else { throw ImmiBridgeControlError.invalidArguments("开启删除需要明确确认。") }
                try await changeDeletion(enabled)
            case .uploadSet:
                if request.enabled == true {try TestEnvironmentBoundary.requireWritesAllowed()}
                guard let enabled = request.enabled, !enabled || request.confirm else { throw ImmiBridgeControlError.invalidArguments("开启上传需要明确确认。") }
                model.macUploadEnabled = enabled
            case .settingsSet:
                guard request.windowMinutes != nil || request.percent != nil || request.dailyGuardEnabled != nil
                    || request.dailyCount != nil || request.dailyPercent != nil || request.dailyRemoteCount != nil else {
                    throw ImmiBridgeControlError.invalidArguments("没有提供要修改的设置。")
                }
                let current = state.deletionSettings ?? ForwardDeletionSettings()
                let settings = ForwardDeletionSettings(windowMinutes:request.windowMinutes ?? current.windowMinutes,
                  maximumPercentInWindow:request.percent ?? current.maximumPercentInWindow,
                  dailyGuardEnabled:request.dailyGuardEnabled ?? current.dailyGuardEnabled,
                  maximumSourcesPerDay:request.dailyCount ?? current.maximumSourcesPerDay,
                  maximumPercentPerDay:request.dailyPercent ?? current.maximumPercentPerDay,
                  maximumRemoteResourcesPerDay:request.dailyRemoteCount ?? current.maximumRemoteResourcesPerDay)
                try await saveDeletionSettings(settings,expected:current)
            case .plan:
                reply.plan = controlPlan(); reply.message = reply.plan == nil ? "没有待处理计划。":"请审核具体清单；当前没有执行删除或恢复。"
            case .matches, .adopt:
                let pending = state.catalog?.mappings.filter { !$0.managed && !$0.keptByUser } ?? []
                let token = reviewToken(pending.map(\.id))
                if request.command == .adopt {
                    guard request.confirm, request.reviewToken == token else { throw DeletionSafetyError.stalePlan }
                    try await localAdopt(Set(pending.map(\.id)))
                } else {
                    let rows = state.catalog?.mappings ?? []
                    reply.items = Array(rows.prefix(request.limit)).map {ImmiBridgeControlItem(id:$0.id,sourceIDs:[$0.sourceID],name:$0.originalFilename,action:$0.keptByUser ? "kept_by_user" : $0.managed ? "automatically_managed" : "awaiting_verification",state:$0.role,at:nil)}
                    reply.totalItems = rows.count; reply.reviewToken = rows.count <= request.limit && !pending.isEmpty ? token : nil
                    reply.message = "可靠关联的资源自动纳入管理；实际删除由总开关与安全检查控制。" + (rows.count > request.limit ? "当前仅显示部分项目，可增大 --limit 或在 GUI 导出全部映射。" : "")
                }
            case .keepConflicts:
                let ids = state.catalog?.conflicts ?? []
                let token = reviewToken(ids)
                if request.confirm {
                    guard request.reviewToken == token else { throw DeletionSafetyError.stalePlan }
                    try await localKeep(Set(ids))
                } else {
                    reply.items = Array(ids.prefix(request.limit)).map {ImmiBridgeControlItem(id:$0,sourceIDs:[],name:nil,action:"conflict",state:nil,at:nil)}
                    reply.totalItems = ids.count; reply.reviewToken = ids.count <= request.limit ? token : nil
                    if ids.count > request.limit { reply.message = "冲突清单未完整显示，不提供确认凭证；请增大 --limit 后核对全部项目。" }
                }
            case .cancelPlan:
                guard request.confirm, let safety else { throw ImmiBridgeControlError.invalidArguments("取消计划需要明确确认。") }
                try await safety.cancelPlan(); await refresh()
            case .history:
                reply.items = state.operations.suffix(request.limit).reversed().map {ImmiBridgeControlItem(id:$0.target.remoteID,sourceIDs:$0.target.sourceIDs,name:nil,action:$0.status.rawValue,state:$0.scope.server,at:$0.requestedAt)}
                reply.totalItems = state.operations.count
            case .logs: reply.lines = recentServiceEvents(limit:request.limit)
            case .openWeb:
                try openImmichWeb(model.immichServerURL)
            case .uploadRun:
                guard request.confirm, model.macUploadEnabled, model.canStart else { throw DeletionSafetyError.uploadsDisabled }
                model.startImmichUpload(); reply.accepted = model.isRunning
                reply.message = "上传任务已提交；请查询状态了解结果。"
            case .check, .matchFull, .preview, .enroll, .rebaseline, .apply, .reconcile, .deletionResume, .audit, .archiveMissingRemotes:
                guard state.effectiveServiceMode == .running else { throw DeletionSafetyError.serviceNotRunning }
                guard safetyReady, !busy, !model.isRunning else { throw DeletionSafetyError.busy }
                if [.enroll,.rebaseline,.apply,.deletionResume,.archiveMissingRemotes].contains(request.command), !request.confirm { throw ImmiBridgeControlError.invalidArguments("此操作需要明确确认。") }
                let missing = state.catalog?.missingRemoteAssets ?? []
                if request.command == .archiveMissingRemotes {
                    guard !missing.isEmpty, request.reviewToken == reviewToken(missing.map(\.id)) else {throw DeletionSafetyError.stalePlan}
                }
                if request.command == .deletionResume {
                    try TestEnvironmentBoundary.requireWritesAllowed()
                    guard state.pausedReason != nil else { throw DeletionSafetyError.paused }
                    guard state.plan?.reasons.isEmpty != false else { throw DeletionSafetyError.approvalRequired }
                    guard !state.operations.contains(where: { $0.status == .requested || $0.status == .restoreRequested }) else { throw DeletionSafetyError.uncertainOperation }
                }
                if request.command == .apply {
                    guard let plan = state.plan, request.planID == plan.id, request.fingerprint == plan.fingerprint else { throw DeletionSafetyError.stalePlan }
                    guard state.enabled else { throw DeletionSafetyError.disabled }
                    guard Date() >= plan.createdAt, Date() < plan.expiresAt else { throw DeletionSafetyError.expired }
                    if let pause = state.pausedReason, pause != plan.reasons.joined(separator:"；") { throw DeletionSafetyError.paused }
                }
                guard model.photosIsConnected else {throw ImmiBridgeControlError.invalidArguments("请先授权完整照片读取权限；已有建库进度保留。")}
                guard model.immichIsConnected else {throw ImmiBridgeControlError.invalidArguments("请先登录并通过 Immich 连接检查。")}
                // Construct first so invalid config cannot be reported as an accepted task.
                try validateConnection(server:model.immichServerURL,key:model.immichApiKey)
                let titles:[ImmiBridgeControlCommand:String] = [.archiveMissingRemotes:"核验并归档远端缺失历史资源",.check:"手动增量检查与关联",.matchFull:"立即检查关联与删除（按当前开关）",.preview:"生成删除与恢复预览（不执行）",.enroll:"开始首次建库",.rebaseline:"归档旧映射并重新建库",.apply:"执行已审核清单",.reconcile:"核验未确认结果（不重发）"]
                let resumeMessage = request.command == .archiveMissingRemotes ? "已归档核验通过的历史资源；安全暂停保留，请检查并继续删除。" : request.command == .deletionResume ? "重新检查完成。无警报时已恢复自动删除与恢复；大量删除仍须审核下方清单。" : [.check,.matchFull].contains(request.command) ? "本次检查已完成；删除开关开启且安全检查通过时，已接续处理删除与恢复。请查看操作历史确认结果。" : nil
                perform(server:model.immichServerURL,key:model.immichApiKey,activity:request.command == .deletionResume ? "重新核验删除安全条件" : titles[request.command] ?? "检查同步状态",successMessage:resumeMessage) { service in
                    switch request.command {
                    case .check, .matchFull:
                        try await service.continueMatching(allowHashing:request.command == .matchFull || (PowerManager.isOnACPower() && !ProcessInfo.processInfo.isLowPowerModeEnabled))
                    case .preview: _ = try await service.preview(onlyRelevantRemotes:true)
                    case .audit: _ = try await service.synchronizeMatching(allowHashing:false,fullInventory:true)
                    case .deletionResume: _ = try await service.resumeDeletion()
                    case .archiveMissingRemotes: try await service.archiveMissingRemotes(expectedIDs:Set(missing.map(\.id)))
                    case .enroll: try await service.enroll()
                    case .rebaseline: try await service.rebaseline()
                    case .apply:
                        guard let id = request.planID, let fingerprint = request.fingerprint else { throw DeletionSafetyError.stalePlan }
                        try await service.safety.approve(planID:id,fingerprint:fingerprint)
                        try await service.apply(planID:id)
                    case .reconcile: try await self.reconcileUsing(service,server:model.immichServerURL,key:model.immichApiKey)
                    default: break
                    }
                }
                reply.accepted = busy; reply.message = "任务已提交；未声称完成，请查询状态和日志。"
            }
            let settings = state.deletionSettings ?? ForwardDeletionSettings()
            reply.settings = ImmiBridgeControlSettings(
                windowMinutes:settings.windowMinutes,
                percent:settings.maximumPercentInWindow,
                dailyGuardEnabled:settings.dailyGuardEnabled,
                dailyCount:settings.maximumSourcesPerDay,
                dailyPercent:settings.maximumPercentPerDay,
                dailyRemoteCount:settings.maximumRemoteResourcesPerDay
            )
            reply.status = controlStatus(model:model,endpoint:endpoint)
        } catch {
            reply.ok = false; reply.code = "rejected"
            // Never serialize arbitrary server errors, credentials, or response bodies.
            reply.message = (error as? DeletionSafetyError)?.localizedDescription ?? (error as? ImmiBridgeControlError)?.localizedDescription ?? "操作被拒绝，请查看状态。"
            reply.status = controlStatus(model:model,endpoint:endpoint)
        }
        if !readOnly {
            controlReplies[request.id] = (request, reply); controlReplyOrder.append(request.id)
            if controlReplyOrder.count > 100 { controlReplies.removeValue(forKey:controlReplyOrder.removeFirst()) }
        }
        return reply
    }
}
