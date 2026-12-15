import XCTest
@testable import DeletionSafety

final class MatchClassificationTests:XCTestCase {
    func testLegacyBurstCompanionsLeaveQueueWithoutLosingAssetsOrHashesAndSelectedFramesReturn() async throws {
        let (service,safety,store,photos,api) = try await ContinuousMatchingTests().fixture()
        await api.publish("anchor-v1",id:"anchor-remote")
        _ = try await service.synchronizeMatching()
        var catalog = store.state.catalog!
        catalog.matching!.burstClassificationVersion = nil
        try await safety.saveCatalog(catalog)
        let history = await photos.hashHistory()
        await photos.setBurstCompanions(["A"])
        _ = try await service.synchronizeMatching(allowHashing:false)
        let classified = store.state.catalog!
        XCTAssertEqual(classified.currentIDs,["A","anchor"])
        XCTAssertEqual(classified.matching!.burstCompanionSourceIDs,["A"])
        XCTAssertEqual(classified.matching!.progress(in:classified).unassociatedSources,0)
        XCTAssertEqual(classified.matching!.progress(in:classified).burstCompanionSources,1)
        XCTAssertEqual(classified.matching!.progress(in:classified).optionalVariantResources,0)
        XCTAssertTrue(classified.matching!.unmatched(in:classified).isEmpty)
        XCTAssertNil(classified.matching!.nextAttemptAt)
        XCTAssertNil(classified.matching!.continuationDelay(in:classified,allowHashing:true))
        // A representative/user-selected frame is eligible again without discarding its hash.
        await photos.setBurstCompanions([])
        await api.publish("A-v1",id:"selected-frame")
        _ = try await service.synchronizeMatching(allowHashing:false)
        XCTAssertTrue(store.state.catalog!.mappings.contains {$0.remoteID == "selected-frame"})
        XCTAssertTrue(store.state.catalog!.matching!.burstCompanionSourceIDs!.isEmpty)
        let after = await photos.hashHistory();XCTAssertEqual(after,history)
        XCTAssertTrue(store.state.operations.isEmpty)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }
    func testFullMetadataAuditPreservesHashesAndDoesNotInventDeletionEvidence() async throws {
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture()
        _ = try await service.synchronizeMatching()
        let hashes = await photos.hashHistory()
        let reads = await photos.reads()
        await photos.removeWithoutDeletionEvidence("A")
        _ = try await service.synchronizeMatching(allowHashing:false,fullInventory:true)
        let nextReads = await photos.reads()
        let afterHashes = await photos.hashHistory()
        XCTAssertEqual(nextReads.0,reads.0 + 1)
        XCTAssertEqual(afterHashes,hashes)
        XCTAssertFalse(store.state.catalog!.currentIDs.contains("A"))
        XCTAssertFalse(store.state.catalog!.knownDeletedIDs.contains("A"))
        XCTAssertTrue(store.state.operations.isEmpty)
        XCTAssertFalse(store.state.enabled)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
        XCTAssertEqual(try ImmiBridgeCLIInvocation.parse(["audit"]).request.command,.audit)
    }
    func testCoveredVariantsAndAuxiliariesLeaveRetryQueueButNewVariantsGetOneCheck() async throws {
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture()
        await photos.setResources("A",[
          .init(sourceID:"A",role:"original",checksum:"raw"),
          .init(sourceID:"A",role:"edited",checksum:"rendered"),
          .init(sourceID:"A",role:"adjustments",checksum:"sidecar")])
        await api.publish("rendered",id:"remote-edited")
        let t = Date();_ = try await service.synchronizeMatching(now:t)
        let first = await api.trace()
        XCTAssertFalse(first.contains {$0.checksum == "sidecar"})
        XCTAssertEqual(first.filter {$0.checksum == "raw"}.count,1)
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(301))
        let second = await api.trace()
        XCTAssertEqual(second.filter {$0.checksum == "raw"}.count,1)
        XCTAssertFalse(second.contains {$0.checksum == "sidecar"})
        let progress = store.state.catalog!.matching!.progress(in:store.state.catalog!)
        XCTAssertEqual(progress.unassociatedSources,1) // anchor only
        XCTAssertEqual(progress.optionalVariantResources,1)
        XCTAssertEqual(progress.auxiliaryResources,1)
        await photos.add("A",version:"v2")
        await photos.setResources("A",[.init(sourceID:"A",role:"edited",checksum:"new-rendered")])
        await api.publish("new-rendered",id:"remote-new")
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(302))
        XCTAssertTrue(store.state.catalog!.mappings.contains {$0.remoteID == "remote-new"})
        XCTAssertFalse(store.state.enabled)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }

    func testMissingLiveVideoRemainsActionableAndVideoAloneDoesNotCoverPhoto() {
        let scope = DeletionScope(server:"test",ownerID:"owner",libraryID:"photos")
        var c = ForwardSyncCatalog(scope:scope,baselineCount:3,token:Data([1]),currentIDs:["A","B","C"],lastHealthyAt:Date())
        c.mappings = [
          .init(sourceID:"A",role:"original",remoteID:"still",checksum:"s",livePhotoVideoID:"required-video",managed:true),
          .init(sourceID:"B",role:"pairedVideo",remoteID:"only-motion",checksum:"v",livePhotoVideoID:nil,managed:true),
          .init(sourceID:"C",role:"edited",remoteID:"edited",checksum:"edited",livePhotoVideoID:nil,managed:true)]
        var m = ForwardMatchingState()
        m.fingerprints = [
          .init(sourceID:"A",role:"pairedVideo",checksum:"missing-motion"),
          .init(sourceID:"A",role:"adjustments",checksum:"aae"),
          .init(sourceID:"B",role:"original",checksum:"missing-still"),
          .init(sourceID:"C",role:"original",checksum:"optional-raw")]
        for id in c.currentIDs {m.indexedSignatures[id] = "v";m.observedSignatures[id] = "v"}
        m.lookupCompletedKeys = m.fingerprints.map(\.key)
        XCTAssertEqual(Set(m.unmatched(in:c).map(\.checksum)),["missing-motion","missing-still"])
        XCTAssertTrue(m.unattempted(in:c).isEmpty)
        XCTAssertEqual(m.progress(in:c).missingPairSources,1)
        XCTAssertEqual(m.progress(in:c).unassociatedSources,1)
        XCTAssertEqual(m.progress(in:c).fractionComplete,1)
    }

    func testAuxiliaryCacheDoesNotPreventInitialCheckCompletionOrForceMediaQueries() async throws {
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture(ids:["A"])
        await photos.setResources("A",[.init(sourceID:"A",role:"original",checksum:"photo"),.init(sourceID:"A",role:"adjustments",checksum:"aae")])
        await api.publish("photo",id:"remote")
        try await service.matchExisting()
        let calls = await api.trace();XCTAssertEqual(calls.map(\.checksum),["photo"])
        let catalog = store.state.catalog!
        XCTAssertEqual(catalog.matching!.progress(in:catalog).fractionComplete,1)
        XCTAssertTrue(catalog.matching!.unmatched(in:catalog).isEmpty)
        XCTAssertNil(catalog.matching!.continuationDelay(in:catalog,allowHashing:true))
    }

    func testReadOnlyDiagnosisDistinguishesTrashContentMismatchExternalAndAbsent() async throws {
        for status in ["exact_active_asset","exact_asset_in_trash","exact_external_asset","same_filename_different_content","not_found_by_checksum_or_filename"] {
            let store = MemorySafetyStore();let safety = try DeletionSafetyController(store:store)
            let photos = FakePhotos();let api = FakeForwardAPI(photos:photos)
            let service = ForwardSyncService(safety:safety,photos:photos,api:api)
            try await service.enroll()
            var catalog = store.state.catalog!
            catalog.matching!.fingerprints = [.init(sourceID:"A",role:"original",checksum:"hash",originalFilename:"IMG_0001.JPG")]
            try await safety.saveCatalog(catalog)
            if status != "not_found_by_checksum_or_filename" {
                await api.setDiagnosticCandidates([.init(id:"candidate",checksum:status == "same_filename_different_content" ? "other":"hash",isTrashed:status == "exact_asset_in_trash",isExternal:status == "exact_external_asset")])
            }
            let revision = store.state.revision
            let rows = try await service.diagnoseUnassociated()
            XCTAssertEqual(rows.items.first?.result,status)
            XCTAssertEqual(store.state.revision,revision)
            XCTAssertTrue(store.state.catalog!.mappings.isEmpty)
            XCTAssertTrue(store.state.operations.isEmpty)
            let calls = await api.trace();XCTAssertFalse(calls.contains {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")})
        }
    }
}
