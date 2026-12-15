import XCTest
@testable import DeletionSafety

final class ServiceLifecycleTests: XCTestCase {
    func testLatestFailureDetailsPersistAndNeverIncludeArbitraryErrorText() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        let error = NSError(domain:"PrivateServer",code:42,userInfo:[
          NSLocalizedDescriptionKey:"private-body-value https://secret.invalid"
        ])
        await engine.reportFailure(error,stage:"关联检查")
        let failure = try XCTUnwrap(store.state.lastFailure)
        XCTAssertEqual(failure.stage,"关联检查")
        XCTAssertEqual(failure.summary,"未分类错误")
        XCTAssertEqual(failure.errorDomain,"PrivateServer")
        XCTAssertEqual(failure.errorCode,42)
        XCTAssertFalse(failure.summary.contains("private-body-value"))
        XCTAssertFalse(failure.summary.contains("secret.invalid"))

        let restarted = try DeletionSafetyController(store:store)
        let snapshot = await restarted.snapshot()
        XCTAssertEqual(snapshot.lastFailure,failure)
        XCTAssertNotNil(snapshot.pausedReason)
    }
    func testNetworkRetryFailureStoresAttemptAndUnderlyingCodes() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        let underlying = NSError(domain:"kCFErrorDomainCFNetwork",code:-9816)
        let error = NSError(domain:NSURLErrorDomain,code:NSURLErrorSecureConnectionFailed,
          userInfo:[NSUnderlyingErrorKey:underlying])
        await engine.reportFailure(ForwardRequestFailure(error:error,attempts:3),stage:"关联检查")
        let failure = try XCTUnwrap(store.state.lastFailure)
        XCTAssertEqual(failure.summary,"安全连接失败（TLS、证书或本地代理中断）")
        XCTAssertEqual(failure.errorDomain,NSURLErrorDomain)
        XCTAssertEqual(failure.errorCode,NSURLErrorSecureConnectionFailed)
        XCTAssertEqual(failure.underlyingDomain,"kCFErrorDomainCFNetwork")
        XCTAssertEqual(failure.underlyingCode,-9816)
        XCTAssertEqual(failure.attempts,3)
    }
    func testIdlePhotosPermissionLossStaysPausedAcrossSwitchesAndRestart() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        try await engine.setEnabled(true)
        await engine.pauseForMissingPhotosAuthorization()
        XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.photoAuthorizationRevoked.localizedDescription)
        let revision = store.state.revision
        await engine.pauseForMissingPhotosAuthorization()
        XCTAssertEqual(store.state.revision,revision)
        try await engine.setEnabled(false);try await engine.setEnabled(true)
        XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.photoAuthorizationRevoked.localizedDescription)
        try await engine.cancelPlan()
        XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.photoAuthorizationRevoked.localizedDescription)
        let restarted = try DeletionSafetyController(store:store)
        let snapshot = await restarted.snapshot()
        XCTAssertFalse(snapshot.enabled)
        XCTAssertEqual(snapshot.pausedReason,DeletionSafetyError.photoAuthorizationRevoked.localizedDescription)
    }
    func input(_ now:Date) -> DeletionObservation {
        DeletionObservation(scope:DeletionScope(server:"https://test.invalid",ownerID:"test",libraryID:"test"),observedAt:now,baselineCount:1000,currentCount:999,
          targets:[DeletionTarget(sourceIDs:["A"],remoteID:"remote",checksum:"h")],fullyAuthorized:true,libraryAvailable:true,scanComplete:true,hasDeletionEvidence:true,trashEnabled:true,trashDays:30,errors:[])
    }
    func testStopAndStartPreserveFeatureFlagsAndSafetyPause() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        try await engine.setEnabled(true);try await engine.stop()
        let original = store.state.pausedReason
        try await engine.setServiceMode(.stopped);try await engine.setServiceMode(.running)
        XCTAssertTrue(store.state.enabled);XCTAssertEqual(store.state.pausedReason,original)
    }
    func testStoppedServiceCannotExecuteOrCreateNetworkTraffic() async throws {
        let t = Date();let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        try await engine.setEnabled(true);let plan = try await engine.preview(input(t),now:t)
        try await engine.setServiceMode(.stopped)
        let backend = FakeDeletionBackend(input(t))
        do {try await engine.execute(planID:plan.id,backend:backend,clock:{t});XCTFail()}catch{XCTAssertEqual(error as? DeletionSafetyError,.serviceNotRunning)}
        let calls = await backend.trace();XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(store.state.pausedReason)
    }
    func testStoppingDuringRequestPreventsNextRequestAndKeepsIntent() async throws {
        let t = Date();let fixture = DeletionSafetyTests()
        let (engine,store,backend,plan) = try await fixture.setup(fixture.input(2,now:t),now:t)
        await backend.setHook { try await engine.setServiceMode(.stopped) }
        do {try await engine.execute(planID:plan.id,backend:backend,clock:{t});XCTFail()}catch{}
        let calls = await backend.trace();XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")}.count,1)
        XCTAssertEqual(store.state.operations.count,1)
        XCTAssertNotNil(store.state.pausedReason)
    }
    func testStopModePersistsAndRestartDoesNotRestoreApproval() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        try await engine.setEnabled(true);try await engine.setServiceMode(.paused)
        let restarted = try DeletionSafetyController(store:store)
        let snapshot = await restarted.snapshot()
        XCTAssertEqual(snapshot.effectiveServiceMode,.paused);XCTAssertFalse(snapshot.enabled);XCTAssertNil(snapshot.approval)
    }
    func testExpiredPlanCannotRestoreBeforeFailingDeleteExecution() async throws {
        let t = Date();let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        try await engine.setEnabled(true)
        let target = input(t).targets[0]
        let plan = try await engine.preview(input(t),now:t,restoreTargets:[target])
        let backend = FakeDeletionBackend(input(t))
        do {try await engine.restore([target],backend:backend,planID:plan.id,clock:{t.addingTimeInterval(301)});XCTFail()}
        catch{XCTAssertEqual(error as? DeletionSafetyError,.expired)}
        let calls = await backend.trace();XCTAssertTrue(calls.isEmpty)
    }
    func testStorageFailureIsObservableAndRejectsFurtherControls() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        store.failSaveAt = 1
        do {try await engine.setServiceMode(.stopped);XCTFail()}catch{}
        let ready = await engine.isStorageUsable();XCTAssertFalse(ready)
        do {try await engine.setServiceMode(.running);XCTFail()}catch{}
    }
}
