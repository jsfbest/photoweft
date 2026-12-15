import XCTest
@testable import DeletionSafety

final class PartialPreviewTests:XCTestCase {
    func testPartialPreviewKeepsUnexaminedLivePhotoConflictAndManagementDecision() async throws {
        let (service,_,store,_,api) = try await ForwardSyncTests().fixture()
        await api.set("remote",live:"missing-pair")
        _ = try await service.preview()
        XCTAssertEqual(store.state.catalog!.conflicts,["remote"])
        let mappings = store.state.catalog!.mappings
        _ = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertEqual(store.state.catalog!.conflicts,["remote"])
        XCTAssertEqual(store.state.catalog!.mappings,mappings)
    }
    func testPartialPreviewKeepsUnexaminedManualTrashSuppression() async throws {
        let (service,_,store,_,api) = try await ForwardSyncTests().fixture()
        await api.set("remote",trashed:true)
        _ = try await service.preview()
        XCTAssertEqual(store.state.catalog!.suppressedSourceIDs,["A"])
        _ = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertEqual(store.state.catalog!.suppressedSourceIDs,["A"])
        XCTAssertTrue(store.state.operations.isEmpty)
    }
    func testCheckedHealthyReferenceCanClearItsOwnWarningOnly() throws {
        let scope = DeletionScope(server:"test",ownerID:"owner",libraryID:"library")
        var c = ForwardSyncCatalog(scope:scope,baselineCount:100,token:Data([1]),currentIDs:["A","B"],lastHealthyAt:Date())
        c.mappings = [
            .init(sourceID:"A",role:"original",remoteID:"a",checksum:"hash-a",livePhotoVideoID:nil,managed:true),
            .init(sourceID:"B",role:"original",remoteID:"b",checksum:"hash-b",livePhotoVideoID:nil,managed:true)
        ]
        c.conflicts = ["a","b"];c.suppressedSourceIDs = ["A","B"]
        let remote = ForwardRemoteAsset(id:"a",ownerID:"owner",checksum:"hash-a",libraryID:nil,isTrashed:false,livePhotoVideoID:nil)
        _ = try c.plan(remotes:["a":remote],operations:[],consideredRemoteIDs:["a"])
        XCTAssertEqual(c.conflicts,["b"])
        XCTAssertEqual(c.suppressedSourceIDs,["B"])
    }
    func testSharedSourceSuppressionSurvivesUntilOtherVersionIsChecked() throws {
        let scope = DeletionScope(server:"test",ownerID:"owner",libraryID:"library")
        var c = ForwardSyncCatalog(scope:scope,baselineCount:100,token:Data([1]),currentIDs:["A"],lastHealthyAt:Date())
        c.mappings = [
            .init(sourceID:"A",role:"original",remoteID:"a",checksum:"h1",livePhotoVideoID:nil,managed:true),
            .init(sourceID:"A",role:"edited",remoteID:"b",checksum:"h2",livePhotoVideoID:nil,managed:true)
        ]
        c.suppressedSourceIDs = ["A"]
        let a = ForwardRemoteAsset(id:"a",ownerID:"owner",checksum:"h1",libraryID:nil,isTrashed:false,livePhotoVideoID:nil)
        _ = try c.plan(remotes:["a":a],operations:[],consideredRemoteIDs:["a"])
        XCTAssertEqual(c.suppressedSourceIDs,["A"])
        let b = ForwardRemoteAsset(id:"b",ownerID:"owner",checksum:"h2",libraryID:nil,isTrashed:false,livePhotoVideoID:nil)
        _ = try c.plan(remotes:["a":a,"b":b],operations:[])
        XCTAssertTrue(c.suppressedSourceIDs.isEmpty)
    }
}
