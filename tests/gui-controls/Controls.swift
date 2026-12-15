import Foundation

@main struct GUIControlsHarness {
    @MainActor static func waitUntil(_ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !predicate(), Date() < deadline { try? await Task.sleep(nanoseconds:1_000_000) }
        return predicate()
    }

    static func runCLI(_ executable:String,_ arguments:[String]) async throws -> (Int32,String) {
        try await Task.detached {
            let process = Process();let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath:executable);process.arguments = arguments
            process.standardOutput = pipe;process.standardError = pipe
            try process.run();let data = pipe.fileHandleForReading.readDataToEndOfFile();process.waitUntilExit()
            return (process.terminationStatus,String(decoding:data,as:UTF8.self))
        }.value
    }

    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let file = root.appendingPathComponent("gui-controls.json")
        let store = try DeletionSafetyFileStore(url:file)
        var seed = try store.load()
        seed.catalog = ForwardSyncCatalog(scope:DeletionScope(server:"https://test.invalid/api",ownerID:"test",libraryID:"test"),baselineCount:1000,token:Data([1]),currentIDs:["anchor"],lastHealthyAt:Date())
        seed.catalog?.matching = ForwardMatchingState()
        seed.scope = seed.catalog?.scope;seed.revision += 1
        try store.save(seed,expectedRevision:0)
        let model = ForwardSyncViewModel(stateURL:file,executionAllowed:false)
        var failures = 0
        var checks = 0
        func check(_ name:String,_ condition:Bool) {
            checks += 1
            print("[\(condition ? "PASS":"FAIL")] GUI control: \(name)")
            if !condition {failures += 1}
        }
        check("deletion defaults off",!model.state.enabled)
        try await model.changeMatching(false)
        let matchingSaved = try store.load()
        check("matching switch changes displayed and persisted state",model.state.catalog?.matching?.enabled == false && matchingSaved.catalog?.matching?.enabled == false)
        try await model.changeMatching(true)
        check("matching on does not enable deletion",model.state.catalog?.matching?.enabled == true && !model.state.enabled)
        model.toggle(true)
        let deletionOn = await waitUntil {model.state.enabled}
        let deletionSaved = try store.load()
        check("deletion switch reaches executor state",deletionOn && deletionSaved.enabled)
        try await model.safety!.stop();await model.refresh()
        model.toggle(false);_ = await waitUntil {!model.state.enabled}
        model.toggle(true);_ = await waitUntil {model.state.enabled}
        check("off/on cannot clear safety pause",model.state.pausedReason != nil)
        try await model.saveDeletionSettings(ForwardDeletionSettings(
            windowMinutes:30,
            maximumPercentInWindow:2.5,
            dailyGuardEnabled:false,
            maximumSourcesPerDay:150,
            maximumPercentPerDay:3,
            maximumRemoteResourcesPerDay:300
        ))
        let settingsSaved = try store.load()
        check("window and daily guard settings reach persisted execution policy",
            model.state.deletionSettings?.maximumPercentInWindow == 2.5
            && settingsSaved.deletionSettings?.maximumPercentInWindow == 2.5
            && settingsSaved.deletionSettings?.windowMinutes == 30
            && settingsSaved.deletionSettings?.dailyGuardEnabled == false
            && settingsSaved.deletionSettings?.maximumSourcesPerDay == 150
            && settingsSaved.deletionSettings?.maximumPercentPerDay == 3
            && settingsSaved.deletionSettings?.maximumRemoteResourcesPerDay == 300)
        do {try await model.saveDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow:0));check("invalid policy rejected",false)}
        catch {check("invalid policy rejected without changing saved value",(try store.load()).deletionSettings?.maximumPercentInWindow == 2.5)}
        let restarted = ForwardSyncViewModel(stateURL:file,executionAllowed:false)
        check("restarting retains matching and all deletion policies but disarms deletion",
            restarted.state.catalog?.matching?.enabled == true
            && restarted.state.deletionSettings?.maximumPercentInWindow == 2.5
            && restarted.state.deletionSettings?.windowMinutes == 30
            && restarted.state.deletionSettings?.dailyGuardEnabled == false
            && !restarted.state.enabled)
        let suite = "immibridge-gui-controls-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite)}
        let uploads = PhotoBackupViewModel(defaults:defaults,deletionSync:model,loadCredentials:false,initializePhotos:false)
        uploads.immichServerURL = "https://test.invalid";uploads.immichApiKey = "synthetic-not-read-from-keychain"
        check("actual Mac upload control defaults off and cannot start",!uploads.macUploadEnabled && !uploads.canStart)
        uploads.macUploadEnabled = true
        check("actual upload toggle enables only its upload start path",uploads.canStart && defaults.bool(forKey:"macUploadEnabled") && model.state.catalog?.matching?.enabled == true)
        uploads.macUploadEnabled = false
        check("actual upload toggle disables start and saves off state",!uploads.canStart && !defaults.bool(forKey:"macUploadEnabled"))
        let restoredUploadControl = PhotoBackupViewModel(defaults:defaults,deletionSync:model,loadCredentials:false,initializePhotos:false)
        check("actual Mac upload control remains off after restart",!restoredUploadControl.macUploadEnabled && !restoredUploadControl.canStart)
        let controlled = PhotoBackupViewModel(defaults:defaults,deletionSync:restarted,loadCredentials:false,initializePhotos:false)
        let endpoint = root.appendingPathComponent("control-endpoint.json")
        let socket = URL(fileURLWithPath:"/tmp/ibctl-ui-" + String(UUID().uuidString.prefix(8)) + ".sock")
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) { request in
            await restarted.dispatchControl(request,model:controlled,endpoint:endpoint.path)
        }
        try server.start();defer {server.stop()}
        func send(_ request:ImmiBridgeControlRequest) async throws -> ImmiBridgeControlResponse {
            try await Task.detached { try ImmiBridgeLocalClient.send(request,endpointFile:endpoint) }.value
        }
        let status = try await send(.init(command:.status))
        check("real local socket reads the same GUI state",status.ok && status.status?.matchingEnabled == restarted.state.catalog?.matching?.enabled)
        let absentDiagnosis = try await send(.init(command:.matchDiagnostics))
        check("no diagnostic report is not represented as a complete empty result",absentDiagnosis.ok && absentDiagnosis.message.contains("尚无核验"))
        restarted.acceptMatchDiagnostics(.init(items:[.init(sourceID:"synthetic",filename:"synthetic.jpg",result:"not_found_by_checksum_or_filename",candidateIDs:[])],totalSources:1003))
        let partialDiagnosis = try await send(.init(command:.matchDiagnostics))
        check("partial diagnostic scope remains explicit through GUI and CLI",partialDiagnosis.totalItems == 1003 && partialDiagnosis.items?.count == 1 && partialDiagnosis.message.contains("尚未全部") && partialDiagnosis.message.contains("不是实时"))
        var change = ImmiBridgeControlRequest(command:.settingsSet);change.windowMinutes = 15;change.percent = 2
        let changed = try await send(change)
        check("CLI changes the live rolling policy without replacing daily fields",
            changed.ok
            && restarted.state.deletionSettings?.windowMinutes == 15
            && restarted.state.deletionSettings?.maximumPercentInWindow == 2
            && restarted.state.deletionSettings?.dailyGuardEnabled == false)
        let revision = try store.load().revision
        _ = try await send(change)
        check("same request ID is idempotent",(try store.load()).revision == revision)
        change.percent = 3
        let conflict = try await send(change)
        check("same ID cannot silently change intent",!conflict.ok && conflict.code == "request_id_conflict")
        var daily = ImmiBridgeControlRequest(command:.settingsSet)
        daily.dailyGuardEnabled = true
        daily.dailyCount = 160
        daily.dailyPercent = 4
        daily.dailyRemoteCount = 320
        let dailyChanged = try await send(daily)
        let dailySaved = try store.load().deletionSettings
        check("GUI and CLI share configurable 24-hour protection",
            dailyChanged.ok
            && dailySaved?.dailyGuardEnabled == true
            && dailySaved?.maximumSourcesPerDay == 160
            && dailySaved?.maximumPercentPerDay == 4
            && dailySaved?.maximumRemoteResourcesPerDay == 320
            && dailyChanged.settings?.dailyCount == 160)
        var risky = ImmiBridgeControlRequest(command:.uploadSet);risky.enabled = true
        let refused = try await send(risky)
        check("raw CLI cannot enable upload without confirmation",!refused.ok && !controlled.macUploadEnabled)
        let resumePause = restarted.state.pausedReason
        var resume = ImmiBridgeControlRequest(command:.deletionResume)
        let unconfirmedResume = try await send(resume)
        check("resume button and raw CLI require explicit confirmation",!unconfirmedResume.ok && unconfirmedResume.message.contains("确认") && restarted.state.pausedReason == resumePause)
        resume.id = UUID();resume.confirm = true
        let deniedResume = try await send(resume)
        check("resume without Photos permission preserves pause and never starts work",!deniedResume.ok && deniedResume.message.contains("照片") && restarted.state.pausedReason == resumePause && !restarted.busy && !controlled.macUploadEnabled)
        let pausedBefore = restarted.state.pausedReason
        _ = try await send(.init(command:.serviceStop))
        let stopped = try await send(.init(command:.status))
        check("CLI stops the engine but leaves state channel available",stopped.ok && stopped.status?.service == .stopped)
        _ = try await send(.init(command:.serviceStart))
        check("CLI start preserves safety pause",restarted.state.pausedReason == pausedBefore)
        if CommandLine.arguments.count > 2 {
            let executable = CommandLine.arguments[2]
            let cliStatus = try await runCLI(executable,["status","--json","--endpoint-file",endpoint.path])
            let statusJSON = try JSONSerialization.jsonObject(with:Data(cliStatus.1.utf8)) as! [String:Any]
            check("actual CLI executable returns JSON from the GUI",cliStatus.0 == 0 && statusJSON["ok"] as? Bool == true && !cliStatus.1.contains("synthetic-not-read-from-keychain"))
            let invalidCLI = try await runCLI(executable,["settings","set","--percent","nan","--endpoint-file",endpoint.path,"--json"])
            check("CLI invalid input exits 2 without changing the GUI",invalidCLI.0 == 2 && restarted.state.deletionSettings?.maximumPercentInWindow == 2)
            let cliResume = try await runCLI(executable,["deletion","resume","--endpoint-file",endpoint.path,"--json"])
            check("actual CLI refuses resume without confirmation",cliResume.0 == 2 && restarted.state.pausedReason == resumePause)
            let absent = try await runCLI(executable,["status","--json","--endpoint-file",root.appendingPathComponent("absent.json").path])
            check("CLI distinguishes an app that is not running",absent.0 == 3 && absent.1.contains("not_running"))
        }
        let reviewFile = root.appendingPathComponent("review-state.json")
        let reviewStore = try DeletionSafetyFileStore(url:reviewFile)
        var reviewSeed = seed;reviewSeed.revision = 1
        reviewSeed.catalog?.mappings = (0..<3).map { ForwardResourceMapping(sourceID:"source-\($0)",role:"original",remoteID:"remote-\($0)",checksum:"synthetic",livePhotoVideoID:nil,managed:false) }
        reviewSeed.catalog?.conflicts = ["remote-0","remote-1","remote-2"]
        try reviewStore.save(reviewSeed,expectedRevision:0)
        let reviewModel = ForwardSyncViewModel(stateURL:reviewFile,executionAllowed:false)
        let reviewHost = PhotoBackupViewModel(defaults:defaults,deletionSync:reviewModel,loadCredentials:false,initializePhotos:false)
        var partialMatches = ImmiBridgeControlRequest(command:.matches);partialMatches.limit = 2
        let partial = await reviewModel.dispatchControl(partialMatches,model:reviewHost)
        check("truncated mapping review cannot authorize unseen resources",partial.ok && partial.items?.count == 2 && partial.totalItems == 3 && partial.reviewToken == nil)
        var completeMatches = partialMatches;completeMatches.limit = 3
        let complete = await reviewModel.dispatchControl(completeMatches,model:reviewHost)
        check("complete mapping list provides an exact review token",complete.items?.count == 3 && complete.reviewToken != nil)
        var partialConflicts = ImmiBridgeControlRequest(command:.keepConflicts);partialConflicts.limit = 2
        let partialConflictList = await reviewModel.dispatchControl(partialConflicts,model:reviewHost)
        check("truncated conflicts cannot authorize unseen resources",partialConflictList.totalItems == 3 && partialConflictList.reviewToken == nil)
        let missingFile = root.appendingPathComponent("missing-review.json")
        let missingStore = try DeletionSafetyFileStore(url:missingFile)
        var missingSeed = reviewSeed
        missingSeed.pausedReason = DeletionSafetyError.remoteAssetMissing.localizedDescription
        missingSeed.catalog!.missingRemoteAssets = (0..<3).map {ForwardMissingRemote(remoteID:"remote-\($0)",checksum:"synthetic",rootID:"remote-\($0)",trashPlanID:UUID(),observedAt:Date())}
        try missingStore.save(missingSeed,expectedRevision:0)
        let missingModel = ForwardSyncViewModel(stateURL:missingFile,executionAllowed:false)
        let missingHost = PhotoBackupViewModel(defaults:defaults,deletionSync:missingModel,loadCredentials:false,initializePhotos:false)
        var missingRequest = ImmiBridgeControlRequest(command:.missingRemotes);missingRequest.limit = 2
        let partialMissing = await missingModel.dispatchControl(missingRequest,model:missingHost)
        check("partial missing-resource review cannot grant archive token",partialMissing.totalItems == 3 && partialMissing.reviewToken == nil)
        missingRequest.limit = 3
        let allMissing = await missingModel.dispatchControl(missingRequest,model:missingHost)
        check("complete missing-resource review binds the exact list",allMissing.items?.count == 3 && allMissing.reviewToken != nil)
        var archiveRequest = ImmiBridgeControlRequest(command:.archiveMissingRemotes)
        archiveRequest.reviewToken = allMissing.reviewToken
        let noConfirmArchive = await missingModel.dispatchControl(archiveRequest,model:missingHost)
        check("archive GUI/CLI path requires confirmation",!noConfirmArchive.ok && noConfirmArchive.message.contains("确认"))
        archiveRequest.id = UUID();archiveRequest.confirm = true;archiveRequest.reviewToken = "stale"
        let staleArchive = await missingModel.dispatchControl(archiveRequest,model:missingHost)
        check("archive GUI/CLI rejects a stale reviewed list",!staleArchive.ok && missingModel.state.catalog!.archivedRemoteAssets == nil)
        archiveRequest.id = UUID();archiveRequest.reviewToken = allMissing.reviewToken
        let deniedArchive = await missingModel.dispatchControl(archiveRequest,model:missingHost)
        check("archive prerequisites preserve pause and block writes",!deniedArchive.ok && deniedArchive.message.contains("照片") && missingModel.state.pausedReason == missingSeed.pausedReason && !missingModel.busy)
        let pauseBeforeDeniedRead = restarted.state.pausedReason
        let deniedRead = await restarted.dispatchControl(.init(command:.matchFull),model:controlled)
        check("missing Photos permission gives a prerequisite message without latching a new failure",!deniedRead.ok && deniedRead.message.contains("照片") && restarted.state.pausedReason == pauseBeforeDeniedRead && !restarted.busy)
        var performanceRequest = ImmiBridgeControlRequest(command:.performanceSet);performanceRequest.enabled = true
        let performanceReply = await restarted.dispatchControl(performanceRequest,model:controlled)
        let savedPerformance = try store.load()
        check("performance switch reaches persisted policy and CLI status",performanceReply.ok && performanceReply.status?.forceHighPerformance == true && savedPerformance.catalog?.matching?.forceHighPerformance == true)
        let timerFile = root.appendingPathComponent("timer-state.json")
        let timerStore = try DeletionSafetyFileStore(url:timerFile)
        var timerSeed = seed;timerSeed.enabled = false;timerSeed.pausedReason = nil;timerSeed.plan = nil;timerSeed.revision = 1
        timerSeed.catalog!.matching!.observedSignatures = ["anchor":"v1"]
        timerSeed.catalog!.matching!.indexedSignatures = ["anchor":"v1"]
        timerSeed.catalog!.matching!.lastCompletedAt = Date()
        try timerStore.save(timerSeed,expectedRevision:0)
        let timerModel = ForwardSyncViewModel(stateURL:timerFile,observePhotoChanges:false)
        let timerHost = PhotoBackupViewModel(defaults:defaults,deletionSync:timerModel,loadCredentials:false,initializePhotos:false)
        timerModel.bindAutomatic(to:timerHost)
        let scheduled = timerModel.nextAutomaticCheckAt
        for _ in 0..<50 { _ = await timerModel.dispatchControl(.init(command:.status),model:timerHost) }
        check("frequent CLI status reads never postpone scheduled work",scheduled != nil && timerModel.nextAutomaticCheckAt == scheduled)
        await timerModel.refresh()
        let stableDeadline = timerModel.nextAutomaticCheckAt
        try await Task.sleep(nanoseconds:20_000_000)
        await timerModel.refresh()
        check("display refresh preserves absolute audit deadline",timerModel.nextAutomaticCheckAt == stableDeadline)
        let idleDelay = timerModel.nextAutomaticCheckAt?.timeIntervalSinceNow ?? 0
        check("idle association retains low-frequency audit",idleDelay > 1790 && idleDelay <= 1800)
        try await timerModel.changeDeletion(true)
        let deletionIdleDelay = timerModel.nextAutomaticCheckAt?.timeIntervalSinceNow ?? 0
        check("enabling deletion does not introduce 60-second idle polling",deletionIdleDelay > 1790 && deletionIdleDelay <= 1800)
        timerModel.queueSourceRecheck()
        let recheckDelay = timerModel.nextAutomaticCheckAt?.timeIntervalSinceNow ?? 999
        check("superseded automatic plan queues a debounced check without pausing deletion",recheckDelay > 0 && recheckDelay <= 3 && timerModel.state.enabled && timerModel.state.pausedReason == nil)
        try await timerModel.changeServiceMode(.stopped)

        for unfinished in [false,true] {
            let powerFile = root.appendingPathComponent("matching-off-\(unfinished).json")
            let powerStore = try DeletionSafetyFileStore(url:powerFile)
            var powerSeed = timerSeed
            powerSeed.catalog!.matching!.enabled = false
            powerSeed.catalog!.matching!.nextAttemptAt = Date().addingTimeInterval(-60)
            powerSeed.catalog!.matching!.fingerprints = [.init(sourceID:"anchor",role:"original",checksum:"pending")]
            if unfinished {powerSeed.catalog!.matching!.lastCompletedAt = nil;powerSeed.catalog!.matching!.indexedSignatures = [:]}
            try powerStore.save(powerSeed,expectedRevision:0)
            let powerModel = ForwardSyncViewModel(stateURL:powerFile,observePhotoChanges:false)
            let powerHost = PhotoBackupViewModel(defaults:defaults,deletionSync:powerModel,loadCredentials:false,initializePhotos:false)
            powerModel.bindAutomatic(to:powerHost)
            try await powerModel.changeDeletion(true)
            let delay = powerModel.nextAutomaticCheckAt?.timeIntervalSinceNow ?? 0
            check("disabled matching ignores overdue retries and unfinished batches (\(unfinished))",delay > 1790 && delay <= 1800)
            try await powerModel.changeDeletion(false)
            check("both switches off have no idle timer (\(unfinished))",powerModel.nextAutomaticCheckAt == nil)
            try await powerModel.changeServiceMode(.stopped)
        }

        let brokenFile = root.appendingPathComponent("storage-failure.json")
        let brokenStore = try DeletionSafetyFileStore(url:brokenFile)
        var brokenSeed = seed;brokenSeed.revision = 1
        try brokenStore.save(brokenSeed,expectedRevision:0)
        let broken = ForwardSyncViewModel(stateURL:brokenFile,executionAllowed:false)
        let brokenUploads = PhotoBackupViewModel(defaults:defaults,deletionSync:broken,loadCredentials:false,initializePhotos:false)
        brokenUploads.immichServerURL = "https://test.invalid";brokenUploads.immichApiKey = "synthetic"
        brokenUploads.macUploadEnabled = true
        try FileManager.default.removeItem(at:brokenFile)
        do {try await broken.changeServiceMode(.stopped)}catch{}
        check("storage failure is visible and blocks actual upload control",!broken.safetyReady && !brokenUploads.canStart)
        print("GUI control checks: \(checks); failures: \(failures). No view mounted, no Keychain, no Photos, no network.")
        exit(failures == 0 ? 0:1)
    }
}
