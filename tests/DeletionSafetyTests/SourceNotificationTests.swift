import XCTest
@testable import DeletionSafety

final class SourceNotificationTests:XCTestCase {
    func runNotification(_ mode:String, automatic:Bool = true) async throws -> (MemorySafetyStore,FakeForwardAPI) {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        await api.setAssetHook {
            guard await safety.hasActiveExecution() else {return}
            let state = await safety.snapshot()
            guard let planID = state.plan?.id, let c = state.catalog else {return}
            if mode == "stop" {try await safety.stop();return}
            if mode == "permission" || mode == "unstable" {await safety.verifySourceNotification(planID:planID,inventory:nil,failure:mode == "permission" ? DeletionSafetyError.unsafeObservation:.matchingSourceChanged);return}
            var ids = c.currentIDs;var signatures = c.matching!.observedSignatures
            if mode == "changed" || mode == "late" {ids.insert("new-source");signatures["new-source"] = "v1"}
            if mode == "signature" {signatures["B"] = "v2"}
            await safety.verifySourceNotification(planID:mode == "late" ? UUID():planID,inventory:.init(ids:ids,deletedIDs:[],token:Data([1]),signatures:signatures))
        }
        do {
            if automatic {try await service.automaticRun()}
            else {let p = try await service.preview(onlyRelevantRemotes:true);try await safety.approve(planID:p.plan.id,fingerprint:p.plan.fingerprint);try await service.apply(planID:p.plan.id)}
        } catch {}
        return (store,api)
    }
    func testUnchangedAndLateNotificationsDoNotStopDeletion() async throws {
        for mode in ["unchanged","late"] {
            let (store,api) = try await runNotification(mode)
            XCTAssertNil(store.state.pausedReason,mode)
            XCTAssertEqual(store.state.operations.last?.status,.trashed,mode)
            let calls = await api.trace();XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote"],mode)
        }
    }
    func testActualSourceOrSignatureChangeStopsBeforeWritingAndKeepsReason() async throws {
        for mode in ["changed","signature"] {
            let (store,api) = try await runNotification(mode,automatic:false)
            XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.stalePlan.localizedDescription,mode)
            XCTAssertTrue(store.state.operations.isEmpty,mode)
            let calls = await api.trace();XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")},mode)
        }
    }
    func testNotificationReadFailureStopsAndNeverClaimsUserStopped() async throws {
        for mode in ["permission","unstable"] {
            let (store,api) = try await runNotification(mode,automatic:false)
            XCTAssertEqual(store.state.pausedReason,(mode == "permission" ? DeletionSafetyError.unsafeObservation:.stalePlan).localizedDescription)
            let calls = await api.trace();XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
        }
    }
    func testExplicitStopStillHasTheUserStopReason() async throws {
        let (store,api) = try await runNotification("stop")
        XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.cancelled.localizedDescription)
        let calls = await api.trace();XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
    }
    func testFirstFailureDuringInFlightWriteSurvivesSecondaryInterruption() async throws {
        let helper = DeletionSafetyTests();let now = Date()
        let (engine,store,backend,plan) = try await helper.setup(helper.input(2,now:now),now:now)
        await backend.setHook {await engine.reportFailure(DeletionSafetyError.stalePlan)}
        do {try await engine.execute(planID:plan.id,backend:backend,clock:{now});XCTFail()} catch {}
        XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.stalePlan.localizedDescription)
        let calls = await backend.trace();XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")}.count,1)
        XCTAssertEqual(store.state.operations.last?.status,.trashed)
    }
    func testUnexpectedCancellationIsNotAUserStop() async throws {
        let store = MemorySafetyStore();let safety = try DeletionSafetyController(store:store)
        await safety.reportFailure(CancellationError())
        XCTAssertEqual(store.state.pausedReason,DeletionSafetyError.executionInterrupted.localizedDescription)
    }
}
