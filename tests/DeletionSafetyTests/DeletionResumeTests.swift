import XCTest
@testable import DeletionSafety

final class DeletionResumeTests: XCTestCase {
    func fixture() async throws -> (ForwardSyncService, DeletionSafetyController, MemorySafetyStore, FakePhotos, FakeForwardAPI) {
        let store = MemorySafetyStore()
        let safety = try DeletionSafetyController(store:store)
        let photos = FakePhotos()
        let api = FakeForwardAPI(photos:photos)
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        try await service.enroll()
        try await safety.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow:100))
        await api.set("remote")
        await photos.setMatches([ForwardResourceMapping(sourceID:"A",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:nil,managed:false)])
        try await service.matchExisting()
        try await service.adoptMatches()
        try await safety.stop()
        return (service,safety,store,photos,api)
    }

    func assertNoWrites(_ api:FakeForwardAPI, file:StaticString = #filePath, line:UInt = #line) async {
        let calls = await api.trace()
        XCTAssertFalse(calls.contains { $0.hasPrefix("trash:") || $0.hasPrefix("restore:") },file:file,line:line)
    }

    func testExplicitResumeRechecksWithoutWritingAndPreservesMappings() async throws {
        let (service,_,store,photos,api) = try await fixture()
        let mappings = store.state.catalog!.mappings
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.resumeDeletion()
        XCTAssertNil(store.state.pausedReason)
        XCTAssertTrue(store.state.enabled)
        XCTAssertEqual(preview.plan.targets.count,1)
        XCTAssertEqual(store.state.catalog!.mappings,mappings)
        XCTAssertNil(store.state.approval)
        XCTAssertTrue(store.state.operations.isEmpty)
        await assertNoWrites(api)
    }

    func testReadFailuresAndUnsafeConditionsNeverResume() async throws {
        for failure in ["network","permission","owner","trash","empty","checksum"] {
            let (service,_,store,photos,api) = try await fixture()
            switch failure {
            case "network": await api.setFailure()
            case "permission": await photos.setFailure()
            case "owner": await api.setOwner("another-user")
            case "trash": await api.setTrashDays(6)
            case "empty": await photos.set(ids:[],deleted:["A","B","anchor"])
            default:
                await photos.set(ids:["B","anchor"],deleted:["A"])
                await api.set("remote",checksum:"changed")
            }
            do { _ = try await service.resumeDeletion(); XCTFail("resumed after " + failure) } catch {}
            XCTAssertNotNil(store.state.pausedReason,failure)
            XCTAssertFalse(store.state.enabled,failure)
            await assertNoWrites(api)
        }
    }

    func testFreshBulkWarningRequiresExactPlanApproval() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        try await safety.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow:1))
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.resumeDeletion()
        XCTAssertFalse(preview.plan.reasons.isEmpty)
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertNil(store.state.approval)
        await assertNoWrites(api)
        let plan = store.state.plan
        let reason = store.state.pausedReason
        do { _ = try await service.resumeDeletion(); XCTFail("bulk warning bypassed") }
        catch { XCTAssertEqual(error as? DeletionSafetyError,.approvalRequired) }
        XCTAssertEqual(store.state.plan,plan)
        XCTAssertEqual(store.state.pausedReason,reason)
        try await service.automaticRun()
        await assertNoWrites(api)
        // Approval still works after the rejected generic resume; use only fake assets.
        try await safety.approve(planID:preview.plan.id,fingerprint:preview.plan.fingerprint)
        try await service.apply(planID:preview.plan.id)
        let calls = await api.trace()
        XCTAssertEqual(calls.filter { $0.hasPrefix("trash:") },["trash:remote"])
    }

    func testUnconfirmedDeleteAndRestoreCannotResumeOrBeResent() async throws {
        for status:DeletionOperationStatus in [.requested,.restoreRequested] {
            let (_,_,store,photos,api) = try await fixture()
            let scope = store.state.catalog!.scope
            store.state.operations = [DeletionOperation(planID:UUID(),scope:scope,
              target:DeletionTarget(sourceIDs:["A"],remoteID:"remote",checksum:"hash"),requestedAt:Date(),status:status)]
            let safety = try DeletionSafetyController(store:store)
            let service = ForwardSyncService(safety:safety,photos:photos,api:api)
            do { _ = try await service.resumeDeletion(); XCTFail("uncertain request bypassed") }
            catch { XCTAssertEqual(error as? DeletionSafetyError,.uncertainOperation) }
            XCTAssertNotNil(store.state.pausedReason)
            XCTAssertEqual(store.state.operations[0].status,status)
            XCTAssertFalse(store.state.enabled)
            await assertNoWrites(api)
        }
    }

    func testStopOrServiceChangeDuringRecheckInvalidatesResume() async throws {
        for action in ["stop","pause","disable","settings"] {
            let (service,safety,store,_,api) = try await fixture()
            await api.setContextHook {
                switch action {
                case "stop": try await safety.stop() // Same reason, newer revision.
                case "pause": try await safety.setServiceMode(.paused)
                case "disable": try await safety.setEnabled(false)
                default: try await safety.setDeletionSettings(ForwardDeletionSettings(windowMinutes:20))
                }
            }
            do { _ = try await service.resumeDeletion(); XCTFail("newer intent lost: " + action) } catch {}
            XCTAssertNotNil(store.state.pausedReason,action)
            XCTAssertFalse(store.state.enabled,action)
            await assertNoWrites(api)
        }
    }

    func testStorageFailureKeepsDeletionStopped() async throws {
        let (service,_,store,_,api) = try await fixture()
        store.failSaveAt = store.saves + 1
        do { _ = try await service.resumeDeletion(); XCTFail("storage failure ignored") } catch {}
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertFalse(store.state.enabled)
        await assertNoWrites(api)
    }

    func testLibraryChangeDuringRemoteCheckKeepsPauseAndOriginalCatalog() async throws {
        let (service,_,store,photos,api) = try await fixture()
        let before = store.state.catalog!.currentIDs
        await photos.set(ids:["B","anchor"],deleted:["A"])
        await api.setAssetHook { await photos.set(ids:["A","B","anchor"]) }
        do { _ = try await service.resumeDeletion(); XCTFail("changed library accepted") }
        catch { XCTAssertEqual(error as? DeletionSafetyError,.matchingSourceChanged) }
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertFalse(store.state.enabled)
        XCTAssertEqual(store.state.catalog!.currentIDs,before)
        await assertNoWrites(api)
    }

    func testFailureAtEachResumePersistenceStageNeverClearsPause() async throws {
        for offset in 1...3 {
            let (service,_,store,_,api) = try await fixture()
            store.failSaveAt = store.saves + offset
            do { _ = try await service.resumeDeletion(); XCTFail("save failure ignored") } catch {}
            XCTAssertNotNil(store.state.pausedReason)
            XCTAssertFalse(store.state.enabled)
            await assertNoWrites(api)
        }
    }

    func testCancellationCannotClearPause() async throws {
        let (service,_,store,_,api) = try await fixture()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.resumeDeletion()
        }
        do { _ = try await task.value; XCTFail("cancelled check resumed deletion") } catch {}
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertFalse(store.state.enabled)
        await assertNoWrites(api)
    }

    func testCLIResumeRequiresConfirmation() throws {
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["deletion","resume"]))
        let request = try ImmiBridgeCLIInvocation.parse(["deletion","resume","--confirm"]).request
        XCTAssertEqual(request.command,.deletionResume)
        XCTAssertTrue(request.confirm)
    }

    func testCompletedProgressDisplaysOneHundredPercent() {
        for count in [1,17,16000,2000000] {
            let progress = ForwardIndexProgress(initialBuild:false,totalSources:count,indexedSources:count,completedSources:count,totalResources:count*2,matchedResources:count,pendingResources:count)
            XCTAssertEqual(progress.fractionComplete,1)
            XCTAssertEqual(progress.percentageText,"100.00%")
        }
    }
}
