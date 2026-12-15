import XCTest
@testable import DeletionSafety

final class MemorySafetyStore: DeletionSafetyPersistence, @unchecked Sendable {
    private let lock = NSLock()
    var state = DeletionSafetyState()
    var failSaveAt: Int?
    var saves = 0
    var failLoad = false
    func load() throws -> DeletionSafetyState {
        lock.lock(); defer { lock.unlock() }
        if failLoad { throw TestFault.disk }
        return state
    }
    func save(_ next: DeletionSafetyState, expectedRevision: Int) throws {
        lock.lock(); defer { lock.unlock() }
        saves += 1
        if failSaveAt == saves { throw TestFault.disk }
        guard state.revision == expectedRevision else { throw DeletionSafetyError.persistenceConflict }
        state = next
    }
}

enum TestFault: Error { case disk, network, permission }

actor FakeDeletionBackend: DeletionSafetyBackend {
    var input: DeletionObservation
    var remotes: [String: DeletionRemoteState]
    var calls: [String] = []
    var failAt: Int?
    var preserveActive = false
    var responseLost = false
    var restoreSource = false
    var trashHook: (@Sendable () async throws -> Void)?
    init(_ input: DeletionObservation) {
        self.input = input
        self.remotes = Dictionary(uniqueKeysWithValues: input.targets.map { target in
            (target.remoteID, DeletionRemoteState(id: target.remoteID, ownerID: input.scope.ownerID,
              checksum: target.checksum, isInternal: true, isTrashed: false, hasUnresolvedReferences: false))
        })
    }
    func configure(failAt: Int? = nil, preserveActive: Bool = false, responseLost: Bool = false, restoreSource: Bool = false) {
        self.failAt = failAt; self.preserveActive = preserveActive; self.responseLost = responseLost; self.restoreSource = restoreSource
    }
    func setInput(_ input: DeletionObservation) { self.input = input }
    func setRemote(_ remote: DeletionRemoteState) { remotes[remote.id] = remote }
    func setHook(_ hook: @escaping @Sendable () async throws -> Void) { trashHook = hook }
    func trace() -> [String] { calls }
    func record(_ name: String) throws {
        calls.append(name)
        if calls.count == failAt { throw TestFault.network }
    }
    func observe() throws -> DeletionObservation { try record("observe"); return input }
    func confirmSourcesDeleted(_ target: DeletionTarget) throws -> Bool { try record("sources:\(target.remoteID)"); return !restoreSource }
    func remoteState(_ id: String) throws -> DeletionRemoteState { try record("get:\(id)"); return remotes[id]! }
    func trash(_ id: String) async throws {
        try record("trash:\(id)")
        if let trashHook { try await trashHook() }
        let old = remotes[id]!
        remotes[id] = DeletionRemoteState(id: id, ownerID: old.ownerID, checksum: old.checksum,
          isInternal: old.isInternal, isTrashed: !preserveActive, hasUnresolvedReferences: old.hasUnresolvedReferences)
        if responseLost { throw TestFault.network }
    }
}

