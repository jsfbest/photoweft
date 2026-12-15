import XCTest
@testable import DeletionSafety

final class LivePhotoVariantsTests:XCTestCase {
    func testOnlyLegacyEditedLivePhotosAreReindexedAndUpgradeResumes() throws {
        var state = ForwardMatchingState()
        state.fingerprints = [
          .init(sourceID:"edited-live",role:"pairedVideo",checksum:"raw"),
          .init(sourceID:"edited-live",role:"fullSizePhoto",checksum:"still"),
          .init(sourceID:"plain-live",role:"pairedVideo",checksum:"video"),
          .init(sourceID:"photo",role:"edited",checksum:"image")]
        for id in ["edited-live","plain-live","photo"] {
            state.indexedSignatures[id] = "v1";state.observedSignatures[id] = "v1"
        }
        let before = state.fingerprints
        state.preparePairedVideoUpgrade(currentIDs:["edited-live","plain-live","photo"])
        XCTAssertEqual(state.pairedVideoReindexIDs,["edited-live"])
        XCTAssertTrue(state.needsIndex("edited-live"))
        XCTAssertFalse(state.needsIndex("plain-live"))
        XCTAssertFalse(state.needsIndex("photo"))
        XCTAssertEqual(state.fingerprints,before)
        var resumed = try JSONDecoder().decode(ForwardMatchingState.self,from:JSONEncoder().encode(state))
        resumed.preparePairedVideoUpgrade(currentIDs:["edited-live","plain-live","photo"])
        XCTAssertEqual(resumed.pairedVideoReindexIDs,["edited-live"])
        resumed.pairedVideoReindexIDs?.remove("edited-live")
        resumed.preparePairedVideoUpgrade(currentIDs:["edited-live","plain-live","photo"])
        XCTAssertFalse(resumed.needsIndex("edited-live"))
    }

    func testVariantDedupKeepsDifferentVideosAndDifferentSources() {
        let raw = ForwardResourceFingerprint(sourceID:"A",role:"pairedVideo",checksum:"raw")
        let full = ForwardResourceFingerprint(sourceID:"A",role:"pairedVideo",checksum:"edited")
        let other = ForwardResourceFingerprint(sourceID:"B",role:"pairedVideo",checksum:"raw")
        XCTAssertEqual(ForwardResourceFingerprint.unique([raw,full,raw,other,full]),[raw,full,other])
    }

    func testLegacyMissingPairWithoutCachedVideoIsStillReindexed() {
        var state = ForwardMatchingState()
        state.fingerprints = [.init(sourceID:"base-only",role:"original",checksum:"still")]
        state.preparePairedVideoUpgrade(currentIDs:["base-only"],missingPairedSourceIDs:["base-only","absent"])
        XCTAssertEqual(state.pairedVideoReindexIDs,["base-only"])
    }

    func testEditedVideoPairResolvesConflictWithoutDeletingStandaloneVideos() async throws {
        let store = MemorySafetyStore();let safety = try DeletionSafetyController(store:store)
        let photos = FakePhotos();let api = FakeForwardAPI(photos:photos)
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        try await service.enroll()
        try await safety.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow:100))
        await api.set("still",checksum:"still-hash",live:"edited-video")
        await api.set("raw-video",checksum:"raw-hash")
        await api.set("edited-video",checksum:"edited-hash")
        let still = ForwardResourceMapping(sourceID:"A",role:"fullSizePhoto",remoteID:"still",checksum:"still-hash",livePhotoVideoID:"edited-video",managed:false)
        let raw = ForwardResourceMapping(sourceID:"A",role:"pairedVideo",remoteID:"raw-video",checksum:"raw-hash",livePhotoVideoID:nil,managed:false)
        let edited = ForwardResourceMapping(sourceID:"A",role:"pairedVideo",remoteID:"edited-video",checksum:"edited-hash",livePhotoVideoID:nil,managed:false)
        await photos.setMatches([still,raw])
        try await service.matchExisting()
        let incomplete = try await service.preview()
        XCTAssertEqual(incomplete.catalog.conflicts,["still"])
        var legacy = store.state.catalog!
        legacy.matching!.pairedVideoResourceVersion = nil
        try await safety.saveCatalog(legacy)
        await photos.setMatches([still,raw,edited])
        _ = try await service.synchronizeMatching()
        XCTAssertTrue(store.state.catalog!.matching!.pairedVideoReindexIDs!.isEmpty)
        XCTAssertTrue(store.state.catalog!.conflicts.isEmpty)
        let complete = try await service.preview()
        XCTAssertTrue(complete.catalog.conflicts.isEmpty)
        XCTAssertTrue(complete.plan.targets.isEmpty)
        XCTAssertFalse(store.state.enabled)
        XCTAssertTrue(store.state.operations.isEmpty)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let deleted = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertEqual(deleted.plan.targets.map(\.remoteID),["still"])
        XCTAssertEqual(store.state.catalog!.mappings.filter {$0.role == "pairedVideo"}.count,2)
    }

    func testFailedSupplementalReadRetainsUpgradeWorkAndMappings() async throws {
        let store = MemorySafetyStore();let safety = try DeletionSafetyController(store:store)
        let photos = FakePhotos();let api = FakeForwardAPI(photos:photos)
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        try await service.enroll()
        var catalog = store.state.catalog!
        catalog.matching!.fingerprints = [.init(sourceID:"A",role:"pairedVideo",checksum:"v"),.init(sourceID:"A",role:"edited",checksum:"s")]
        catalog.matching!.indexedSignatures = ["A":"v1"]
        catalog.matching!.observedSignatures = ["A":"v1"]
        try await safety.saveCatalog(catalog)
        await photos.setFailure()
        do { _ = try await service.synchronizeMatching();XCTFail() } catch {}
        XCTAssertEqual(store.state.catalog!.matching!.fingerprints,catalog.matching!.fingerprints)
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertTrue(store.state.operations.isEmpty)
    }
}
