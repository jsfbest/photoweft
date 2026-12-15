import XCTest
@testable import DeletionSafety

private actor OncePhotoChange {
    var fired = false
    func take() -> Bool {guard !fired else {return false};fired = true;return true}
}

final class ContinuousDeletionTests:XCTestCase {
    func fixture(third:Bool = false) async throws -> (ForwardSyncService,DeletionSafetyController,MemorySafetyStore,FakePhotos,FakeForwardAPI) {
        let f = try await ForwardSyncTests().fixture()
        await f.4.set("remote-B",checksum:"hash-B")
        var matches:[ForwardResourceMapping] = [
            .init(sourceID:"A",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:nil,managed:false),
            .init(sourceID:"B",role:"original",remoteID:"remote-B",checksum:"hash-B",livePhotoVideoID:nil,managed:false)
        ]
        if third {
            await f.3.set(ids:["A","B","C","anchor"]);await f.4.set("remote-C",checksum:"hash-C")
            matches.append(.init(sourceID:"C",role:"original",remoteID:"remote-C",checksum:"hash-C",livePhotoVideoID:nil,managed:false))
        }
        await f.3.setMatches(matches);try await f.0.matchExisting();try await f.1.setEnabled(true)
        return f
    }
    func testSecondDeletionDuringConfirmedFirstWriteRequeuesAndCompletesWithoutUserResume() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        let once = OncePhotoChange()
        await photos.set(ids:["B","anchor"],deleted:["A"])
        await api.setAssetHook {
            guard await safety.hasActiveExecution(), (await api.trace()).contains("trash:remote"), await once.take() else {return}
            await photos.set(ids:["anchor"],deleted:["A","B"])
            let state = await safety.snapshot();let c = state.catalog!
            let inventory = try await photos.matchingInventory(since:c.token,knownIDs:c.currentIDs,signatures:c.matching!.observedSignatures)
            await safety.verifySourceNotification(planID:state.plan!.id,inventory:inventory)
        }
        do {try await service.automaticRun();XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        XCTAssertNil(store.state.pausedReason);XCTAssertTrue(store.state.enabled)
        XCTAssertNil(store.state.plan)
        XCTAssertEqual(store.state.operations.map(\.status),[.trashed])
        try await service.automaticRun() // the next event/debounce pass, without a resume action
        XCTAssertNil(store.state.pausedReason)
        XCTAssertEqual(store.state.operations.map(\.status),[.trashed,.trashed])
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote","trash:remote-B"])
    }
    func testSourceChangeCaughtByPreflightAlsoRequeuesWithoutNotification() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let once = OncePhotoChange()
        await api.setContextHook {
            if await safety.hasActiveExecution(), await once.take() {await photos.set(ids:["anchor"],deleted:["A","B"])}
        }
        do {try await service.automaticRun();XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        XCTAssertNil(store.state.pausedReason);XCTAssertTrue(store.state.operations.isEmpty)
        try await service.automaticRun()
        XCTAssertEqual(store.state.operations.count,2)
        XCTAssertNil(store.state.pausedReason)
    }
    func testNewlyAccumulatedDeletionsStillFreezeWholeNextBatch() async throws {
        let (service,safety,store,photos,api) = try await fixture(third:true)
        try await safety.setDeletionSettings(.init(maximumPercentInWindow:70))
        let once = OncePhotoChange()
        await photos.set(ids:["B","C","anchor"],deleted:["A"])
        await api.setAssetHook {
            guard await safety.hasActiveExecution(), (await api.trace()).contains("trash:remote"), await once.take() else {return}
            await photos.set(ids:["anchor"],deleted:["A","B","C"])
            let state = await safety.snapshot();let c = state.catalog!
            let inventory = try await photos.matchingInventory(since:c.token,knownIDs:c.currentIDs,signatures:c.matching!.observedSignatures)
            await safety.verifySourceNotification(planID:state.plan!.id,inventory:inventory)
        }
        do {try await service.automaticRun()} catch {XCTAssertEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        try await service.automaticRun()
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertTrue(store.state.plan!.reasons.contains("短时间累计删除数量或比例超限"))
        XCTAssertEqual(Set(store.state.plan!.targets.map(\.remoteID)),["remote-B","remote-C"])
        let calls = await api.trace();XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote"])
    }
    func testActualWriteFailureDuringSourceChangeIsUncertainAndNeverRequeued() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        await photos.set(ids:["B","anchor"],deleted:["A"])
        await api.setTrashHook {
            await photos.set(ids:["anchor"],deleted:["A","B"])
            let state = await safety.snapshot();let c = state.catalog!
            let inventory = try await photos.matchingInventory(since:c.token,knownIDs:c.currentIDs,signatures:c.matching!.observedSignatures)
            await safety.verifySourceNotification(planID:state.plan!.id,inventory:inventory)
            throw URLError(.timedOut)
        }
        do {try await service.automaticRun();XCTFail()} catch {XCTAssertNotEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertEqual(store.state.operations.last?.status,.requested)
        try await service.automaticRun()
        let calls = await api.trace();XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote"])
    }
    func testSourceChangesWhileIndexingKeepAutoPermissionAndRetryFreshBatch() async throws {
        let (service,safety,store,photos,_) = try await ContinuousMatchingTests().fixture()
        try await safety.setEnabled(true);await photos.configure(changeWhileHashing:true)
        do {try await service.automaticRun();XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        XCTAssertNil(store.state.pausedReason);XCTAssertTrue(store.state.enabled)
        await photos.configure()
        try await service.automaticRun()
        XCTAssertEqual(store.state.catalog!.matching!.indexedSignatures.count,2)
        XCTAssertNil(store.state.pausedReason)
    }
    func testApprovedPlanCannotUseAutomaticReplanningMode() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let p = try await service.preview(onlyRelevantRemotes:true)
        try await safety.approve(planID:p.plan.id,fingerprint:p.plan.fingerprint)
        do {try await service.apply(planID:p.plan.id,automaticReplanning:true);XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.approvalRequired)}
        XCTAssertNotNil(store.state.pausedReason)
        let calls = await api.trace();XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
    }
    func testSecondRestoreDuringFirstRestoreRequeuesWithoutDuplicatingWrites() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        await photos.set(ids:["anchor"],deleted:["A","B"])
        try await service.automaticRun()
        await photos.set(ids:["A","anchor"])
        let once = OncePhotoChange()
        await api.setAssetHook {
            guard await safety.hasActiveExecution(), (await api.trace()).contains("restore:remote"), await once.take() else {return}
            await photos.set(ids:["A","B","anchor"])
            let state = await safety.snapshot();let c = state.catalog!
            let inventory = try await photos.matchingInventory(since:c.token,knownIDs:c.currentIDs,signatures:c.matching!.observedSignatures)
            await safety.verifySourceNotification(planID:state.plan!.id,inventory:inventory)
        }
        do {try await service.automaticRun();XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        XCTAssertNil(store.state.pausedReason);XCTAssertTrue(store.state.enabled)
        XCTAssertEqual(store.state.operations.last?.status,.restored)
        try await service.automaticRun()
        let calls = await api.trace();XCTAssertEqual(calls.filter {$0.hasPrefix("restore:")},["restore:remote","restore:remote-B"])
        XCTAssertNil(store.state.pausedReason)
        XCTAssertEqual(store.state.operations.count,4)
    }
}