final class DeletionSafetyTests: XCTestCase {
    let scope = DeletionScope(server: "https://test.invalid/api", ownerID: "test-owner", libraryID: "test-library")
    func input(_ count: Int = 1, now: Date = Date(), baseline: Int = 1000, current: Int = 999,
               authorized: Bool = true, available: Bool = true, complete: Bool = true,
               evidence: Bool = true, trash: Bool = true, days: Int = 30, errors: [String] = [],
               scope: DeletionScope? = nil, targets: [DeletionTarget]? = nil) -> DeletionObservation {
        DeletionObservation(scope: scope ?? self.scope, observedAt: now, baselineCount: baseline,
          currentCount: current, targets: targets ?? (0..<count).map { DeletionTarget(sourceIDs: ["source-\($0)"], remoteID: "remote-\($0)", checksum: "hash-\($0)") },
          fullyAuthorized: authorized, libraryAvailable: available, scanComplete: complete,
          hasDeletionEvidence: evidence, trashEnabled: trash, trashDays: days, errors: errors)
    }
    func throwsAsync(_ expected: DeletionSafetyError? = nil, _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("Expected failure", file: file, line: line) }
        catch { if let expected { XCTAssertEqual(error as? DeletionSafetyError, expected, file: file, line: line) } }
    }
    func setup(_ observation: DeletionObservation, limits: DeletionLimits = DeletionLimits(), now: Date) async throws -> (DeletionSafetyController, MemorySafetyStore, FakeDeletionBackend, DeletionPlan) {
        let store = MemorySafetyStore(); let engine = try DeletionSafetyController(store: store)
        try await engine.setEnabled(true)
        let plan = try await engine.preview(observation, limits: limits, now: now)
        return (engine, store, FakeDeletionBackend(observation), plan)
    }

    func testDefaultsDisabledAndPreviewHasNoRemoteSideEffects() async throws {
        let engine = try DeletionSafetyController(store: MemorySafetyStore()); let t = Date(); let obs = input(now:t)
        let plan = try await engine.preview(obs, now:t); let backend = FakeDeletionBackend(obs)
        await throwsAsync(.disabled) { try await engine.execute(planID: plan.id, backend: backend, clock:{t}) }
        let calls = await backend.trace(); XCTAssertTrue(calls.isEmpty)
    }
    func testHealthySmallPlanTrashesAndVerifiesSequentially() async throws {
        let t = Date(); let (engine, store, backend, plan) = try await setup(input(2,now:t),now:t)
        try await engine.execute(planID:plan.id,backend:backend,clock:{t})
        XCTAssertEqual(store.state.operations.map(\.status),[.trashed,.trashed])
        let calls = await backend.trace(); XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")},["trash:remote-0","trash:remote-1"])
        XCTAssertNil(store.state.plan)
    }
    func testEachUnsafeObservationLatchesAndSendsZeroRequests() async throws {
        let t = Date()
        let cases = [input(now:t,authorized:false),input(now:t,available:false),input(now:t,complete:false),
                     input(now:t,evidence:false),input(now:t,trash:false),input(now:t,days:0),
                     input(now:t,days:6),input(now:t,errors:["scan failed"]),input(now:t,current:0),
                     input(now:t,baseline:0),input(now:t.addingTimeInterval(-301)),input(now:t.addingTimeInterval(1))]
        for obs in cases {
            let store = MemorySafetyStore(); let engine = try DeletionSafetyController(store:store)
            await throwsAsync(.unsafeObservation) {_ = try await engine.preview(obs,now:t)}
            XCTAssertNotNil(store.state.pausedReason)
        }
    }
    func testAbsoluteThresholdFreezesWholeBatchUntilExactApproval() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(26,now:t,baseline:10000,current:9999),now:t)
        XCTAssertFalse(plan.reasons.isEmpty)
        await throwsAsync { try await engine.execute(planID:plan.id,backend:backend,clock:{t}) }
        let calls = await backend.trace(); XCTAssertTrue(calls.isEmpty)
        XCTAssertNotNil(store.state.pausedReason)
    }
    func testApprovedMassPlanCanRunWithoutRemovingSafetyChecks() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(26,now:t,baseline:10000,current:9999),now:t)
        try await engine.approve(planID:plan.id,fingerprint:plan.fingerprint,now:t)
        try await engine.execute(planID:plan.id,backend:backend,clock:{t})
        XCTAssertEqual(store.state.operations.count,26)
    }
    func testPercentageThresholdAndSmallLibraryFloor() async throws {
        let t = Date(); let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let plan = try await engine.preview(input(6,now:t,baseline:100,current:99),now:t)
        XCTAssertFalse(plan.reasons.isEmpty)
        try await engine.cancelPlan()
        let small = try await engine.preview(input(5,now:t,baseline:100,current:99),now:t)
        XCTAssertTrue(small.reasons.isEmpty)
    }
    func testSuddenCountDropStopsEvenIfMappedCandidateSetIsSmall() async throws {
        let t = Date(); let (engine,_,_,plan) = try await setup(input(now:t,current:700),now:t)
        XCTAssertTrue(plan.reasons.contains("检测到短时间大量删除或图库数量骤降"))
        try await engine.setEnabled(false); try await engine.setEnabled(true)
        let state = await engine.snapshot(); XCTAssertNotNil(state.pausedReason)
    }
    func testRollingWindowCannotBeBypassedBySplittingBatches() async throws {
        let t = Date(); let store = MemorySafetyStore()
        store.state.operations = (0..<10).map { i in DeletionOperation(planID:UUID(),scope:scope,
          target:DeletionTarget(sourceIDs:["previous-\(i)"],remoteID:"old-\(i)",checksum:"x"),requestedAt:t.addingTimeInterval(-20),status:.trashed) }
        let engine = try DeletionSafetyController(store:store)
        let plan = try await engine.preview(input(now:t),now:t)
        XCTAssertTrue(plan.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testDayWindowSurvivesCancelAndRestart() async throws {
        let t = Date(); let store = MemorySafetyStore()
        store.state.operations = (0..<21).map { i in DeletionOperation(planID:UUID(),scope:scope,
          target:DeletionTarget(sourceIDs:["previous-\(i)"],remoteID:"old-\(i)",checksum:"x"),requestedAt:t.addingTimeInterval(-7200),status:.trashed) }
        let engine = try DeletionSafetyController(store:store); try await engine.cancelPlan()
        let restarted = try DeletionSafetyController(store:store)
        let plan = try await restarted.preview(input(now:t),now:t)
        XCTAssertTrue(plan.reasons.contains("24 小时累计删除数量或比例超限"))
    }
    func testOldWindowEntriesExpireButFutureEntriesStopExecution() async throws {
        let t = Date(); let store = MemorySafetyStore()
        store.state.operations = [DeletionOperation(planID:UUID(),scope:scope,target:DeletionTarget(sourceIDs:["past"],remoteID:"past",checksum:"x"),requestedAt:t.addingTimeInterval(-86401),status:.trashed)]
        let engine = try DeletionSafetyController(store:store)
        let plan = try await engine.preview(input(now:t),now:t); XCTAssertTrue(plan.reasons.isEmpty)
        store.state.operations[0] = DeletionOperation(planID:UUID(),scope:scope,target:DeletionTarget(sourceIDs:["future"],remoteID:"future",checksum:"x"),requestedAt:t.addingTimeInterval(1),status:.trashed)
        let restarted = try DeletionSafetyController(store:store)
        await throwsAsync(.clockMovedBackwards) {_ = try await restarted.preview(input(now:t),now:t)}
    }
    func testNoFixedRemoteResourceCapButOptionalDayCapStillCountsVariants() async throws {
        let t = Date(); let targets = (0..<51).map { DeletionTarget(sourceIDs:["same-source"],remoteID:"r-\($0)",checksum:"h") }
        let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let plan = try await engine.preview(input(now:t,targets:targets),now:t)
        XCTAssertEqual(plan.sourceCount,1); XCTAssertTrue(plan.reasons.isEmpty)
        try await engine.cancelPlan()
        let many = (0..<201).map { DeletionTarget(sourceIDs:["same-source"],remoteID:"r-\($0)",checksum:"h") }
        let dayPlan = try await engine.preview(input(now:t,targets:many),now:t)
        XCTAssertTrue(dayPlan.reasons.contains("24 小时远端资源累计超限"))
    }
    func testInvalidTargetsAndPoliciesFailClosed() async throws {
        let t = Date(); let engine = try DeletionSafetyController(store:MemorySafetyStore())
        for targets in [[DeletionTarget(sourceIDs:[],remoteID:"x",checksum:"h")],
                        [DeletionTarget(sourceIDs:["x"],remoteID:"x",checksum:"")],
                        [DeletionTarget(sourceIDs:["x","x"],remoteID:"x",checksum:"h")],
                        [DeletionTarget(sourceIDs:["x"],remoteID:"same",checksum:"h"),DeletionTarget(sourceIDs:["y"],remoteID:"same",checksum:"h")]] {
            await throwsAsync(.invalidTargets) {_ = try await engine.preview(input(now:t,targets:targets),now:t)}
        }
        var limits = DeletionLimits(); limits.perRunFraction = .nan
        await throwsAsync(.invalidLimits) {_ = try await engine.preview(input(now:t),limits:limits,now:t)}
    }
    func testScopeChangeCannotReusePlanOrApproval() async throws {
        let t = Date(); let (engine,_,backend,plan) = try await setup(input(now:t),now:t)
        let other = DeletionScope(server:scope.server,ownerID:"another-owner",libraryID:scope.libraryID)
        await backend.setInput(input(now:t,scope:other))
        await throwsAsync(.scopeChanged) {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        let calls = await backend.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
    }
    func testChangedPlanExpiryAndWrongApprovalAreRejected() async throws {
        let t = Date(); let (engine,_,backend,plan) = try await setup(input(26,now:t,baseline:10000,current:9999),now:t)
        await throwsAsync(.stalePlan) {try await engine.approve(planID:plan.id,fingerprint:"wrong",now:t)}
        await throwsAsync(.expired) {try await engine.approve(planID:plan.id,fingerprint:plan.fingerprint,now:t.addingTimeInterval(300))}
        try await engine.approve(planID:plan.id,fingerprint:plan.fingerprint,now:t)
        await throwsAsync(.expired) {try await engine.execute(planID:plan.id,backend:backend,clock:{t.addingTimeInterval(301)})}
    }
    func testSourceRestoredStopsEntireQueue() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.configure(restoreSource:true)
        await throwsAsync(.sourcePresent) {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        XCTAssertTrue(store.state.operations.isEmpty)
    }
    func testRemoteIdentityOwnerChecksumLibraryAndReferencesMustMatch() async throws {
        let t = Date()
        for variant in 0..<4 {
            let (engine,store,backend,plan) = try await setup(input(now:t),now:t)
            await backend.setRemote(DeletionRemoteState(id:"remote-0",ownerID:variant == 0 ? "other" : scope.ownerID,
              checksum:variant == 1 ? "other" : "hash-0",isInternal:variant != 2,isTrashed:false,hasUnresolvedReferences:variant == 3))
            await throwsAsync(.remoteMismatch) {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
            XCTAssertTrue(store.state.operations.isEmpty)
        }
    }
    func testNetworkFailureAtEveryBoundaryStopsFollowingDeletes() async throws {
        let t = Date()
        // Each call in the successful two-target trace is an independent fault injection point.
        for failAt in 1...15 {
            let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
            await backend.configure(failAt:failAt)
            await throwsAsync {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
            XCTAssertNotNil(store.state.pausedReason)
            let calls = await backend.trace(); XCTAssertEqual(calls.count,failAt)
        }
    }
    func testUnconfirmedTrashStopsBeforeNextItem() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.configure(preserveActive:true)
        await throwsAsync(.unconfirmedResult) {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        XCTAssertEqual(store.state.operations.count,1); XCTAssertEqual(store.state.operations[0].status,.requested)
    }
    func testLostResponseCannotRetryAndCanOnlyReconcileReadOnly() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.configure(responseLost:true)
        await throwsAsync {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        let restarted = try DeletionSafetyController(store:store)
        await throwsAsync {try await restarted.execute(planID:plan.id,backend:backend,clock:{t})}
        try await restarted.reconcile(backend:backend)
        XCTAssertEqual(store.state.operations[0].status,.trashed)
        XCTAssertNotNil(store.state.pausedReason)
        let calls = await backend.trace(); XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")}.count,1)
    }
    func testDiskFailureBeforeIntentPreventsRequest() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(now:t),now:t)
        store.failSaveAt = store.saves + 1
        await throwsAsync {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        let calls = await backend.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
        await throwsAsync {try await engine.cancelPlan()}
    }
    func testDiskFailureAfterRequestPreservesUncertainIntentAndStopsNext() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        store.failSaveAt = store.saves + 2
        await throwsAsync {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        XCTAssertEqual(store.state.operations.count,1); XCTAssertEqual(store.state.operations[0].status,.requested)
    }
    func testUserStopDuringRequestSurvivesRestart() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.setHook {try await engine.stop()}
        await throwsAsync(.cancelled) {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        let restarted = try DeletionSafetyController(store:store)
        let restartedState = await restarted.snapshot(); XCTAssertNotNil(restartedState.pausedReason)
        let calls = await backend.trace(); XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")}.count,1)
    }
    func testConcurrentExecutionCannotInterleave() async throws {
        let t = Date(); let (engine,_,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.setHook {
            do { try await engine.execute(planID:plan.id,backend:backend,clock:{t}); XCTFail("Concurrent run allowed") }
            catch {XCTAssertEqual(error as? DeletionSafetyError,.busy)}
        }
        try await engine.execute(planID:plan.id,backend:backend,clock:{t})
    }
    func testAlreadyTrashedDoesNotIssueAnotherRequest() async throws {
        let t = Date(); let (engine,_,backend,plan) = try await setup(input(now:t),now:t)
        await backend.setRemote(DeletionRemoteState(id:"remote-0",ownerID:scope.ownerID,checksum:"hash-0",isInternal:true,isTrashed:true,hasUnresolvedReferences:false))
        try await engine.execute(planID:plan.id,backend:backend,clock:{t})
        let calls = await backend.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
    }
    func testHealthyPreviewDoesNotClearErrorLatch() async throws {
        let t = Date(); let engine = try DeletionSafetyController(store:MemorySafetyStore())
        await throwsAsync {_ = try await engine.preview(input(now:t,complete:false),now:t)}
        let plan = try await engine.preview(input(now:t),now:t)
        await throwsAsync(.paused) {try await engine.approve(planID:plan.id,fingerprint:plan.fingerprint,now:t)}
        try await engine.cancelPlan()
        _ = try await engine.preview(input(now:t),now:t)
        let finalState = await engine.snapshot(); XCTAssertNotNil(finalState.pausedReason)
    }
    func testExternalStoreRevisionChangeStopsBeforeRequest() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(now:t),now:t)
        store.state.revision += 1
        await throwsAsync {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        let calls = await backend.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
    }
    func testCorruptFileNeverResetsStateToEmpty() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let url = directory.appendingPathComponent("safety.json")
        let store = try DeletionSafetyFileStore(url:url)
        try Data("broken".utf8).write(to:url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try DeletionSafetyController(store:store))
    }
    func testFileRoundTripAndOptimisticLocking() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let url = directory.appendingPathComponent("safety.json")
        let a = try DeletionSafetyFileStore(url:url); let b = try DeletionSafetyFileStore(url:url)
        var state = try a.load(); state.pausedReason = "test pause"; state.revision += 1
        try a.save(state,expectedRevision:0)
        XCTAssertEqual(try b.load().pausedReason,"test pause")
        XCTAssertThrowsError(try b.save(state,expectedRevision:0))
        let attributes = try FileManager.default.attributesOfItem(atPath:url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue,0o600)
    }
    func testInvalidLaterTargetBlocksWholeBatchBeforeAnyDelete() async throws {
        let t = Date(); let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.setRemote(DeletionRemoteState(id:"remote-1",ownerID:"wrong-owner",checksum:"hash-1",isInternal:true,isTrashed:false,hasUnresolvedReferences:false))
        await throwsAsync(.remoteMismatch) {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        XCTAssertTrue(store.state.operations.isEmpty)
        let calls = await backend.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
    }
    func testRestartDisarmsAutomaticDeletionEvenIfPreviousStopCouldNotPersist() async throws {
        let t = Date();let (_,store,_,_) = try await setup(input(now:t),now:t)
        let restarted = try DeletionSafetyController(store:store)
        let state = await restarted.snapshot()
        XCTAssertFalse(state.enabled);XCTAssertNil(state.approval);XCTAssertNotNil(state.pausedReason)
    }
    func testMissingPreviouslyInitializedStateFileDoesNotResetProtection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let url = directory.appendingPathComponent("safety.json")
        _ = try DeletionSafetyFileStore(url:url)
        try FileManager.default.removeItem(at:url)
        XCTAssertThrowsError(try DeletionSafetyFileStore(url:url))
    }
    func testRecentMassDeletionDetectedEvenIfNewPhotosKeepTotalCountStable() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        var observed = input(now:t,baseline:1000,current:1000)
        observed.previousCount = 1000;observed.recentDeletedCount = 100
        let plan = try await engine.preview(observed,now:t)
        XCTAssertTrue(plan.reasons.contains("检测到短时间大量删除或图库数量骤降"))
    }
    func testAfterRestartMassPlanStillNeedsReview() async throws {
        let t = Date();let (_,store,_,plan) = try await setup(input(26,now:t,baseline:10000,current:9999),now:t)
        let restarted = try DeletionSafetyController(store:store)
        try await restarted.setEnabled(true)
        let state = await restarted.snapshot();XCTAssertEqual(state.plan?.id,plan.id);XCTAssertNotNil(state.pausedReason)
    }
    func testUncertainRequestThatDidNotApplyRequiresReadOnlyReconciliation() async throws {
        let t = Date();let (engine,store,backend,plan) = try await setup(input(now:t),now:t)
        await backend.configure(preserveActive:true)
        await throwsAsync {try await engine.execute(planID:plan.id,backend:backend,clock:{t})}
        await throwsAsync(.uncertainOperation) {try await engine.reconcile(backend:backend)}
        XCTAssertEqual(store.state.operations[0].status,.requested)
        XCTAssertNotNil(store.state.pausedReason)
        let calls = await backend.trace();XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")}.count,1)
    }

}
