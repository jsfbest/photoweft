import XCTest
@testable import DeletionSafety

actor FakePhotos: ForwardPhotoSource {
    var ids: Set<String> = ["A", "B", "anchor"]
    var deleted: Set<String> = []
    var fail = false
    var matches: [ForwardResourceMapping] = []
    var fullInventoryCalls = 0
    var matchingInventoryCalls = 0
    var incrementalHistoryInvalid = false
    func invalidateIncrementalHistory() {incrementalHistoryInvalid = true}
    var signature = "v1"
    func setSignature(_ value: String) {signature = value}
    func set(ids: Set<String>, deleted: Set<String> = []) { self.ids = ids; self.deleted = deleted }
    func setFailure() { fail = true }
    func setMatches(_ matches: [ForwardResourceMapping]) { self.matches = matches }
    func resetInventoryTrace() { fullInventoryCalls = 0; matchingInventoryCalls = 0 }
    func inventoryTrace() -> (full: Int, matching: Int) { (fullInventoryCalls, matchingInventoryCalls) }
    func inventory(since token: Data?) throws -> ForwardInventory {
        fullInventoryCalls += 1
        if fail { throw TestFault.permission }
        return ForwardInventory(ids: ids, deletedIDs: deleted, token: Data("token".utf8), signatures: Dictionary(uniqueKeysWithValues: ids.map { ($0, signature) }))
    }
    func matchingInventory(since token: Data, knownIDs: Set<String>, signatures: [String: String]) throws -> ForwardInventory {
        matchingInventoryCalls += 1
        if fail { throw TestFault.permission }
        if incrementalHistoryInvalid { throw DeletionSafetyError.unsafeObservation }
        return ForwardInventory(ids: ids, deletedIDs: deleted, token: Data("token".utf8), signatures: Dictionary(uniqueKeysWithValues: ids.map { ($0, signature) }))
    }
    func fingerprints(for sourceIDs: Set<String>) -> [ForwardResourceFingerprint] {
        var result = matches.filter { sourceIDs.contains($0.sourceID) }.map {
            ForwardResourceFingerprint(sourceID: $0.sourceID, role: $0.role, checksum: $0.checksum, originalFilename: $0.originalFilename)
        }
        let covered = Set(result.map(\.sourceID))
        for id in sourceIDs.subtracting(covered).sorted() {
            result.append(ForwardResourceFingerprint(sourceID: id, role: "original", checksum: "unmatched-" + id))
        }
        return result
    }
    func lookup(sourceID: String, role: String, checksum: String) -> ForwardResourceMapping? {
        matches.first { $0.sourceID == sourceID && $0.role == role && $0.checksum == checksum }
    }
}

actor FakeForwardAPI: ForwardImmichConnection {
    nonisolated let serverIdentity = "https://test.invalid/api"
    private let photos: FakePhotos
    init(photos: FakePhotos) { self.photos = photos }
    var assets: [String:ForwardRemoteAsset] = [:]
    var owner = "owner"
    var calls: [String] = []
    var failure = false
    var diagnosticCandidates: [ForwardFilenameCandidate] = []
    func setDiagnosticCandidates(_ rows: [ForwardFilenameCandidate]) {diagnosticCandidates = rows}
    func filenameCandidates(_ filename: String) throws -> [ForwardFilenameCandidate] {
        if failure {throw TestFault.network}
        calls.append("filename:" + filename);return diagnosticCandidates
    }
    var trashDays = 30
    var contextHook: (@Sendable () async throws -> Void)?
    var assetHook: (@Sendable () async throws -> Void)?
    var trashHook: (@Sendable () async throws -> Void)?
    func setTrashDays(_ days:Int) { trashDays = days }
    func setContextHook(_ hook: @escaping @Sendable () async throws -> Void) { contextHook = hook }
    func setAssetHook(_ hook: @escaping @Sendable () async throws -> Void) { assetHook = hook }
    func setTrashHook(_ hook: @escaping @Sendable () async throws -> Void) {trashHook = hook}
    func context() async throws -> (ownerID:String,trashDays:Int) {
        try await contextHook?()
        if failure { throw TestFault.network }; return (owner,trashDays)
    }
    func setOwner(_ owner:String) { self.owner = owner }
    func removeAsset(_ id:String) {assets.removeValue(forKey:id)}
    var missingAsNotFound = false
    func useNotFoundErrors() {missingAsNotFound = true}
    var missingAccessAmbiguous = false
    func useUnavailableErrors() {missingAccessAmbiguous = true}
    func setFailure() { failure = true }
    func asset(_ id:String) async throws -> ForwardRemoteAsset {
        try await assetHook?()
        calls.append("get:\(id)")
        guard let asset = assets[id] else {
            if missingAccessAmbiguous {throw ForwardImmichError.assetUnavailable(id)}
            if missingAsNotFound {throw ForwardImmichError.assetNotFound(id)}
            throw TestFault.network
        }
        return asset
    }
    func set(_ id:String, checksum:String = "hash", trashed:Bool = false, live:String? = nil, library:String? = nil) {
        assets[id] = ForwardRemoteAsset(id:id,ownerID:owner,checksum:checksum,libraryID:library,isTrashed:trashed,livePhotoVideoID:live)
    }
    func trace() -> [String] {calls}
    func match(sourceID:String,role:String,checksum:String) async -> ForwardResourceMapping? {
        await photos.lookup(sourceID: sourceID, role: role, checksum: checksum)
    }
    func trash(_ id:String) async throws {
        calls.append("trash:\(id)")
        try await trashHook?()
        let asset = assets[id]!
        assets[id] = ForwardRemoteAsset(id:id,ownerID:asset.ownerID,checksum:asset.checksum,libraryID:nil,isTrashed:true,livePhotoVideoID:asset.livePhotoVideoID)
    }
    func restore(_ id:String) {
        calls.append("restore:\(id)"); let asset = assets[id]!
        assets[id] = ForwardRemoteAsset(id:id,ownerID:asset.ownerID,checksum:asset.checksum,libraryID:nil,isTrashed:false,livePhotoVideoID:asset.livePhotoVideoID)
    }
}

