import XCTest
@testable import DeletionSafety

actor IndexConcurrencyProbe {
    var active = 0;var peak = 0
    func work(_ value:Int) async throws -> Int {
        active += 1;peak = max(peak,active)
        defer {active -= 1}
        try await Task.sleep(nanoseconds:2_000_000)
        return value
    }
    func maximum() -> Int {peak}
}

final class InitialIndexTests:XCTestCase {
    func testInitialBuildContinuesUntilEveryResourceHasOneLookupThenIdles() async throws {
        let ids = (0..<80).map {String(format:"source-%03d",$0)}
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture(ids:ids)
        let now = Date()
        _ = try await service.synchronizeMatching(now:now)
        let first = store.state.catalog!
        XCTAssertEqual(first.matching!.indexedSignatures.count,ForwardMatchingState.initialSourceBatchSize)
        XCTAssertEqual(first.matching!.continuationDelay(in:first,allowHashing:true),1)
        for offset in 1..<10 where store.state.catalog!.matching!.initialBuildCompletedAt == nil {
            _ = try await service.synchronizeMatching(now:now.addingTimeInterval(Double(offset)))
        }
        let complete = store.state.catalog!, matching = complete.matching!
        XCTAssertNotNil(matching.initialBuildCompletedAt)
        XCTAssertEqual(matching.progress(in:complete).completedSources,ids.count)
        XCTAssertNil(matching.continuationDelay(in:complete,allowHashing:true))
        let history = await photos.hashHistory(), calls = await api.trace()
        XCTAssertEqual(history.reduce(0){$0+$1.count},ids.count)
        XCTAssertEqual(Set(calls).count,ids.count)
        let prior = calls.count
        _ = try await service.synchronizeMatching(now:now.addingTimeInterval(20))
        let after = await api.trace();XCTAssertEqual(after.count,prior)
    }
    func testQueryFailureKeepsFinishedHashesForResume() async throws {
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture(ids:(0..<50).map{"s-\($0)"})
        // Fail only in matching; context and source reads remain healthy.
        await api.configure(wrongMapping:true);await api.publish("s-0-v1",id:"wrong")
        do {_ = try await service.synchronizeMatching();XCTFail()}catch{}
        XCTAssertEqual(store.state.catalog!.matching!.indexedSignatures.count,ForwardMatchingState.initialSourceBatchSize)
        let before = await photos.hashHistory()
        let resumed = try DeletionSafetyController(store:store)
        try await resumed.cancelPlan();await api.configure()
        let next = ForwardSyncService(safety:resumed,photos:photos,api:api)
        _ = try await next.synchronizeMatching()
        let after = await photos.hashHistory()
        XCTAssertTrue(before[0].isDisjoint(with:after.last!))
    }
    func testBoundedConcurrencyPreservesOrderAndDoesNotExceedLimit() async throws {
        let probe = IndexConcurrencyProbe()
        let values = try await forwardConcurrentMap(Array(0..<20),limit:4) {try await probe.work($0)}
        XCTAssertEqual(values,Array(0..<20));let maximum = await probe.maximum()
        XCTAssertEqual(maximum,4)
    }
    func testOldSchemaKeepsCachedHashesMappingsAndJournalAndBacksUpOnce() async throws {
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture(ids:["A","anchor"])
        await api.publish("A-v1",id:"known")
        _ = try await service.synchronizeMatching()
        var old = store.state
        old.catalog!.matching!.initialBuildCompletedAt = nil
        old.catalog!.matching!.lookupCompletedKeys = nil
        old.operations = [DeletionOperation(planID:UUID(),scope:old.scope!,target:DeletionTarget(sourceIDs:["old"],remoteID:"historical",checksum:"history"),requestedAt:Date(),status:.trashed)]
        old.retiredCatalogs = [old.catalog!]
        old.deletionSettings = ForwardDeletionSettings(windowMinutes:5,maximumPercentInWindow:2)
        let encoder = JSONEncoder();encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(old)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-upgrade-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let file = root.appendingPathComponent("forward-safety.json")
        try original.write(to:file)
        let disk = try DeletionSafetyFileStore(url:file)
        let controller = try DeletionSafetyController(store:disk)
        let resumed = ForwardSyncService(safety:controller,photos:photos,api:api)
        let before = await photos.hashHistory()
        _ = try await resumed.synchronizeMatching()
        let after = await photos.hashHistory();XCTAssertEqual(before,after)
        let saved = try disk.load()
        XCTAssertEqual(try encoder.encode(saved.operations),try encoder.encode(old.operations))
        XCTAssertEqual(saved.retiredCatalogs.count,old.retiredCatalogs.count)
        XCTAssertEqual(saved.deletionSettings,old.deletionSettings)
        XCTAssertEqual(saved.scope,old.scope);XCTAssertEqual(saved.catalog!.mappings,old.catalog!.mappings)
        XCTAssertEqual(saved.catalog!.matching!.indexedSignatures,old.catalog!.matching!.indexedSignatures)
        XCTAssertEqual(try Data(contentsOf:file.appendingPathExtension("before-index-v2.backup")),original)
        _ = try await resumed.synchronizeMatching()
        XCTAssertEqual(try Data(contentsOf:file.appendingPathExtension("before-index-v2.backup")),original)
    }
    func testCompletedInitialBuildUsesSmallBatchesForNewPhotos() async throws {
        let (service,_,store,photos,_) = try await ContinuousMatchingTests().fixture()
        _ = try await service.synchronizeMatching()
        XCTAssertNotNil(store.state.catalog!.matching!.initialBuildCompletedAt)
        for i in 0..<50 {await photos.add("new-\(i)")}
        _ = try await service.synchronizeMatching()
        let batches = await photos.hashHistory();XCTAssertEqual(batches.last!.count,ForwardMatchingState.initialSourceBatchSize)
        XCTAssertEqual(store.state.catalog!.matching!.continuationDelay(in:store.state.catalog!,allowHashing:true),1)
    }
    func testPowerPolicyDoesNotContinuouslyPollWhenOnlyHashingIsDeferred() async throws {
        let (service,_,store,_,_) = try await ContinuousMatchingTests().fixture(ids:(0..<80).map{"s-\($0)"})
        _ = try await service.synchronizeMatching()
        let c = store.state.catalog!
        XCTAssertNil(c.matching!.continuationDelay(in:c,allowHashing:false))
        XCTAssertEqual(c.matching!.progress(in:c).totalSources,80)
    }
    func testInvalidExistingUpgradeBackupStopsBeforeChangingDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-invalid-backup-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let file = root.appendingPathComponent("state.json"), disk = try DeletionSafetyFileStore(url:file)
        var current = try disk.load()
        let scope = DeletionScope(server:"https://test.invalid/api",ownerID:"owner",libraryID:"library")
        current.catalog = ForwardSyncCatalog(scope:scope,baselineCount:1,token:Data([1]),currentIDs:["A"],lastHealthyAt:Date())
        current.catalog!.matching = ForwardMatchingState();current.revision += 1
        try disk.save(current,expectedRevision:0)
        let original = try Data(contentsOf:file)
        try FileManager.default.createDirectory(at:file.appendingPathExtension("before-index-v2.backup"),withIntermediateDirectories:false)
        var next = current;next.revision += 1;next.catalog!.matching!.lookupCompletedKeys = []
        XCTAssertThrowsError(try disk.save(next,expectedRevision:current.revision))
        XCTAssertEqual(try Data(contentsOf:file),original)
    }
    func testUnknownSchemaIsRejectedWithoutResettingFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-future-schema-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let file = root.appendingPathComponent("state.json"), disk = try DeletionSafetyFileStore(url:file)
        var future = DeletionSafetyState();future.schemaVersion = 99
        let data = try JSONEncoder().encode(future);try data.write(to:file)
        XCTAssertThrowsError(try disk.load());XCTAssertEqual(try Data(contentsOf:file),data)
    }

    func testNormalSourceChangeRequeuesReadOnlyWorkWithoutDeletionPause() async throws {
        let (service,_,store,photos,_) = try await ContinuousMatchingTests().fixture()
        await photos.configure(changeWhileHashing:true)
        do {_ = try await service.synchronizeMatching();XCTFail()}catch{XCTAssertEqual(error as? DeletionSafetyError,.matchingSourceChanged)}
        XCTAssertNil(store.state.pausedReason);XCTAssertFalse(store.state.enabled)
        XCTAssertNil(store.state.plan);XCTAssertTrue(store.state.catalog!.mappings.isEmpty)
        await photos.configure()
        _ = try await service.synchronizeMatching()
        XCTAssertEqual(store.state.catalog!.matching!.indexedSignatures.count,2)
    }
    func testSourceChangeDisarmsEnabledDeletionAndKeepsProtectionLatch() async throws {
        let (service,safety,store,photos,api) = try await ContinuousMatchingTests().fixture()
        try await safety.setEnabled(true);await photos.configure(changeWhileHashing:true)
        do {_ = try await service.synchronizeMatching();XCTFail()}catch{}
        XCTAssertFalse(store.state.enabled);XCTAssertNotNil(store.state.pausedReason)
        XCTAssertNil(store.state.approval)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }

    func testReadWorkerCancellationRemainsCancellationInsteadOfGenericFailure() async throws {
        let task = Task {
            try await runForwardPhotoRead { () async throws -> Int in
                while !Task.isCancelled {await Task.yield()}
                throw TestFault.permission
            }
        }
        task.cancel()
        do {_ = try await task.value;XCTFail()}catch{XCTAssertTrue(error is CancellationError)}
    }
    func testMappedResourcesDoNotDuplicateProgressKeysInDatabase() async throws {
        let (service,_,store,_,api) = try await ContinuousMatchingTests().fixture()
        await api.publish("A-v1",id:"remote-A")
        _ = try await service.synchronizeMatching()
        XCTAssertFalse(store.state.catalog!.matching!.lookupCompletedKeys!.contains {$0.sourceID == "A"})
        XCTAssertEqual(store.state.catalog!.matching!.progress(in:store.state.catalog!).completedSources,2)
    }

    func testAssociationPercentageDoesNotRoundIncompleteWorkToOneHundred() {
        let value = ForwardIndexProgress(initialBuild:false,totalSources:16000,indexedSources:15999,completedSources:15999,totalResources:16000,matchedResources:15000,pendingResources:1)
        XCTAssertLessThan(value.fractionComplete,1);XCTAssertEqual(value.percentageText,"99.99%")
        let half = ForwardIndexProgress(initialBuild:true,totalSources:10,indexedSources:10,completedSources:0,totalResources:10,matchedResources:0,pendingResources:10)
        XCTAssertEqual(half.fractionComplete,0.5)
    }

}
