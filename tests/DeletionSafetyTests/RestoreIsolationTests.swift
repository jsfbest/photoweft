import XCTest
@testable import DeletionSafety

final class RestoreIsolationTests:XCTestCase {
    func fixture() async throws -> (ForwardSyncService,DeletionSafetyController,MemorySafetyStore,FakePhotos,FakeForwardAPI) {
        let f = try await ForwardSyncTests().fixture()
        await f.4.set("remote-B",checksum:"hash-B")
        await f.3.setMatches([
            .init(sourceID:"A",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:nil,managed:false),
            .init(sourceID:"B",role:"original",remoteID:"remote-B",checksum:"hash-B",livePhotoVideoID:nil,managed:false)
        ])
        try await f.0.matchExisting();try await f.1.setEnabled(true)
        await f.3.set(ids:["anchor"],deleted:["A","B"])
        try await f.0.automaticRun()
        XCTAssertEqual(f.2.state.operations.count,2)
        XCTAssertEqual(f.2.state.operations[0].planID,f.2.state.operations[1].planID)
        return f
    }
    func testManualRestoreOnlyVoidsTheAffectedAssetNotItsSibling() async throws {
        let (service,_,store,photos,api) = try await fixture()
        await api.set("remote",trashed:false)
        _ = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertTrue(store.state.catalog!.voidedTrashPlans.isEmpty)
        XCTAssertEqual(store.state.catalog!.voidedTrashOperations?.count,1)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let next = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertEqual(next.restores.map(\.remoteID),["remote-B"])
        try await service.apply(planID:next.plan.id)
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("restore:")},["restore:remote-B"])
    }
    func testManualRetrashStillCannotResurrectThatAsset() async throws {
        let (service,_,store,photos,api) = try await fixture()
        await api.set("remote",trashed:false)
        _ = try await service.preview(onlyRelevantRemotes:true)
        await api.set("remote",trashed:true)
        await photos.set(ids:["A","B","anchor"])
        let next = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertEqual(next.restores.map(\.remoteID),["remote-B"])
        XCTAssertTrue(next.catalog.conflicts.contains("remote"))
        let loaded = try JSONDecoder().decode(DeletionSafetyState.self,from:JSONEncoder().encode(store.state))
        XCTAssertEqual(loaded.catalog!.voidedTrashOperations,store.state.catalog!.voidedTrashOperations)
    }
    func testLegacyBatchExceptionsRemainProtectedAndVisible() async throws {
        let (service,safety,store,photos,_) = try await fixture()
        var catalog = store.state.catalog!
        let legacy = store.state.operations[0].planID
        catalog.voidedTrashPlans = [legacy]
        try await safety.saveCatalog(catalog)
        await photos.set(ids:["A","B","anchor"])
        let next = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertTrue(next.restores.isEmpty)
        XCTAssertEqual(Set(next.catalog.conflicts),["remote","remote-B"])
        XCTAssertEqual(next.catalog.voidedTrashPlans,[legacy])
    }
}