final class ForwardSyncTests: XCTestCase {
    func fixture() async throws -> (ForwardSyncService,DeletionSafetyController,MemorySafetyStore,FakePhotos,FakeForwardAPI) {
        let store = MemorySafetyStore(); let safety = try DeletionSafetyController(store:store)
        let photos = FakePhotos(); let api = FakeForwardAPI(photos: photos)
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        try await service.enroll()
        try await safety.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow: 100))
        await api.set("remote")
        await photos.setMatches([ForwardResourceMapping(sourceID:"A",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:nil,managed:false)])
        try await service.matchExisting()
        return (service,safety,store,photos,api)
    }
    func testFirstVerifiedMappingIsAutomaticallyManagedWithoutEnablingOrExecutingDeletion() async throws {
        let (_,_,store,_,api) = try await fixture()
        XCTAssertFalse(store.state.enabled)
        XCTAssertTrue(store.state.catalog!.mappings[0].managed)
        let calls = await api.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:") || $0.hasPrefix("restore:")}))
    }
    func testMissingWithoutExplicitDeletionEvidenceDoesNotDelete() async throws {
        let (service,safety,_,photos,_) = try await fixture()
        try await service.adoptMatches(); try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"])
        let preview = try await service.preview()
        XCTAssertTrue(preview.plan.targets.isEmpty)
    }
    func testEndToEndPreviewApplyAndRestoreUseSameRemoteID() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        try await service.adoptMatches(); try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.preview()
        XCTAssertEqual(preview.plan.targets.count,1)
        let before = await api.trace(); XCTAssertFalse(before.contains(where:{$0.hasPrefix("trash:")}))
        try await service.apply(planID:preview.plan.id)
        XCTAssertEqual(store.state.operations.last?.status,.trashed)
        await photos.set(ids:["A","B","anchor"])
        let restored = try await service.preview()
        XCTAssertEqual(restored.restores.count,1)
        try await service.apply(planID:restored.plan.id)
        XCTAssertEqual(store.state.operations.last?.status,.restored)
        let calls = await api.trace(); XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")},["trash:remote"])
        XCTAssertEqual(calls.filter{$0.hasPrefix("restore:")},["restore:remote"])
    }
    func testManualRemoteTrashSuppressesUploadAndIsNotAutoRestored() async throws {
        let (service,_,store,_,api) = try await fixture()
        try await service.adoptMatches(); await api.set("remote",trashed:true)
        let preview = try await service.preview()
        XCTAssertTrue(preview.restores.isEmpty)
        XCTAssertEqual(store.state.catalog!.suppressedSourceIDs,["A"])
    }
    func testManualRemoteRestoreDoesNotGetTrashedAgain() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        try await service.adoptMatches(); try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let first = try await service.preview(); try await service.apply(planID:first.plan.id)
        await api.set("remote",trashed:false)
        let next = try await service.preview()
        XCTAssertTrue(next.plan.targets.isEmpty); XCTAssertEqual(next.catalog.conflicts,["remote"])
        try await service.keepConflicts()
        let kept = try await service.preview(); XCTAssertTrue(kept.catalog.conflicts.isEmpty)
        XCTAssertTrue(kept.catalog.mappings[0].keptByUser)
    }
    func testAccountChangeAndPhotoFailureLatchWithoutWrites() async throws {
        for photoFailure in [true,false] {
            let (service,safety,store,photos,api) = try await fixture()
            try await safety.setEnabled(true)
            if photoFailure {await photos.setFailure()} else {await api.setOwner("different")}
            do {_ = try await service.preview(); XCTFail("unsafe preview accepted")} catch {}
            XCTAssertNotNil(store.state.pausedReason)
            let calls = await api.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
        }
    }
    func testSharedChecksumPreservesRemoteWhileAnySourceLives() async throws {
        let (service,_,_,photos,_) = try await fixture()
        await photos.setMatches([ForwardResourceMapping(sourceID:"B",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:nil,managed:false)])
        try await service.matchExisting(); try await service.adoptMatches()
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.preview(); XCTAssertTrue(preview.plan.targets.isEmpty)
    }
    func testLivePhotoOnlyTrashesRootAndRetainsPairedVideo() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        await api.set("remote",live:"motion"); await api.set("motion",checksum:"motion-hash")
        // The original mapping has no linkage, so a stale relationship must be rejected first.
        do {_ = try await service.preview();} catch {}
        let freshStore = MemorySafetyStore(); let freshSafety = try DeletionSafetyController(store:freshStore)
        let fresh = ForwardSyncService(safety:freshSafety,photos:photos,api:api)
        try await fresh.enroll()
        try await freshSafety.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow: 100))
        await photos.setMatches([
          ForwardResourceMapping(sourceID:"A",role:"original",remoteID:"remote",checksum:"hash",livePhotoVideoID:"motion",managed:false),
          ForwardResourceMapping(sourceID:"A",role:"pairedVideo",remoteID:"motion",checksum:"motion-hash",livePhotoVideoID:nil,managed:false)])
        try await fresh.matchExisting(); try await fresh.adoptMatches(); try await freshSafety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let plan = try await fresh.preview(); XCTAssertEqual(plan.plan.targets.map(\.remoteID),["remote"])
        try await fresh.apply(planID:plan.plan.id)
        let calls = await api.trace(); XCTAssertFalse(calls.contains("trash:motion"))
        _ = safety
    }
    func testUnmanagedPairOrMissingLinkIsConflict() async throws {
        let (service,_,_,_,api) = try await fixture()
        try await service.adoptMatches(); await api.set("remote",live:"untracked-motion")
        let preview = try await service.preview(); XCTAssertEqual(preview.catalog.conflicts,["remote"])
    }
    func testCreatedUploadsManagedButChecksumDuplicatesNeedAdoption() async throws {
        let (service,_,store,_,api) = try await fixture()
        await api.set("new-video",checksum:"video-hash")
        try await service.recordUploads([ForwardUploadEvent(deviceAssetID:"B:video",remoteID:"new-video",checksum:"video-hash",created:true)])
        XCTAssertTrue(store.state.catalog!.mappings.first(where:{$0.remoteID == "new-video"})!.managed)
        await api.set("duplicate",checksum:"dup-hash")
        try await service.recordUploads([ForwardUploadEvent(deviceAssetID:"B:edited",remoteID:"duplicate",checksum:"dup-hash",created:false)])
        XCTAssertFalse(store.state.catalog!.mappings.first(where:{$0.remoteID == "duplicate"})!.managed)
    }
    func testHistoricalVariantsAreRetainedAndMissingRemoteIsAnError() async throws {
        let (service,_,store,_,api) = try await fixture()
        await api.set("version2",checksum:"v2")
        try await service.recordUploads([ForwardUploadEvent(deviceAssetID:"A",remoteID:"version2",checksum:"v2",created:true)])
        XCTAssertEqual(store.state.catalog!.mappings.count,2)
        await api.setFailure()
        do {_ = try await service.preview(); XCTFail()} catch {}
        XCTAssertNotNil(store.state.pausedReason)
    }
    func testSourceRestoresAfterPreviewBeforeApplyStopsDeletes() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        try await service.adoptMatches(); try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.preview()
        await photos.set(ids:["A","B","anchor"])
        do {try await service.apply(planID:preview.plan.id); XCTFail()} catch {}
        let calls = await api.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
    }
    func testAutomaticRunDoesNothingWhenDisabledOrPaused() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        try await service.adoptMatches(); await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.automaticRun()
        try await safety.setEnabled(true); try await safety.stop()
        try await service.automaticRun()
        let calls = await api.trace(); XCTAssertFalse(calls.contains(where:{$0.hasPrefix("trash:")}))
    }
    func testEmptyInventoryAndInvalidTokenCannotCreateNewBaseline() async throws {
        let (service,_,store,photos,_) = try await fixture()
        await photos.set(ids:[])
        do {_ = try await service.preview(); XCTFail()} catch {}
        XCTAssertEqual(store.state.catalog!.baselineCount,3); XCTAssertNotNil(store.state.pausedReason)
        do {try await service.enroll(); XCTFail()} catch {}
    }
    func testExplicitRebaselineDisarmsMappingsAndRetainsAuditHistory() async throws {
        let (service,safety,store,_,_) = try await fixture()
        try await service.adoptMatches();let previous = store.state.catalog!.scope
        try await service.rebaseline()
        XCTAssertFalse(store.state.enabled);XCTAssertTrue(store.state.catalog!.mappings.isEmpty)
        XCTAssertNotEqual(previous.libraryID,store.state.catalog!.scope.libraryID)
        XCTAssertEqual(store.state.retiredCatalogs.count,1)
        try await safety.setEnabled(true)
        do {try await service.rebaseline();XCTFail()}catch{}
    }

    func testApprovalCannotAdoptNewUnseenMatches() async throws {
        let (service,_,_,photos,api) = try await fixture()
        await api.set("another",checksum:"another")
        await photos.setMatches([ForwardResourceMapping(sourceID:"B",role:"video",remoteID:"another",checksum:"another",livePhotoVideoID:nil,managed:false)])
        try await service.matchExisting()
        do {try await service.adoptMatches(expectedIDs:["A|original|remote"]);XCTFail()}catch{XCTAssertEqual(error as? DeletionSafetyError,.stalePlan)}
    }
    func testManualRestoreThenManualRetrashDoesNotResurrectAsset() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        try await service.adoptMatches();try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let deleted = try await service.preview();try await service.apply(planID:deleted.plan.id)
        await photos.set(ids:["A","B","anchor"]);await api.set("remote",trashed:false)
        _ = try await service.preview()
        await api.set("remote",trashed:true)
        let next = try await service.preview();XCTAssertTrue(next.restores.isEmpty)
    }

    func testStoppingLargePhotoReadCancelsItsDetachedWorker() async throws {
        let started = expectation(description:"worker started")
        let cancelled = expectation(description:"worker cancelled")
        let operation = Task {
            try await runForwardPhotoRead {
                started.fulfill()
                do {try await Task.sleep(nanoseconds:5_000_000_000)}
                catch {cancelled.fulfill();throw error}
                return true
            }
        }
        await fulfillment(of:[started],timeout:1)
        operation.cancel()
        do {_ = try await operation.value;XCTFail("detached read ignored stop")}catch{}
        await fulfillment(of:[cancelled],timeout:1)
    }

    func testManualDecisionObservedDuringApplyPersistsBeforeNextScan() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        try await service.adoptMatches();try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let first = try await service.preview();try await service.apply(planID:first.plan.id)
        let empty = try await service.preview()
        await api.set("remote",trashed:false)
        try await service.apply(planID:empty.plan.id)
        await photos.set(ids:["A","B","anchor"]);await api.set("remote",trashed:true)
        let next = try await service.preview();XCTAssertTrue(next.restores.isEmpty)
    }

    func testOpaqueSourceIdentifierContainingColonIsNotTruncated() async throws {
        let (service,_,store,photos,api) = try await fixture()
        await photos.set(ids:["A","B","anchor","opaque:source"])
        await api.set("colon-video",checksum:"colon-hash")
        try await service.recordUploads([ForwardUploadEvent(deviceAssetID:"opaque:source:video",remoteID:"colon-video",checksum:"colon-hash",created:true)])
        XCTAssertEqual(store.state.catalog?.mappings.last?.sourceID,"opaque:source")
        XCTAssertEqual(store.state.catalog?.mappings.last?.role,"video")
    }

    func testUnindexedNewSourceCannotBeBypassedByDisablingMatching() async throws {
        let (service,_,_,photos,_) = try await fixture()
        try await service.adoptMatches();try await service.setMatchingEnabled(false)
        await photos.set(ids:["B","anchor","new-unindexed"],deleted:["A"])
        let preview = try await service.preview()
        XCTAssertTrue(preview.plan.targets.isEmpty);XCTAssertEqual(preview.catalog.conflicts,["remote"])
    }
    func testKnownLiveFingerprintProtectsSharedRemoteBeforeItsLookupFinishes() async throws {
        let (service,safety,_,photos,_) = try await fixture()
        try await service.adoptMatches()
        var catalog = await safety.snapshot().catalog!
        catalog.matching?.fingerprints.removeAll { $0.sourceID == "B" }
        catalog.matching?.fingerprints.append(ForwardResourceFingerprint(sourceID:"B",role:"original",checksum:"hash"))
        try await safety.saveCatalog(catalog)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.preview()
        XCTAssertTrue(preview.plan.targets.isEmpty);XCTAssertEqual(preview.catalog.conflicts,["remote"])
    }

}
