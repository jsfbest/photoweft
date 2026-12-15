import XCTest
@testable import DeletionSafety

final class MissingRemoteTests:XCTestCase {
    func fixture(ambiguous:Bool = false) async throws -> (ForwardSyncService,DeletionSafetyController,MemorySafetyStore,FakePhotos,FakeForwardAPI) {
        let f = try await ForwardSyncTests().fixture()
        try await f.1.setEnabled(true)
        await f.3.set(ids:["B","anchor"],deleted:["A"])
        try await f.0.automaticRun()
        await f.4.useNotFoundErrors();await f.4.removeAsset("remote")
        if ambiguous {await f.4.useUnavailableErrors()}
        var catalog = await f.1.snapshot().catalog!
        catalog.lastHistoricalRemoteAuditAt = Date().addingTimeInterval(-1801)
        try await f.1.saveCatalog(catalog)
        do {try await f.0.automaticRun();XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.remoteAssetMissing)}
        return f
    }
    func testAmbiguousMissingOrReadPermissionResponseRequiresExplicitLocalDecision() async throws {
        let (service,_,store,_,api) = try await fixture(ambiguous:true)
        let candidates = store.state.catalog!.missingRemoteAssets!
        XCTAssertTrue(candidates[0].accessAmbiguous == true)
        try await service.automaticRun()
        XCTAssertTrue(store.state.catalog!.archivedRemoteAssets?.isEmpty != false)
        try await service.archiveMissingRemotes(expectedIDs:Set(candidates.map(\.id)))
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertTrue(store.state.catalog!.archivedRemoteAssets![0].accessAmbiguous == true)
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")},["trash:remote"])
    }
    func testConfirmedTrashMissingPausesBeforeExplicitArchiveAndCheckedResume() async throws {
        let (service,_,store,photos,api) = try await fixture()
        let before = store.state
        let candidates = before.catalog!.missingRemoteAssets!
        XCTAssertEqual(candidates.map(\.remoteID),["remote"])
        try await service.archiveMissingRemotes(expectedIDs:Set(candidates.map(\.id)))
        XCTAssertEqual(store.state.pausedReason,before.pausedReason)
        XCTAssertEqual(store.state.enabled,before.enabled)
        XCTAssertEqual(store.state.operations.count,before.operations.count)
        XCTAssertEqual(store.state.catalog!.mappings.count,before.catalog!.mappings.count)
        XCTAssertTrue(store.state.catalog!.missingRemoteAssets!.isEmpty)
        XCTAssertEqual(store.state.catalog!.archivedRemoteIDs,["remote"])
        _ = try await service.resumeDeletion()
        let gets = await api.trace().filter {$0.hasPrefix("get:")}.count
        await photos.set(ids:["A","B","anchor"])
        try await service.automaticRun()
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("get:")}.count,gets)
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")},["trash:remote"])
        XCTAssertFalse(store.state.catalog!.mappings[0].managed)
    }
    func testUnconfirmedAssetMissingCannotBecomeArchiveCandidate() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        await api.useNotFoundErrors();await api.removeAsset("remote")
        do {try await service.automaticRun();XCTFail()} catch {}
        XCTAssertTrue(store.state.catalog!.missingRemoteAssets?.isEmpty != false)
        XCTAssertTrue(store.state.catalog!.archivedRemoteAssets?.isEmpty != false)
        XCTAssertNotNil(store.state.pausedReason)
        let calls = await api.trace()
        XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
    }
    func testMissingLivePhotoRootAndMovieAreArchivedTogetherWithoutWrites() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        await api.set("remote",live:"motion");await api.set("motion",checksum:"motion-hash")
        await photos.setMatches([
            .init(sourceID:"A",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:"motion",managed:false),
            .init(sourceID:"A",role:"pairedVideo",remoteID:"motion",checksum:"motion-hash",livePhotoVideoID:nil,managed:false)
        ])
        try await service.matchExisting();try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.automaticRun()
        await api.useNotFoundErrors();await api.removeAsset("remote");await api.removeAsset("motion")
        var catalog = await safety.snapshot().catalog!
        catalog.lastHistoricalRemoteAuditAt = Date().addingTimeInterval(-1801)
        try await safety.saveCatalog(catalog)
        do {try await service.automaticRun();XCTFail()} catch {}
        let rows = store.state.catalog!.missingRemoteAssets!
        XCTAssertEqual(Set(rows.map(\.remoteID)),["remote","motion"])
        try await service.archiveMissingRemotes(expectedIDs:Set(rows.map(\.id)))
        _ = try await service.resumeDeletion()
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")},["trash:remote"])
        XCTAssertEqual(store.state.catalog!.archivedRemoteIDs,["remote","motion"])
    }
    func testArchiveRejectsReappearancePermissionNetworkAccountAndSnapshotChange() async throws {
        for failure in ["reappeared","network","account","permission","snapshot","ambiguity"] {
            let (service,_,store,photos,api) = try await fixture()
            let ids = Set(store.state.catalog!.missingRemoteAssets!.map(\.id))
            switch failure {
            case "reappeared": await api.set("remote",trashed:true)
            case "network": await api.setFailure()
            case "account": await api.setOwner("other")
            case "permission": await photos.setFailure()
            case "ambiguity": await api.useUnavailableErrors()
            default: await photos.setSignature("changed")
            }
            do {try await service.archiveMissingRemotes(expectedIDs:ids);XCTFail(failure)} catch {}
            XCTAssertTrue(store.state.catalog!.archivedRemoteAssets?.isEmpty != false,failure)
            XCTAssertEqual(store.state.operations.count,1,failure)
            XCTAssertNotNil(store.state.pausedReason,failure)
            let calls = await api.trace()
            XCTAssertEqual(calls.filter {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")},["trash:remote"],failure)
        }
    }
    func testStopDuringArchiveInvalidatesReadResults() async throws {
        let (service,safety,store,_,api) = try await fixture()
        let ids = Set(store.state.catalog!.missingRemoteAssets!.map(\.id))
        await api.setContextHook {try await safety.stop()}
        do {try await service.archiveMissingRemotes(expectedIDs:ids);XCTFail()} catch {}
        XCTAssertTrue(store.state.catalog!.archivedRemoteAssets?.isEmpty != false)
    }
    func testUncertainRequestNeverArchives() async throws {
        let (_,_,store,photos,api) = try await fixture()
        let ids = Set(store.state.catalog!.missingRemoteAssets!.map(\.id))
        store.state.operations[0].status = .requested
        let safety = try DeletionSafetyController(store:store)
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        do {try await service.archiveMissingRemotes(expectedIDs:ids);XCTFail()} catch {XCTAssertEqual(error as? DeletionSafetyError,.uncertainOperation)}
        XCTAssertTrue(store.state.catalog!.archivedRemoteAssets?.isEmpty != false)
        XCTAssertEqual(store.state.operations[0].status,.requested)
    }
    func testReviewIdentityAndPersistedArchiveSurviveRoundTrip() async throws {
        let (service,_,store,_,_) = try await fixture()
        let ids = Set(store.state.catalog!.missingRemoteAssets!.map(\.id))
        do {try await service.archiveMissingRemotes(expectedIDs:["unreviewed"]);XCTFail()} catch {}
        // A rejected direct call latches an error; a new preview restores the specific missing-resource explanation.
        do {_ = try await service.preview(onlyRelevantRemotes:true)} catch {}
        try await service.archiveMissingRemotes(expectedIDs:ids)
        let decoded = try JSONDecoder().decode(DeletionSafetyState.self,from:JSONEncoder().encode(store.state))
        XCTAssertEqual(decoded.catalog?.archivedRemoteAssets,store.state.catalog?.archivedRemoteAssets)
        XCTAssertEqual(decoded.catalog?.mappings.count,1)
        XCTAssertEqual(decoded.operations.count,1)
    }
    func testArchiveStorageFailureRetainsHistoryAndLocksFurtherExecution() async throws {
        let (service,safety,store,_,api) = try await fixture()
        let ids = Set(store.state.catalog!.missingRemoteAssets!.map(\.id))
        store.failSaveAt = store.saves + 1
        do {try await service.archiveMissingRemotes(expectedIDs:ids);XCTFail()} catch {}
        let usable = await safety.isStorageUsable()
        XCTAssertFalse(usable)
        XCTAssertTrue(store.state.catalog!.archivedRemoteAssets?.isEmpty != false)
        XCTAssertEqual(store.state.operations.count,1)
        XCTAssertEqual(store.state.catalog!.mappings.count,1)
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")},["trash:remote"])
    }
}
